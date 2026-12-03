import ArgumentParser
import Containerization
import ContainerizationOS
import Darwin
import Foundation
import HakoCore

// Persistent sandboxes for the CLI: `hako up` boots a VM that stays, `hako exec`
// runs commands in it in about 10 ms, `hako down` destroys it.
//
// There is still no daemon. Each sandbox is held by one background `hako`
// process that owns the VM and listens on a Unix socket under ~/.hako/run.
// The socket directory is mode 0700; only the same user can reach it.

enum Holders {
    static func socketPath(_ name: String) throws -> String {
        try CommitName.validate(name)
        let p = Env.runDir.appending(path: "\(name).sock").path
        guard p.utf8.count < 100 else { throw HakoError("socket path \(p) is too long for a Unix socket; set HAKO_HOME to a shorter path") }
        return p
    }
    static func metaPath(_ name: String) -> String { Env.runDir.appending(path: "\(name).json").path }
    static func logPath(_ name: String) -> String { Env.runDir.appending(path: "\(name).log").path }

    static func prepareRunDir() throws {
        try FileManager.default.createDirectory(at: Env.runDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(Env.runDir.path, 0o700)
    }

    static func sockaddr(_ path: String) -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() where i < buf.count - 1 { buf[i] = b }
        }
        return addr
    }

    static func connect(_ name: String) throws -> Int32 {
        let path = try socketPath(name)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HakoError("socket: \(String(cString: strerror(errno)))") }
        var addr = sockaddr(path)
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: Darwin.sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard rc == 0 else {
            close(fd)
            throw HakoError("no running sandbox named \(name). Start it with `hako up \(name)`; list with `hako ps`.")
        }
        return fd
    }

    static func listen(_ path: String) throws -> Int32 {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HakoError("socket: \(String(cString: strerror(errno)))") }
        var addr = sockaddr(path)
        let old = umask(0o177)
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: Darwin.sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        umask(old)
        guard rc == 0, Darwin.listen(fd, 16) == 0 else {
            close(fd)
            throw HakoError("could not listen on \(path): \(String(cString: strerror(errno)))")
        }
        return fd
    }

    /// Held (flock, exclusive) by a holder for its whole life: only one holder per name.
    static func holdPath(_ name: String) -> String { Env.runDir.appending(path: "\(name).hold").path }

    /// Whether a holder holds `name` now; nil when no holder of this version ever ran under it.
    static func holderRunning(_ name: String) -> Bool? {
        let fd = open(holdPath(name), O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return errno == EWOULDBLOCK
    }

    struct Meta: Codable { var name: String; var pid: Int32; var id: String; var image: String; var started: Date; var network: Bool; var mounts: [String] }

    static func list() -> [Meta] {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        var out: [Meta] = []
        for f in (try? FileManager.default.contentsOfDirectory(atPath: Env.runDir.path)) ?? [] where f.hasSuffix(".json") {
            let path = Env.runDir.appending(path: f)
            guard let d = try? Data(contentsOf: path), let m = try? dec.decode(Meta.self, from: d) else { continue }
            let running = holderRunning(m.name)
            let pidGone = kill(m.pid, 0) != 0 && errno == ESRCH
            if running == true {
                if pidGone { continue }     // a new holder is starting under this name; leave its files alone
            } else if pidGone || running == false {
                // The holder died without cleaning up. Lock files stay: removing one that
                // someone holds would let a second holder take the same name.
                for ext in ["json", "sock", "log"] { unlink(Env.runDir.appending(path: "\(m.name).\(ext)").path) }
                continue
            }
            out.append(m)
        }
        return out.sorted { $0.name < $1.name }
    }

    /// Sends one request and returns the final reply, handing stream frames to `onFrame`.
    /// `onSent` gets the connection's writer once the request is out, for lines that follow it.
    static func request(_ name: String, _ req: [String: Any], onSent: (LineWriter) -> Void = { _ in },
                        onFrame: (String, Data) -> Void = { _, _ in }) throws -> [String: Any] {
        let fd = try connect(name)
        defer { close(fd) }
        let writer = LineWriter(fd: fd)
        guard writer.send(req) else { throw HakoError("sandbox \(name) closed the connection") }
        onSent(writer)
        var pending = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { throw HakoError("sandbox \(name) went away before answering") }
            pending.append(buf, count: n)
            while let nl = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[pending.startIndex..<nl])
                pending = Data(pending[pending.index(after: nl)...])
                guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                if let stream = o["stream"] as? String, let b64 = o["data"] as? String, let d = Data(base64Encoded: b64) {
                    onFrame(stream, d)
                } else {
                    return o
                }
            }
        }
    }
}

