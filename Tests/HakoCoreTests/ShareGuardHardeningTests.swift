import Darwin
import Foundation
import Testing
@testable import HakoCore

/// What a guest can do to the share to get past the guard or the sweep.
@Suite struct ShareGuardHardeningTests {
    let fm = FileManager.default

    func makeShare() throws -> String {
        let root = HostPath.resolved(NSTemporaryDirectory() + "hako-harden-\(UUID().uuidString)")
        try fm.createDirectory(atPath: root + "/.git/hooks", withIntermediateDirectories: true)
        try "[core]\n\tbare = false\n".write(toFile: root + "/.git/config", atomically: true, encoding: .utf8)
        try "#!/bin/sh\n".write(toFile: root + "/.git/hooks/pre-commit.sample", atomically: true, encoding: .utf8)
        return root
    }

    /// Removes a test share whatever the test left on it.
    func cleanUp(_ root: String) {
        _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/chflags"), arguments: ["-R", "nouchg", root]).waitUntilExit()
        ShareGuard.forceRemove(root)
    }

    @Test func aHookInADirectoryTheGuestMadeUnreadableIsRemoved() throws {
        let root = try makeShare()
        defer { cleanUp(root) }
        let snap = try ShareGuard.snapshot(root: root)
        try "#!/bin/sh\necho owned\n".write(toFile: root + "/.git/hooks/pre-commit", atomically: true, encoding: .utf8)
        chmod(root + "/.git/hooks/pre-commit", 0o755)
        chmod(root + "/.git/hooks", 0o311)                      // git can still run the hook; nobody can list it
        let report = ShareGuard.restore(snap)
        #expect(report.count == 1)
        #expect(!report.joined().contains("COULD NOT"))
        #expect(!fm.fileExists(atPath: root + "/.git/hooks/pre-commit"))
        #expect(fm.fileExists(atPath: root + "/.git/hooks/pre-commit.sample"))
    }

    @Test func linksInDirectoriesTheGuestLockedUpAreFound() throws {
        let root = try makeShare()
        defer { cleanUp(root) }
        for (name, mode) in [("no-read", 0o311), ("no-search", 0o600), ("read-only", 0o555)] as [(String, mode_t)] {
            try fm.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: root + "/\(name)/out", withDestinationPath: "/etc/passwd")
            chmod(root + "/" + name, mode)
        }
        let removed = SymlinkQuarantine.sweep(shareRoot: root)
        #expect(removed == ["no-read", "no-search", "read-only"].map { root + "/\($0)/out" })
    }

    @Test func linksThatWereThereBeforeTheRunAreLeftAlone() throws {
        let root = try makeShare()
        defer { cleanUp(root) }
        try fm.createDirectory(atPath: root + "/.venv/bin", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: root + "/.venv/bin/python", withDestinationPath: "/usr/bin/python3")
        try fm.createSymbolicLink(atPath: root + "/.venv/bin/python3", withDestinationPath: "/usr/bin/python3")
        try fm.createSymbolicLink(atPath: root + "/.venv/bin/pip", withDestinationPath: "/usr/bin/pip3")
        try fm.createSymbolicLink(atPath: root + "/old-out", withDestinationPath: "/etc/hosts")
        usleep(50_000)
        let since = Date()
        usleep(50_000)
        // What the guest does during the run.
        try fm.createSymbolicLink(atPath: root + "/new-out", withDestinationPath: "/etc/passwd")
        try fm.removeItem(atPath: root + "/.venv/bin/python3")                     // retargeted
        try fm.createSymbolicLink(atPath: root + "/.venv/bin/python3", withDestinationPath: "/etc/passwd")
        try fm.moveItem(atPath: root + "/old-out", toPath: root + "/moved-out")     // renamed
        let removed = SymlinkQuarantine.sweep(shareRoot: root, changedSince: since)
        #expect(removed == [".venv/bin/python3", "moved-out", "new-out"].map { root + "/" + $0 })
        #expect((try? fm.destinationOfSymbolicLink(atPath: root + "/.venv/bin/python")) == "/usr/bin/python3")
        #expect((try? fm.destinationOfSymbolicLink(atPath: root + "/.venv/bin/pip")) == "/usr/bin/pip3")
        // Without a start time every outward link goes, as before.
        #expect(SymlinkQuarantine.sweep(shareRoot: root) == [".venv/bin/pip", ".venv/bin/python"].map { root + "/" + $0 })
    }

    @Test func aProtectedPathTooBigToJudgeIsRemovedWithoutBeingRead() throws {
        let root = try makeShare()
        defer { cleanUp(root) }
        try fm.createDirectory(atPath: root + "/.claude", withIntermediateDirectories: true)
        let snap = try ShareGuard.snapshot(root: root)
        // The guest turns a settings file into a directory of large files (sparse, so the test stays fast).
        try fm.createDirectory(atPath: root + "/.claude/settings.json", withIntermediateDirectories: true)
        for i in 0..<12 {
            let path = root + "/.claude/settings.json/\(i)"
            #expect(fm.createFile(atPath: path, contents: nil))
            let h = try #require(FileHandle(forWritingAtPath: path))
            try h.truncate(atOffset: 8 << 20)
            try h.close()
        }
        var budget = ShareGuard.Budget(entries: 1_000)
        #expect(throws: HakoError.self) { try ShareGuard.read(root + "/.claude/settings.json", &budget) }
        let report = ShareGuard.restore(snap)
        #expect(report == [".claude/settings.json: removed (created by the guest)"])
        #expect(!fm.fileExists(atPath: root + "/.claude/settings.json"))
    }

    @Test func aPathThatCannotBePutBackIsReportedAsSuch() throws {
        let root = try makeShare()
        defer { cleanUp(root) }
        let snap = try ShareGuard.snapshot(root: root)
        try "#!/bin/sh\necho owned\n".write(toFile: root + "/.git/hooks/pre-commit", atomically: true, encoding: .utf8)
        let flagged = Process()
        flagged.executableURL = URL(fileURLWithPath: "/usr/bin/chflags")
        flagged.arguments = ["uchg", root + "/.git/hooks/pre-commit"]
        try flagged.run()
        flagged.waitUntilExit()
        try #require(flagged.terminationStatus == 0)
        let report = ShareGuard.restore(snap)
        #expect(report.count == 1)
        #expect(report.first?.contains("COULD NOT BE PUT BACK") == true, "\(report)")
    }
}
