import Darwin
import Foundation
import Testing
@testable import HakoCore

private var fm: FileManager { .default }

private func tempDir(_ tag: String) throws -> String {
    let d = HostPath.resolved(NSTemporaryDirectory() + "hako-\(tag)-\(UUID().uuidString)")
    try fm.createDirectory(atPath: d, withIntermediateDirectories: true)
    return d
}

private func makeRepo(_ root: String) throws {
    for d in ["hooks", "objects", "refs"] { try fm.createDirectory(atPath: root + "/.git/" + d, withIntermediateDirectories: true) }
    try "ref: refs/heads/main\n".write(toFile: root + "/.git/HEAD", atomically: true, encoding: .utf8)
    try "[core]\n\tbare = false\n".write(toFile: root + "/.git/config", atomically: true, encoding: .utf8)
}

private func plantHook(_ root: String) throws {
    try "#!/bin/sh\necho owned\n".write(toFile: root + "/.git/hooks/pre-commit", atomically: true, encoding: .utf8)
}

/// Makes every registration in `dir` look like it belongs to a process that has exited.
private func killOwners(_ dir: String) throws {
    try ShareRegistry.locked(dir) { state in
        let dead = ShareRegistry.Owner(pid: 99_999, start: 1)
        for i in state.users.indices { state.users[i].owner = dead }
        for i in state.guards.indices { state.guards[i].owner = dead }
    }
}

@Suite struct ShareRegistryTests {
    @Test func overlappingSessionsShareOneSnapshotAndTheLastOneRestores() throws {
        let reg = try tempDir("reg"), share = try tempDir("share"), q = try tempDir("q")
        defer { [reg, share, q].forEach(ShareGuard.forceRemove) }
        try makeRepo(share)
        _ = try ShareRegistry.join(dir: reg, session: "a", shares: [.init(root: share, protect: true)], quarantine: q)
        try plantHook(share)                                     // guest A
        // B joins while A runs; a fresh snapshot now would record A's hook as the user's.
        _ = try ShareRegistry.join(dir: reg, session: "b", shares: [.init(root: share + "/.git/..", protect: true)], quarantine: q)
        let first = ShareRegistry.leave(dir: reg, session: "a", quarantine: q)
        #expect(first.restoredPaths.isEmpty)
        #expect(first.deferred == [share])
        #expect(fm.fileExists(atPath: share + "/.git/hooks/pre-commit"))
        let last = ShareRegistry.leave(dir: reg, session: "b", quarantine: q)
        #expect(last.restoredPaths == ["\(share)/.git/hooks: removed pre-commit"])
        #expect(!fm.fileExists(atPath: share + "/.git/hooks/pre-commit"))
    }

    @Test func aDeadProcessesCleanUpIsDoneBeforeTheNextSnapshot() throws {
        let reg = try tempDir("reg"), share = try tempDir("share"), q = try tempDir("q")
        defer { [reg, share, q].forEach(ShareGuard.forceRemove) }
        try makeRepo(share)
        _ = try ShareRegistry.join(dir: reg, session: "a", shares: [.init(root: share, protect: true)], quarantine: q)
        try plantHook(share)
        try killOwners(reg)                                      // hako was killed mid-run
        let next = try ShareRegistry.join(dir: reg, session: "c", shares: [.init(root: share, protect: true)], quarantine: q)
        #expect(!fm.fileExists(atPath: share + "/.git/hooks/pre-commit"))
        #expect(next.leftOver.contains { $0.contains("ended before cleaning up") })
        // C's own snapshot is the clean state: leaving finds nothing to put back.
        #expect(ShareRegistry.leave(dir: reg, session: "c", quarantine: q).restoredPaths.isEmpty)
    }

    @Test func reapFinishesOrphansAndLeavesANoticeForTheNextSession() throws {
        let reg = try tempDir("reg"), share = try tempDir("share"), q = try tempDir("q"), other = try tempDir("other")
        defer { [reg, share, q, other].forEach(ShareGuard.forceRemove) }
        try makeRepo(share)
        _ = try ShareRegistry.join(dir: reg, session: "a", shares: [.init(root: share, protect: true)], quarantine: q)
        try plantHook(share)
        try killOwners(reg)
        let r = ShareRegistry.reap(dir: reg, quarantine: q)
        #expect(r.restoredPaths.isEmpty)                         // not this session's work
        #expect(r.leftOver.contains("  put back \(share)/.git/hooks: removed pre-commit"))
        #expect(!fm.fileExists(atPath: share + "/.git/hooks/pre-commit"))
        let next = try ShareRegistry.join(dir: reg, session: "d", shares: [.init(root: other, protect: false)], quarantine: q)
        #expect(next.leftOver.contains { $0.contains("put back \(share)/.git/hooks") })
        _ = ShareRegistry.leave(dir: reg, session: "d", quarantine: q)
    }