struct Up: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Boot a sandbox that stays up; run commands in it with `hako exec`")
    @OptionGroup var opts: CommonOptions
    @Argument(help: "Name for the sandbox (letters, digits, . - _). Generated when omitted.") var name: String?
    @Option(name: .long, help: "Destroy the sandbox after this many idle seconds. 0 keeps it until `hako down`.") var idleTimeout: Int = 1800
    @Flag(name: .long, help: "Succeed silently if a sandbox with this name is already running. For scripts and hooks.") var ensure = false

    func run() async throws {
        try await cli {
            let name = self.name ?? "sb-\(UUID().uuidString.prefix(6).lowercased())"
            _ = try Holders.socketPath(name)
            try Holders.prepareRunDir()
            // Two `hako up` for one name may race (an agent running commands in
            // parallel); the lock makes the second one wait and then see the first.
            let lock = open(Env.runDir.appending(path: "\(name).lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard lock >= 0, flock(lock, LOCK_EX) == 0 else { throw HakoError("could not lock sandbox name \(name)") }
            defer { close(lock) }
            if Holders.holderRunning(name) == true || Holders.list().contains(where: { $0.name == name }) {
                if ensure { return }
                throw HakoError("a sandbox named \(name) is already running")
            }
            let spec = try opts.spec()
            try spec.validate()
            let specJSON = String(decoding: try JSONEncoder().encode(spec), as: UTF8.self)

            // Start the holder in its own session so it outlives this command and the terminal.
            var pipeFds: [Int32] = [0, 0]
            guard pipe(&pipeFds) == 0 else { throw HakoError("pipe: \(String(cString: strerror(errno)))") }
            var actions: posix_spawn_file_actions_t? = nil
            posix_spawn_file_actions_init(&actions)
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_adddup2(&actions, pipeFds[1], 1)
            posix_spawn_file_actions_addopen(&actions, 2, Holders.logPath(name), O_WRONLY | O_CREAT | O_TRUNC, 0o600)
            posix_spawn_file_actions_addclose(&actions, pipeFds[0])
            var attr: posix_spawnattr_t? = nil
            posix_spawnattr_init(&attr)
            posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))
            let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
            let args = [exe, "_hold", name, "--spec", specJSON, "--idle-timeout", String(idleTimeout)]
            var argv: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
            defer { argv.forEach { free($0) } }
            var pid: pid_t = 0
            let rc = posix_spawn(&pid, exe, &actions, &attr, &argv, environ)
            posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attr)
            close(pipeFds[1])
            guard rc == 0 else { throw HakoError("could not start the sandbox process: \(String(cString: strerror(rc)))") }

            // The holder prints one line when the VM is up, or an error.
            var line = Data()
            var b: UInt8 = 0
            while read(pipeFds[0], &b, 1) == 1, b != 0x0A { line.append(b) }
            close(pipeFds[0])
            guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                let log = (try? String(contentsOfFile: Holders.logPath(name), encoding: .utf8)) ?? ""
                throw HakoError("the sandbox did not start. \(log.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            if let e = o["error"] as? String { throw HakoError(e) }
            for n in (o["notes"] as? [String]) ?? [] { warn(n) }
            if ensure { return }
            print(name)
            warn("sandbox \(name) is up (boot \(o["bootMs"] ?? "?") ms). Run: hako exec \(name) -- <command>; stop: hako down \(name)")
        }
    }
}

