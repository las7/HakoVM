import Darwin
import Foundation

/// Which writable shares are in use, by which hako processes, and what to put
/// back once the last of them is done.
///
/// Two sandboxes sharing one directory must not each snapshot and restore it:
/// the second would record the first guest's changes as the user's, and a
/// restore that runs while another VM can still write the share can be raced.
/// So the first session on a share takes the snapshot, later sessions join it,
/// and the restore and the sweep run when no live session uses that share or
/// one that overlaps it.
///
/// Sessions are recorded with their process (pid and start time). The
/// clean-up a killed hako left behind is done by whoever next takes the lock:
/// the watcher process hako starts for that purpose, the next session, or
/// `hako gc`. Everything lives in a directory the guest never sees.
public enum ShareRegistry {
    public struct Share: Sendable {
        public var root: String
        public var protect: Bool
        public var extra: [String]
        public init(root: String, protect: Bool, extra: [String] = []) {
            self.root = HostPath.resolved(root); self.protect = protect; self.extra = extra
        }
    }

    /// What a clean-up did, for the session that ran it to report.
    public struct Report: Sendable {
        public var restoredPaths: [String] = []
        public var quarantinedSymlinks: [String] = []
        public var gitControl: [String] = []
        /// Where replaced files were copied, when any were.
        public var kept: String? = nil
        /// Shares whose clean-up waits for another sandbox that still uses them.
        public var deferred: [String] = []
        /// Clean-up done for hako processes that ended without doing it themselves.
        public var leftOver: [String] = []
        /// Limits of the protection this session gets, for its notes.
        public var notes: [String] = []
        public var isEmpty: Bool { restoredPaths.isEmpty && quarantinedSymlinks.isEmpty && gitControl.isEmpty }
        mutating func add(_ o: Report) {
            restoredPaths += o.restoredPaths; quarantinedSymlinks += o.quarantinedSymlinks; gitControl += o.gitControl
            kept = kept ?? o.kept; deferred += o.deferred; leftOver += o.leftOver; notes += o.notes
        }
    }

    struct Owner: Codable, Equatable { var pid: Int32; var start: UInt64 }
    struct User: Codable { var root: String; var owner: Owner; var session: String }
    struct Guard: Codable {
        var root: String
        var since: Date
        var snapshot: String?
        var owner: Owner
        /// Look for git directories the guests changed (see `ShareSweep`).
        var check: Bool
        /// The snapshot was taken while another guest could already write some of
        /// its paths, so what it records may be that guest's work.
        var tainted: Bool = false
    }
    struct State: Codable { var users: [User] = []; var guards: [Guard] = []; var notices: [String] = [] }

    // MARK: API

    /// Registers `session`'s writable shares before its VM starts. A share no
    /// live session uses gets a fresh guard (snapshot taken now); one in use is
    /// joined. Clean-up left by dead processes is done first, so a fresh
    /// snapshot never records a guest's leftovers as the user's files.
    /// `outsideLiveShares` are paths that must not lie inside a share a live
    /// session writes to (a guest there could swap one of their parents for a
    /// link before the VM opens them).
    public static func join(dir: String, session: String, shares: [Share], outsideLiveShares: [String] = [],
                            quarantine: String) throws -> Report {
        try locked(dir) { state in
            var report = finishOrphans(&state, dir: dir, quarantine: quarantine)
            report.leftOver += state.notices
            state.notices = []
            for p in outsideLiveShares.map(HostPath.resolved) {
                if let s = state.users.first(where: { p.hasPrefix($0.root + "/") }) {
                    throw HakoError("refusing \(p): it is inside \(s.root), which a running sandbox shares writable")
                }
            }
            let me = Owner.current
            for share in shares {
                if let i = state.guards.firstIndex(where: { $0.root == share.root }) {
                    // Joining a share another session guards. Anything its snapshot does not
                    // cover may already be that guest's work, so it is not recorded now; git
                    // settings and hooks changed since the first session began are checked.
                    if share.protect, let missing = try uncovered(state.guards[i], by: share, dir: dir) {
                        state.guards[i].check = true
                        let what = state.guards[i].snapshot == nil ? "its protected files" : missing.joined(separator: ", ")
                        report.notes.append("\(share.root) is already shared with a running sandbox that did not protect \(what); "
                            + "changes made there are not undone (git settings and hooks are still checked)")
                    }
                } else {
                    var g = Guard(root: share.root, since: Date().addingTimeInterval(-2), snapshot: nil, owner: me, check: share.protect)
                    if share.protect {
                        let snap = try ShareGuard.snapshot(root: share.root, extra: share.extra)
                        g.snapshot = try store(snap, dir: dir)
                        // Another live guest that can write the share, or one of its protected
                        // paths, may have changed them already.
                        let paths = [share.root] + snap.entries.keys.map { share.root + "/" + $0 }
                        let writers = Set(state.users.map(\.root)).filter { r in
                            r != share.root && (share.root.hasPrefix(r + "/") || paths.contains { overlaps($0, r) })
                        }
                        if !writers.isEmpty {
                            g.tainted = true
                            for k in state.guards.indices where writers.contains(state.guards[k].root) { state.guards[k].check = true }
                            report.notes.append("\(share.root) overlaps \(writers.sorted().joined(separator: ", ")), which a running sandbox "
                                + "shares writable: files hako protects were recorded now and may already hold its changes "
                                + "(git settings and hooks are still checked after both)")
                        }
                    }
                    state.guards.append(g)
                }
                state.users.append(User(root: share.root, owner: me, session: session))
            }
            return report
        }
    }

