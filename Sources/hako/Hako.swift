import ArgumentParser
import Containerization
import ContainerizationOCI
import Foundation
import Logging

@main
struct Hako: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hako",
        abstract: "microVM runtime for AI workloads on macOS",
        subcommands: [Setup.self, Run.self, Bench.self, Pull.self]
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
}

/// One-time host setup: kernel, guest init, a base image.
struct Setup: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Download the kernel and cache the base images")
    @Flag(name: .long) var force = false

    func run() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Env.kernelPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        if force || !fm.fileExists(atPath: Env.kernelPath.path) {
            print("Downloading kernel (Kata Containers 3.17.0, arm64)...")
            let tmp = fm.temporaryDirectory.appending(path: "hako-kata-\(UUID().uuidString)")
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tmp) }
            let tarball = tmp.appending(path: "kata.tar.xz")
            let (dl, _) = try await URLSession.shared.download(from: URL(string: Env.kernelURL)!)
            try fm.moveItem(at: dl, to: tarball)
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            tar.arguments = ["-xf", tarball.path, "-C", tmp.path, "./opt/kata/share/kata-containers/"]
            try tar.run(); tar.waitUntilExit()
            guard tar.terminationStatus == 0 else { throw ValidationError("tar failed extracting kernel") }
            // vmlinux.container is a symlink inside the tarball; read through it.
            let src = tmp.appending(path: Env.kernelMemberPath)
            let bytes = try Data(contentsOf: src)
            guard bytes.count > 1_000_000 else { throw ValidationError("kernel extract looks wrong (\(bytes.count) bytes)") }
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
    @Argument(parsing: .captureForPassthrough) var command: [String] = ["/bin/sh", "-c", "uname -a"]

    func run() async throws {
        let log = Env.makeLogger(verbose: opts.verbose)
        var mgr = try await Env.manager(logger: log, extraKernelArgs: opts.kernelArg, network: opts.network)
        let id = "hako-\(UUID().uuidString.prefix(8).lowercased())"

        let container = try await mgr.create(
            id, reference: Env.normalize(opts.image),
            rootfsSizeInBytes: opts.fsSize.mib(), networking: opts.network
        ) { cfg in
            cfg.cpus = opts.cpus
            cfg.memoryInBytes = opts.memory.mib()
            cfg.process.arguments = ["/bin/sh", "-c", "exec sleep infinity"]
            if opts.network { cfg.dns = DNS(nameservers: ["1.1.1.1", "8.8.8.8"]) }
            for m in opts.mount {
                let p = m.split(separator: ":")
                guard p.count == 2 else { throw ValidationError("mount must be host:guest") }
                cfg.mounts.append(.share(source: String(p[0]), destination: String(p[1])))
            }
        }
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
        if status.exitCode != 0 { throw ExitCode(status.exitCode) }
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
        var mgr = try await Env.manager(logger: log, extraKernelArgs: opts.kernelArg, network: opts.network)
        let id = "bench-\(UUID().uuidString.prefix(8).lowercased())"

        let tCreate = Clock()
        let container = try await mgr.create(
            id, reference: Env.normalize(opts.image),
            rootfsSizeInBytes: opts.fsSize.mib(), networking: opts.network
        ) { cfg in
            cfg.cpus = opts.cpus
            cfg.memoryInBytes = opts.memory.mib()
            cfg.process.arguments = ["/bin/sh", "-c", "exec sleep infinity"]
        }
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