/// The background process behind one `hako up`. Not for direct use.
struct Hold: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "_hold", shouldDisplay: false)
    @Argument var name: String
    @Option(name: .long) var spec: String
    @Option(name: .long) var idleTimeout: Int = 1800

    func run() async throws {
        signal(SIGPIPE, SIG_IGN)
        let ready = LineWriter(fd: STDOUT_FILENO)
        // Kept open, and locked, until this process exits.
        let hold = open(Holders.holdPath(name), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        var locked = false
        for _ in 0..<20 where hold >= 0 {
            if flock(hold, LOCK_EX | LOCK_NB) == 0 { locked = true; break }
            usleep(10_000)                          // a probe from `hako ps` holds it for an instant
        }
        guard locked else {
            ready.send(["error": "a sandbox named \(name) is already running"])
            throw ExitCode(125)
        }
        let session: Session
        let listener: Int32
        var started: Session? = nil
        do {
            let spec = try JSONDecoder().decode(SandboxSpec.self, from: Data(self.spec.utf8))
            let path = try Holders.socketPath(name)
            session = try await Session.start(spec, idPrefix: "sb")
            started = session
            listener = try Holders.listen(path)
            let meta = Holders.Meta(name: name, pid: getpid(), id: session.id, image: session.imageRef, started: Date(),
                                    network: spec.network, mounts: spec.mounts.map(\.cliText))
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            try enc.encode(meta).write(to: URL(fileURLWithPath: Holders.metaPath(name)), options: .atomic)
        } catch {
            // The VM may have booted: stop it rather than leave it running, and so its shares get their clean-up.
            if let started { _ = try? await started.stop(hurry: true) }
            ready.send(["error": String(describing: error)])
            throw ExitCode(125)
        }
        ready.send(["ok": true, "name": name, "bootMs": session.bootMs, "notes": session.notes])
        // Detach from the pipe `hako up` was reading.
        let devnull = open("/dev/null", O_WRONLY); dup2(devnull, STDOUT_FILENO); close(devnull)

        let holder = Holder(name: name, session: session, idleTimeout: idleTimeout)
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            src.setEventHandler { Task { await holder.shutdown(commit: nil) } }
            src.resume()
            Holder.signalSources.withLock { $0.append(src) }
        }
        Task { await holder.watchIdle() }
        // Accept on a plain thread; each connection gets a task.
        let accept = Thread {
            while true {
                let fd = Darwin.accept(listener, nil, nil)
                if fd < 0 { if errno == EINTR { continue }; break }
                Task { await holder.serve(fd) }
            }
        }
        accept.start()
        while true { try? await Task.sleep(for: .seconds(3600)) }
    }
}

/// Writes guest output to the client as base64 frames.
final class FrameWriter: Writer, @unchecked Sendable {
    let out: LineWriter
    let stream: String
    init(_ out: LineWriter, stream: String) { self.out = out; self.stream = stream }
    func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        out.send(["stream": stream, "data": data.base64EncodedString()])
    }
    func close() throws {}
}

actor Holder {
    static let signalSources = NSLockBox<[DispatchSourceSignal]>([])

    let name: String
    let session: Session
    let idleTimeout: Int
    private var closing = false

    init(name: String, session: Session, idleTimeout: Int) {
        self.name = name; self.session = session; self.idleTimeout = idleTimeout
    }

    func watchIdle() async {
        while true {
            try? await Task.sleep(for: .seconds(5))
            if await session.dead { await shutdown(commit: nil) }
            guard idleTimeout > 0 else { continue }
            if let idle = await session.idleTime(), idle > .seconds(idleTimeout) { await shutdown(commit: nil) }
        }
    }

    @discardableResult
    func shutdown(commit: String?) async -> Result<StopReport, HakoError> {
        guard !closing else { return .success(StopReport()) }
        closing = true
        let result: Result<StopReport, HakoError>
        do { result = .success(try await session.stop(commit: commit)) } catch { result = .failure(HakoError(String(describing: error))) }
        for ext in ["sock", "json", "log"] { unlink(Env.runDir.appending(path: "\(name).\(ext)").path) }
        // Give the reply to `hako down` a moment to leave, then go.
        Task { try? await Task.sleep(for: .milliseconds(200)); Darwin.exit(0) }
        return result
    }

    nonisolated func serve(_ fd: Int32) async {
        let out = LineWriter(fd: fd)
        defer { close(fd) }
        var iterator = LineReader.lines(fd: fd).makeAsyncIterator()
        guard let line = await iterator.next(), let req = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
        let a = ToolArgs(req)
        do {
            switch req["op"] as? String {
            case "exec":
                let argv = try a.strings("argv", max: 4096)
                let request = ExecRequest(argv: argv, cwd: try a.string("cwd") ?? "/", env: try a.strings("env", max: 1024),
                                          timeout: try a.int("timeout", in: 1...86_400))
                // With a tty, keystrokes and window sizes follow the request as `TtyControl` lines.
                var tty: TtyIO? = nil
                var input: AsyncStream<Data>.Continuation? = nil, sizes: AsyncStream<Terminal.Size>.Continuation? = nil
                var stdin: (any ReaderStream)? = try a.string("stdin").flatMap { Data(base64Encoded: $0) }.map { DataStream(data: $0) }
                if try a.bool("tty") ?? false {
                    let (inStream, inC) = AsyncStream<Data>.makeStream()
                    let (sizeStream, sizeC) = AsyncStream<Terminal.Size>.makeStream()
                    input = inC; sizes = sizeC
                    stdin = ChannelStream(data: inStream)
                    let size = Terminal.Size(width: UInt16(try a.int("cols", in: 1...65535) ?? 80), height: UInt16(try a.int("rows", in: 1...65535) ?? 24))
                    tty = TtyIO(size: size, resizes: sizeStream, signals: AsyncStream { $0.finish() })
                }
                let session = self.session
                let box = UncheckedBox((stdin, tty))
                // If the client disconnects (Ctrl-C), stop the command.
                let work = Task {
                    try await session.exec(request, stdout: FrameWriter(out, stream: "stdout"), stderr: FrameWriter(out, stream: "stderr"),
                                           stdin: box.value.0, tty: box.value.1)
                }
                let watch = Task { [iterator, input, sizes] in
                    var it = iterator
                    while let line = await it.next() {
                        switch TtyControl.parse(line) {
                        case .stdin(let d): input?.yield(d)
                        case .eof: input?.finish()
                        case .resize(let cols, let rows): sizes?.yield(Terminal.Size(width: cols, height: rows))
                        case nil: continue
                        }
                    }
                    input?.finish(); sizes?.finish()
                    work.cancel()
                }
                let o = try await work.value
                watch.cancel()
                input?.finish(); sizes?.finish()
                var reply: [String: Any] = ["exit": Int(o.exit), "timedOut": o.timedOut, "ms": o.ms]
                if await session.dead { reply["error"] = "the sandbox stopped answering and was destroyed" }
                out.send(reply)
            case "snapshot":
                try await session.snapshot(name: try a.requiredString("name"), overwrite: try a.bool("overwrite") ?? false)
                out.send(["ok": true])
            case "stop":
                switch await shutdown(commit: try a.string("commit")) {
                case .success(let r):
                    var reply: [String: Any] = ["ok": true, "quarantinedSymlinks": r.quarantinedSymlinks, "restoredPaths": r.restoredPaths]
                    if let k = r.kept { reply["kept"] = k }
                    if let c = r.committed { reply["committed"] = c }
                    if let e = r.commitError { reply["commitError"] = e }
                    if !r.notes.isEmpty { reply["notes"] = r.notes }
                    out.send(reply)
                case .failure(let e): out.send(["error": e.message])
                }
            default:
                out.send(["error": "unknown request"])
            }
        } catch {
            out.send(["error": String(describing: error), "exit": 125])
        }
    }
}

