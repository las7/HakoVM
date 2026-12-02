import Darwin
import Foundation

/// Host-side protection for a directory shared writable with a guest.
///
/// Some files in a project are not data: host tools run or obey them without
/// being asked. `git status` runs whatever `.git/config` names as its file
/// monitor, any git command runs `.git/hooks`, and editors and agents load
/// their settings from the project. A guest that can write those files can
/// make the host run code after the VM is gone.
///
/// The guard records those paths before the VM starts and puts them back after
/// it stops. It runs on the host and needs nothing from the guest. It does not
/// cover the time the VM is running: a host tool that reads a protected file
/// during the run sees what the guest wrote. Share the directory read-only
/// when that matters.
public enum ShareGuard {
    public indirect enum Node: Equatable, Sendable {
        case absent
        case file(Data, mode: UInt16)
        case symlink(String)
        case dir([String: Node])
        case other
    }

    public struct Snapshot: Sendable {
        public let root: String
        public let entries: [String: Node]
    }

    /// Paths, relative to the share root, that host tools act on by themselves.
    public static let defaultProtected: [String] = [
        ".git/config", ".git/config.worktree", ".git/commondir", ".git/hooks",
        ".claude/settings.json", ".claude/settings.local.json", ".mcp.json",
        ".vscode/settings.json", ".vscode/tasks.json", ".cursor/mcp.json",
    ]

    private static let maxEntries = 5_000
    private static let maxFileBytes = 8 << 20

    public static func snapshot(root: String, extra: [String] = []) throws -> Snapshot {
        let root = HostPath.resolved(root)
        var paths = Set(defaultProtected)
        for e in extra {
            let rel = e.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
            guard !rel.isEmpty, !rel.split(separator: "/").contains("..") else {
                throw HakoError("--protect '\(e)' must be a path inside the shared directory")
            }
            paths.insert(rel)
        }
        // A `.git` that is a file points at the real git directory; guard the pointer.
        var st = stat()
        if lstat(root + "/.git", &st) == 0, (st.st_mode & S_IFMT) != S_IFDIR { paths.insert(".git") }
        // Submodules keep their own config and hooks under .git/modules.
        for sub in submoduleDirs(root + "/.git/modules", rel: ".git/modules", depth: 0) {
            paths.insert(sub + "/config"); paths.insert(sub + "/hooks")
        }
        var budget = maxEntries
        var entries: [String: Node] = [:]
        // A protected path may run through a link the user made (a dotfiles
        // manager linking `.claude`, shared hooks linked into `.git`). Record
        // the link itself, and protect what it leads to when that is inside
        // the share, because the guest can write there directly.
        var queue = Array(paths), seen = Set<String>()
        while let rel = queue.popLast() {
            guard seen.insert(rel).inserted, seen.count <= 256 else { continue }
            let comps = rel.split(separator: "/").map(String.init)
            var prefix = "", linkAt: Int? = nil
            for (i, c) in comps.enumerated() {
                prefix += (prefix.isEmpty ? "" : "/") + c
                var ls = stat()
                guard lstat(root + "/" + prefix, &ls) == 0 else { break }
                if (ls.st_mode & S_IFMT) == S_IFLNK { linkAt = i; break }
            }
            guard let i = linkAt else {
                entries[rel] = try read(root + "/" + rel, &budget)
                continue
            }
            entries[prefix] = try read(root + "/" + prefix, &budget)
            if let target = HostPath.resolve(root + "/" + prefix), HostPath.isInside(target, root: root) {
                let base = target == root ? [] : [String(target.dropFirst(root.count + 1))]
                let inside = (base + comps[(i + 1)...]).joined(separator: "/")
                if !inside.isEmpty { queue.append(inside) }
            }
        }
        return Snapshot(root: root, entries: entries)
    }

