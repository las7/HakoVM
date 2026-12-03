import ArgumentParser
import Containerization
import Foundation
import HakoCore

/// Model Context Protocol server over stdio. Register with:  claude mcp add hako -- hako mcp
///
/// Everything a tool call asks for is checked against the flags the person
/// started the server with. The model can choose commands; it cannot widen what
/// the sandbox reaches.
struct Mcp: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Serve HakoVM as an MCP tool server on stdio")
    @Option(name: .long, help: "Default image") var image: String = Env.defaultImage
    @Option(name: .long, help: "Share a host directory with every sandbox: host:guest[:ro]. Repeatable.") var mount: [String] = []
    @Flag(name: .long, help: "Allow tools to request a network interface for the guest") var allowNetwork = false
    @Flag(name: .long, help: "Allow tools to name images that are not cached. The host then contacts the registry in the image name.") var allowPull = false
    @Option(name: .long, help: "Allow tools to share directories under this host path. Repeatable.") var allowMountUnder: [String] = []
    @Flag(name: .long, help: "Allow tools to share any host directory except your home directory and its parents") var allowMounts = false
    @Flag(name: .long, help: "Allow tools to replace an existing commit") var allowCommitOverwrite = false
    @Option(name: .long, help: "Largest guest memory a tool may ask for, MiB") var maxMemory: Int = 4096
    @Option(name: .long, help: "Largest vCPU count a tool may ask for") var maxCpus: Int = 4
    @Option(name: .long, help: "Longest command timeout a tool may ask for, seconds") var maxTimeout: Int = 600
    @Option(name: .long, help: "Bytes of stdout, and of stderr, returned per command") var maxOutput: Int = 256 * 1024
    @Option(name: .long, help: "Persistent sandboxes that may exist at once") var maxSandboxes: Int = 8
    @Option(name: .long, help: "One-shot runs that may execute at once; more wait") var maxConcurrent: Int = 4
    @Option(name: .long, help: "Stop a persistent sandbox after this many idle seconds") var idleTimeout: Int = 900
    @Flag(name: .long, help: "Do not put git config, git hooks and tool settings in writable shares back after a run") var noProtect = false

    func run() async throws {
        try await cli {
            signal(SIGPIPE, SIG_IGN)
            let policy = McpPolicy(
                defaultImage: image, defaultMounts: try mount.map { try MountSpec.parse($0) },
                allowNetwork: allowNetwork, allowPull: allowPull, mountRoots: allowMountUnder.map { HostPath.resolved(MountSpecPath.expand($0)) },
                allowAnyMount: allowMounts, allowCommitOverwrite: allowCommitOverwrite,
                maxMemory: max(64, maxMemory), maxCpus: max(1, min(maxCpus, SandboxSpec.cpuRange.upperBound)), maxTimeout: max(1, maxTimeout),
                maxOutput: max(1024, maxOutput), maxSandboxes: max(0, maxSandboxes), maxConcurrent: max(1, maxConcurrent),
                idleTimeout: max(0, idleTimeout), protect: !noProtect)
            for m in policy.defaultMounts { try m.validateOnDisk() }
            let server = McpServer(policy: policy, out: LineWriter(fd: STDOUT_FILENO))
            await server.serve(lines: LineReader.lines(fd: STDIN_FILENO))
            await server.shutdown()
        }
    }
}

enum MountSpecPath {
    static func expand(_ p: String) -> String {
        if p == "~" { return NSHomeDirectory() }
        if p.hasPrefix("~/") { return NSHomeDirectory() + String(p.dropFirst(1)) }
        return p.hasPrefix("/") ? p : FileManager.default.currentDirectoryPath + "/" + p
    }
}

struct McpPolicy: Sendable {
    var defaultImage: String
    var defaultMounts: [MountSpec]
    var allowNetwork: Bool
    var allowPull: Bool
    var mountRoots: [String]
    var allowAnyMount: Bool
    var allowCommitOverwrite: Bool
    var maxMemory: Int
    var maxCpus: Int
    var maxTimeout: Int
    var maxOutput: Int
    var maxSandboxes: Int
    var maxConcurrent: Int
    var idleTimeout: Int
    var protect: Bool
}

