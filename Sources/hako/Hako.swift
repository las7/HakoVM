import ArgumentParser
import Containerization
import ContainerizationOCI
import ContainerizationOS
import CryptoKit
import Foundation
import HakoCore
import Logging

@main
struct Hako: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hako",
        abstract: "microVM runtime for AI workloads on macOS",
        version: Env.version,
        subcommands: [Setup.self, Run.self, Up.self, Exec.self, Down.self, Ps.self, Pull.self, Commit.self, Mcp.self, Bench.self, Gc.self, Info.self, Hold.self, WatchShares.self]
    )
}

/// Runs a command body and turns hako's own failures into one line on stderr and exit 125,
/// so they are never confused with the guest command's exit code or printed with usage text.
func cli(_ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch let e as ExitCode {
        throw e
    } catch let e as ValidationError {
        throw e
    } catch {
        warn(String(describing: error))
        throw ExitCode(125)
    }
}

struct CommonOptions: ParsableArguments {
    @Option(name: .long, help: "OCI image for the rootfs")
    var image: String = Env.defaultImage
    @Option(name: .long, help: "Virtual CPUs") var cpus: Int = 2
    @Option(name: .long, help: "Memory in MiB") var memory: UInt64 = 1024
    @Option(name: .long, help: "Rootfs size in MiB. The guest cannot use more host disk than this.") var fsSize: UInt64 = 2048
    @Option(name: .long, help: "Share a host directory: host:guest, or host:guest:ro for read-only. Repeatable.") var mount: [String] = []
    @Flag(name: .long) var verbose = false
    @Option(name: .long, help: "Extra kernel args, repeatable") var kernelArg: [String] = []
    @Flag(name: .long, help: "Give the guest a NAT network interface (off by default)") var network = false
    @Option(name: .long, help: "Boot from a committed rootfs instead of --image") var from: String?
    @Option(name: .long, help: "Kernel path (default ~/.hako/kernel/vmlinux-arm64)") var kernel: String?
    @Flag(name: .long, help: "Lean guest: less VM memory overhead, minimal mounts, no masked paths") var lean = false
    @Option(name: .long, help: "Also put this path (relative to each writable share) back after the run. Repeatable.") var protect: [String] = []
    @Flag(name: .long, help: "Do not put git config, git hooks and tool settings in writable shares back after the run") var noProtect = false
    @Flag(name: .long, help: "All Linux capabilities and no masked or read-only /proc paths in the guest, e.g. to run dockerd. The VM is still the boundary.") var privileged = false
    @Flag(name: .long, help: "Boot /sbin/init (systemd) as the guest's main process, so systemctl works. Implies --privileged; the image must contain systemd.") var systemd = false

    func spec() throws -> SandboxSpec {
        var s = SandboxSpec()
        s.image = image; s.from = from
        s.cpus = cpus; s.memoryMiB = memory; s.fsSizeMiB = fsSize
        s.mounts = try mount.map { try MountSpec.parse($0) }
        s.network = network; s.lean = lean
        s.kernelArgs = kernelArg; s.kernel = kernel; s.verbose = verbose
        s.protect = !noProtect; s.extraProtected = protect
        s.privileged = privileged; s.systemd = systemd
        for m in s.mounts where !m.readOnly {
            if let why = HostPath.broadShareReason(m.host) {
                warn("warning: sharing \(m.host) writable: \(why). The guest can change anything in it. Share a project directory, or add :ro.")
            }
        }
        return s
    }
}

/// One-time host setup: kernel, guest init, a base image.
struct Setup: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Download the kernel and cache the base images")
    @Flag(name: .long, help: "Download the kernel again even if it is present") var force = false

    func run() async throws {
        try await cli {
            let fm = FileManager.default
            try fm.createDirectory(at: Env.kernelPath.deletingLastPathComponent(), withIntermediateDirectories: true)
            if force || !fm.fileExists(atPath: Env.kernelPath.path) {
                print("Downloading the guest kernel (28 MB)...")
                let (dl, _) = try await URLSession.shared.download(from: URL(string: Env.kernelURL)!)
                let bytes = try Data(contentsOf: dl)
                let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                guard digest == Env.kernelSHA256 else { throw HakoError("kernel checksum mismatch: got \(digest), expected \(Env.kernelSHA256)") }
                try bytes.write(to: Env.kernelPath, options: .atomic)
                print("Kernel installed at \(Env.kernelPath.path)")
            } else {
                print("Kernel present at \(Env.kernelPath.path)")
            }
            let store = try Env.imageStore()
            for ref in [Env.initImage, Env.defaultImage] {
                let c = Clock()
                _ = try await store.get(reference: ref, pull: true)
                print("cached \(ref) (\(Int(c.ms)) ms)")
            }
            // Flatten the default image now so the first `hako run` does not pay for it.
            let spec = SandboxSpec()
            let img = try await store.get(reference: ImageRef.normalize(spec.image))
            try await Env.snapshots(sizeInBytes: spec.fsSizeMiB * 1_048_576).unpack(img)
            print("Ready. Try: hako run -- uname -a")
        }
    }
}

