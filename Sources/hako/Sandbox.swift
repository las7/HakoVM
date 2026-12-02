import ArgumentParser
import Containerization
import ContainerizationOS
import Foundation
import Logging

/// Result of one sandboxed command.
struct RunResult: Codable {
    var exit: Int32
    var stdout: String
    var stderr: String
    var timedOut: Bool
    var bootMs: Int
    var totalMs: Int
    var committed: String?
    var quarantinedSymlinks: [String] = []
}

/// Run `op`; if it has not finished within `seconds`, run `onExpire` and return nil.
func withDeadline<T: Sendable>(_ seconds: Double, _ op: @escaping @Sendable () async throws -> T, onExpire: @escaping @Sendable () async -> Void) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { try? await op() }
        group.addTask { try? await Task.sleep(for: .seconds(seconds)); return nil }
        let first = await group.next() ?? nil
        group.cancelAll()
        if first == nil { await onExpire() }
        return first
    }
}

let traceEnabled = ProcessInfo.processInfo.environment["HAKO_TRACE"] != nil
let traceClock = Clock()
func trace(_ msg: @autoclosure () -> String) {
    guard traceEnabled else { return }
    FileHandle.standardError.write("[hako +\(Int(traceClock.ms))ms] \(msg())\n".data(using: .utf8)!)
}

enum Sandbox {
    /// Boot a fresh VM, run one command, tear down. `stream` writes output live
    /// to the host terminal; when false, output is captured into the result.
    /// `tty` attaches the host terminal (raw mode, stdin, window size) to the
    /// guest process; it implies streaming and merges stderr into the pty.
    static func run(
        opts: CommonOptions, cwd: String, command: [String], env: [String] = [],
        timeout: Int?, commit: String?, stream: Bool, tty: Bool = false
    ) async throws -> RunResult {
        let total = Clock()
        let log = Env.makeLogger(verbose: opts.verbose)
        trace("manager init")
        var mgr = try await Env.manager(logger: log, extraKernelArgs: opts.kernelArg, network: opts.network, kernelOverride: opts.kernel)
        let id = "hako-\(UUID().uuidString.prefix(8).lowercased())"
        trace("make container")
        let (container, runfs) = try await opts.makeContainer(&mgr, id: id)
        defer { try? mgr.delete(id) }

        let tBoot = Clock()
        trace("create")
        try await container.create()
        trace("start")
        try await container.start()
        trace("booted")
        let bootMs = Int(tBoot.ms)
        // Hypervisor-level handle for a hard stop when the guest agent is unresponsive.
        let vm = try? await container.withVirtualMachineInstance { $0 }
        let hardStop: @Sendable () async -> Void = {
            trace("hard stop: vm.stop()")
            let ok = await withDeadline(5, { try await vm?.stop() }, onExpire: {})
            trace("hard stop done: \(ok != nil)")
        }

        if opts.systemd {
            trace("waiting for systemd")
            let ready = await withDeadline(30, {
                let p = try await container.exec("systemd-ready") { c in
                    c.arguments = ["/bin/sh", "-c", "command -v systemctl >/dev/null || exit 127; until [ -S /run/systemd/private ]; do sleep 0.05; done; systemctl is-system-running --wait >/dev/null 2>&1; exit 0"]
                    c.capabilities = .allCapabilities
                }
                try await p.start()
                let st = try await p.wait()
                try await p.delete()
                return st.exitCode
            }, onExpire: {})
            if ready == 127 { throw ValidationError("--systemd: image has no systemctl; install systemd and systemd-sysv first") }
            trace("systemd ready=\(ready.map(String.init) ?? "timeout")")
        }

        let out = BufferWriter(), err = BufferWriter()
        let argv = command.first == "--" ? Array(command.dropFirst()) : command
        let term: Terminal? = tty ? try Terminal.current : nil
        let proc = try await container.exec("main") { p in
            p.arguments = argv
            p.workingDirectory = cwd
            p.environmentVariables += env
            if opts.allCapabilities { p.capabilities = .allCapabilities }
            if let term {
                p.setTerminalIO(terminal: term)
            } else {
                p.stdout = stream ? HandleWriter(.standardOutput) : out
                p.stderr = stream ? HandleWriter(.standardError) : err
            }
        }
        // Raw mode only for the life of the guest process; restored on every exit path.
        if let term { try term.setraw() }
        defer { term?.tryReset() }
        try await proc.start()
        var resizeTask: Task<Void, Never>? = nil
        if let term {
            try? await proc.resize(to: try term.size)
            let winch = AsyncSignalHandler.create(notify: [SIGWINCH])
            resizeTask = Task {
                for await _ in winch.signals {
                    guard let size = try? term.size else { continue }
                    try? await proc.resize(to: size)
                }
            }
        }
        defer { resizeTask?.cancel() }
        var timedOut = false
        var status: ExitStatus
        // The agent-side timeout is unreliable when the guest is starved (fork
        // bomb), so enforce the deadline on the host as well.
        let hostDeadline = timeout.map { Double($0) + 1.0 } ?? 1e9
        trace("waiting (timeout \(timeout.map(String.init) ?? "none"))")
        if let st = await withDeadline(hostDeadline, { try await proc.wait(timeoutInSeconds: timeout.map { Int64($0) }) }, onExpire: {}) {
            status = st
        } else {
            timedOut = true
            status = ExitStatus(exitCode: 124)
            // Best effort inside the guest, bounded; a fork bomb can starve the agent.
            _ = await withDeadline(3, { try await proc.kill(.kill); _ = try await proc.wait(timeoutInSeconds: 2) }, onExpire: {})
        }
        trace("wait done timedOut=\(timedOut) exit=\(status.exitCode)")
        _ = await withDeadline(3, { try await proc.delete() }, onExpire: {})
        trace("proc deleted; stopping container")
        let stopped = await withDeadline(timedOut ? 3 : 10, { try await container.stop() }, onExpire: hardStop)
        trace("container.stop returned=\(stopped != nil)")
        if stopped == nil { await hardStop() }
        var quarantined: [String] = []
        for m in opts.mount {
            if let host = m.split(separator: ":").first { quarantined += Env.quarantineEscapingSymlinks(shareRoot: String(host)) }
        }
        if !quarantined.isEmpty && stream {
            FileHandle.standardError.write("hako: removed \(quarantined.count) symlink(s) escaping a shared directory: \(quarantined.joined(separator: ", "))\n".data(using: .utf8)!)
        }

        var committed: String? = nil
        if let name = commit {
            guard status.exitCode == 0, !timedOut else {
                throw ValidationError("command failed (exit \(status.exitCode)); not committing")
            }
            try FileManager.default.createDirectory(at: Env.commitsDir, withIntermediateDirectories: true)
            try Env.clone(runfs, to: try Env.commitPath(name))
            let base: Env.CommitMeta = try opts.from.map { try Env.commitMeta($0) }
                ?? .init(image: Env.normalize(opts.image), sizeInBytes: opts.fsSize.mib(), created: Date())
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            try enc.encode(Env.CommitMeta(image: base.image, sizeInBytes: base.sizeInBytes, created: Date()))
                .write(to: Env.commitsDir.appending(path: "\(name).json"))
            committed = name
        }
        trace("done")
        return RunResult(
            exit: timedOut ? 124 : status.exitCode,
            stdout: String(decoding: out.data, as: UTF8.self),
            stderr: String(decoding: err.data, as: UTF8.self),
            timedOut: timedOut, bootMs: bootMs, totalMs: Int(total.ms), committed: committed,
            quarantinedSymlinks: quarantined)
    }
}