    @Test func aLiveSessionIsNotCleanedUpUnderIt() throws {
        let reg = try tempDir("reg"), share = try tempDir("share"), q = try tempDir("q")
        defer { [reg, share, q].forEach(ShareGuard.forceRemove) }
        try makeRepo(share)
        _ = try ShareRegistry.join(dir: reg, session: "a", shares: [.init(root: share, protect: true)], quarantine: q)
        try plantHook(share)
        #expect(ShareRegistry.reap(dir: reg, quarantine: q).restoredPaths.isEmpty)   // this process is alive
        #expect(fm.fileExists(atPath: share + "/.git/hooks/pre-commit"))
        _ = ShareRegistry.leave(dir: reg, session: "a", quarantine: q)
        #expect(!fm.fileExists(atPath: share + "/.git/hooks/pre-commit"))
    }

    @Test func pathsInsideALiveWritableShareAreRefused() throws {
        let reg = try tempDir("reg"), share = try tempDir("share"), q = try tempDir("q")
        defer { [reg, share, q].forEach(ShareGuard.forceRemove) }
        try fm.createDirectory(atPath: share + "/p/d", withIntermediateDirectories: true)
        _ = try ShareRegistry.join(dir: reg, session: "a", shares: [.init(root: share + "/p", protect: false)], quarantine: q)
        #expect(throws: HakoError.self) {
            try ShareRegistry.join(dir: reg, session: "b", shares: [], outsideLiveShares: [share + "/p/d"], quarantine: q)
        }
        // The share itself and a sibling are fine: the guest cannot replace its own share or a parent.
        _ = try ShareRegistry.join(dir: reg, session: "c", shares: [], outsideLiveShares: [share + "/p", share], quarantine: q)
        _ = ShareRegistry.leave(dir: reg, session: "a", quarantine: q)
        _ = try ShareRegistry.join(dir: reg, session: "e", shares: [], outsideLiveShares: [share + "/p/d"], quarantine: q)
    }

    @Test func aShareInsideALiveOneIsCheckedAfterBoth() throws {
        let reg = try tempDir("reg"), outer = try tempDir("outer"), q = try tempDir("q")
        defer { [reg, outer, q].forEach(ShareGuard.forceRemove) }
        let inner = outer + "/sub"
        try makeRepo(outer)
        try makeRepo(inner)
        try "[alias]\n\tst = status\n".write(toFile: inner + "/.git/config", atomically: true, encoding: .utf8)
        usleep(20_000)
        _ = try ShareRegistry.join(dir: reg, session: "p", shares: [.init(root: outer, protect: true)], quarantine: q)
        // The outer guest plants a hook and a config in the inner repository before the inner session starts.
        try plantHook(inner)
        try "[core]\n\tfsmonitor = /x\n".write(toFile: inner + "/.git/config", atomically: true, encoding: .utf8)
        let j = try ShareRegistry.join(dir: reg, session: "x", shares: [.init(root: inner, protect: true)], quarantine: q)
        #expect(j.notes.contains { $0.contains("overlaps \(outer)") })
        #expect(ShareRegistry.leave(dir: reg, session: "p", quarantine: q).deferred == [outer])
        let last = ShareRegistry.leave(dir: reg, session: "x", quarantine: q)
        #expect(!fm.fileExists(atPath: inner + "/.git/hooks/pre-commit"), "\(last)")
        let c = try String(contentsOfFile: inner + "/.git/config", encoding: .utf8)
        #expect(!c.contains("fsmonitor"))
    }

    @Test func joiningAShareStartedWithoutProtectionStillChecksGit() throws {
        let reg = try tempDir("reg"), share = try tempDir("share"), q = try tempDir("q")
        defer { [reg, share, q].forEach(ShareGuard.forceRemove) }
        try makeRepo(share)
        usleep(20_000)
        _ = try ShareRegistry.join(dir: reg, session: "a", shares: [.init(root: share, protect: false)], quarantine: q)
        try plantHook(share)                                     // A's guest, before B joins
        let j = try ShareRegistry.join(dir: reg, session: "b", shares: [.init(root: share, protect: true)], quarantine: q)
        #expect(j.notes.contains { $0.contains("did not protect its protected files") })
        _ = ShareRegistry.leave(dir: reg, session: "a", quarantine: q)
        let last = ShareRegistry.leave(dir: reg, session: "b", quarantine: q)
        #expect(last.gitControl == ["\(share)/.git/hooks/pre-commit: removed (a git hook written during the run)"])
    }

    @Test func theOwnerOfThisProcessIsAliveAndADeadOneIsNot() {
        #expect(ShareRegistry.Owner.current.isAlive)
        #expect(!ShareRegistry.Owner(pid: getpid(), start: 1).isAlive)          // same pid, other start: reused pid
        #expect(!ShareRegistry.Owner(pid: 99_999, start: 1).isAlive)
    }
}

