import ArgumentParser
import Containerization
import ContainerizationOCI
import Foundation
import Logging

@main
struct MVM: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mvm",
        abstract: "microVM runtime for AI workloads on macOS",
        subcommands: [Run.self, Bench.self, Pull.self]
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
}

/// Pull an image into the local store so later boots are offline.
struct Pull: AsyncParsableCommand {
    @Argument var reference: String = "ghcr.io/linuxcontainers/alpine:3.20"
    func run() async throws {
        let store = try ImageStore(path: Env.store)
        let c = Clock()
        _ = try await store.get(reference: reference, pull: true)
        print("pulled \(reference) in \(Int(c.ms)) ms")
    }
}

/// Boot a fresh VM, exec one command, stream output, tear down.
struct Run: AsyncParsableCommand {
    @OptionGroup var opts: CommonOptions
    @Option(name: .long) var cwd: String = "/"
    @Argument(parsing: .captureForPassthrough) var command: [String] = ["/bin/sh", "-c", "uname -a"]

    func run() async throws {
        let log = Env.makeLogger(verbose: opts.verbose)
        var mgr = try await Env.manager(logger: log, extraKernelArgs: opts.kernelArg)
        let id = "mvm-\(UUID().uuidString.prefix(8).lowercased())"

        let container = try await mgr.create(
            id, reference: opts.image,
            rootfsSizeInBytes: opts.fsSize.mib(), networking: false
        ) { cfg in
            cfg.cpus = opts.cpus
            cfg.memoryInBytes = opts.memory.mib()
            cfg.process.arguments = ["/bin/sh", "-c", "exec sleep infinity"]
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
        var mgr = try await Env.manager(logger: log, extraKernelArgs: opts.kernelArg)
        let id = "bench-\(UUID().uuidString.prefix(8).lowercased())"

        let tCreate = Clock()
        let container = try await mgr.create(
            id, reference: opts.image,
            rootfsSizeInBytes: opts.fsSize.mib(), networking: false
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
