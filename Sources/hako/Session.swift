import Containerization
import ContainerizationError
import ContainerizationOCI
import ContainerizationOS
import Darwin
import Foundation
import HakoCore
import Logging

/// Everything that defines one sandbox VM.
struct SandboxSpec: Sendable, Codable {
    var image: String = Env.defaultImage
    var from: String? = nil
    var cpus: Int = 2
    var memoryMiB: UInt64 = 1024
    var fsSizeMiB: UInt64 = 2048
    var mounts: [MountSpec] = []
    var network = false
    var lean = false
    var kernelArgs: [String] = []
    var kernel: String? = nil
    var verbose = false
    /// Put git config, git hooks and tool settings in writable shares back after the run.
    var protect = true
    var extraProtected: [String] = []
    /// Fetch the image from its registry when it is not in the local store.
    var allowPull = true
    /// All Linux capabilities and no masked or read-only /proc paths for every
    /// guest process. The VM is still the boundary. CLI only: never set from MCP.
    var privileged = false
    /// Boot /sbin/init (systemd) as the guest's main process. Implies `privileged`.
    var systemd = false

    var allCapabilities: Bool { privileged || systemd }

    static let cpuRange = 1...max(1, ProcessInfo.processInfo.activeProcessorCount)
    static let memoryRange: ClosedRange<UInt64> = 64...UInt64(max(64, ProcessInfo.processInfo.physicalMemory / 1_048_576))
    static let fsSizeRange: ClosedRange<UInt64> = 64...1_048_576

    func validate() throws {
        guard Self.cpuRange.contains(cpus) else { throw HakoError("--cpus must be between 1 and \(Self.cpuRange.upperBound)") }
        guard Self.memoryRange.contains(memoryMiB) else { throw HakoError("--memory must be between 64 and \(Self.memoryRange.upperBound) MiB") }
        guard Self.fsSizeRange.contains(fsSizeMiB) else { throw HakoError("--fs-size must be between 64 and \(Self.fsSizeRange.upperBound) MiB") }
        for m in mounts { try m.validateOnDisk() }
        if let from { try CommitName.validate(from) }
        if systemd && lean { throw HakoError("--systemd cannot be combined with --lean: systemd needs /sys and cgroups, which a lean guest does not mount") }
    }
}

struct ExecRequest: Sendable {
    var argv: [String]
    var cwd = "/"
    var env: [String] = []
    /// Seconds. nil waits for as long as the command runs.
    var timeout: Int? = nil
}

struct ExecOutcome: Sendable {
    var exit: Int32
    var timedOut = false
    var cancelled = false
    var ms: Int
}

struct StopReport: Sendable {
    var quarantinedSymlinks: [String] = []
    var restoredPaths: [String] = []
    /// Directory holding what was found in place of the restored paths.
    var kept: String? = nil
    var committed: String? = nil
    /// Why the requested commit was not saved. The rest of the report still holds.
    var commitError: String? = nil
}