/// Serialises whole lines onto one file descriptor.
final class LineWriter: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    init(fd: Int32) { self.fd = fd }

    /// Returns false when the peer is gone.
    @discardableResult
    func send(_ object: [String: Any]) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return false }
        data.append(0x0A)
        return lock.withLock {
            data.withUnsafeBytes { buf in
                var off = 0
                while off < buf.count {
                    let n = write(fd, buf.baseAddress! + off, buf.count - off)
                    if n < 0 { if errno == EINTR { continue }; return false }
                    off += n
                }
                return true
            }
        }
    }
}

/// Reads newline-delimited text from a file descriptor on its own thread.
enum LineReader {
    static func lines(fd: Int32, maxLine: Int = 64 << 20) -> AsyncStream<String> {
        AsyncStream { continuation in
            let thread = Thread {
                var pending = Data()
                var buf = [UInt8](repeating: 0, count: 65536)
                while true {
                    let n = read(fd, &buf, buf.count)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { break }
                    pending.append(buf, count: n)
                    while let nl = pending.firstIndex(of: 0x0A) {
                        let line = pending[pending.startIndex..<nl]
                        continuation.yield(String(decoding: line, as: UTF8.self))
                        pending = Data(pending[pending.index(after: nl)...])
                    }
                    if pending.count > maxLine { break }
                }
                continuation.finish()
            }
            thread.stackSize = 1 << 20
            thread.start()
        }
    }
}