final class NSLockBox<T>: @unchecked Sendable {
    private var value: T
    private let lock = NSLock()
    init(_ value: T) { self.value = value }
    func withLock<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
}

struct Exec: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Run a command in a sandbox started with `hako up`",
                                                    usage: "hako exec <name> [options] -- <command> [args...]")
    @Argument(help: "Sandbox name") var name: String
    @Option(name: .long, help: "Working directory in the guest") var cwd: String = "/"
    @Option(name: .long, help: "KEY=VALUE for the guest process, repeatable") var env: [String] = []
    @Option(name: .long, help: "Kill the command after N seconds (exit 124)") var timeout: Int?
    @Flag(name: .long, help: "Capture output and print one JSON object instead of streaming") var json = false
    @Flag(name: [.customShort("i"), .customLong("stdin")], help: "Send hako's standard input to the command") var forwardStdin = false
    @Option(name: .long, help: "With --json: bytes of stdout, and of stderr, to keep") var maxOutput: Int = Sandbox.defaultMaxOutput
    @Flag(name: .long, help: "Print guest output to a terminal unfiltered") var raw = false
    @Flag(name: [.customShort("t"), .long], help: "Attach this terminal to the command (interactive shell)") var tty = false
    @Argument(parsing: .postTerminator, help: "The command, after --") var command: [String] = []

    func validate() throws {
        if tty && (json || forwardStdin) { throw ValidationError("--tty cannot be combined with --json or --stdin") }
        if tty && isatty(STDIN_FILENO) == 0 { throw ValidationError("--tty needs an interactive terminal on stdin") }
    }

    func run() async throws {
        let argv = command.isEmpty && tty ? ["/bin/sh"] : command
        let t = Clock()
        var r = RunResult(exit: 0)
        let out = BufferWriter(limit: max(0, maxOutput)), err = BufferWriter(limit: max(0, maxOutput))
        do {
            guard !argv.isEmpty else { throw HakoError("no command given. Usage: hako exec \(name) -- <command>") }
            for e in env where !e.contains("=") { throw HakoError("--env '\(e)' must be KEY=VALUE") }
            var req: [String: Any] = ["op": "exec", "argv": argv, "cwd": cwd, "env": env]
            if let timeout { req["timeout"] = timeout }
            if forwardStdin { req["stdin"] = FileHandle.standardInput.readDataToEndOfFile().base64EncodedString() }
            let term: Terminal? = tty ? try Terminal.current : nil
            if let term {
                let size = try term.size
                req["tty"] = true
                signal(SIGPIPE, SIG_IGN)
                // Dying closes the socket, which stops the command in the sandbox.
                HostTerminal.resetOnSignals(term, [SIGINT, SIGTERM, SIGHUP, SIGQUIT])
                // A pty with no window reports 0x0; the holder then uses 80x24.
                if size.width > 0 && size.height > 0 { req["cols"] = Int(size.width); req["rows"] = Int(size.height) }
                try term.setraw()
            }
            defer { term?.tryReset() }
            let so = HandleWriter(.standardOutput, raw: raw, interactive: tty), se = HandleWriter(.standardError, raw: raw)
            let box = UncheckedBox(req)
            (r.exit, r.timedOut, r.error) = try await blocking { [name, json] in
                let reply = try Holders.request(name, box.value, onSent: { w in
                    if let term { Exec.pumpTerminal(term, to: w) }
                }) { stream, data in
                    if json { try? (stream == "stdout" ? out : err).write(data) } else { try? (stream == "stdout" ? so : se).write(data) }
                }
                return (Int32(reply["exit"] as? Int ?? 125), reply["timedOut"] as? Bool ?? false, reply["error"] as? String)
            }
        } catch {
            r = .failure(String(describing: error))
        }
        r.totalMs = Int(t.ms)
        if json {
            r.stdout = out.buffer.text; r.stderr = err.buffer.text
            r.stdoutTruncated = out.buffer.truncated; r.stderrTruncated = err.buffer.truncated
            let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
            print(String(decoding: try enc.encode(r), as: UTF8.self))
        } else {
            if let e = r.error { warn(e) }
            if r.timedOut { warn("the command was killed at its \(timeout ?? 0) s timeout") }
        }
        if r.exit != 0 { throw ExitCode(r.exit) }
    }
}