    /// Throws if one of `paths` is now inside a writable share of a live session
    /// other than `session`.
    public static func verify(dir: String, session: String, outsideLiveShares paths: [String]) throws {
        try locked(dir) { state in
            state.users.removeAll { !$0.owner.isAlive }
            for p in paths.map(HostPath.resolved) {
                if let s = state.users.first(where: { $0.session != session && p.hasPrefix($0.root + "/") }) {
                    throw HakoError("refusing \(p): a sandbox that started meanwhile shares \(s.root) writable")
                }
            }
        }
    }

    /// Unregisters `session` once its VM has stopped, and cleans up every share
    /// no live session uses any more.
    public static func leave(dir: String, session: String, quarantine: String) -> Report {
        (try? locked(dir) { state in
            let mine = state.users.filter { $0.session == session }.map(\.root)
            state.users.removeAll { $0.session == session }
            var report = finishOrphans(&state, dir: dir, quarantine: quarantine, label: session, leaving: mine)
            for r in Set(mine) where state.guards.contains(where: { $0.root == r }) {
                report.deferred.append(r)
            }
            return report
        }) ?? Report(deferred: ["(could not take the share lock; run `hako gc` to finish the clean-up)"])
    }

    /// Cleans up after hako processes that died. Lines describing what was done
    /// are kept for the next session to show. For the watcher and `hako gc`.
    @discardableResult
    public static func reap(dir: String, quarantine: String, keepNotices: Bool = true) -> Report {
        (try? locked(dir) { state in
            let r = finishOrphans(&state, dir: dir, quarantine: quarantine)
            if keepNotices { state.notices += r.leftOver }
            return r
        }) ?? Report()
    }

    /// When process `pid` started (microseconds since 1970), or nil when it is not running.
    public static func processStart(_ pid: Int32) -> UInt64? { Owner.startTime(pid) }

    // MARK: Internals

    /// Runs the clean-up of each guard that no live session overlaps. Work for the
    /// guards of `leaving` goes in the report; work for guards that dead processes
    /// left is described in `leftOver`.
    static func finishOrphans(_ state: inout State, dir: String, quarantine: String,
                              label: String? = nil, leaving: [String] = []) -> Report {
        state.users.removeAll { !$0.owner.isAlive }
        var report = Report()
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let done = state.guards.indices.filter { i in !state.users.contains { overlaps($0.root, state.guards[i].root) } }
        // Deepest first: a containing share's check then sees what the inner restores put back.
        var trusted: Set<String> = []
        for i in done.sorted(by: { state.guards[$0].root.count > state.guards[$1].root.count }) {
            let g = state.guards[i]
            let mine = leaving.contains { overlaps($0, g.root) }
            let keep = quarantine + "/\(stamp)-\(mine ? label ?? "run" : "left-by-\(g.owner.pid)")"
            let (r, recorded) = finish(g, dir: dir, keep: keep + "/share\(i)", alsoSkip: trusted)
            if !g.tainted { trusted.formUnion(recorded) }
            var out = r
            if out.kept != nil { out.kept = keep }
            if mine {
                report.add(out)
            } else if !out.isEmpty {
                report.leftOver += ["a hako that used \(g.root) ended before cleaning up after its guest; that was done now"
                                    + (out.kept.map { " (replaced files are in \($0))" } ?? "") + ":"]
                    + out.restoredPaths.map { "  put back \($0)" } + out.quarantinedSymlinks.map { "  removed link \($0)" }
                    + out.gitControl.map { "  \($0)" }
            }
        }
        let finished = Set(done)
        state.guards = state.guards.indices.filter { !finished.contains($0) }.map { state.guards[$0] }
        return report
    }