actor McpServer {
    private var startsInFlight = 0
    static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    let policy: McpPolicy
    let out: LineWriter
    private var sessions: [String: Session] = [:]
    private var inflight: [String: Task<Void, Never>] = [:]
    private var oneShots = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var reaper: Task<Void, Never>? = nil

    init(policy: McpPolicy, out: LineWriter) { self.policy = policy; self.out = out }

    func serve(lines: AsyncStream<String>) async {
        if policy.idleTimeout > 0 {
            reaper = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    await self?.reapIdle()
                }
            }
        }
        for await line in lines {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            guard let data = line.data(using: .utf8), let any = try? JSONSerialization.jsonObject(with: data) else {
                out.send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "parse error"]])
                continue
            }
            guard let msg = any as? [String: Any], let method = msg["method"] as? String else {
                // A response to something we never asked, or a batch. Neither is supported.
                if let m = any as? [String: Any], m["id"] != nil, m["method"] == nil { continue }
                out.send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32600, "message": "invalid request"]])
                continue
            }
            let id = msg["id"]
            let params = msg["params"] as? [String: Any] ?? [:]
            switch method {
            case "initialize":
                let asked = params["protocolVersion"] as? String ?? ""
                let version = Self.protocolVersions.contains(asked) ? asked : Self.protocolVersions[0]
                reply(id, ["protocolVersion": version, "capabilities": ["tools": [:] as [String: Any]],
                           "serverInfo": ["name": "hako", "title": "HakoVM", "version": Env.version],
                           "instructions": "Runs commands in disposable Linux microVMs on this Mac. hako_run is one command in a fresh VM. sandbox_start gives a VM that keeps its state across sandbox_exec calls until sandbox_stop."])
            case "ping":
                reply(id, [:])
            case "tools/list":
                reply(id, ["tools": McpTools.definitions(policy)])
            case "notifications/cancelled":
                if let rid = params["requestId"] { inflight[Self.key(rid)]?.cancel() }
            case "tools/call":
                guard let id else { continue }
                let name = params["name"] as? String ?? ""
                let args = params["arguments"] as? [String: Any] ?? [:]
                guard McpTools.names.contains(name) else {
                    replyError(id, -32602, "unknown tool: \(name)")
                    continue
                }
                let key = Self.key(id)
                let box = UncheckedBox(args)
                inflight[key] = Task {
                    let result = await self.call(name, ToolArgs(box.value))
                    self.finish(key, id: UncheckedBox(id), result: UncheckedBox(result))
                }
            default:
                if method.hasPrefix("notifications/") { continue }
                replyError(id, -32601, "method not found: \(method)")
            }
        }
    }

    private static func key(_ id: Any) -> String {
        if let s = id as? String { return "s:" + s }
        if let n = id as? NSNumber { return "n:" + n.stringValue }
        return "?"
    }

    private func finish(_ key: String, id: UncheckedBox<Any>, result: UncheckedBox<[String: Any]>) {
        inflight[key] = nil
        out.send(["jsonrpc": "2.0", "id": id.value, "result": result.value])
    }

    private func reply(_ id: Any?, _ result: [String: Any]) {
        guard let id else { return }
        out.send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func replyError(_ id: Any?, _ code: Int, _ message: String) {
        guard let id else { return }
        out.send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    /// Called when the client closes its end. Calls already running finish first:
    /// each is bounded by its own timeout, and a script that pipes requests in
    /// and closes stdin still gets every answer.
    func shutdown() async {
        reaper?.cancel()
        while let t = inflight.values.first { await t.value }
        for s in sessions.values { _ = try? await s.stop(hurry: true) }
        sessions.removeAll()
    }

    private func reapIdle() async {
        let limit = Duration.seconds(policy.idleTimeout)
        for (id, s) in sessions {
            let idleTime = await s.idleTime()
            let dead = await s.dead
            if dead || (idleTime.map { $0 > limit } ?? false) {
                sessions[id] = nil
                _ = try? await s.stop(hurry: dead)
            }
        }
    }

    // MARK: Tools

    private func call(_ name: String, _ a: ToolArgs) async -> [String: Any] {
        do {
            switch name {
            case "hako_run": return try await toolRun(a)
            case "hako_commits": return McpTools.text(Env.commitNames().isEmpty ? "(no commits)" : Env.commitNames().joined(separator: "\n"),
                                                      structured: ["commits": Env.commitNames()])
            case "sandbox_start": return try await toolStart(a)
            case "sandbox_exec": return try await toolExec(a)
            case "sandbox_write_file": return try await toolWrite(a)
            case "sandbox_read_file": return try await toolRead(a)
            case "sandbox_snapshot": return try await toolSnapshot(a)
            case "sandbox_stop": return try await toolStop(a)
            case "sandbox_list": return await toolList()
            default: return McpTools.failure("unknown tool \(name)")
            }
        } catch {
            return McpTools.failure(String(describing: error))
        }
    }

    /// Builds the VM description a tool call asks for, refusing anything the server's flags do not allow.
    private func spec(from a: ToolArgs) throws -> SandboxSpec {
        var s = SandboxSpec()
        s.image = try a.string("image") ?? policy.defaultImage
        s.from = try a.string("from")
        if let f = s.from { try CommitName.validate(f) }
        s.memoryMiB = UInt64(try a.int("memory", in: 64...policy.maxMemory) ?? min(1024, policy.maxMemory))
        s.cpus = try a.int("cpus", in: 1...policy.maxCpus) ?? min(2, policy.maxCpus)
        s.lean = true
        s.protect = policy.protect
        s.allowPull = policy.allowPull
        if try a.bool("network") ?? false {
            guard policy.allowNetwork else { throw HakoError("network requested but the server was started without --allow-network") }
            s.network = true
        }
        var mounts = policy.defaultMounts
        var chosen: [String] = []
        for text in try a.strings("mounts", max: 16) {
            var m = try MountSpec.parse(text)
            try m.validateOnDisk()
            // Resolve once: the path checked here is the path the VM opens.
            m.host = HostPath.resolved(m.host)
            chosen.append(m.host)
            if let why = HostPath.broadShareReason(m.host) { throw HakoError("refusing to share \(m.host): \(why)") }
            let allowed = policy.allowAnyMount || policy.mountRoots.contains { HostPath.isInside(m.host, root: $0) }
            guard allowed else {
                throw HakoError("mount of \(m.host) refused: the server was started without --allow-mount-under for it")
            }
            mounts.append(m)
        }
        s.mounts = mounts
        s.verifyMounts = chosen.isEmpty ? nil : chosen
        return s
    }

    private func checkCommit(_ name: String?) throws {
        guard let name else { return }
        try CommitName.validate(name)
        if Env.commitExists(name) && !policy.allowCommitOverwrite {
            throw HakoError("a commit named \(name) already exists and the server was started without --allow-commit-overwrite; pick another name")
        }
    }

    private func defaultCwd(_ spec: SandboxSpec) -> String { spec.mounts.first?.guest ?? "/" }

    private func acquireSlot() async {
        if oneShots < policy.maxConcurrent { oneShots += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func releaseSlot() {
        if waiters.isEmpty { oneShots -= 1 } else { waiters.removeFirst().resume() }
    }

    private func toolRun(_ a: ToolArgs) async throws -> [String: Any] {
        try a.rejectUnknown(allowed: ["command", "image", "from", "commit", "cwd", "env", "mounts", "network", "timeout", "memory", "cpus", "stdin"])
        let command = try a.requiredString("command")
        let spec = try spec(from: a)
        let commit = try a.string("commit")
        try checkCommit(commit)
        let req = ExecRequest(argv: ["/bin/sh", "-c", command], cwd: try a.string("cwd") ?? defaultCwd(spec), env: try a.env("env"),
                              timeout: try a.int("timeout", in: 1...policy.maxTimeout) ?? min(120, policy.maxTimeout))
        let stdin = try a.string("stdin").map { DataStream(data: Data($0.utf8)) }
        await acquireSlot()
        defer { releaseSlot() }
        if Task.isCancelled { return McpTools.failure("cancelled") }
        let r = try await Sandbox.run(spec: spec, request: req, commit: commit, overwriteCommit: policy.allowCommitOverwrite,
                                      stream: false, stdin: stdin, maxOutput: policy.maxOutput)
        return McpTools.result(r)
    }

    private func toolStart(_ a: ToolArgs) async throws -> [String: Any] {
        try a.rejectUnknown(allowed: ["image", "from", "mounts", "network", "memory", "cpus"])
        // Starts in flight count against the limit, or parallel calls would all pass the check.
        guard sessions.count + startsInFlight < policy.maxSandboxes else {
            throw HakoError("\(sessions.count + startsInFlight) sandboxes are running or starting, which is the limit; stop one with sandbox_stop first")
        }
        startsInFlight += 1
        defer { startsInFlight -= 1 }
        let spec = try spec(from: a)
        let s = try await Session.start(spec, idPrefix: "sb")
        guard !Task.isCancelled else {
            _ = try? await s.stop(hurry: true)
            throw HakoError("cancelled")
        }
        sessions[s.id] = s
        var info: [String: Any] = ["sandbox_id": s.id, "bootMs": s.bootMs, "image": s.imageRef, "cwd": defaultCwd(spec),
                                   "network": spec.network, "mounts": spec.mounts.map(\.cliText)]
        let notes = await s.notes
        if !notes.isEmpty { info["notes"] = notes }
        return McpTools.text("sandbox \(s.id) is running (\(s.imageRef), booted in \(s.bootMs) ms). It stops after \(policy.idleTimeout) s without use."
                             + notes.map { "\n" + $0 }.joined(), structured: info)
    }

    private func session(_ a: ToolArgs) throws -> Session {
        let id = try a.requiredString("sandbox_id")
        guard let s = sessions[id] else { throw HakoError("no sandbox \(id); it may have been stopped for being idle. Start one with sandbox_start.") }
        return s
    }

    private func toolExec(_ a: ToolArgs) async throws -> [String: Any] {
        try a.rejectUnknown(allowed: ["sandbox_id", "command", "cwd", "env", "timeout", "stdin"])
        let s = try session(a)
        let command = try a.requiredString("command")
        let req = ExecRequest(argv: ["/bin/sh", "-c", command], cwd: try a.string("cwd") ?? defaultCwd(s.spec), env: try a.env("env"),
                              timeout: try a.int("timeout", in: 1...policy.maxTimeout) ?? min(120, policy.maxTimeout))
        let out = BufferWriter(limit: policy.maxOutput), err = BufferWriter(limit: policy.maxOutput)
        let o = try await s.exec(req, stdout: out, stderr: err, stdin: try a.string("stdin").map { DataStream(data: Data($0.utf8)) })
        var r = RunResult(exit: o.exit, stdout: out.buffer.text, stderr: err.buffer.text, timedOut: o.timedOut, totalMs: o.ms,
                          stdoutTruncated: out.buffer.truncated, stderrTruncated: err.buffer.truncated)
        if o.cancelled { r.error = "cancelled" }
        if await s.dead {
            sessions[s.id] = nil
            _ = try? await s.stop(hurry: true)
            r.error = "the sandbox stopped answering and was destroyed"
        }
        return McpTools.result(r)
    }

    private func toolWrite(_ a: ToolArgs) async throws -> [String: Any] {
        try a.rejectUnknown(allowed: ["sandbox_id", "path", "content", "encoding"])
        let s = try session(a)
        let path = try a.requiredString("path")
        guard path.hasPrefix("/") else { throw HakoError("'path' must be absolute") }
        let text = try a.string("content") ?? ""
        let data: Data
        switch try a.string("encoding") ?? "utf8" {
        case "utf8": data = Data(text.utf8)
        case "base64":
            guard let d = Data(base64Encoded: text) else { throw HakoError("'content' is not valid base64") }
            data = d
        default: throw HakoError("'encoding' must be utf8 or base64")
        }
        let err = BufferWriter(limit: 4096)
        let o = try await s.exec(ExecRequest(argv: ["/bin/sh", "-c", "mkdir -p \"$(dirname \"$1\")\" && cat > \"$1\"", "sh", path], timeout: 60),
                                 stdout: err, stderr: err, stdin: DataStream(data: data))
        guard o.exit == 0 else { return McpTools.failure("write failed (exit \(o.exit)): \(err.buffer.text)") }
        return McpTools.text("wrote \(data.count) bytes to \(path)", structured: ["path": path, "bytes": data.count])
    }

    private func toolRead(_ a: ToolArgs) async throws -> [String: Any] {
        try a.rejectUnknown(allowed: ["sandbox_id", "path", "encoding", "max_bytes"])
        let s = try session(a)
        let path = try a.requiredString("path")
        guard path.hasPrefix("/") else { throw HakoError("'path' must be absolute") }
        let limit = try a.int("max_bytes", in: 1...policy.maxOutput) ?? policy.maxOutput
        let encoding = try a.string("encoding") ?? "utf8"
        guard ["utf8", "base64"].contains(encoding) else { throw HakoError("'encoding' must be utf8 or base64") }
        let out = BufferWriter(limit: limit + 1), err = BufferWriter(limit: 4096)
        let o = try await s.exec(ExecRequest(argv: ["/bin/sh", "-c", "head -c \"$2\" -- \"$1\"", "sh", path, String(limit + 1)], timeout: 60), stdout: out, stderr: err)
        guard o.exit == 0 else { return McpTools.failure("read failed (exit \(o.exit)): \(err.buffer.text)") }
        var data = out.buffer.data
        let truncated = data.count > limit
        if truncated { data = data.prefix(limit) }
        let content = encoding == "base64" ? data.base64EncodedString() : String(decoding: data, as: UTF8.self)
        return McpTools.text(content, structured: ["path": path, "content": content, "encoding": encoding, "bytes": data.count, "truncated": truncated])
    }

    private func toolSnapshot(_ a: ToolArgs) async throws -> [String: Any] {
        try a.rejectUnknown(allowed: ["sandbox_id", "name"])
        let s = try session(a)
        let name = try a.requiredString("name")
        try checkCommit(name)
        try await s.snapshot(name: name, overwrite: policy.allowCommitOverwrite)
        return McpTools.text("saved the sandbox's disk as commit \(name); boot copies of it with from=\(name)", structured: ["committed": name])
    }

    private func toolStop(_ a: ToolArgs) async throws -> [String: Any] {
        try a.rejectUnknown(allowed: ["sandbox_id", "commit"])
        let s = try session(a)
        let commit = try a.string("commit")
        try checkCommit(commit)
        sessions[s.id] = nil
        let report = try await s.stop(commit: commit, overwrite: policy.allowCommitOverwrite)
        var info: [String: Any] = ["sandbox_id": s.id, "quarantinedSymlinks": report.quarantinedSymlinks, "restoredPaths": report.restoredPaths]
        if let c = report.committed { info["committed"] = c }
        var text = "sandbox \(s.id) stopped" + (report.committed.map { ", committed \($0)" } ?? "")
        for p in report.restoredPaths { text += "\nprotected path put back: \(p)" }
        if let k = report.kept { info["kept"] = k }
        for p in report.quarantinedSymlinks { text += "\nremoved symlink pointing outside the share: \(p)" }
        for n in report.notes { text += "\n\(n)" }
        if !report.notes.isEmpty { info["notes"] = report.notes }
        if let e = report.commitError {
            info["error"] = e
            text += "\nerror: the commit was not saved: \(e)"
        }
        return McpTools.text(text, structured: info, isError: report.commitError != nil)
    }

    private func toolList() async -> [String: Any] {
        var rows: [[String: Any]] = []
        for (id, s) in sessions.sorted(by: { $0.key < $1.key }) {
            rows.append(["sandbox_id": id, "image": s.imageRef, "network": s.spec.network,
                         "ageSeconds": Int(Date().timeIntervalSince(s.started)), "busy": await s.running > 0])
        }
        let text = rows.isEmpty ? "(no sandboxes)" : rows.map { "\($0["sandbox_id"]!)  \($0["image"]!)  age \($0["ageSeconds"]!)s" }.joined(separator: "\n")
        return McpTools.text(text, structured: ["sandboxes": rows])
    }
}

/// Carries a JSON value across an isolation boundary. The value is built once and never mutated.
struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

enum McpTools {
    static let names: Set<String> = ["hako_run", "hako_commits", "sandbox_start", "sandbox_exec", "sandbox_write_file",
                                     "sandbox_read_file", "sandbox_snapshot", "sandbox_stop", "sandbox_list"]

    static func text(_ text: String, structured: [String: Any]? = nil, isError: Bool = false) -> [String: Any] {
        var r: [String: Any] = ["content": [["type": "text", "text": text]], "isError": isError]
        if let structured { r["structuredContent"] = structured }
        return r
    }

    static func failure(_ message: String) -> [String: Any] {
        text("error: \(message)", structured: ["error": message, "exit": 125, "stdout": "", "stderr": "", "timedOut": false], isError: true)
    }

    static func result(_ r: RunResult) -> [String: Any] {
        var t = r.stdout
        if !r.stderr.isEmpty { t += (t.isEmpty ? "" : "\n") + "[stderr]\n" + r.stderr }
        var notes = ["exit \(r.exit)"]
        if r.timedOut { notes.append("timed out") }
        if let c = r.committed { notes.append("committed \(c)") }
        if r.stdoutTruncated || r.stderrTruncated { notes.append("output truncated") }
        t += "\n[\(notes.joined(separator: ", "))]"
        if let e = r.error { t += "\n[hako: \(e)]" }
        for p in r.restoredPaths { t += "\n[hako: protected path put back: \(p)]" }
        for p in r.quarantinedSymlinks { t += "\n[hako: removed symlink pointing outside the share: \(p)]" }
        for n in r.notes { t += "\n[hako: \(n)]" }
        var s: [String: Any] = ["exit": Int(r.exit), "stdout": r.stdout, "stderr": r.stderr, "timedOut": r.timedOut,
                                "stdoutTruncated": r.stdoutTruncated, "stderrTruncated": r.stderrTruncated, "totalMs": r.totalMs,
                                "restoredPaths": r.restoredPaths, "quarantinedSymlinks": r.quarantinedSymlinks]
        if r.bootMs > 0 { s["bootMs"] = r.bootMs }
        if let c = r.committed { s["committed"] = c }
        if let e = r.error { s["error"] = e }
        if !r.notes.isEmpty { s["notes"] = r.notes }
        if let k = r.kept { s["kept"] = k }
        return text(t, structured: s, isError: r.exit != 0 || r.error != nil)
    }

    private static var resultSchema: [String: Any] { [
        "type": "object",
        "properties": [
            "exit": ["type": "integer", "description": "Exit code. 124 = killed at the timeout, 125 = hako could not run the command."],
            "stdout": ["type": "string"], "stderr": ["type": "string"], "timedOut": ["type": "boolean"],
            "stdoutTruncated": ["type": "boolean"], "stderrTruncated": ["type": "boolean"],
            "error": ["type": "string", "description": "Present when hako itself failed."],
        ],
        "required": ["exit", "stdout", "stderr", "timedOut"],
    ] }

    static func definitions(_ p: McpPolicy) -> [[String: Any]] {
        let net = p.allowNetwork ? "Set network=true when the command needs the internet." : "The guest has no network."
        let vm: [String: Any] = [
            "image": ["type": "string", "description": "OCI image, e.g. python:3.12-alpine. Default \(p.defaultImage)." + (p.allowPull ? "" : " Only images already cached on this Mac.")],
            "from": ["type": "string", "description": "Boot a copy of a named commit instead of an image"],
            "mounts": ["type": "array", "items": ["type": "string"], "description": "Extra host:guest[:ro] directory shares. Refused unless the server allows the host path."],
            "network": ["type": "boolean", "description": "Give the VM a NAT interface. Refused unless the server allows it."],
            "memory": ["type": "integer", "description": "MiB", "default": 1024, "minimum": 64, "maximum": p.maxMemory],
            "cpus": ["type": "integer", "default": 2, "minimum": 1, "maximum": p.maxCpus],
        ]
        let exec: [String: Any] = [
            "command": ["type": "string", "description": "Shell command, run with /bin/sh -c"],
            "cwd": ["type": "string", "description": "Working directory in the guest. Default: the first shared directory, else /."],
            "env": ["type": "object", "additionalProperties": ["type": "string"], "description": "Environment variables for the command"],
            "timeout": ["type": "integer", "description": "Seconds before the command is killed (exit 124)", "default": 120, "minimum": 1, "maximum": p.maxTimeout],
            "stdin": ["type": "string", "description": "Text to feed the command on standard input"],
        ]
        let sid: [String: Any] = ["sandbox_id": ["type": "string", "description": "Id returned by sandbox_start"]]
        func tool(_ name: String, _ title: String, _ description: String, _ props: [String: Any], required: [String], output: [String: Any]? = nil,
                  readOnly: Bool = false, destructive: Bool = false) -> [String: Any] {
            var t: [String: Any] = [
                "name": name, "title": title, "description": description,
                "inputSchema": ["type": "object", "properties": props, "required": required, "additionalProperties": false] as [String: Any],
                "annotations": ["readOnlyHint": readOnly, "destructiveHint": destructive, "openWorldHint": p.allowNetwork || p.allowPull],
            ]
            if let output { t["outputSchema"] = output }
            return t
        }
        return [
            tool("hako_run", "Run in a fresh VM",
                 "Run one shell command in a fresh, disposable Linux microVM and return stdout, stderr and the exit code. Nothing persists afterwards except files written to shared directories, or the whole disk when `commit` is set. \(net)",
                 vm.merging(exec) { a, _ in a }.merging(["commit": ["type": "string", "description": "If the command exits 0, save the VM's disk under this name"]]) { a, _ in a },
                 required: ["command"], output: resultSchema),
            tool("hako_commits", "List commits", "List saved disk images usable as `from`.", [:], required: [], readOnly: true),
            tool("sandbox_start", "Start a sandbox",
                 "Boot a Linux microVM that keeps running: files, installed packages and background processes persist across sandbox_exec calls until sandbox_stop. Use it for multi-step work; use hako_run for a single command. \(net)",
                 vm, required: []),
            tool("sandbox_exec", "Run in a sandbox", "Run one shell command in a running sandbox. Each call is a new shell: the working directory and exported variables do not carry over, files and processes do.",
                 sid.merging(exec) { a, _ in a }, required: ["sandbox_id", "command"], output: resultSchema),
            tool("sandbox_write_file", "Write a file in a sandbox", "Create or replace a file inside the sandbox. Parent directories are created.",
                 sid.merging(["path": ["type": "string", "description": "Absolute path in the guest"], "content": ["type": "string"],
                              "encoding": ["type": "string", "enum": ["utf8", "base64"], "default": "utf8"]]) { a, _ in a },
                 required: ["sandbox_id", "path", "content"]),
            tool("sandbox_read_file", "Read a file from a sandbox", "Return the contents of a file inside the sandbox, up to max_bytes.",
                 sid.merging(["path": ["type": "string", "description": "Absolute path in the guest"],
                              "encoding": ["type": "string", "enum": ["utf8", "base64"], "default": "utf8"],
                              "max_bytes": ["type": "integer", "minimum": 1, "maximum": p.maxOutput]]) { a, _ in a },
                 required: ["sandbox_id", "path"], readOnly: true),
            tool("sandbox_snapshot", "Snapshot a sandbox", "Save the running sandbox's disk as a named commit without stopping it. Boot copies later with `from`.",
                 sid.merging(["name": ["type": "string", "description": "Commit name: letters, digits, dot, dash, underscore"]]) { a, _ in a },
                 required: ["sandbox_id", "name"]),
            tool("sandbox_stop", "Stop a sandbox", "Destroy a sandbox and its disk. With `commit`, save the disk under that name first.",
                 sid.merging(["commit": ["type": "string"]]) { a, _ in a }, required: ["sandbox_id"], destructive: true),
            tool("sandbox_list", "List sandboxes", "List the sandboxes this server is running.", [:], required: [], readOnly: true),
        ]
    }
}
