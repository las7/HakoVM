import Containerization
import ContainerizationOCI
import Foundation
import Logging

/// Where mvm keeps everything on the host.
enum Env {
    static let root = URL(fileURLWithPath: NSHomeDirectory()).appending(path: "microvm")
    static let store = root.appending(path: "store")
    static let kernelPath = root.appending(path: "kernel/vmlinux-arm64")
    /// Prebuilt guest init published by Apple for this framework version.
    static let initImage = "ghcr.io/apple/containerization/vminit:0.44.0"

    static func makeLogger(verbose: Bool) -> Logger {
        var log = Logger(label: "mvm")
        log.logLevel = verbose ? .debug : .warning
        return log
    }

    /// Builds a ContainerManager. Networking is deliberately off in v0:
    /// no vmnet, no extra entitlement, guest has no NIC.
    static func manager(logger: Logger, extraKernelArgs: [String] = []) async throws -> ContainerManager {
        var kernel = Kernel(path: kernelPath, platform: .linuxArm)
        kernel.commandLine.kernelArgs.append(contentsOf: extraKernelArgs)
        let imageStore = try ImageStore(path: store)
        return try await ContainerManager(
            kernel: kernel,
            initfsReference: initImage,
            imageStore: imageStore,
            network: nil,
            logger: logger
        )
    }
}

/// Collects process output in memory.
final class BufferWriter: Writer, @unchecked Sendable {
    private let lock = NSLock()
    private var buf = Data()
    var data: Data { lock.withLock { buf } }
    func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        lock.withLock { buf.append(data) }
    }
    func close() throws {}
}

/// Streams process output straight to a host file handle.
final class HandleWriter: Writer, @unchecked Sendable {
    private let handle: FileHandle
    init(_ handle: FileHandle) { self.handle = handle }
    func write(_ data: Data) throws { handle.write(data) }
    func close() throws {}
}

struct Clock {
    let start = ContinuousClock.now
    var ms: Double {
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }
}
