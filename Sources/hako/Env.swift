import Containerization
import ContainerizationError
import ContainerizationOCI
import Darwin
import Foundation
import HakoCore
import Logging

/// Where hako keeps everything on the host, and how it reaches Apple's framework.
enum Env {
    static let version = "0.4.0"

    /// Data directory. `HAKO_HOME` moves it, for tests and for a second store.
    static let root: URL = {
        if let h = ProcessInfo.processInfo.environment["HAKO_HOME"], !h.isEmpty {
            return URL(fileURLWithPath: h).standardizedFileURL
        }
        return URL(fileURLWithPath: NSHomeDirectory()).appending(path: ".hako")
    }()
    static let store = root.appending(path: "store")
    static let containersDir = store.appending(path: "containers")
    static let kernelPath = root.appending(path: "kernel/vmlinux-arm64")
    static let snapshotsDir = root.appending(path: "snapshots")
    static let legacyRootfsDir = root.appending(path: "rootfs")
    static let commitsDir = root.appending(path: "commits")
    static let runDir = root.appending(path: "run")
    /// Copies of what the share guard replaced, one directory per run.
    static let quarantineDir = root.appending(path: "quarantine")
    /// Which writable shares running sandboxes use, and what to put back after them.
    static let sharesDir = runDir.appending(path: "shares")

    /// Prebuilt guest init published by Apple for this framework version.
    static let initImage = "ghcr.io/apple/containerization/vminit:0.58.0"
    /// The image every entry point uses when none is named. `hako setup` caches it.
    static let defaultImage = "docker.io/library/alpine:3.20"

    /// Guest kernel built from Apple's Containerization kernel config. Virtio-only, fast boot.
    static let kernelURL = "https://github.com/las7/HakoVM/releases/download/kernel-6.12/vmlinux-arm64"
    static let kernelSHA256 = "7271c65721f31bb8f1c6effb39c464d05bfa0051266cadfef00208449d5d21bb"

    static func makeLogger(verbose: Bool) -> Logger {
        var log = Logger(label: "hako")
        log.logLevel = verbose ? .debug : .warning
        return log
    }

    static func imageStore() throws -> ImageStore { try ImageStore(path: store) }

    /// Builds a ContainerManager. The guest has no network device unless `network` is set.
    static func manager(logger: Logger, extraKernelArgs: [String] = [], network: Bool = false, kernelOverride: String? = nil) async throws -> ContainerManager {
        let kpath = kernelOverride.map { URL(fileURLWithPath: $0) } ?? kernelPath
        guard FileManager.default.fileExists(atPath: kpath.path) else {
            throw HakoError("no kernel at \(kpath.path). Run `hako setup` first.")
        }
        var kernel = Kernel(path: kpath, platform: .linuxArm)
        kernel.commandLine.kernelArgs.append(contentsOf: extraKernelArgs)
        let net: Network? = network ? try VmnetNetwork() : nil
        return try await ContainerManager(
            kernel: kernel,
            initfsReference: initImage,
            imageStore: try imageStore(),
            network: net,
            logger: logger
        )
    }

    /// Looks an image up in the local store, pulling it only when `pull` allows.
    static func image(_ ref: String, pull: Bool, store: ImageStore) async throws -> Containerization.Image {
        do {
            return try await store.get(reference: ref, pull: pull)
        } catch let e as ContainerizationError where e.code == .notFound && !pull {
            throw HakoError("image \(ref) is not in the local store. Fetch it first with `hako pull \(ref)`.")
        }
    }

    /// The flattened ext4 of an image at one capacity, built once and shared.
    /// Apple's SnapshotManager takes a lock per image, so parallel first runs
    /// wait for one unpack and do not collide.
    static func snapshots(sizeInBytes: UInt64) throws -> SnapshotManager {
        try SnapshotManager(path: snapshotsDir.appending(path: "\(sizeInBytes / 1_048_576)"), capacityInBytes: sizeInBytes)
    }

    /// Remove per-run directories whose owning process is gone (crash, SIGKILL).
    static func reapStaleRuns() {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: containersDir.path)) ?? [] {
            let d = containersDir.appending(path: name)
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

    /// Copy-on-write clone. O(1) on APFS; falls back to a real copy elsewhere.
    static func clone(_ src: URL, to dst: URL) throws {
        try? FileManager.default.removeItem(at: dst)
        if clonefile(src.path, dst.path, 0) == 0 { return }
        try FileManager.default.copyItem(at: src, to: dst)
    }

    // MARK: Commits

    struct CommitMeta: Codable { var image: String; var sizeInBytes: UInt64; var created: Date }

    static func commitPath(_ name: String) throws -> URL {
        try CommitName.validate(name)
        return commitsDir.appending(path: "\(name).ext4")
    }

    static func commitExists(_ name: String) -> Bool {
        guard let p = try? commitPath(name) else { return false }
        return FileManager.default.fileExists(atPath: p.path)
    }

    static func commitMeta(_ name: String) throws -> CommitMeta {
        try CommitName.validate(name)
        let url = commitsDir.appending(path: "\(name).json")
        guard let d = try? Data(contentsOf: url) else { throw HakoError("no commit named \(name)") }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try dec.decode(CommitMeta.self, from: d)
    }

    static func commitNames() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: commitsDir.path)) ?? [])
            .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.map { String($0.dropLast(5)) }.sorted()
    }

    /// Saves a rootfs file as a named commit. The image appears under its name in
    /// one rename, so a run booting `--from NAME` at the same moment sees either
    /// the old commit or the new one, never half of one.
    static func saveCommit(_ name: String, rootfs: URL, image: String, sizeInBytes: UInt64, overwrite: Bool) throws {
        let dest = try commitPath(name)
        let fm = FileManager.default
        try fm.createDirectory(at: commitsDir, withIntermediateDirectories: true)
        if !overwrite && fm.fileExists(atPath: dest.path) {
            throw HakoError("a commit named \(name) already exists; pick another name")
        }
        let tmp = commitsDir.appending(path: ".\(name).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tmp) }
        try clone(rootfs, to: tmp)
        // The check above is only for a friendly early error: two saves can pass it at
        // once, so without overwrite the rename itself refuses an existing name.
        guard renamex_np(tmp.path, dest.path, overwrite ? 0 : UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw HakoError("a commit named \(name) already exists; pick another name") }
            throw HakoError("could not save commit \(name): \(String(cString: strerror(errno)))")
        }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try enc.encode(CommitMeta(image: image, sizeInBytes: sizeInBytes, created: Date()))
            .write(to: commitsDir.appending(path: "\(name).json"), options: .atomic)
    }

    static func removeCommit(_ name: String) throws {
        let path = try commitPath(name)
        guard FileManager.default.fileExists(atPath: path.path) else { throw HakoError("no commit named \(name)") }
        try FileManager.default.removeItem(at: path)
        try? FileManager.default.removeItem(at: commitsDir.appending(path: "\(name).json"))
    }
}

struct Clock {
    let start = ContinuousClock.now
    var ms: Double {
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }
}

let traceEnabled = ProcessInfo.processInfo.environment["HAKO_TRACE"] != nil
let traceClock = Clock()
func trace(_ msg: @autoclosure () -> String) {
    guard traceEnabled else { return }
    FileHandle.standardError.write(Data("[hako +\(Int(traceClock.ms))ms] \(msg())\n".utf8))
}

func warn(_ msg: String) {
    FileHandle.standardError.write(Data("hako: \(msg)\n".utf8))
}