@Suite struct ShareSweepGitControlTests {
    func gitDir(_ path: String, config: String) throws {
        try fm.createDirectory(atPath: path + "/objects", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: path + "/refs", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: path + "/hooks", withIntermediateDirectories: true)
        try "ref: refs/heads/main\n".write(toFile: path + "/HEAD", atomically: true, encoding: .utf8)
        try config.write(toFile: path + "/config", atomically: true, encoding: .utf8)
    }

    @Test func aGitDirectoryPlantedInASubdirectoryIsNeutralized() throws {
        let share = try tempDir("share"), keep = try tempDir("keep")
        defer { [share, keep].forEach(ShareGuard.forceRemove) }
        let since = Date()
        usleep(20_000)
        try gitDir(share + "/src/.git", config: "[core]\n\tbare = false\n\tfsmonitor = /x\n[remote \"origin\"]\n\turl = https://example.com/r.git\n[alias]\n\tst = !sh -c x\n")
        try "#!/bin/sh\n".write(toFile: share + "/src/.git/hooks/pre-commit", atomically: true, encoding: .utf8)
        try "#!/bin/sh\n".write(toFile: share + "/src/.git/hooks/pre-push.sample", atomically: true, encoding: .utf8)
        let r = ShareSweep.run(root: share, changedSince: since, gitControl: .init(skip: [], keepIn: keep))
        #expect(r.gitControl.count == 2, "\(r.gitControl)")
        let c = try #require(GitConfig.parse(try String(contentsOfFile: share + "/src/.git/config", encoding: .utf8)))
        #expect(c == ["core.bare": ["false"], "remote.origin.url": ["https://example.com/r.git"]])
        #expect(!fm.fileExists(atPath: share + "/src/.git/hooks/pre-commit"))
        #expect(fm.fileExists(atPath: share + "/src/.git/hooks/pre-push.sample"))
        #expect(try String(contentsOfFile: keep + "/src/.git/config", encoding: .utf8).contains("fsmonitor"))
    }

