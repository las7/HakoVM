import ArgumentParser
import Containerization
import ContainerizationOCI
import CryptoKit
import Darwin
import Foundation
import Logging

/// Where hako keeps everything on the host.
enum Env {
    static let root = URL(fileURLWithPath: NSHomeDirectory()).appending(path: ".hako")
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
    static func manager(logger: Logger, extraKernelArgs: [String] = [], network: Bool = false, kernelOverride: String? = nil) async throws -> ContainerManager {
        let kpath = kernelOverride.map { URL(fileURLWithPath: $0) } ?? kernelPath
        guard FileManager.default.fileExists(atPath: kpath.path) else {
            throw ValidationError("no kernel at \(kpath.path). Run `hako setup` first.")
        }
        var kernel = Kernel(path: kpath, platform: .linuxArm)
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

    /// Linux 6.12 built from Apple's Containerization kernel config. Virtio-only, fast boot.
    static let kernelURL = "https://github.com/las7/HakoVM/releases/download/kernel-6.12/vmlinux-arm64"
    static let kernelSHA256 = "7271c65721f31bb8f1c6effb39c464d05bfa0051266cadfef00208449d5d21bb"

    static let rootfsDir = root.appending(path: "rootfs")
    static let commitsDir = root.appending(path: "commits")

    /// A flattened ext4 of the image, built once per (digest, size) and reused
    /// for every run via APFS clone.
    static func baseRootfs(for image: Containerization.Image, sizeInBytes: UInt64) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: rootfsDir, withIntermediateDirectories: true)
        let key = image.digest.replacingOccurrences(of: "sha256:", with: "").prefix(16)
        let dest = rootfsDir.appending(path: "\(key)-\(sizeInBytes / 1_048_576).ext4")
        if fm.fileExists(atPath: dest.path) { return dest }
        let tmp = rootfsDir.appending(path: ".tmp-\(UUID().uuidString).ext4")
        _ = try await EXT4Unpacker(capacityInBytes: sizeInBytes).unpack(image, for: .current, at: tmp)
        try fm.moveItem(at: tmp, to: dest)
        return dest
    }

    /// Remove per-run directories whose owning process is gone (crash, SIGKILL).
    static func reapStaleRuns() {
        let fm = FileManager.default
        let dir = store.appending(path: "containers")
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
            let d = dir.appending(path: name)
            let pidFile = d.appending(path: "pid")
            guard let txt = try? String(contentsOf: pidFile, encoding: .utf8), let pid = pid_t(txt.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                // No pid file: older layout or mid-creation. Reap if older than 10 minutes.
                if let m = (try? fm.attributesOfItem(atPath: d.path))?[.modificationDate] as? Date, Date().timeIntervalSince(m) > 600 {
                    try? fm.removeItem(at: d)
                }
                continue
            }
            if pid != getpid() && kill(pid, 0) != 0 && errno == ESRCH { try? fm.removeItem(at: d) }
        }
    }

    /// Symlinks inside a shared directory that resolve outside it are removed.
    /// The host would otherwise follow them when it reads the agent's output.
    /// Returns the paths removed.
    static func quarantineEscapingSymlinks(shareRoot: String) -> [String] {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: shareRoot).resolvingSymlinksInPath().path
        guard let e = fm.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.producesRelativePathURLs]) else { return [] }
        var removed: [String] = []
        for case let url as URL in e {
            guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true else { continue }
            let target = URL(fileURLWithPath: url.path).resolvingSymlinksInPath().path
            if !(target == root || target.hasPrefix(root + "/")) {
                try? fm.removeItem(at: url); removed.append(url.path)
            }
        }
        return removed
    }

    /// Copy-on-write clone. O(1) on APFS; falls back to a real copy elsewhere.
    static func clone(_ src: URL, to dst: URL) throws {
        try? FileManager.default.removeItem(at: dst)
        if clonefile(src.path, dst.path, 0) == 0 { return }
        try FileManager.default.copyItem(at: src, to: dst)
    }

    struct CommitMeta: Codable { var image: String; var sizeInBytes: UInt64; var created: Date }

    /// Commit names are a single path segment: letters, digits, dot, dash, underscore.
    static func validateCommitName(_ name: String) throws {
        let ok = !name.isEmpty && name.count <= 64 && !name.hasPrefix(".") && !name.hasPrefix("-")
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") }
        guard ok else { throw ValidationError("invalid commit name '\(name)': use [A-Za-z0-9._-], max 64 chars") }
    }
    static func commitPath(_ name: String) throws -> URL {
        try validateCommitName(name)
        return commitsDir.appending(path: "\(name).ext4")
    }
    static func commitMeta(_ name: String) throws -> CommitMeta {
        try validateCommitName(name)
        let url = commitsDir.appending(path: "\(name).json")
        guard let d = try? Data(contentsOf: url) else { throw ValidationError("no commit named \(name)") }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try dec.decode(CommitMeta.self, from: d)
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