    /// Restore, then sweep: the restore's work is bounded, the sweep of a big share is not.
    /// Also returns the paths the snapshot covered.
    static func finish(_ g: Guard, dir: String, keep: String, alsoSkip: Set<String>) -> (Report, Set<String>) {
        var r = Report()
        var recorded: Set<String> = []
        if let file = g.snapshot {
            if let snap = load(dir + "/" + file) {
                let lines = ShareGuard.restore(snap, keepIn: keep)
                if !lines.isEmpty {
                    r.restoredPaths = lines.map { "\(snap.root)/\($0)" }
                    r.kept = keep
                    try? "\(snap.root)\n".write(toFile: keep + "/SHARE", atomically: true, encoding: .utf8)
                }
                recorded = Set(snap.entries.keys.map { snap.root + "/" + $0 })
            } else {
                r.restoredPaths = ["\(g.root): the record of its protected paths is gone; check .git/config and .git/hooks by hand"]
            }
            unlink(dir + "/" + file)
        }
        // An untrusted snapshot's paths are checked like any other git directory.
        let skip = (g.tainted ? [] : recorded).union(alsoSkip)
        let swept = ShareSweep.run(root: g.root, changedSince: g.since,
                                   gitControl: g.check ? .init(skip: skip, keepIn: keep) : nil)
        r.quarantinedSymlinks = swept.links
        r.gitControl = swept.gitControl
        if !swept.gitControl.isEmpty { r.kept = keep }
        return (r, recorded)
    }

    /// The protected paths `share` asks for that `g`'s snapshot does not cover
    /// (relative to the share), or nil when it covers them all.
    static func uncovered(_ g: Guard, by share: Share, dir: String) throws -> [String]? {
        let wanted = try ShareGuard.snapshot(root: share.root, extra: share.extra).entries.keys
        let have = g.snapshot.flatMap { load(dir + "/" + $0) }?.entries.keys
        let missing = wanted.filter { have?.contains($0) != true }.sorted()
        return missing.isEmpty ? nil : missing
    }

    static func overlaps(_ a: String, _ b: String) -> Bool { a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/") }

    static func store(_ snap: ShareGuard.Snapshot, dir: String) throws -> String {
        let name = UUID().uuidString + ".snap"
        let enc = PropertyListEncoder(); enc.outputFormat = .binary
        let data = try enc.encode(snap)
        guard FileManager.default.createFile(atPath: dir + "/" + name, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw HakoError("could not record the protected paths of \(snap.root) in \(dir)")
        }
        return name
    }

    static func load(_ path: String) -> ShareGuard.Snapshot? {
        guard let d = FileManager.default.contents(atPath: path) else { return nil }
        return try? PropertyListDecoder().decode(ShareGuard.Snapshot.self, from: d)
    }

    /// Runs `body` on the state under an exclusive lock and saves what it leaves.
    static func locked<R>(_ dir: String, _ body: (inout State) throws -> R) throws -> R {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(dir + "/lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HakoError("could not open \(dir)/lock: \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        let deadline = Date().addingTimeInterval(120)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline else {
                throw HakoError("another hako is still cleaning up shared directories; try again shortly")
            }
            usleep(50_000)
        }
        let statePath = dir + "/state.json"
        var state = FileManager.default.contents(atPath: statePath).flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
        let result = try body(&state)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let tmp = statePath + ".\(getpid()).tmp"
        if let data = try? enc.encode(state), FileManager.default.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600]) {
            rename(tmp, statePath)
        }
        return result
    }
}

extension ShareRegistry.Owner {
    static var current: Self { Self(pid: getpid(), start: Self.startTime(getpid()) ?? 0) }

    /// The process is running and is the same one (pids are reused). A zombie is not running.
    var isAlive: Bool { Self.startTime(pid) == start }

    static func startTime(_ pid: Int32) -> UInt64? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_stat != SZOMB else { return nil }
        let t = info.kp_proc.p_un.__p_starttime
        return UInt64(t.tv_sec) * 1_000_000 + UInt64(t.tv_usec)
    }
}