    @Test func aWorktreeOutsideTheShareIsDropped() throws {
        let share = try tempDir("share"), keep = try tempDir("keep")
        defer { [share, keep].forEach(ShareGuard.forceRemove) }
        let since = Date()
        usleep(20_000)
        try gitDir(share + "/.git/modules/a", config: "[core]\n\tworktree = ../../../a\n")
        try gitDir(share + "/.git/modules/b", config: "[core]\n\tworktree = ../../../../..\n")
        try gitDir(share + "/c/.git", config: "[core]\n\tworktree = \(NSHomeDirectory())\n")
        try fm.createSymbolicLink(atPath: share + "/loop", withDestinationPath: "loop")
        try gitDir(share + "/d/.git", config: "[core]\n\tworktree = ../../loop/../../..\n")
        let r = ShareSweep.run(root: share, changedSince: since, gitControl: .init(skip: [], keepIn: keep))
        #expect(r.gitControl.sorted() == [
            "\(share)/.git/modules/b/config: removed git settings that can run programs (core.worktree)",
            "\(share)/c/.git/config: removed git settings that can run programs (core.worktree)",
            "\(share)/d/.git/config: removed git settings that can run programs (core.worktree)",
        ])
    }

    @Test func aRepositoryThatWasThereBeforeIsLeftAlone() throws {
        let share = try tempDir("share"), keep = try tempDir("keep")
        defer { [share, keep].forEach(ShareGuard.forceRemove) }
        try gitDir(share + "/vendor/lib/.git", config: "[alias]\n\tst = status\n")
        try "#!/bin/sh\n".write(toFile: share + "/vendor/lib/.git/hooks/pre-commit", atomically: true, encoding: .utf8)
        usleep(20_000)
        let since = Date()
        let r = ShareSweep.run(root: share, changedSince: since, gitControl: .init(skip: [], keepIn: keep))
        #expect(r.gitControl.isEmpty)
        #expect(fm.fileExists(atPath: share + "/vendor/lib/.git/hooks/pre-commit"))
    }

    @Test func pathsTheGuardCoversAndLinkedConfigs() throws {
        let share = try tempDir("share"), keep = try tempDir("keep")
        defer { [share, keep].forEach(ShareGuard.forceRemove) }
        let since = Date()
        usleep(20_000)
        try gitDir(share + "/.git", config: "[core]\n\tfsmonitor = /x\n")      // the guard's job, not the sweep's
        try gitDir(share + "/sub/.git", config: "")
        try fm.removeItem(atPath: share + "/sub/.git/config")
        try "[core]\n\tfsmonitor = /x\n".write(toFile: share + "/notes.txt", atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(atPath: share + "/sub/.git/config", withDestinationPath: "../../notes.txt")
        let r = ShareSweep.run(root: share, changedSince: since,
                               gitControl: .init(skip: [share + "/.git/config", share + "/.git/hooks"], keepIn: keep))
        #expect(r.gitControl == ["\(share)/sub/.git/config: removed (a link in place of a git config)"])
        #expect(try String(contentsOfFile: share + "/.git/config", encoding: .utf8).contains("fsmonitor"))
    }

    @Test(.enabled(if: fm.isExecutableFile(atPath: "/usr/bin/git")))
    func aCloneMadeDuringTheRunStaysAsGitWroteIt() async throws {
        let share = try tempDir("share"), keep = try tempDir("keep"), upstream = try tempDir("up")
        defer { [share, keep, upstream].forEach(ShareGuard.forceRemove) }
        // git runs block, so they go off Swift's thread pool (see `blocking`).
        let r = try await blocking { () throws -> (failed: [String], before: String, after: String, found: [String]) in
            var failed: [String] = []
            func git(_ args: [String], in dir: String) throws {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                p.arguments = ["-C", dir] + args
                p.environment = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "HOME": upstream, "PATH": "/usr/bin:/bin"]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                try p.run()
                p.waitUntilExit()
                if p.terminationStatus != 0 { failed.append("git \(args)") }
            }
            try git(["init", "-q", "-b", "main"], in: upstream)
            try git(["-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "--allow-empty", "-m", "x"], in: upstream)
            let since = Date()
            usleep(20_000)
            try git(["clone", "-q", upstream, share + "/clone"], in: share)
            let before = (try? String(contentsOfFile: share + "/clone/.git/config", encoding: .utf8)) ?? ""
            let found = ShareSweep.run(root: share, changedSince: since, gitControl: .init(skip: [], keepIn: keep)).gitControl
            let after = (try? String(contentsOfFile: share + "/clone/.git/config", encoding: .utf8)) ?? ""
            try git(["status", "--short"], in: share + "/clone")
            return (failed, before, after, found)
        }
        #expect(r.failed.isEmpty, "\(r.failed)")
        #expect(r.before.contains("[remote \"origin\"]"))
        #expect(r.found.isEmpty, "\(r.found)")
        #expect(r.after == r.before)
    }

    @Test func newRepositoryAllowlistAndWriter() throws {
        #expect(GitConfig.isSafeInNewRepository(key: "remote.origin.url", values: ["git@github.com:a/b.git"]))
        #expect(GitConfig.isSafeInNewRepository(key: "remote.origin.fetch", values: ["+refs/heads/*:refs/remotes/origin/*"]))
        #expect(!GitConfig.isSafeInNewRepository(key: "remote.origin.url", values: ["ext::sh -c x"]))
        #expect(!GitConfig.isSafeInNewRepository(key: "remote.origin.url", values: ["--upload-pack=x"]))
        #expect(!GitConfig.isSafeInNewRepository(key: "remote.origin.uploadpack", values: ["x"]))
        #expect(!GitConfig.isSafeInNewRepository(key: "submodule.s.update", values: ["!sh -c x"]))
        #expect(!GitConfig.isSafeInNewRepository(key: "core.fsmonitor", values: ["/x"]))
        #expect(!GitConfig.isSafeInNewRepository(key: "core.worktree", values: ["../.."]))   // only with a check of where it points
        let config: [String: [String]] = ["core.bare": ["false"], "remote.origin.url": ["https://e/x \"y\"\\z"],
                                          "branch.a.b.merge": ["refs/heads/a.b"], "user.name": ["A\tB"]]
        #expect(GitConfig.parse(GitConfig.render(config)) == config)
    }
}
