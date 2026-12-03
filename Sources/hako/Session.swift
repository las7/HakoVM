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
    /// Host paths an MCP client chose to share. Refused when inside a share a
    /// running sandbox writes to, where its guest could swap them for links.
    var verifyMounts: [String]? = nil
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

/// A pseudo-terminal for one command. The command's output arrives on stdout
/// only; `resizes` and `signals` are passed on to it while it runs.
struct TtyIO: Sendable {
    var size: Terminal.Size
    var resizes: AsyncStream<Terminal.Size>
    var signals: AsyncStream<Int32>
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
    /// Share clean-up that waits for another sandbox, or that was done for a hako that died.
    var notes: [String] = []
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
    /// Whether this session registered writable shares with `ShareRegistry`.
    private let joinedShares: Bool
    private var seq = 0
    private var stopped = false
    /// Set when the VM had to be stopped at the hypervisor because the guest stopped answering.
    private(set) var dead = false
    private(set) var lastUsed = ContinuousClock.now
    private(set) var running = 0

    private init(id: String, spec: SandboxSpec, bootMs: Int, imageRef: String, sizeInBytes: UInt64, mgr: ContainerManager,
                 container: LinuxContainer, runfs: URL, vm: (any VirtualMachineInstance)?, joinedShares: Bool, notes: [String]) {
        self.id = id; self.spec = spec; self.bootMs = bootMs; self.imageRef = imageRef; self.sizeInBytes = sizeInBytes
        self.mgr = mgr; self.container = container; self.runfs = runfs; self.vm = vm; self.joinedShares = joinedShares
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

        // Register the writable shares before the guest can touch them: the first
        // session on a share records its protected paths, and the clean-up runs when
        // the last one leaves (see ShareRegistry).
        var notes: [String] = []
        let shares = spec.mounts.filter { !$0.readOnly }.map { ShareRegistry.Share(root: $0.host, protect: spec.protect, extra: spec.extraProtected) }
        let joined = !shares.isEmpty || !(spec.verifyMounts ?? []).isEmpty
        if joined {
            let verify = spec.verifyMounts ?? []
            let r = try await blocking {
                try ShareRegistry.join(dir: Env.sharesDir.path, session: id, shares: shares,
                                       outsideLiveShares: verify, quarantine: Env.quarantineDir.path)
            }
            notes += r.leftOver + r.notes
            ShareWatcher.ensureStarted()
        }
        var created: LinuxContainer? = nil
        do {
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
                    // The resolved path: what was checked is what Virtualization.framework opens.
                    cfg.mounts.append(.share(source: HostPath.resolved(m.host), destination: m.guest, options: m.readOnly ? ["ro"] : []))
                }
            }

