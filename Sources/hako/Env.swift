import ArgumentParser
import Containerization
import ContainerizationOCI
import Foundation
import Logging

/// Where hako keeps everything on the host.
enum Env {
    static let root = URL(fileURLWithPath: NSHomeDirectory()).appending(path: "hako")
    static let store = root.appending(path: "store")
    static let kernelPath = root.appending(path: "kernel/vmlinux-arm64")
    /// Prebuilt guest init published by Apple for this framework version.
    static let initImage = "ghcr.io/apple/containerization/vminit:0.44.0"

    static func makeLogger(verbose: Bool) -> Logger {
        var log = Logger(label: "hako")
        log.logLevel = verbose ? .debug : .warning
        return log
    }

    /// Builds a ContainerManager. Networking is deliberately off in v0:
    /// no vmnet, no extra entitlement, guest has no NIC.
    static func manager(logger: Logger, extraKernelArgs: [String] = [], network: Bool = false) async throws -> ContainerManager {
        guard FileManager.default.fileExists(atPath: kernelPath.path) else {
            throw ValidationError("no kernel at \(kernelPath.path). Run `hako setup` first.")
        }
        var kernel = Kernel(path: kernelPath, platform: .linuxArm)
        kernel.commandLine.kernelArgs.append(contentsOf: extraKernelArgs)
        let imageStore = try ImageStore(path: store)
        // Networking is opt-in. When on, the guest gets a NAT interface via vmnet.
        let net: Network? = network ? try VmnetNetwork() : nil
        return try await ContainerManager(
            kernel: kernel,
            initfsReference: initImage,
            imageStore: imageStore,
            network: net,
            logger: logger
        )
    }

    static let kernelURL = "https://github.com/kata-containers/kata-containers/releases/download/3.17.0/kata-static-3.17.0-arm64.tar.xz"
    static let kernelMemberPath = "./opt/kata/share/kata-containers/vmlinux.container"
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

extension Env {
    /// Docker-style short names → fully qualified references.
    /// `python:3.12-alpine` → `docker.io/library/python:3.12-alpine`,
    /// `las7/foo` → `docker.io/las7/foo:latest`.
    static func normalize(_ ref: String) -> String {
        var r = ref
        let firstSeg = r.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? r
        let looksLikeHost = r.contains("/") && (firstSeg.contains(".") || firstSeg.contains(":") || firstSeg == "localhost")
        if !looksLikeHost {
            r = r.contains("/") ? "docker.io/\(r)" : "docker.io/library/\(r)"
        }
        // add :latest if no tag or digest after the last path segment
        let last = r.split(separator: "/").last.map(String.init) ?? r
        if !last.contains(":") && !last.contains("@") { r += ":latest" }
        return r
    }
}