extension Exec {
    /// Sends keystrokes and window sizes to the holder until stdin closes.
    static func pumpTerminal(_ term: Terminal, to w: LineWriter) {
        let box = UncheckedBox(term)
        HostTerminal.onSignal(SIGWINCH) {
            if let s = try? box.value.size, s.width > 0, s.height > 0 { w.send(["resize": [Int(s.width), Int(s.height)]]) }
        }
        let reader = Thread {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(STDIN_FILENO, &buf, buf.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { w.send(["eof": true]); return }
                guard w.send(["stdin": Data(buf[0..<n]).base64EncodedString()]) else { return }
            }
        }
        reader.start()
    }
}

struct Down: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Destroy a sandbox started with `hako up`")
    @Argument(help: "Sandbox name") var name: String
    @Option(name: .long, help: "Save the sandbox's disk as a named commit first") var commit: String?

    func run() async throws {
        try await cli {
            var req: [String: Any] = ["op": "stop"]
            if let commit { try CommitName.validate(commit); req["commit"] = commit }
            let reply = try Holders.request(name, req)
            if let e = reply["error"] as? String { throw HakoError(e) }
            for p in reply["restoredPaths"] as? [String] ?? [] { warn("protected path put back: \(p)") }
            if let k = reply["kept"] as? String { warn("what was found there is kept in \(k)") }
            for p in reply["quarantinedSymlinks"] as? [String] ?? [] { warn("removed symlink pointing outside the share: \(p)") }
            if let c = reply["committed"] as? String { warn("committed \(c)") }
            for n in reply["notes"] as? [String] ?? [] { warn(n) }
            if let e = reply["commitError"] as? String { throw HakoError("the sandbox is destroyed, but the commit was not saved: \(e)") }
        }
    }
}

struct Ps: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List sandboxes started with `hako up`")
    @Flag(name: .long) var json = false

    func run() async throws {
        try await cli {
            let all = Holders.list()
            if json {
                let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.sortedKeys]
                print(String(decoding: try enc.encode(all), as: UTF8.self))
                return
            }
            if all.isEmpty { print("no sandboxes running"); return }
            for m in all {
                let age = Int(Date().timeIntervalSince(m.started))
                print("\(m.name)\t\(m.image)\t\(m.network ? "network" : "offline")\tup \(age)s\t\(m.mounts.joined(separator: " "))")
            }
        }
    }
}
