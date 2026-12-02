import Darwin
import Foundation

/// An error whose text is meant for the person or agent that made the request.
public struct HakoError: Error, CustomStringConvertible, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

public enum ImageRef {
    /// Docker-style short names → fully qualified references.
    /// `python:3.12-alpine` → `docker.io/library/python:3.12-alpine`,
    /// `las7/foo` → `docker.io/las7/foo:latest`.
    public static func normalize(_ ref: String) -> String {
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

public enum CommitName {
    /// Commit names are a single path segment: letters, digits, dot, dash, underscore.
    public static func validate(_ name: String) throws {
        let ok = !name.isEmpty && name.count <= 64 && !name.hasPrefix(".") && !name.hasPrefix("-")
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") }
        guard ok else { throw HakoError("invalid commit name '\(name)': use [A-Za-z0-9._-], max 64 chars, no leading dot or dash") }
    }
}

/// One `--mount host:guest[:ro|rw]` share.
public struct MountSpec: Equatable, Sendable, Codable {
    public var host: String
    public var guest: String
    public var readOnly: Bool

    public init(host: String, guest: String, readOnly: Bool = false) {
        self.host = host; self.guest = guest; self.readOnly = readOnly
    }

    /// Parses `host:guest`, `host:guest:ro` or `host:guest:rw`. The host side may be
    /// relative or start with `~`; it is made absolute but not checked on disk.
    public static func parse(_ text: String, cwd: String = FileManager.default.currentDirectoryPath, home: String = NSHomeDirectory()) throws -> MountSpec {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 || parts.count == 3 else {
            throw HakoError("mount '\(text)' must be host:guest or host:guest:ro")
        }
        var readOnly = false
        if parts.count == 3 {
            switch parts[2] {
            case "ro": readOnly = true
            case "rw": readOnly = false
            default: throw HakoError("mount '\(text)': mode must be ro or rw, not '\(parts[2])'")
            }
        }
        var host = parts[0]
        let guest = parts[1]
        guard !host.isEmpty else { throw HakoError("mount '\(text)': host path is empty") }
        if host == "~" { host = home } else if host.hasPrefix("~/") { host = home + String(host.dropFirst(1)) }
        if !host.hasPrefix("/") { host = cwd + "/" + host }
        host = URL(fileURLWithPath: host).standardizedFileURL.path
        guard guest.hasPrefix("/"), guest != "/" else {
            throw HakoError("mount '\(text)': guest path must be absolute and not /")
        }
        guard !guest.split(separator: "/").contains("..") else {
            throw HakoError("mount '\(text)': guest path must not contain ..")
        }
        return MountSpec(host: host, guest: guest, readOnly: readOnly)
    }

    /// Checks the host side exists and is a directory.
    public func validateOnDisk() throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: host, isDirectory: &isDir) else {
            throw HakoError("mount source \(host) does not exist")
        }
        guard isDir.boolValue else { throw HakoError("mount source \(host) is not a directory") }
    }

    public var cliText: String { "\(host):\(guest)\(readOnly ? ":ro" : "")" }
}

public enum HostPath {
    /// Where `path` really leads: every symlink followed the way the kernel
    /// follows them, component by component. Unlike `realpath`, a path whose
    /// tail does not exist yet still resolves, because a link to a missing file
    /// is exactly what a later write would create. Returns nil for a link loop.
    public static func resolve(_ path: String, cwd: String = FileManager.default.currentDirectoryPath) -> String? {
        var pending = ((path.hasPrefix("/") ? path : cwd + "/" + path).split(separator: "/").map(String.init))[...]
        var resolved: [String] = []
        var hops = 0
        while let c = pending.popFirst() {
            if c == "." { continue }
            if c == ".." { _ = resolved.popLast(); continue }
            let next = "/" + (resolved + [c]).joined(separator: "/")
            var st = stat()
            if lstat(next, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                hops += 1
                guard hops <= 64, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: next) else { return nil }
                if target.hasPrefix("/") { resolved = [] }
                pending = (target.split(separator: "/").map(String.init) + Array(pending))[...]
                continue
            }
            // A real entry, or one that does not exist: nothing below a missing entry can be a link.
            resolved.append(c)
        }
        return "/" + resolved.joined(separator: "/")
    }

    /// `resolve`, falling back to the path itself for a link loop.
    public static func resolved(_ path: String) -> String { resolve(path) ?? path }

    /// True when `path` is `root` or lies under it. Both are compared after resolving symlinks.
    public static func isInside(_ path: String, root: String) -> Bool {
        let p = resolved(path), r = resolved(root)
        return p == r || r == "/" || p.hasPrefix(r + "/")
    }

    /// Why sharing this directory writable hands the guest far more than a project:
    /// it is `/`, the home directory, or a directory that contains the home directory.
    public static func broadShareReason(_ path: String, home: String = NSHomeDirectory()) -> String? {
        let p = resolved(path), h = resolved(home)
        if p == "/" { return "it is the root of the host filesystem" }
        if p == h { return "it is your home directory (shell startup files, SSH keys, cloud credentials)" }
        if h.hasPrefix(p + "/") { return "it contains your home directory" }
        return nil
    }
}