/// Pull an image into the local store so later boots are offline.
struct Pull: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Fetch an image into the local store")
    @Argument var reference: String = Env.defaultImage
    @Flag(name: .long, help: "Ask the registry again even if the image is cached, to pick up a moved tag") var update = false

    func run() async throws {
        try await cli {
            let store = try Env.imageStore()
            let c = Clock()
            let ref = ImageRef.normalize(reference)
            if update { _ = try await store.pull(reference: ref) } else { _ = try await store.get(reference: ref, pull: true) }
            print("pulled \(ref) in \(Int(c.ms)) ms")
        }
    }
}

/// Boot a fresh VM, exec one command, stream output, tear down.
struct Run: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Boot a fresh VM, run one command in it, destroy it")
    @OptionGroup var opts: CommonOptions
    @Option(name: .long, help: "Working directory in the guest") var cwd: String = "/"
    @Option(name: .long, help: "After the command exits 0, save the rootfs as a named commit") var commit: String?
    @Option(name: .long, help: "Kill the command after N seconds (exit 124)") var timeout: Int?
    @Option(name: .long, help: "KEY=VALUE for the guest process, repeatable") var env: [String] = []
    @Flag(name: .long, help: "Capture output and print one JSON object instead of streaming") var json = false
    @Flag(name: [.customShort("i"), .customLong("stdin")], help: "Forward hako's standard input to the command") var forwardStdin = false
    @Option(name: .long, help: "With --json: bytes of stdout, and of stderr, to keep") var maxOutput: Int = Sandbox.defaultMaxOutput
    @Flag(name: .long, help: "Print guest output to a terminal unfiltered (control sequences included)") var raw = false
    @Flag(name: [.customShort("t"), .customLong("tty")], help: "Attach this terminal to the command, for an interactive shell. Cursor control passes; clipboard, title and terminal queries are dropped unless --raw. Any exit that is not a timeout commits.") var tty = false
    @Argument(parsing: .captureForPassthrough) var command: [String] = ["/bin/sh", "-c", "uname -a"]

    func validate() throws {
        // The command takes everything after the options, so `hako run --help`
        // would otherwise boot a VM to run a program called --help.
        if command.first == "--help" || command.first == "-h" { throw CleanExit.helpRequest(self) }
    }

    func run() async throws {
        let term: Terminal? = tty ? try? Terminal.current : nil
        let resetBox = UncheckedBox(term)
        if tty { signal(SIGPIPE, SIG_IGN) }
        // Watchdog: if teardown ever wedges past the deadline, exit anyway. The
        // VM lives in this process, so exiting destroys it.
        if let t = timeout {
            let grace = Double(t) + 30
            Task.detached {
                try? await Task.sleep(for: .seconds(grace))
                resetBox.value?.tryReset()
                warn("watchdog fired after \(Int(grace))s; exiting")
                Darwin.exit(124)
            }
        }
        let started = Clock()
        var r: RunResult
        do {
            if let t = timeout, t < 1 { throw HakoError("--timeout must be at least 1 second") }
            guard maxOutput >= 0 else { throw HakoError("--max-output must not be negative") }
            for e in env where !e.contains("=") { throw HakoError("--env '\(e)' must be KEY=VALUE") }
            if tty && json { throw HakoError("-t cannot be combined with --json") }
            if tty && (isatty(STDIN_FILENO) == 0 || isatty(STDOUT_FILENO) == 0) {
                throw HakoError("-t needs a terminal on stdin and stdout; use -i to forward piped input")
            }
            let argv = command.first == "--" ? Array(command.dropFirst()) : command
            // Raw mode and signal forwarding start once the VM is up, so Ctrl-C
            // still interrupts a slow pull or systemd boot.
            defer { term?.tryReset() }
            r = try await Sandbox.run(
                spec: try opts.spec(),
                request: ExecRequest(argv: argv, cwd: cwd, env: env, timeout: timeout),
                commit: commit, stream: !json, raw: raw,
                stdin: forwardStdin || tty ? HandleStream(handle: .standardInput) : nil,
                tty: term.map { t in {
                    HostTerminal.resetOnSignals(t, [SIGQUIT])
                    try t.setraw()
                    return try HostTerminal.ttyIO(t)
                } },
                maxOutput: maxOutput)
        } catch {
            r = .failure(String(describing: error), totalMs: Int(started.ms))
        }
        if json {
            let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
            print(String(decoding: try enc.encode(r), as: UTF8.self))
        } else {
            if let e = r.error { warn(e) }
            if r.timedOut { warn("the command was killed at its \(timeout ?? 0) s timeout") }
            if !r.quarantinedSymlinks.isEmpty {
                warn("removed \(r.quarantinedSymlinks.count) symlink(s) escaping a shared directory: \(r.quarantinedSymlinks.joined(separator: ", "))")
            }
            for p in r.restoredPaths { warn("protected path put back: \(p)") }
            if let k = r.kept { warn("what was found there is kept in \(k)") }
            if let c = r.committed { warn("committed \(c)") }
        }
        if r.exit != 0 { throw ExitCode(r.exit) }
    }
}

