import ArgumentParser
import Containerization
import ContainerizationOCI
import CryptoKit
import Foundation
import Logging

@main
struct Hako: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hako",
        abstract: "microVM runtime for AI workloads on macOS",
        subcommands: [Setup.self, Run.self, Bench.self, Pull.self, Commit.self]
    )
}

struct CommonOptions: ParsableArguments {
    @Option(name: .long, help: "OCI image for the rootfs")
    var image: String = "ghcr.io/linuxcontainers/alpine:3.20"
    @Option(name: .long) var cpus: Int = 2
    @Option(name: .long, help: "Memory in MiB") var memory: UInt64 = 1024
    @Option(name: .long, help: "Rootfs size in MiB") var fsSize: UInt64 = 2048
    @Option(name: .long, help: "Host dir to share, host:guest") var mount: [String] = []
    @Flag(name: .long) var verbose = false
    @Option(name: .long, help: "Extra kernel args, repeatable") var kernelArg: [String] = []
    @Flag(name: .long, help: "Give the guest a NAT network interface (off by default)") var network = false
    @Option(name: .long, help: "Boot from a committed rootfs instead of --image") var from: String?
    @Option(name: .long, help: "Kernel path (default ~/.hako/kernel/vmlinux-arm64)") var kernel: String?
    @Flag(name: .long, help: "Lean guest: no VM overhead cores/memory, minimal mounts, no masked paths") var lean = false
}

extension CommonOptions {
    /// Resolve image + base rootfs, clone a private rootfs for this run, build the container.
    func makeContainer(_ mgr: inout ContainerManager, id: String) async throws -> (LinuxContainer, URL) {
        let store = mgr.imageStore
        let ref: String
        let base: URL
        let size: UInt64
        if let from {
            let meta = try Env.commitMeta(from)
            ref = meta.image; size = meta.sizeInBytes; base = Env.commitPath(from)
        } else {
            ref = Env.normalize(image); size = fsSize.mib()
            let img = try await store.get(reference: ref, pull: true)
            base = try await Env.baseRootfs(for: img, sizeInBytes: size)
        }
        let img = try await store.get(reference: ref, pull: false)
        let dir = Env.store.appending(path: "containers").appending(path: id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let runfs = dir.appending(path: "rootfs.ext4")
        try Env.clone(base, to: runfs)
        let rootfs = Containerization.Mount.block(format: "ext4", source: runfs.path, destination: "/", options: [])
        let c = try await mgr.create(id, image: img, rootfs: rootfs, networking: network) { cfg in try self.apply(to: &cfg) }
        return (c, runfs)
    }

    /// Applies the shared VM shape to a container configuration.
    func apply(to cfg: inout LinuxContainer.Configuration) throws {
        cfg.cpus = cpus
        cfg.memoryInBytes = memory.mib()
        cfg.process.arguments = ["/bin/sh", "-c", "exec sleep infinity"]
        if network { cfg.dns = DNS(nameservers: ["1.1.1.1", "8.8.8.8"]) }
        if lean {
            cfg.cpuOverhead = 0
            cfg.memoryOverhead = 32.mib()
            cfg.mounts = [
                .any(type: "proc", source: "proc", destination: "/proc"),
                .any(type: "devtmpfs", source: "none", destination: "/dev", options: ["nosuid", "mode=755"]),
                .any(type: "devpts", source: "devpts", destination: "/dev/pts", options: ["nosuid", "noexec", "newinstance", "gid=5", "mode=0620", "ptmxmode=0666"]),
                .any(type: "tmpfs", source: "tmpfs", destination: "/dev/shm", options: ["nosuid", "noexec", "nodev", "mode=1777", "size=65536k"]),
            ]
            cfg.maskedPaths = []
            cfg.readonlyPaths = []
        }
        for m in mount {
            let p = m.split(separator: ":")
            guard p.count == 2 else { throw ValidationError("mount must be host:guest") }
            cfg.mounts.append(.share(source: String(p[0]), destination: String(p[1])))
        }
    }
}

/// One-time host setup: kernel, guest init, a base image.
struct Setup: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Download the kernel and cache the base images")
    @Flag(name: .long) var force = false

    func run() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Env.kernelPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        if force || !fm.fileExists(atPath: Env.kernelPath.path) {
            print("Downloading kernel (Linux 6.12, Apple Containerization config, 28 MB)...")
            let (dl, _) = try await URLSession.shared.download(from: URL(string: Env.kernelURL)!)
            let bytes = try Data(contentsOf: dl)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard digest == Env.kernelSHA256 else { throw ValidationError("kernel checksum mismatch: \(digest)") }
            try? fm.removeItem(at: Env.kernelPath)
            try bytes.write(to: Env.kernelPath)
            print("Kernel installed at \(Env.kernelPath.path)")
        } else {
            print("Kernel present at \(Env.kernelPath.path)")
        }
        let store = try ImageStore(path: Env.store)
        for ref in [Env.initImage, "docker.io/library/alpine:3.20"] {
            let c = Clock()
            _ = try await store.get(reference: ref, pull: true)
            print("cached \(ref) (\(Int(c.ms)) ms)")
        }
        print("Ready. Try: hako run -- uname -a")
    }
}

/// Pull an image into the local store so later boots are offline.
struct Pull: AsyncParsableCommand {
    @Argument var reference: String = "ghcr.io/linuxcontainers/alpine:3.20"
    func run() async throws {
        let store = try ImageStore(path: Env.store)
        let c = Clock()
        let ref = Env.normalize(reference)
        _ = try await store.get(reference: ref, pull: true)
        print("pulled \(ref) in \(Int(c.ms)) ms")
    }
}