            created = container
            let tBoot = Clock()
            do {
                trace("create")
                try await container.create()
                trace("start")
                try await container.start()
            } catch {
                if spec.systemd { throw HakoError("--systemd: could not start /sbin/init (\(error)). The image must contain systemd.") }
                throw error
            }
            trace("booted")
            if spec.systemd {
                switch await Self.waitForSystemd(container) {
                case .ready(let state):
                    if state != "running" { notes.append("systemd is up but reports \(state); `systemctl --failed` lists the units that did not start") }
                case .noSystemctl:
                    throw HakoError("--systemd: the image has no systemctl; install systemd and systemd-sysv in it first")
                case .notReady(let why):
                    notes.append("systemd did not finish booting within \(Int(Self.systemdWait)) s (\(why)); running the command anyway")
                }
            }
            // The shares are open now. A sandbox that started meanwhile with one of the
            // checked paths inside its writable share could have swapped it before the open.
            if let paths = spec.verifyMounts, !paths.isEmpty {
                try await blocking { try ShareRegistry.verify(dir: Env.sharesDir.path, session: id, outsideLiveShares: paths) }
            }
            // Hypervisor-level handle for a hard stop when the guest agent is unresponsive.
            let vm = try? await container.withVirtualMachineInstance { $0 }
            keepDir = true
            return Session(id: id, spec: spec, bootMs: Int(tBoot.ms), imageRef: ref, sizeInBytes: size, mgr: mgr,
                           container: container, runfs: runfs, vm: vm, joinedShares: joined, notes: notes)
        } catch {
            // Guest code may already have run (an init, the systemd probe): stop the VM
            // within a bound, then leave the shares so their clean-up runs.
            var stopped = true
            if let c = created {
                let r: Bounded<Void> = await shielded(10) { try await c.stop() }
                if r.value == nil, let vm = try? await c.withVirtualMachineInstance({ $0 }) {
                    stopped = await shielded(5) { try await vm.stop() }.finished
                }
            }
            try? mgr.delete(id)
            if joined && stopped {
                let r = await blocking { ShareRegistry.leave(dir: Env.sharesDir.path, session: id, quarantine: Env.quarantineDir.path) }
                for p in r.restoredPaths + r.gitControl { warn("protected path put back: \(p)") }
                for p in r.quarantinedSymlinks { warn("removed symlink pointing outside the share: \(p)") }
                for n in r.leftOver { warn(n) }
            }
            throw error
        }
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

    /// Set when a hard stop could not confirm the VM is gone.
    private var vmStopFailed = false

    private func hardStop() async {
        trace("hard stop: vm.stop()")
        // Set before the await: readers take `dead` to mean the hypervisor stop has begun.
        dead = true
        let vm = self.vm
        let r: Bounded<Void> = await shielded(5) { try await vm?.stop() }
        if !(r.finished && vm != nil) { vmStopFailed = true }
        trace("hard stop done: \(r.finished)")
    }

    /// Runs one command in the VM. Output goes to the given writers as it arrives.
    /// A command that outlives its timeout is killed and reported with exit 124;
    /// if the guest no longer answers, the whole VM is stopped.
    func exec(_ req: ExecRequest, stdout: any Writer, stderr: any Writer, stdin: (any ReaderStream)? = nil, tty: TtyIO? = nil) async throws -> ExecOutcome {
        guard !stopped, !dead else { throw HakoError("sandbox \(id) is no longer running") }
        guard !req.argv.isEmpty else { throw HakoError("no command given") }
        seq += 1; running += 1
        lastUsed = .now
        defer { running -= 1; lastUsed = .now }
        let t = Clock()
        let allCaps = spec.allCapabilities, isTty = tty != nil
        let proc = try await container.exec("x\(seq)") { p in
            p.arguments = req.argv
            p.workingDirectory = req.cwd
            p.environmentVariables += req.env
            if allCaps { p.capabilities = .allCapabilities }
            if isTty && !req.env.contains(where: { $0.hasPrefix("TERM=") }) {
                let host = ProcessInfo.processInfo.environment["TERM"] ?? ""
                p.environmentVariables.append(host.hasSuffix("256color") ? "TERM=xterm-256color" : "TERM=xterm")
            }
            p.stdin = stdin
            p.stdout = stdout
            if isTty { p.terminal = true } else { p.stderr = stderr }
        }
        try await proc.start()
        // The wait below can outlive a hard stop: the agent RPC does not always
        // fail once the VM is gone. The killer settles it instead (nil = hard-stopped).
        let settle = Once<Bounded<ExitStatus?>?>()
        var ttyTasks: [Task<Void, Never>] = []
        if let tty {
            try? await proc.resize(to: tty.size)
            ttyTasks = [
                Task { for await s in tty.resizes { try? await proc.resize(to: s) } },
                Task {
                    // A command that ignores hangup or termination must not keep the VM alive
                    // after its terminal is gone: SIGKILL it after a grace period.
                    var killer: Task<Void, Never>? = nil
                    for await sig in tty.signals {
                        try? await proc.kill(Signal(rawValue: sig))
                        if (sig == SIGHUP || sig == SIGTERM) && killer == nil {
                            killer = Task {
                                guard (try? await Task.sleep(for: .seconds(5))) != nil else { return }
                                trace("grace expired; SIGKILL")
                                // A starved guest never answers the kill; then stop the VM itself.
                                let killed: Bounded<Void> = await shielded(3) { try await proc.kill(.kill) }
                                if !killed.finished {
                                    await self.hardStop()
                                    settle.resolve(nil)
                                }
                            }
                        }
                    }
                    killer?.cancel()
                },
            ]
        }
        defer { ttyTasks.forEach { $0.cancel() } }
        // The agent-side timeout is unreliable when the guest is starved (fork
        // bomb), so enforce the deadline on the host as well.
        let timeout = req.timeout
        let hostDeadline = timeout.map { Double($0) + 1.0 } ?? 1e9
        trace("waiting (timeout \(timeout.map(String.init) ?? "none"))")
        let waitTask = Task { () -> Bounded<ExitStatus?> in
            await withDeadline(hostDeadline) { () -> ExitStatus? in
                do {
                    return try await proc.wait(timeoutInSeconds: timeout.map { Int64($0) })
                } catch let e as ContainerizationError where e.code == .timeout {
                    return nil                                    // the guest agent's own timeout fired
                }
            }
        }
        Task { settle.resolve(await waitTask.value) }
        let settled = await withTaskCancellationHandler { await settle.value } onCancel: { waitTask.cancel() }
        var out = ExecOutcome(exit: 0, ms: 0)
        guard let waited = settled else {
            out.exit = 137
            out.ms = Int(t.ms)
            return out
        }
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
            // A stop that failed may have left the VM running.
            if r.value == nil { await hardStop() }
        }
        let vmGone = !vmStopFailed
        // Clean up the shares once the VM is gone and no other sandbox uses them. If
        // the VM could not be confirmed stopped, the clean-up waits for this process
        // to exit (the share watcher does it then).
        if joinedShares && vmGone {
            let sid = id
            let r = await blocking { ShareRegistry.leave(dir: Env.sharesDir.path, session: sid, quarantine: Env.quarantineDir.path) }
            report.restoredPaths = r.restoredPaths + r.gitControl
            report.quarantinedSymlinks = r.quarantinedSymlinks
            report.kept = r.kept
            report.notes = r.deferred.map { "the clean-up of \($0) waits for another sandbox that still uses it" } + r.leftOver
        } else if joinedShares {
            report.notes = ["the VM did not confirm it stopped; its shares are cleaned up after this hako process exits"]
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