    private static func submoduleDirs(_ path: String, rel: String, depth: Int) -> [String] {
        guard depth < 4, let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return [] }
        var out: [String] = []
        for n in names {
            let p = path + "/" + n
            var st = stat()
            guard lstat(p, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            if FileManager.default.fileExists(atPath: p + "/HEAD") { out.append(rel + "/" + n) }
            out += submoduleDirs(p + "/modules", rel: rel + "/" + n + "/modules", depth: depth + 1)
        }
        return out
    }

    static func read(_ path: String, _ budget: inout Int) throws -> Node {
        var st = stat()
        guard lstat(path, &st) == 0 else { return .absent }
        budget -= 1
        guard budget > 0 else { throw HakoError("protected paths hold more than \(maxEntries) entries; pass --no-protect or protect less") }
        switch st.st_mode & S_IFMT {
        case S_IFLNK:
            return .symlink((try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? "")
        case S_IFREG:
            guard st.st_size <= maxFileBytes else { throw HakoError("protected file \(path) is larger than \(maxFileBytes >> 20) MiB; pass --no-protect") }
            return .file((try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data(), mode: UInt16(st.st_mode & 0o7777))
        case S_IFDIR:
            var children: [String: Node] = [:]
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
                children[name] = try read(path + "/" + name, &budget)
            }
            return .dir(children)
        default:
            return .other
        }
    }

    /// Puts every protected path back the way the snapshot recorded it and
    /// returns one line per path it changed. An edit to `.git/config` that only
    /// touches branch tracking, commit identity or what `git init` writes is kept.
    ///
    /// Call it only after the VM has stopped: it works on paths, and a running
    /// guest could swap a directory for a link between the check and the write.
    /// With `keepIn`, whatever was found in place of a protected path is copied
    /// there first, so nothing is lost if the change came from the host side.
    public static func restore(_ snap: Snapshot, keepIn: String? = nil) -> [String] {
        var report: [String] = []
        for rel in snap.entries.keys.sorted() {
            guard let before = snap.entries[rel] else { continue }
            let path = snap.root + "/" + rel
            var budget = maxEntries * 4
            let after = (try? read(path, &budget)) ?? .other
            if after == before { continue }
            var line: String
            if rel.hasPrefix(".git/"), rel.hasSuffix("/config"), let why = gitConfigVerdict(before: before, after: after) {
                if why.isEmpty { continue }                       // harmless edit, keep it
                line = "\(rel): restored (guest set \(why.joined(separator: ", ")))"
            } else {
                line = "\(rel): \(describe(before: before, after: after))"
            }
            if let keepIn { keep(after, at: rel, under: keepIn) }
            put(before, at: rel, root: snap.root)
            report.append(line)
        }
        return report
    }

    /// Copies `node` to `dir/rel` in an inert form: no execute bits, and links
    /// stored as a text file naming their target.
    private static func keep(_ node: Node, at rel: String, under dir: String) {
        let dest = dir + "/" + rel
        try? FileManager.default.createDirectory(atPath: (dest as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        func copy(_ n: Node, _ path: String) {
            switch n {
            case .absent, .other: break
            case .symlink(let target): try? Data((target + "\n").utf8).write(to: URL(fileURLWithPath: path + ".link"))
            case .file(let data, _):
                FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600])
            case .dir(let children):
                try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                for (name, child) in children { copy(child, path + "/" + name) }
            }
        }
        copy(node, dest)
    }

    /// nil when the change is not a plain text edit of a config file; otherwise
    /// the blocked keys (empty when the edit is acceptable).
    private static func gitConfigVerdict(before: Node, after: Node) -> [String]? {
        guard case .file(let newData, _) = after else { return nil }
        let oldText: String
        switch before {
        case .file(let d, _): oldText = String(decoding: d, as: UTF8.self)
        case .absent: oldText = ""
        default: return nil
        }
        guard let newText = String(data: newData, encoding: .utf8) else { return ["bytes that are not UTF-8"] }
        return GitConfig.blockedChanges(from: oldText, to: newText) ?? ["a config git may read differently than hako does"]
    }

    private static func describe(before: Node, after: Node) -> String {
        switch (before, after) {
        case (.absent, _): return "removed (created by the guest)"
        case (_, .absent): return "restored (deleted by the guest)"
        case (.dir(let b), .dir(let a)):
            let added = Set(a.keys).subtracting(b.keys).sorted()
            let changed = b.keys.filter { a[$0] != nil && a[$0] != b[$0] }.sorted()
            let gone = Set(b.keys).subtracting(a.keys).sorted()
            var parts: [String] = []
            if !added.isEmpty { parts.append("removed \(added.joined(separator: ", "))") }
            if !changed.isEmpty { parts.append("restored \(changed.joined(separator: ", "))") }
            if !gone.isEmpty { parts.append("put back \(gone.joined(separator: ", "))") }
            return parts.joined(separator: "; ")
        default: return "restored (changed by the guest)"
        }
    }

    /// Makes `root/rel` equal to `node`. Every parent is forced to be a real
    /// directory first, so a link the guest planted in the way is never followed.
    static func put(_ node: Node, at rel: String, root: String) {
        let fm = FileManager.default
        var dir = root
        let parts = rel.split(separator: "/").map(String.init)
        for comp in parts.dropLast() {
            dir += "/" + comp
            var st = stat()
            if lstat(dir, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFDIR { continue }
                try? fm.removeItem(atPath: dir)
            }
            if case .absent = node { return }                     // nothing to put back under a missing parent
            guard mkdir(dir, 0o755) == 0 else { return }
        }
        let path = root + "/" + rel
        try? fm.removeItem(atPath: path)                          // removes a link itself, never its target
        write(node, to: path)
    }

    private static func write(_ node: Node, to path: String) {
        switch node {
        case .absent, .other: break
        case .symlink(let target): try? FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
        case .file(let data, let mode):
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(mode))
            guard fd >= 0 else { return }
            data.withUnsafeBytes { buf in
                var off = 0
                while off < buf.count {
                    let n = Darwin.write(fd, buf.baseAddress! + off, buf.count - off)
                    if n <= 0 { break }
                    off += n
                }
            }
            fchmod(fd, mode_t(mode)); close(fd)
        case .dir(let children):
            guard mkdir(path, 0o755) == 0 else { return }
            for (name, child) in children { write(child, to: path + "/" + name) }
        }
    }
}