/// The host terminal as a guest pty.
enum HostTerminal {
    private static let sources = NSLockBox<[DispatchSourceSignal]>([])

    /// Window size changes follow SIGWINCH. SIGINT, SIGTERM and SIGHUP go to the
    /// guest command instead of killing hako, so closing the window still ends
    /// the run through a clean stop and can commit.
    static func ttyIO(_ term: Terminal) throws -> TtyIO {
        let size = try term.size
        let winch = AsyncSignalHandler.create(notify: [SIGWINCH])
        let resizes = AsyncStream<Terminal.Size> { c in
            let t = Task { for await _ in winch.signals { if let s = try? term.size { c.yield(s) } } }
            c.onTermination = { _ in t.cancel(); winch.cancel() }
        }
        let stop = AsyncSignalHandler.create(notify: [SIGINT, SIGTERM, SIGHUP])
        let signals = AsyncStream<Int32> { c in
            let t = Task { for await sig in stop.signals { c.yield(sig) } }
            c.onTermination = { _ in
                t.cancel(); stop.cancel()
                for sig in [SIGINT, SIGTERM, SIGHUP] { signal(sig, SIG_DFL) }
            }
        }
        return TtyIO(size: size, resizes: resizes, signals: signals)
    }

    /// Runs `handler` on a dispatch queue for each `sig`, for the life of the process.
    static func onSignal(_ sig: Int32, _ handler: @escaping @Sendable () -> Void) {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
        src.setEventHandler(handler: handler)
        src.resume()
        sources.withLock { $0.append(src) }
    }

    /// For signals that are not forwarded: put the terminal back, then die of the signal.
    static func resetOnSignals(_ term: Terminal, _ signals: [Int32]) {
        let box = UncheckedBox(term)
        for sig in signals {
            onSignal(sig) {
                box.value.tryReset()
                signal(sig, SIG_DFL)
                kill(getpid(), sig)
            }
        }
    }
}

/// Manage committed rootfs images.
struct Commit: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List, save or remove committed rootfs images", subcommands: [List.self, Save.self, Remove.self], defaultSubcommand: List.self)
    struct Save: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "save", abstract: "Save the disk of a running `hako up` sandbox as a commit, without stopping it")
        @Argument(help: "Sandbox name") var sandbox: String
        @Argument(help: "Commit name") var name: String
        @Flag(name: .long, help: "Replace an existing commit of that name") var force = false
        func run() async throws {
            try await cli {
                try CommitName.validate(name)
                let reply = try Holders.request(sandbox, ["op": "snapshot", "name": name, "overwrite": force])
                if let e = reply["error"] as? String { throw HakoError(e) }
                warn("committed \(name)")
            }
        }
    }
    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "ls")
        func run() async throws {
            try await cli {
                for name in Env.commitNames() {
                    guard let m = try? Env.commitMeta(name) else { continue }
                    let attrs = try? FileManager.default.attributesOfItem(atPath: (try Env.commitPath(name)).path)
                    let mb = ((attrs?[.size] as? UInt64) ?? 0) / 1_048_576
                    print("\(name)\t\(m.image)\t\(mb) MiB\t\(m.created.formatted(date: .abbreviated, time: .shortened))")
                }
            }
        }
    }
    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "rm")
        @Argument var name: String
        func run() async throws { try await cli { try Env.removeCommit(name) } }
    }
}