/// Boot a fresh VM, exec one command, stream output, tear down.
struct Run: AsyncParsableCommand {
    @OptionGroup var opts: CommonOptions
    @Option(name: .long) var cwd: String = "/"
    @Option(name: .long, help: "After the command exits, save the rootfs as a named commit") var commit: String?
    @Argument(parsing: .captureForPassthrough) var command: [String] = ["/bin/sh", "-c", "uname -a"]

    func run() async throws {
        let log = Env.makeLogger(verbose: opts.verbose)
        var mgr = try await Env.manager(logger: log, extraKernelArgs: opts.kernelArg, network: opts.network, kernelOverride: opts.kernel)
        let id = "hako-\(UUID().uuidString.prefix(8).lowercased())"

        let (container, runfs) = try await opts.makeContainer(&mgr, id: id)
        defer { try? mgr.delete(id) }

        try await container.create()
        try await container.start()

        let argv = command.first == "--" ? Array(command.dropFirst()) : command
        let proc = try await container.exec("main") { p in
            p.arguments = argv
            p.workingDirectory = cwd
            p.stdout = HandleWriter(.standardOutput)
            p.stderr = HandleWriter(.standardError)
        }
        try await proc.start()
        let status = try await proc.wait()
        try await proc.delete()
        try await container.stop()
        if let name = commit {
            guard status.exitCode == 0 else { throw ValidationError("command failed (exit \(status.exitCode)); not committing") }
            try FileManager.default.createDirectory(at: Env.commitsDir, withIntermediateDirectories: true)
            try Env.clone(runfs, to: Env.commitPath(name))
            let meta: Env.CommitMeta
            if let from = opts.from { meta = try Env.commitMeta(from) }
            else { meta = .init(image: Env.normalize(opts.image), sizeInBytes: opts.fsSize.mib(), created: Date()) }
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            try enc.encode(Env.CommitMeta(image: meta.image, sizeInBytes: meta.sizeInBytes, created: Date()))
                .write(to: Env.commitsDir.appending(path: "\(name).json"))
            FileHandle.standardError.write("committed \(name)\n".data(using: .utf8)!)
        }
        if status.exitCode != 0 { throw ExitCode(status.exitCode) }
    }
}

/// Manage committed rootfs images.
struct Commit: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List or remove committed rootfs images", subcommands: [List.self, Remove.self], defaultSubcommand: List.self)
    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "ls")
        func run() async throws {
            let fm = FileManager.default
            let items = (try? fm.contentsOfDirectory(atPath: Env.commitsDir.path)) ?? []
            for f in items.filter({ $0.hasSuffix(".json") }).sorted() {
                let name = String(f.dropLast(5))
                let m = try Env.commitMeta(name)
                let attrs = try? fm.attributesOfItem(atPath: Env.commitPath(name).path)
                let mb = ((attrs?[.size] as? UInt64) ?? 0) / 1_048_576
                print("\(name)\t\(m.image)\t\(mb) MiB\t\(m.created.formatted(date: .abbreviated, time: .shortened))")
            }
        }
    }
    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "rm")
        @Argument var name: String
        func run() async throws {
            try? FileManager.default.removeItem(at: Env.commitPath(name))
            try? FileManager.default.removeItem(at: Env.commitsDir.appending(path: "\(name).json"))
        }
    }
}

/// Measure boot, exec latency, and teardown. This is the number that decides
/// whether a warm pool is needed and how big.
struct Bench: AsyncParsableCommand {
    @OptionGroup var opts: CommonOptions
    @Option(name: .long, help: "Number of execs to time inside the booted VM") var execs: Int = 20

    func run() async throws {
        let log = Env.makeLogger(verbose: opts.verbose)
        let total = Clock()
        var mgr = try await Env.manager(logger: log, extraKernelArgs: opts.kernelArg, network: opts.network, kernelOverride: opts.kernel)
        let id = "bench-\(UUID().uuidString.prefix(8).lowercased())"

        let tCreate = Clock()
        let (container, _) = try await opts.makeContainer(&mgr, id: id)
        defer { try? mgr.delete(id) }
        let msRootfs = tCreate.ms

        let tBoot = Clock()
        try await container.create()
        try await container.start()
        let msBoot = tBoot.ms

        var lat: [Double] = []
        for i in 0..<execs {
            let t = Clock()
            let out = BufferWriter()
            let p = try await container.exec("e\(i)") { c in
                c.arguments = ["/bin/true"]
                c.stdout = out
            }
            try await p.start()
            _ = try await p.wait()
            try await p.delete()
            lat.append(t.ms)
        }

        let tStop = Clock()
        try await container.stop()
        let msStop = tStop.ms

        lat.sort()
        func pct(_ q: Double) -> Int { Int(lat[min(lat.count - 1, Int(Double(lat.count) * q))]) }
        print("rootfs prepare : \(Int(msRootfs)) ms")
        print("boot to init   : \(Int(msBoot)) ms")
        print("exec p50/p90/max: \(pct(0.5)) / \(pct(0.9)) / \(Int(lat.last ?? 0)) ms  (n=\(execs))")
        print("stop           : \(Int(msStop)) ms")
        print("total          : \(Int(total.ms)) ms")
    }
}