/// Removes symlinks in a shared directory that point outside it. The guest
/// resolves links in its own namespace, so they are harmless inside the VM, but
/// a host tool that later reads the directory would follow them to host files.
public enum SymlinkQuarantine {
    /// Walks `shareRoot` without following links and deletes every link whose
    /// target, fully resolved, is not inside the share. Returns the deleted paths.
    public static func sweep(shareRoot: String) -> [String] {
        let root = HostPath.resolved(shareRoot)
        var removed: [String] = []
        var stack = [root]
        while let dir = stack.popLast() {
            guard let d = opendir(dir) else { continue }
            defer { closedir(d) }
            while let ent = readdir(d) {
                let name = withUnsafePointer(to: &ent.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(ent.pointee.d_namlen) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                var type = Int32(ent.pointee.d_type)
                let path = dir + "/" + name
                if type == DT_UNKNOWN {
                    var st = stat()
                    guard lstat(path, &st) == 0 else { continue }
                    type = (st.st_mode & S_IFMT) == S_IFDIR ? DT_DIR : ((st.st_mode & S_IFMT) == S_IFLNK ? DT_LNK : DT_REG)
                }
                if type == DT_DIR {
                    stack.append(path)
                } else if type == DT_LNK {
                    // A loop resolves to nil and is removed too: nothing useful can be read through it.
                    let target = HostPath.resolve(path)
                    if target == nil || !(target! == root || target!.hasPrefix(root + "/")) {
                        if unlink(path) == 0 { removed.append(path) }
                    }
                }
            }
        }
        return removed.sorted()
    }
}