/// One running microVM. Boot it once, run any number of commands in it, stop it.
/// Stopping always destroys the VM and its private disk; `commit` keeps a copy.
actor Session {
    nonisolated let id: String
    nonisolated let spec: SandboxSpec
    nonisolated let bootMs: Int
    nonisolated let imageRef: String
    nonisolated let sizeInBytes: UInt64
    nonisolated let started = Date()
    /// Things the user should know about the boot, for the caller to print.
    nonisolated let notes: [String]

    private var mgr: ContainerManager
    private let container: LinuxContainer
    private let runfs: URL
    private let vm: (any VirtualMachineInstance)?
    private let guards: [ShareGuard.Snapshot]
    /// Just before the guest could first touch the shares. Links changed after this are the guest's.
    private let sharesSince: Date
    private var seq = 0
    private var stopped = false
    /// Set when the VM had to be stopped at the hypervisor because the guest stopped answering.
    private(set) var dead = false
    private(set) var lastUsed = ContinuousClock.now
    private(set) var running = 0

    private init(id: String, spec: SandboxSpec, bootMs: Int, imageRef: String, sizeInBytes: UInt64, mgr: ContainerManager,
                 container: LinuxContainer, runfs: URL, vm: (any VirtualMachineInstance)?, guards: [ShareGuard.Snapshot], sharesSince: Date, notes: [String]) {
        self.id = id; self.spec = spec; self.bootMs = bootMs; self.imageRef = imageRef; self.sizeInBytes = sizeInBytes
        self.mgr = mgr; self.container = container; self.runfs = runfs; self.vm = vm; self.guards = guards; self.sharesSince = sharesSince
        self.notes = notes
    }

    /// Boots a VM for `spec` and returns once its guest agent accepts commands.
    static func start(_ spec: SandboxSpec, idPrefix: String = "hako") async throws -> Session {
        try spec.validate()
        let log = Env.makeLogger(verbose: spec.verbose)
        trace("manager init")
        var mgr = try await Env.manager(logger: log, extraKernelArgs: spec.kernelArgs, network: spec.network, kernelOverride: spec.kernel)
        let id = "\(idPrefix)-\(UUID().uuidString.prefix(8).lowercased())"
        let fm = FileManager.default

        // Record protected paths before the guest can touch the shares. The margin
        // covers a clock step; a link made just before the run is still swept.
        let sharesSince = Date().addingTimeInterval(-2)
        var guards: [ShareGuard.Snapshot] = []
        if spec.protect {
            for m in spec.mounts where !m.readOnly {
                guards.append(try ShareGuard.snapshot(root: m.host, extra: spec.extraProtected))
            }
        }

        trace("resolve image")
        let ref: String, size: UInt64
        let img: Containerization.Image
        Env.reapStaleRuns()
        let dir = Env.containersDir.appending(path: id)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var keepDir = false
        defer { if !keepDir { try? fm.removeItem(at: dir) } }
        try "\(getpid())".write(to: dir.appending(path: "pid"), atomically: true, encoding: .utf8)
        let runfs = dir.appending(path: "rootfs.ext4")

        if let from = spec.from {
            let meta = try Env.commitMeta(from)
            ref = meta.image; size = meta.sizeInBytes
            img = try await Env.image(ref, pull: false, store: mgr.imageStore)
            try Env.clone(try Env.commitPath(from), to: runfs)
        } else {
            ref = ImageRef.normalize(spec.image); size = spec.fsSizeMiB * 1_048_576
            img = try await Env.image(ref, pull: spec.allowPull, store: mgr.imageStore)
            let snaps = try Env.snapshots(sizeInBytes: size)
            try await snaps.unpack(img)
            _ = try await snaps.clone(img, to: runfs)
        }
        trace("rootfs cloned")

        let rootfs = Containerization.Mount.block(format: "ext4", source: runfs.path, destination: "/", options: [])
        // The VM gets the requested memory plus room for the guest kernel and agent.
        let overhead: UInt64 = spec.lean ? 32 : 128
        let vmRes = VMResources(cpus: spec.cpus, memoryInBytes: (spec.memoryMiB + overhead) * 1_048_576)
        let container = try await mgr.create(id, image: img, rootfs: rootfs, networking: spec.network, vm: vmRes) { cfg in
            cfg.cpus = spec.cpus
            cfg.memoryInBytes = spec.memoryMiB * 1_048_576
            cfg.process.arguments = spec.systemd ? ["/sbin/init"] : ["/bin/sh", "-c", "exec sleep infinity"]
            if spec.lean {
                cfg.mounts = [
                    .any(type: "proc", source: "proc", destination: "/proc"),
                    .any(type: "devtmpfs", source: "none", destination: "/dev", options: ["nosuid", "mode=755"]),
                    .any(type: "devpts", source: "devpts", destination: "/dev/pts", options: ["nosuid", "noexec", "newinstance", "gid=5", "mode=0620", "ptmxmode=0666"]),
                    .any(type: "tmpfs", source: "tmpfs", destination: "/dev/shm", options: ["nosuid", "noexec", "nodev", "mode=1777", "size=65536k"]),
                ]
                cfg.maskedPaths = []
                cfg.readonlyPaths = []
            }
            if spec.systemd {
                cfg.process.environmentVariables.append("container=hako")
                cfg.mounts.append(.any(type: "tmpfs", source: "tmpfs", destination: "/run", options: ["nosuid", "nodev", "mode=755"]))
                cfg.mounts.append(.any(type: "tmpfs", source: "tmpfs", destination: "/run/lock", options: ["nosuid", "nodev", "noexec", "mode=1777"]))
                cfg.mounts.append(.any(type: "tmpfs", source: "tmpfs", destination: "/tmp", options: ["nosuid", "nodev", "mode=1777"]))
            }
            if spec.allCapabilities {
                cfg.process.capabilities = .allCapabilities
                cfg.maskedPaths = []
                cfg.readonlyPaths = []
            }
            for m in spec.mounts {
                // "ro" is enforced by Virtualization.framework on the host side of the share.
                cfg.mounts.append(.share(source: m.host, destination: m.guest, options: m.readOnly ? ["ro"] : []))
            }
        }

        let tBoot = Clock()
        do {
            trace("create")
            try await container.create()
            trace("start")
            try await container.start()
        } catch {
            try? await container.stop()
            try? mgr.delete(id)
            if spec.systemd { throw HakoError("--systemd: could not start /sbin/init (\(error)). The image must contain systemd.") }
            throw error
        }
        trace("booted")
        var notes: [String] = []
        if spec.systemd {
            switch await Self.waitForSystemd(container) {
            case .ready(let state):
                if state != "running" { notes.append("systemd is up but reports \(state); `systemctl --failed` lists the units that did not start") }
            case .noSystemctl:
                try? await container.stop()
                try? mgr.delete(id)
                throw HakoError("--systemd: the image has no systemctl; install systemd and systemd-sysv in it first")
            case .notReady(let why):
                notes.append("systemd did not finish booting within \(Int(Self.systemdWait)) s (\(why)); running the command anyway")
            }
        }
        // Hypervisor-level handle for a hard stop when the guest agent is unresponsive.
        let vm = try? await container.withVirtualMachineInstance { $0 }
        keepDir = true
        return Session(id: id, spec: spec, bootMs: Int(tBoot.ms), imageRef: ref, sizeInBytes: size, mgr: mgr,
                       container: container, runfs: runfs, vm: vm, guards: guards, sharesSince: sharesSince, notes: notes)
    }

    static let systemdWait = 30.0

    enum SystemdBoot { case ready(String), noSystemctl, notReady(String) }

    /// Waits until systemd says boot is finished. "degraded" counts as finished:
    /// some unit failed, which is common in a VM without the hardware it expects.
    private static func waitForSystemd(_ container: LinuxContainer) async -> SystemdBoot {
        trace("waiting for systemd")
        let out = BufferWriter(limit: 4096)
        let r: Bounded<Int32> = await withDeadline(systemdWait) {
            let p = try await container.exec("systemd-ready") { c in
                c.arguments = ["/bin/sh", "-c",
                               "command -v systemctl >/dev/null || exit 127; until [ -S /run/systemd/private ]; do sleep 0.05; done; systemctl is-system-running --wait"]
                c.capabilities = .allCapabilities
                c.stdout = out
            }
            try await p.start()
            let st = try await p.wait()
            try? await p.delete()
            return st.exitCode
        }
        trace("systemd: \(r)")
        switch r {
        case .done(127): return .noSystemctl
        case .done: return .ready(out.buffer.text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").last.map(String.init) ?? "unknown")
        case .failed(let why): return .notReady(why)
        case .expired: return .notReady("timed out")
        }
    }

    /// How long the sandbox has had no command running, or nil while one runs.
    func idleTime() -> Duration? { running > 0 ? nil : ContinuousClock.now - lastUsed }

    private func hardStop() async {
        trace("hard stop: vm.stop()")
        let vm = self.vm
        let r: Bounded<Void> = await shielded(5) { try await vm?.stop() }
        dead = true
        trace("hard stop done: \(r.finished)")
    }

    /// Runs one command in the VM. Output goes to the given writers as it arrives.
    /// A command that outlives its timeout is killed and reported with exit 124;
    /// if the guest no longer answers, the whole VM is stopped.
    ///
    /// With `terminal`, the command gets a pseudo-terminal: it reads keys from
    /// `terminal`, which is put in raw mode while the command runs, and writes
    /// its output (stdout and stderr together) to `stdout`. The window size
    /// follows the host terminal.
    func exec(_ req: ExecRequest, stdout: any Writer, stderr: any Writer, stdin: (any ReaderStream)? = nil,
              terminal: Terminal? = nil) async throws -> ExecOutcome {
        guard !stopped, !dead else { throw HakoError("sandbox \(id) is no longer running") }
        guard !req.argv.isEmpty else { throw HakoError("no command given") }
        seq += 1; running += 1
        lastUsed = .now
        defer { running -= 1; lastUsed = .now }
        let t = Clock()
        let caps = spec.allCapabilities
        let proc = try await container.exec("x\(seq)") { p in
            p.arguments = req.argv
            p.workingDirectory = req.cwd
            p.environmentVariables += req.env
            if caps { p.capabilities = .allCapabilities }
            if let terminal {
                if !req.env.contains(where: { $0.hasPrefix("TERM=") }) {
                    let host = ProcessInfo.processInfo.environment["TERM"] ?? ""
                    p.environmentVariables.append(host.hasSuffix("256color") ? "TERM=xterm-256color" : "TERM=xterm")
                }
                p.terminal = true
                p.stdin = terminal
                p.stdout = stdout
            } else {
                p.stdin = stdin
                p.stdout = stdout
                p.stderr = stderr
            }
        }
        var resize: Task<Void, Never>? = nil
        if let terminal {
            try RawTerminal.enter(terminal)
            let winch = AsyncSignalHandler.create(notify: [SIGWINCH])
            resize = Task {
                for await _ in winch.signals {
                    guard let size = try? terminal.size else { continue }
                    try? await proc.resize(to: size)
                }
            }
        }
        defer {
            resize?.cancel()
            if terminal != nil { RawTerminal.restore() }
        }
        try await proc.start()
        if let terminal, let size = try? terminal.size { try? await proc.resize(to: size) }
        // The agent-side timeout is unreliable when the guest is starved (fork
        // bomb), so enforce the deadline on the host as well.
        let timeout = req.timeout
        let hostDeadline = timeout.map { Double($0) + 1.0 } ?? 1e9
        trace("waiting (timeout \(timeout.map(String.init) ?? "none"))")
        let waited: Bounded<ExitStatus?> = await withDeadline(hostDeadline) {
            do {
                return try await proc.wait(timeoutInSeconds: timeout.map { Int64($0) })
            } catch let e as ContainerizationError where e.code == .timeout {
                return nil                                    // the guest agent's own timeout fired
            }
        }
        var out = ExecOutcome(exit: 0, ms: 0)
        switch waited {
        case .done(let st?):
            out.exit = st.exitCode
        case .failed(let why):
            _ = await shielded(3) { try await proc.delete() }
            throw HakoError("the guest agent failed while running the command: \(why)")
        case .done(nil), .expired:
            out.cancelled = Task.isCancelled
            out.timedOut = !out.cancelled
            out.exit = out.cancelled ? 130 : 124
            // Best effort inside the guest, bounded; a fork bomb can starve the agent.
            let killed: Bounded<Void> = await shielded(3) { try await proc.kill(.kill); _ = try await proc.wait(timeoutInSeconds: 2) }
            if !killed.finished { await hardStop() }
        }
        trace("wait done timedOut=\(out.timedOut) exit=\(out.exit)")
        if !dead { _ = await shielded(3) { try await proc.delete() } }
        out.ms = Int(t.ms)
        return out
    }

    /// Saves the disk of the running VM as a commit. The guest filesystem is
    /// frozen for the instant of the copy, so the image is consistent.
    func snapshot(name: String, overwrite: Bool) async throws {
        guard !stopped, !dead else { throw HakoError("sandbox \(id) is no longer running") }
        try CommitName.validate(name)
        if !overwrite && Env.commitExists(name) { throw HakoError("a commit named \(name) already exists; pick another name") }
        let container = self.container
        let frozen: Bounded<Void> = await withDeadline(10) { try await container.filesystemOperation(operation: .freeze, path: "/") }
        guard case .done = frozen else {
            // A freeze that missed its deadline may still land later; undo it.
            let thawed: Bounded<Void> = await shielded(10) { try await container.filesystemOperation(operation: .thaw, path: "/") }
            if !thawed.finished { await hardStop() }
            throw HakoError("could not freeze the guest filesystem for a snapshot")
        }
        var saveError: Error? = nil
        do { try Env.saveCommit(name, rootfs: runfs, image: imageRef, sizeInBytes: sizeInBytes, overwrite: overwrite) } catch { saveError = error }
        let thawed: Bounded<Void> = await shielded(10) { try await container.filesystemOperation(operation: .thaw, path: "/") }
        if !thawed.finished { await hardStop() }
        if let saveError { throw saveError }
    }

    /// Stops the VM, cleans the shares, and deletes the private disk. With
    /// `commit`, the disk is saved under that name first.
    @discardableResult
    func stop(commit: String? = nil, overwrite: Bool = true, hurry: Bool = false) async throws -> StopReport {
        guard !stopped else { return StopReport() }
        stopped = true
        var report = StopReport()
        if !dead {
            trace("stopping container")
            let container = self.container
            let r: Bounded<Void> = await shielded(hurry ? 3 : 10) { try await container.stop() }
            trace("container.stop finished=\(r.finished)")
            if !r.finished { await hardStop() }
        }
        // The VM is gone; nothing in the guest can race the host from here on.
        // Protected paths first: that work is bounded, the sweep of a big share is not.
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        for (i, g) in guards.enumerated() {
            let keep = Env.quarantineDir.appending(path: "\(stamp)-\(id)").appending(path: "share\(i)").path
            let lines = ShareGuard.restore(g, keepIn: keep)
            guard !lines.isEmpty else { continue }
            report.restoredPaths += lines.map { "\(g.root)/\($0)" }
            report.kept = Env.quarantineDir.appending(path: "\(stamp)-\(id)").path
            try? "\(g.root)\n".write(toFile: keep + "/SHARE", atomically: true, encoding: .utf8)
        }
        for m in spec.mounts where !m.readOnly {
            report.quarantinedSymlinks += SymlinkQuarantine.sweep(shareRoot: m.host, changedSince: sharesSince)
        }

        if let name = commit {
            do {
                try Env.saveCommit(name, rootfs: runfs, image: imageRef, sizeInBytes: sizeInBytes, overwrite: overwrite)
                report.committed = name
            } catch { report.commitError = String(describing: error) }
        }
        try? mgr.delete(id)
        try? FileManager.default.removeItem(at: Env.containersDir.appending(path: id))
        trace("stopped")
        return report
    }
}
