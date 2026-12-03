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
        try writeCommitMeta(name, CommitMeta(image: image, sizeInBytes: sizeInBytes, created: Date()))
    }

    static func writeCommitMeta(_ name: String, _ meta: CommitMeta) throws {
        try CommitName.validate(name)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try enc.encode(meta).write(to: commitsDir.appending(path: "\(name).json"), options: .atomic)
    }

    /// Grows a commit's disk in place. The new image replaces the old one in one
    /// rename, like `saveCommit`.
    static func resizeCommit(_ name: String, toMiB mib: UInt64) throws -> (fromMiB: UInt64, toMiB: UInt64) {
        var meta = try commitMeta(name)
        let path = try commitPath(name)
        let current = (try FileManager.default.attributesOfItem(atPath: path.path)[.size] as? UInt64) ?? meta.sizeInBytes
        let bytes = mib * 1_048_576
        guard bytes > current else { throw HakoError("\(name) is already \(current / 1_048_576) MiB; resize only grows") }
        let tools = try requireE2fsTools()
        let tmp = commitsDir.appending(path: ".\(name).\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try clone(path, to: tmp)
        try grow(tmp, to: bytes, with: tools)
        guard rename(tmp.path, path.path) == 0 else { throw HakoError("could not replace \(path.path): \(String(cString: strerror(errno)))") }
        meta.sizeInBytes = bytes
        try writeCommitMeta(name, meta)
        return (current / 1_048_576, mib)
    }

    // MARK: Growing disks

    /// e2fsprogs from Homebrew. The guest cannot grow hako disks: the framework's
    /// formatter sets sparse_super2, which the kernel will not resize online.
    struct E2fsTools { var e2fsck: String; var resize2fs: String }

    /// Homebrew installs e2fsprogs keg-only, so its sbin is searched after PATH.
    static let e2fsKegDirs = ["/opt/homebrew/opt/e2fsprogs/sbin", "/usr/local/opt/e2fsprogs/sbin"]

    static func e2fsTools() -> E2fsTools? {
        let path = ProcessInfo.processInfo.environment["PATH", default: ""].split(separator: ":").map(String.init)
        for dir in path + e2fsKegDirs {
            let t = E2fsTools(e2fsck: "\(dir)/e2fsck", resize2fs: "\(dir)/resize2fs")
            if FileManager.default.isExecutableFile(atPath: t.e2fsck) && FileManager.default.isExecutableFile(atPath: t.resize2fs) { return t }
        }
        return nil
    }

    static func requireE2fsTools() throws -> E2fsTools {
        guard let t = e2fsTools() else { throw HakoError("growing a disk needs e2fsprogs. Run `hako setup` or `brew install e2fsprogs`") }
        return t
    }

    static func linkedLibraries(_ exe: String) throws -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/otool")
        p.arguments = ["-L", exe]
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw HakoError("growing a disk needs otool from the Xcode Command Line Tools: xcode-select --install") }
        return E2fsSandbox.linkedLibraries(otoolOutput: text)
    }

    private static func realPath(_ p: String) throws -> String {
        guard let r = Darwin.realpath(p, nil) else { throw HakoError("cannot resolve \(p): \(String(cString: strerror(errno)))") }
        defer { free(r) }
        return String(cString: r)
    }

    /// Extends an unmounted ext4 image file to `size` bytes and grows its filesystem
    /// to fill it. Each tool runs under `E2fsSandbox.profile` and is killed after
    /// `deadline` seconds: the image was written by a guest.
    static func grow(_ disk: URL, to size: UInt64, with tools: E2fsTools, deadline: Double = 600) throws {
        let h = try FileHandle(forWritingTo: disk)
        try h.truncate(atOffset: size)
        try h.close()
        let image = try realPath(disk.path)
        // e2fsck exits 1 when it fixed something; resize2fs requires a fresh check.
        for (tool, args, okCodes) in [(tools.e2fsck, ["-fy", image], [0, 1]), (tools.resize2fs, [image], [0])] {
            let exe = try realPath(tool)
            let name = URL(fileURLWithPath: exe).lastPathComponent
            let profile = try E2fsSandbox.profile(tool: exe, libraries: try linkedLibraries(exe).compactMap { try? realPath($0) }, image: image)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            p.arguments = ["-p", profile, exe] + args
            let pipe = Pipe()
            p.standardOutput = pipe; p.standardError = pipe
            try p.run()
            let timer = DispatchSource.makeTimerSource(queue: .global())
            timer.schedule(deadline: .now() + deadline)
            timer.setEventHandler { kill(p.processIdentifier, SIGKILL) }
            timer.resume()
            let output = CappedBuffer(limit: E2fsSandbox.outputLimit)
            while let d = try? pipe.fileHandleForReading.read(upToCount: 65536), !d.isEmpty { output.append(d) }
            p.waitUntilExit()
            timer.cancel()
            if p.terminationReason == .uncaughtSignal {
                throw HakoError("\(name) was killed (signal \(p.terminationStatus)) after at most \(Int(deadline)) s")
            }
            guard okCodes.contains(Int(p.terminationStatus)) else {
                throw HakoError("\(name) failed (exit \(p.terminationStatus)): \(E2fsSandbox.printable(output))")
            }
        }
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