/// Measure boot, exec latency, and teardown.
struct Bench: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Measure boot, exec and stop times")
    @OptionGroup var opts: CommonOptions
    @Option(name: .long, help: "Number of execs to time inside the booted VM") var execs: Int = 20
    @Flag(name: .long, help: "Print the numbers as one JSON object") var json = false

    func run() async throws {
        try await cli {
            let total = Clock()
            let tStart = Clock()
            let session = try await Session.start(try opts.spec(), idPrefix: "bench")
            let msPrepare = max(0, Int(tStart.ms) - session.bootMs)
            var lat: [Double] = []
            for _ in 0..<max(1, execs) {
                let t = Clock()
                let sink = BufferWriter(limit: 4096)
                _ = try await session.exec(ExecRequest(argv: ["/bin/true"]), stdout: sink, stderr: sink)
                lat.append(t.ms)
            }
            let tStop = Clock()
            try await session.stop()
            let msStop = Int(tStop.ms)
            lat.sort()
            func pct(_ q: Double) -> Int { Int(lat[min(lat.count - 1, Int(Double(lat.count) * q))]) }
            if json {
                let o: [String: Int] = ["prepareMs": msPrepare, "bootMs": session.bootMs, "execP50Ms": pct(0.5), "execP90Ms": pct(0.9),
                                        "execMaxMs": Int(lat.last ?? 0), "stopMs": msStop, "totalMs": Int(total.ms), "execs": lat.count]
                print(String(decoding: try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), as: UTF8.self))
            } else {
                print("rootfs prepare : \(msPrepare) ms")
                print("boot to init   : \(session.bootMs) ms")
                print("exec p50/p90/max: \(pct(0.5)) / \(pct(0.9)) / \(Int(lat.last ?? 0)) ms  (n=\(lat.count))")
                print("stop           : \(msStop) ms")
                print("total          : \(Int(total.ms)) ms")
            }
        }
    }
}

/// Reclaim disk.
struct Gc: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Remove leftovers from crashed runs and caches that can be rebuilt")
    @Flag(name: .long, help: "Also drop the flattened image cache. It is rebuilt on the next run of each image.") var snapshots = false
    @Flag(name: .long, help: "Also drop the copies of files the share guard replaced") var quarantine = false

    func run() async throws {
        try await cli {
            let fm = FileManager.default
            Env.reapStaleRuns()
            let left = ShareRegistry.reap(dir: Env.sharesDir.path, quarantine: Env.quarantineDir.path, keepNotices: false)
            for line in left.leftOver { print(line) }
            var removed: [String] = []
            func drop(_ url: URL) { if (try? fm.removeItem(at: url)) != nil { removed.append(url.path) } }
            for name in (try? fm.contentsOfDirectory(atPath: Env.commitsDir.path)) ?? [] where name.hasPrefix(".") && name.hasSuffix(".tmp") {
                drop(Env.commitsDir.appending(path: name))
            }
            // Base images from hako 0.3 and earlier. Nothing reads them any more.
            if fm.fileExists(atPath: Env.legacyRootfsDir.path) { drop(Env.legacyRootfsDir) }
            if snapshots, fm.fileExists(atPath: Env.snapshotsDir.path) { drop(Env.snapshotsDir) }
            if quarantine, fm.fileExists(atPath: Env.quarantineDir.path) { drop(Env.quarantineDir) }
            if removed.isEmpty { print("nothing to remove") } else { removed.forEach { print("removed \($0)") } }
        }
    }
}

/// What is installed and where.
struct Info: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show versions, paths and what is cached")
    @Flag(name: .long) var json = false

    func run() async throws {
        try await cli {
            let fm = FileManager.default
            let kernelOK = fm.fileExists(atPath: Env.kernelPath.path)
            let images = ((try? await Env.imageStore().list()) ?? []).map(\.reference).sorted()
            let live = ((try? fm.contentsOfDirectory(atPath: Env.containersDir.path)) ?? []).sorted()
            let os = ProcessInfo.processInfo.operatingSystemVersion
            let o: [String: Any] = [
                "version": Env.version,
                "framework": Env.initImage.split(separator: ":").last.map(String.init) ?? "",
                "macOS": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                "home": Env.root.path,
                "kernel": kernelOK ? Env.kernelPath.path : "missing (run `hako setup`)",
                "defaultImage": Env.defaultImage,
                "images": images,
                "commits": Env.commitNames(),
                "liveRuns": live,
            ]
            if json {
                print(String(decoding: try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .prettyPrinted]), as: UTF8.self))
            } else {
                for k in ["version", "framework", "macOS", "home", "kernel", "defaultImage"] { print("\(k.padding(toLength: 13, withPad: " ", startingAt: 0)) \(o[k] ?? "")") }
                print("images        \(images.isEmpty ? "(none)" : images.joined(separator: "\n              "))")
                print("commits       \(Env.commitNames().isEmpty ? "(none)" : Env.commitNames().joined(separator: ", "))")
                print("live runs     \(live.isEmpty ? "(none)" : live.joined(separator: ", "))")
            }
        }
    }
}
