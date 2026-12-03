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
    public indirect enum Node: Equatable, Sendable, Codable {
        case absent
        case file(Data, mode: UInt16)
        case symlink(String)
        case dir([String: Node])
        case other
    }

    public struct Snapshot: Sendable, Codable {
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
    /// The most file content one read holds in memory: the whole snapshot, or one
    /// protected path after the run.
    private static let maxTotalBytes = 64 << 20

    struct Budget {
        var entries: Int
        var bytes: Int = ShareGuard.maxTotalBytes
    }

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
        var budget = Budget(entries: maxEntries)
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

    static func read(_ path: String, _ budget: inout Budget) throws -> Node {
        var st = stat()
        guard lstat(path, &st) == 0 else { return .absent }
        budget.entries -= 1
        guard budget.entries > 0 else { throw HakoError("protected paths hold more than \(maxEntries) entries; pass --no-protect or protect less") }
        switch st.st_mode & S_IFMT {
        case S_IFLNK:
            return .symlink((try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? "")
        case S_IFREG:
            guard st.st_size <= maxFileBytes else { throw HakoError("protected file \(path) is larger than \(maxFileBytes >> 20) MiB; pass --no-protect") }
            budget.bytes -= Int(st.st_size)
            guard budget.bytes >= 0 else { throw HakoError("protected paths hold more than \(maxTotalBytes >> 20) MiB; pass --no-protect or protect less") }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return .other }
            return .file(data, mode: UInt16(st.st_mode & 0o7777))
        case S_IFDIR:
            // A directory whose owner cannot list it would read as empty. Open it
            // up rather than miss what is inside; if that fails, it is not a match.
            _ = openUp(path)
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return .other }
            var children: [String: Node] = [:]
            for name in names {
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
            var budget = Budget(entries: maxEntries * 4)
            let after = (try? read(path, &budget)) ?? .other        // too big to judge is not a match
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
            var check = Budget(entries: maxEntries * 4)
            if (try? read(path, &check)) != before {
                line = "\(rel): COULD NOT BE PUT BACK (guest changed it: \(line.dropFirst(rel.count + 2))); check it before running git or tools here"
            }
            report.append(line)
        }
        return report
    }

    /// Copies `node` to `dir/rel` in an inert form: no execute bits, and links
    /// stored as a text file naming their target.
    static func keep(_ node: Node, at rel: String, under dir: String) {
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
        let oldBytes: [UInt8]
        switch before {
        case .file(let d, _): oldBytes = [UInt8](d)
        case .absent: oldBytes = []
        default: return nil
        }
        return GitConfig.blockedChanges(from: oldBytes, to: [UInt8](newData)) ?? ["a config git may read differently than hako does"]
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
        var dir = root
        let parts = rel.split(separator: "/").map(String.init)
        for comp in parts.dropLast() {
            dir += "/" + comp
            var st = stat()
            if lstat(dir, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFDIR { _ = openUp(dir); continue }
                forceRemove(dir)
            }
            if case .absent = node { return }                     // nothing to put back under a missing parent
            guard mkdir(dir, 0o755) == 0 else { return }
        }
        let path = root + "/" + rel
        forceRemove(path)
        write(node, to: path)
    }

    /// Gives a directory's owner full access when the guest took it away, and
    /// returns the mode it had, or nil when nothing changed. Never follows a link.
    static func openUp(_ path: String) -> mode_t? {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        let mode = st.st_mode & 0o7777
        guard mode & S_IRWXU != S_IRWXU else { return nil }
        return fchmodat(AT_FDCWD, path, mode | S_IRWXU, AT_SYMLINK_NOFOLLOW) == 0 ? mode : nil
    }

    /// Removes `path` and everything under it, whatever modes the guest left on
    /// the directories. Removes a link itself, never its target.
    static func forceRemove(_ path: String) {
        var st = stat()
        guard lstat(path, &st) == 0 else { return }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            _ = openUp(path)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] { forceRemove(path + "/" + name) }
            rmdir(path)
        } else {
            unlink(path)
        }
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
    ///
    /// With `changedSince`, a link whose inode last changed before that time is
    /// left alone: it was there before the guest could touch the share (a
    /// virtualenv's `python`, say), and nothing has changed it since. Creating,
    /// renaming, retargeting or re-timestamping a link all update its change
    /// time, which no program can set. This is trusted only on APFS and HFS+;
    /// elsewhere every outward link is removed.
    public static func sweep(shareRoot: String, changedSince: Date? = nil) -> [String] {
        ShareSweep.run(root: shareRoot, changedSince: changedSince).links
    }
}

/// The walk of a writable share after the VM has stopped: outward links (see
/// `SymlinkQuarantine`) and, with `gitControl`, git directories the guest made
/// or changed anywhere in the share.
///
/// git obeys the nearest git directory: a `.git` planted in any subdirectory, a
/// new submodule under `.git/modules`, or a worktree's own config is read by the
/// next git command run there, and its hooks run. In every directory that looks
/// like a git directory and that the share guard does not already cover, a
/// `config` or `config.worktree` changed during the run keeps only the keys
/// `GitConfig.isSafeInNewRepository` allows, and hooks written during the run
/// are removed. What is replaced is copied to `keepIn` first.
public enum ShareSweep {
    public struct GitControl: Sendable {
        /// Paths the share guard already covers; they and everything under them are skipped.
        public var skip: Set<String>
        public var keepIn: String
        public init(skip: Set<String>, keepIn: String) { self.skip = skip; self.keepIn = keepIn }
        func covers(_ path: String) -> Bool { skip.contains(path) || skip.contains { path.hasPrefix($0 + "/") } }
    }

    public struct Result: Sendable {
        public var links: [String] = []
        public var gitControl: [String] = []
    }

    public static func run(root shareRoot: String, changedSince: Date? = nil, gitControl: GitControl? = nil) -> Result {
        let root = HostPath.resolved(shareRoot)
        var result = Result()
        var rootStat = stat()
        let rootDev = lstat(root, &rootStat) == 0 ? rootStat.st_dev : -1
        let since = changedSince.flatMap { trustsChangeTime(root) ? $0.timeIntervalSince1970 : nil }
        /// Whether the guest may have made or changed `path`. When unsure, yes.
        func changed(_ path: String) -> Bool {
            guard let since else { return true }
            var st = stat()
            guard lstat(path, &st) == 0, st.st_dev == rootDev else { return true }
            return Double(st.st_ctimespec.tv_sec) + Double(st.st_ctimespec.tv_nsec) / 1e9 >= since
        }
        var stack = [root]
        while let dir = stack.popLast() {
            // A directory the guest made unreadable or untraversable would hide what
            // is inside; give its owner (the user) access back and leave it that way.
            var ds = stat()
            if lstat(dir, &ds) == 0, ds.st_mode & (S_IRUSR | S_IXUSR) != (S_IRUSR | S_IXUSR) { _ = ShareGuard.openUp(dir) }
            guard let d = opendir(dir) else { continue }
            var entries: [(name: String, type: Int32)] = []
            while let ent = readdir(d) {
                let name = withUnsafePointer(to: &ent.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(ent.pointee.d_namlen) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                var type = Int32(ent.pointee.d_type)
                if type == DT_UNKNOWN {
                    var st = stat()
                    guard lstat(dir + "/" + name, &st) == 0 else { continue }
                    type = (st.st_mode & S_IFMT) == S_IFDIR ? DT_DIR : ((st.st_mode & S_IFMT) == S_IFLNK ? DT_LNK : DT_REG)
                }
                entries.append((name, type))
            }
            closedir(d)
            for (name, type) in entries {
                let path = dir + "/" + name
                if type == DT_DIR {
                    stack.append(path)
                } else if type == DT_LNK, changed(path) {
                    // A loop resolves to nil and is removed too: nothing useful can be read through it.
                    let target = HostPath.resolve(path)
                    if target == nil || !(target! == root || target!.hasPrefix(root + "/")) {
                        // A link in a directory the guest made read-only needs write access to remove.
                        if unlink(path) == 0 || (ShareGuard.openUp(dir) != nil && unlink(path) == 0) { result.links.append(path) }
                    }
                }
            }
            if let gc = gitControl {
                let names = Set(entries.map(\.name))
                if !names.isDisjoint(with: ["HEAD", "objects", "refs", "commondir"]) {
                    result.gitControl += checkGitDirectory(dir, names: names, root: root, gc, changed: changed)
                }
            }
        }
        result.links.sort()
        return result
    }

    private static func checkGitDirectory(_ dir: String, names: Set<String>, root: String, _ gc: GitControl,
                                          changed: (String) -> Bool) -> [String] {
        var out: [String] = []
        func rel(_ path: String) -> String { String(path.dropFirst(root.count + 1)) }
        func keepAndRemove(_ path: String) {
            var budget = ShareGuard.Budget(entries: 5_000)
            if let node = try? ShareGuard.read(path, &budget) { ShareGuard.keep(node, at: rel(path), under: gc.keepIn) }
            ShareGuard.forceRemove(path)
        }
        for name in ["config", "config.worktree"] where names.contains(name) {
            let path = dir + "/" + name
            guard !gc.covers(path), changed(path) else { continue }
            var st = stat()
            guard lstat(path, &st) == 0 else { continue }
            switch st.st_mode & S_IFMT {
            case S_IFLNK:
                keepAndRemove(path)
                out.append("\(path): removed (a link in place of a git config)")
            case S_IFREG:
                let data = st.st_size <= 1 << 20 ? FileManager.default.contents(atPath: path) : nil
                let parsed = data.flatMap { GitConfig.parse(bytes: [UInt8]($0)) }
                // git resolves a relative work tree against the git directory.
                func inside(_ v: String) -> Bool {
                    guard let p = HostPath.resolve(v.hasPrefix("/") ? v : dir + "/" + v) else { return false }
                    return p == root || p.hasPrefix(root + "/")
                }
                let safe = { (e: (key: String, value: [String])) in GitConfig.isSafeInNewRepository(key: e.key, values: e.value, worktreeInside: inside) }
                let blocked = parsed.map { c in c.filter { !safe($0) }.keys.sorted() }
                if let blocked, blocked.isEmpty { continue }
                let kept = parsed.map { c in c.filter(safe) } ?? [:]
                keepAndRemove(path)
                FileManager.default.createFile(atPath: path, contents: Data(GitConfig.render(kept).utf8), attributes: [.posixPermissions: 0o644])
                if let blocked {
                    out.append("\(path): removed git settings that can run programs (\(blocked.joined(separator: ", ")))")
                } else {
                    out.append("\(path): emptied (git may read it differently than hako does)")
                }
            default:
                continue
            }
        }
        let hooks = dir + "/hooks"
        if names.contains("hooks"), !gc.covers(hooks) {
            var st = stat()
            if lstat(hooks, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    if changed(hooks) {
                        keepAndRemove(hooks)
                        out.append("\(hooks): removed (a link in place of a hooks directory)")
                    }
                } else if (st.st_mode & S_IFMT) == S_IFDIR {
                    _ = ShareGuard.openUp(hooks)
                    for n in ((try? FileManager.default.contentsOfDirectory(atPath: hooks)) ?? []).sorted() where !n.hasSuffix(".sample") {
                        let f = hooks + "/" + n
                        guard changed(f) else { continue }
                        keepAndRemove(f)
                        out.append("\(f): removed (a git hook written during the run)")
                    }
                }
            }
        }
        return out
    }

    private static func trustsChangeTime(_ path: String) -> Bool {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return false }
        let name = withUnsafeBytes(of: &fs.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return name == "apfs" || name == "hfs"
    }
}
