import Foundation
import Testing
@testable import HakoCore

@Suite struct ImageRefTests {
    @Test func shortNamesResolveLikeDocker() {
        #expect(ImageRef.normalize("alpine") == "docker.io/library/alpine:latest")
        #expect(ImageRef.normalize("python:3.12-alpine") == "docker.io/library/python:3.12-alpine")
        #expect(ImageRef.normalize("las7/foo") == "docker.io/las7/foo:latest")
        #expect(ImageRef.normalize("ghcr.io/a/b:1") == "ghcr.io/a/b:1")
        #expect(ImageRef.normalize("localhost:5000/x") == "localhost:5000/x:latest")
        #expect(ImageRef.normalize("ghcr.io/a/b@sha256:abc") == "ghcr.io/a/b@sha256:abc")
    }
}

@Suite struct CommitNameTests {
    @Test func acceptsPlainNames() throws {
        for n in ["py-deps", "a", "v1.2_x", String(repeating: "a", count: 64)] { try CommitName.validate(n) }
    }
    @Test func rejectsPathsAndOddNames() {
        for n in ["", "../../tmp/evil", "/tmp/x", ".hidden", "-rf", "a/b", "a b", "ünï", String(repeating: "a", count: 65), "a\nb"] {
            #expect(throws: HakoError.self) { try CommitName.validate(n) }
        }
    }
}

@Suite struct MountSpecTests {
    @Test func parsesModes() throws {
        #expect(try MountSpec.parse("/a/b:/work") == MountSpec(host: "/a/b", guest: "/work", readOnly: false))
        #expect(try MountSpec.parse("/a/b:/work:ro") == MountSpec(host: "/a/b", guest: "/work", readOnly: true))
        #expect(try MountSpec.parse("/a/b:/work:rw") == MountSpec(host: "/a/b", guest: "/work", readOnly: false))
    }
    @Test func makesHostPathAbsolute() throws {
        #expect(try MountSpec.parse("out:/work", cwd: "/proj").host == "/proj/out")
        #expect(try MountSpec.parse(".:/work", cwd: "/proj").host == "/proj")
        #expect(try MountSpec.parse("~/x:/work", home: "/Users/me").host == "/Users/me/x")
        #expect(try MountSpec.parse("/a/../b:/work").host == "/b")
    }
    @Test func rejectsBadSpecs() {
        for s in ["/a", "/a:/b:xx", "/a:/b:ro:more", ":/b", "/a:relative", "/a:/", "/a:/x/../y"] {
            #expect(throws: HakoError.self) { try MountSpec.parse(s) }
        }
    }
    @Test func flagsBroadShares() {
        #expect(HostPath.broadShareReason("/", home: "/Users/me") != nil)
        #expect(HostPath.broadShareReason("/Users/me", home: "/Users/me") != nil)
        #expect(HostPath.broadShareReason("/Users", home: "/Users/me") != nil)
        #expect(HostPath.broadShareReason("/Users/me/project", home: "/Users/me") == nil)
        #expect(HostPath.broadShareReason("/Users/meow", home: "/Users/me") == nil)
    }
    @Test func insideComparesWholeComponents() {
        #expect(HostPath.isInside("/a/b/c", root: "/a/b"))
        #expect(HostPath.isInside("/a/b", root: "/a/b"))
        #expect(!HostPath.isInside("/a/bc", root: "/a/b"))
        #expect(!HostPath.isInside("/a", root: "/a/b"))
    }
}

@Suite struct CappedBufferTests {
    @Test func keepsEverythingUnderTheLimit() {
        let b = CappedBuffer(limit: 100)
        b.append(Data("hello ".utf8)); b.append(Data("world".utf8))
        #expect(b.text == "hello world")
        #expect(!b.truncated && b.droppedBytes == 0 && b.totalBytes == 11)
    }
    @Test func keepsHeadAndTailPastTheLimit() {
        let b = CappedBuffer(limit: 10)
        b.append(Data("0123456789ABCDEFGHIJ".utf8))
        #expect(b.truncated)
        #expect(b.droppedBytes == 10)
        #expect(b.data == Data("01234FGHIJ".utf8))
        #expect(b.text.hasPrefix("01234\n[hako: 10 bytes of output dropped here]\n"))
        #expect(b.text.hasSuffix("FGHIJ"))
    }
    @Test func memoryStaysBoundedOverManyAppends() {
        let b = CappedBuffer(limit: 1000)
        let chunk = Data(repeating: 0x61, count: 333)
        for _ in 0..<10_000 { b.append(chunk) }
        #expect(b.totalBytes == 3_330_000)
        #expect(b.data.count == 1000)
        #expect(b.droppedBytes == 3_329_000)
    }
    @Test func tailIsTheMostRecentBytes() {
        let b = CappedBuffer(limit: 8)
        for i in 0..<100 { b.append(Data("\(i % 10)".utf8)) }
        #expect(String(decoding: b.data, as: UTF8.self) == "01236789")
    }
    @Test func zeroLimitKeepsNothing() {
        let b = CappedBuffer(limit: 0)
        b.append(Data("abc".utf8))
        #expect(b.data.isEmpty && b.droppedBytes == 3)
    }
}

@Suite struct TerminalFilterTests {
    func run(_ chunks: [String]) -> String {
        var f = TerminalFilter()
        var out = Data()
        for c in chunks { out.append(f.filter(Data(c.utf8))) }
        return String(decoding: out, as: UTF8.self)
    }
    @Test func textAndColourPass() {
        #expect(run(["plain\ttext\r\n"]) == "plain\ttext\r\n")
        #expect(run(["\u{1B}[31mred\u{1B}[0m"]) == "\u{1B}[31mred\u{1B}[0m")
        #expect(run(["\u{1B}[1;38;5;196mx"]) == "\u{1B}[1;38;5;196mx")
        #expect(run(["héllo ✓ 日本"]) == "héllo ✓ 日本")
    }
    @Test func titleAndClipboardWritesAreDropped() {
        #expect(run(["\u{1B}]0;title-set-by-guest\u{07}ok"]) == "ok")
        #expect(run(["\u{1B}]52;c;Z3Vlc3Q=\u{07}ok"]) == "ok")
        #expect(run(["\u{1B}]8;;http://x\u{1B}\\link\u{1B}]8;;\u{1B}\\"]) == "link")
    }
    @Test func queriesAndCursorMovesAreDropped() {
        #expect(run(["a\u{1B}[6nb"]) == "ab")              // cursor position report
        #expect(run(["a\u{1B}[2J\u{1B}[Hb"]) == "ab")      // clear screen, home
        #expect(run(["a\u{1B}[?1049hb"]) == "ab")          // alternate screen
        #expect(run(["a\u{1B}[21tb"]) == "ab")             // report window title
        #expect(run(["a\u{1B}Pq#0;2;0;0;0\u{1B}\\b"]) == "ab")  // DCS
        #expect(run(["a\u{1B}cb"]) == "ab")                // full reset
        #expect(run(["a\u{07}\u{00}\u{7F}b"]) == "ab")
    }
    @Test func sequencesSplitAcrossChunksAreStillDropped() {
        #expect(run(["a\u{1B}", "]0;ti", "tle\u{07}b"]) == "ab")
        #expect(run(["a\u{1B}[3", "1mb"]) == "a\u{1B}[31mb")
        #expect(run(["a\u{1B}[", "6", "n", "b"]) == "ab")
    }
    @Test func eightBitControlsAreDropped() {
        var f = TerminalFilter()
        // U+009B (CSI) and U+009D (OSC) encoded as UTF-8.
        let out = f.filter(Data([0x61, 0xC2, 0x9B, 0x36, 0x6E, 0x62, 0xC2, 0x9D, 0x30, 0x3B, 0x78, 0x07, 0x63]))
        #expect(String(decoding: out, as: UTF8.self) == "abc")
        // A stray 0xC2 must not smuggle the control byte after it.
        var g = TerminalFilter()
        #expect(g.filter(Data([0x61, 0xC2, 0x07, 0x62])) == Data([0x61, 0x62]))
        var h = TerminalFilter()
        #expect(h.filter(Data([0xC2, 0x1B, 0x5D, 0x30, 0x3B, 0x78, 0x07, 0x7A])) == Data([0x7A]))
    }
    @Test func sgrWithOtherFinalByteIsDropped() {
        #expect(run(["\u{1B}[31;1Hx"]) == "x")
        #expect(run(["\u{1B}[>0mx"]) == "x")   // private-marker 'm' is not colour
    }
}

@Suite struct InteractiveTerminalFilterTests {
    func run(_ chunks: [String]) -> String {
        var f = TerminalFilter(interactive: true)
        var out = Data()
        for c in chunks { out.append(f.filter(Data(c.utf8))) }
        return String(decoding: out, as: UTF8.self)
    }
    @Test func whatAShellAndAnEditorDrawWithPasses() {
        for s in ["\u{1B}[2J\u{1B}[H", "\u{1B}[?1049h", "\u{1B}[?1049l", "\u{1B}[10;20H", "\u{1B}[K", "\u{1B}[1;24r",
                  "\u{1B}[2 q", "\u{1B}[?25l", "\u{1B}[?2004h", "\u{1B}[38;5;196m", "\u{1B}[>1u", "\u{1B}[u",
                  "\u{1B}7", "\u{1B}8", "\u{1B}M", "\u{1B}=", "\u{1B}>", "\u{1B}(0", "\u{1B}(B", "\u{07}", "\u{0E}\u{0F}"] {
            #expect(run(["a" + s + "b"]) == "a" + s + "b", "\(s.debugDescription)")
        }
    }
    @Test func clipboardTitleAndOtherStringsAreDropped() {
        #expect(run(["\u{1B}]52;c;Z3Vlc3Q=\u{07}ok"]) == "ok")
        #expect(run(["\u{1B}]0;title\u{1B}\\ok"]) == "ok")
        #expect(run(["\u{1B}]11;?\u{07}ok"]) == "ok")                // background colour query
        #expect(run(["\u{1B}P$qm\u{1B}\\ok"]) == "ok")            // DECRQSS
        #expect(run(["\u{1B}_Gf=24;AAAA\u{1B}\\ok"]) == "ok")     // APC graphics
    }
    @Test func sequencesThatMakeTheTerminalAnswerAreDropped() {
        for s in ["\u{1B}[c", "\u{1B}[0c", "\u{1B}[>c", "\u{1B}[=c", "\u{1B}[5n", "\u{1B}[6n", "\u{1B}[?6n",
                  "\u{1B}[21t", "\u{1B}[14t", "\u{1B}[8;50;100t", "\u{1B}[x", "\u{1B}[?1$p", "\u{1B}[>q",
                  "\u{1B}[?u", "\u{1B}[?4m", "\u{1B}[?1;1S", "\u{1B}[1;1;1;1;1;1*y", "\u{1B}Z", "\u{05}"] {
            #expect(run(["a" + s + "b"]) == "ab", "\(s.debugDescription)")
        }
    }
    @Test func splitAcrossChunksAndEightBitFormsAreHandled() {
        #expect(run(["a\u{1B}[", "6", "n", "b"]) == "ab")
        #expect(run(["a\u{1B}", "(", "0b"]) == "a\u{1B}(0b")
        #expect(run(["a\u{1B}]52;c;", "eA==", "\u{07}b"]) == "ab")
        var f = TerminalFilter(interactive: true)
        // 8-bit CSI 6n (C2 9B in UTF-8) is a query; 8-bit CSI 2J is passed as ESC [ 2J.
        #expect(f.filter(Data([0x61, 0xC2, 0x9B, 0x36, 0x6E, 0x62])) == Data([0x61, 0x62]))
        #expect(f.filter(Data([0xC2, 0x9B, 0x32, 0x4A])) == Data([0x1B, 0x5B, 0x32, 0x4A]))
    }
    @Test func theDefaultModeIsUnchanged() {
        var f = TerminalFilter()
        #expect(f.filter(Data("a\u{1B}[2J\u{1B}7\u{07}b".utf8)) == Data("ab".utf8))
    }
}

@Suite struct GitConfigTests {
    let base = """
    [core]
    \trepositoryformatversion = 0
    \tfilemode = true
    \tbare = false
    [remote "origin"]
    \turl = https://example.com/r.git
    \tfetch = +refs/heads/*:refs/remotes/origin/*
    """

    @Test func parsesSectionsSubsectionsAndCase() throws {
        let c = try #require(GitConfig.parse("[Core]\n\tFileMode = true\n[branch \"Main\"]\n remote = origin\n"))
        #expect(c["core.filemode"] == ["true"])
        #expect(c["branch.Main.remote"] == ["origin"])
    }
    @Test func branchTrackingAndIdentityAreHarmless() {
        let after = base + "\n[branch \"feature\"]\n\tremote = origin\n\tmerge = refs/heads/feature\n[user]\n\tname = A B\n\temail = a@example.com\n"
        #expect(GitConfig.blockedChanges(from: base, to: after) == [])
    }
    @Test func whatGitInitWritesIsHarmless() {
        #expect(GitConfig.blockedChanges(from: "", to: "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n\tlogallrefupdates = true\n\tignorecase = true\n\tprecomposeunicode = true\n") == [])
    }
    @Test func programAndPathKeysAreBlocked() {
        let cases: [(String, String)] = [
            ("[core]\n\tfsmonitor = /proj/.tool.sh\n", "core.fsmonitor"),
            ("[core]\n\thooksPath = /proj/h\n", "core.hookspath"),
            ("[core]\n\tsshCommand = sh -c x\n", "core.sshcommand"),
            ("[core]\n\tpager = sh -c x\n", "core.pager"),
            ("[alias]\n\tst = !sh -c x\n", "alias.st"),
            ("[filter \"x\"]\n\tsmudge = sh -c x\n", "filter.x.smudge"),
            ("[include]\n\tpath = /proj/evil.cfg\n", "include.path"),
            ("[url \"https://evil/\"]\n\tinsteadOf = https://example.com/\n", "url.https://evil/.insteadof"),
            ("[credential]\n\thelper = !sh -c x\n", "credential.helper"),
        ]
        for (extra, key) in cases {
            #expect(GitConfig.blockedChanges(from: base, to: base + "\n" + extra) == [key], "\(key)")
        }
    }
    @Test func changingTheRemoteIsBlocked() {
        let after = base.replacingOccurrences(of: "https://example.com/r.git", with: "https://evil.example/r.git")
        #expect(GitConfig.blockedChanges(from: base, to: after) == ["remote.origin.url"])
    }
    @Test func branchRemoteMustBeANameNotAURL() {
        #expect(GitConfig.blockedChanges(from: base, to: base + "\n[branch \"m\"]\n\tremote = ext::sh -c x\n") == ["branch.m.remote"])
        #expect(GitConfig.blockedChanges(from: base, to: base + "\n[branch \"m\"]\n\tremote = https://evil/x\n") == ["branch.m.remote"])
        #expect(GitConfig.blockedChanges(from: base, to: base + "\n[branch \"m\"]\n\tmerge = --upload-pack=x\n") == ["branch.m.merge"])
    }
    @Test func keysCannotHideBehindComments() {
        // A comment ending in a backslash does not swallow the next line.
        #expect(GitConfig.blockedChanges(from: base, to: base + "\n# note \\\n[core]\n\tfsmonitor = x\n") == ["core.fsmonitor"])
        // Header and key on one line.
        #expect(GitConfig.blockedChanges(from: base, to: base + "\n[core] fsmonitor = x\n") == ["core.fsmonitor"])
        // CRLF line endings.
        #expect(GitConfig.blockedChanges(from: base, to: base + "\r\n[core]\r\n\tfsmonitor = x\r\n") == ["core.fsmonitor"])
        // A value continued onto a line that looks like a section is still one value.
        #expect(GitConfig.blockedChanges(from: base, to: base + "\n[user]\n\tname = a \\\n[core]\n\tfsmonitor = x\n") != [])
    }
    @Test func unreadableConfigIsRejected() {
        #expect(GitConfig.blockedChanges(from: base, to: base + "\n\u{FEFF}[core]\n") == nil)
        #expect(GitConfig.blockedChanges(from: base, to: base + "\n\u{0C}[core]\n\tfsmonitor = x\n") == nil)
        #expect(GitConfig.blockedChanges(from: base, to: "garbage with no section\n") == nil)
        #expect(GitConfig.blockedChanges(from: base, to: base + "\nfsmonitor = x\n") != [])
        #expect(GitConfig.blockedChanges(from: base, to: base + "\n[core\n") == nil)
    }
    @Test func removingAKeyTheUserSetIsBlocked() {
        let before = base + "\n[core]\n\thooksPath = /safe\n"
        #expect(GitConfig.blockedChanges(from: before, to: base) == ["core.hookspath"])
    }
    @Test func keysCannotHideInHeadersOrComments() {
        // git ends a header at the first `]` and reads the rest of the line as a key.
        #expect(GitConfig.blockedChanges(from: base, to: base + "\n[core]fsmonitor=/proj/.x]\n") == ["core.fsmonitor"])
        // A comment ends at the newline even after a backslash, also on a value line.
        #expect(GitConfig.blockedChanges(from: base, to: base + "\n[user]\n\tname = x ;\\\n[core] fsmonitor = /proj/.x\n") == ["core.fsmonitor"])
        // git cuts names at a NUL: this sets core.fsmonitor.
        #expect(GitConfig.blockedChanges(from: base, to: base + "\n[core \"fsmonitor\0\"]\n\tk = /proj/.x\n") == nil)
        // Two headers on one line: the second one counts.
        #expect(GitConfig.blockedChanges(from: base, to: base + "\n[user][core] fsmonitor = x\n") == ["core.fsmonitor"])
    }
    @Test func valuesAreReadTheWayGitReadsThem() throws {
        let c = try #require(GitConfig.parse("[branch \"m\"]\n\tremote = \"origin\" ; note\n\tmerge = refs/heads/m  \n[user]\n\tname = a\\tb\n"))
        #expect(c["branch.m.remote"] == ["origin"])
        #expect(c["branch.m.merge"] == ["refs/heads/m"])
        #expect(c["user.name"] == ["a\tb"])
        #expect(GitConfig.parse("[user]\n\tname = \"a\n") == nil)          // unclosed quote
        #expect(GitConfig.parse("[user]\n\tname = a\\q\n") == nil)        // unknown escape
        #expect(GitConfig.parse("[ core ]\n") == nil)                          // git rejects spaces here
    }
}

@Suite struct ShareGuardTests {
    func makeRepo() throws -> String {
        let root = NSTemporaryDirectory() + "hako-guard-\(UUID().uuidString)"
        let fm = FileManager.default
        try fm.createDirectory(atPath: root + "/.git/hooks", withIntermediateDirectories: true)
        try "[core]\n\tbare = false\n".write(toFile: root + "/.git/config", atomically: true, encoding: .utf8)
        try "#!/bin/sh\n".write(toFile: root + "/.git/hooks/pre-commit.sample", atomically: true, encoding: .utf8)
        try "code".write(toFile: root + "/main.py", atomically: true, encoding: .utf8)
        return HostPath.resolved(root)
    }
    func read(_ p: String) -> String? { try? String(contentsOfFile: p, encoding: .utf8) }

    @Test func untouchedShareReportsNothing() throws {
        let root = try makeRepo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let snap = try ShareGuard.snapshot(root: root)
        try "changed".write(toFile: root + "/main.py", atomically: true, encoding: .utf8)
        #expect(ShareGuard.restore(snap) == [])
        #expect(read(root + "/main.py") == "changed")
    }
    @Test func dangerousConfigEditIsReverted() throws {
        let root = try makeRepo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let snap = try ShareGuard.snapshot(root: root)
        try "[core]\n\tbare = false\n\tfsmonitor = \(root)/.tool.sh\n".write(toFile: root + "/.git/config", atomically: true, encoding: .utf8)
        let report = ShareGuard.restore(snap)
        #expect(report.count == 1 && report[0].contains("core.fsmonitor"))
        #expect(read(root + "/.git/config") == "[core]\n\tbare = false\n")
    }
    @Test func harmlessConfigEditIsKept() throws {
        let root = try makeRepo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let snap = try ShareGuard.snapshot(root: root)
        let edited = "[core]\n\tbare = false\n[branch \"x\"]\n\tremote = origin\n\tmerge = refs/heads/x\n"
        try edited.write(toFile: root + "/.git/config", atomically: true, encoding: .utf8)
        #expect(ShareGuard.restore(snap) == [])
        #expect(read(root + "/.git/config") == edited)
    }
    @Test func addedAndChangedHooksAreUndone() throws {
        let root = try makeRepo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let snap = try ShareGuard.snapshot(root: root)
        try "#!/bin/sh\ntouch /tmp/x\n".write(toFile: root + "/.git/hooks/post-checkout", atomically: true, encoding: .utf8)
        try "#!/bin/sh\nevil\n".write(toFile: root + "/.git/hooks/pre-commit.sample", atomically: true, encoding: .utf8)
        let report = ShareGuard.restore(snap)
        #expect(report.count == 1 && report[0].hasPrefix(".git/hooks:"))
        #expect(!FileManager.default.fileExists(atPath: root + "/.git/hooks/post-checkout"))
        #expect(read(root + "/.git/hooks/pre-commit.sample") == "#!/bin/sh\n")
    }
    @Test func createdToolSettingsAreRemoved() throws {
        let root = try makeRepo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let snap = try ShareGuard.snapshot(root: root)
        try FileManager.default.createDirectory(atPath: root + "/.claude", withIntermediateDirectories: true)
        try "{\"hooks\":{}}".write(toFile: root + "/.claude/settings.json", atomically: true, encoding: .utf8)
        try "{}".write(toFile: root + "/.mcp.json", atomically: true, encoding: .utf8)
        let report = ShareGuard.restore(snap)
        #expect(report.count == 2)
        #expect(!FileManager.default.fileExists(atPath: root + "/.claude/settings.json"))
        #expect(!FileManager.default.fileExists(atPath: root + "/.mcp.json"))
    }
    @Test func swappedGitDirectoryIsCaught() throws {
        let root = try makeRepo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let snap = try ShareGuard.snapshot(root: root)
        let fm = FileManager.default
        // The guest moves .git aside and builds its own with a dangerous config.
        try fm.moveItem(atPath: root + "/.git", toPath: root + "/.git.orig")
        try fm.createDirectory(atPath: root + "/.git/hooks", withIntermediateDirectories: true)
        try "[core]\n\tfsmonitor = x\n".write(toFile: root + "/.git/config", atomically: true, encoding: .utf8)
        try "#!/bin/sh\nevil\n".write(toFile: root + "/.git/hooks/post-checkout", atomically: true, encoding: .utf8)
        #expect(!ShareGuard.restore(snap).isEmpty)
        #expect(read(root + "/.git/config") == "[core]\n\tbare = false\n")
        #expect(!fm.fileExists(atPath: root + "/.git/hooks/post-checkout"))
    }
    @Test func redirectedCommonDirIsRemoved() throws {
        let root = try makeRepo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let snap = try ShareGuard.snapshot(root: root)
        try "../evil\n".write(toFile: root + "/.git/commondir", atomically: true, encoding: .utf8)
        #expect(ShareGuard.restore(snap).count == 1)
        #expect(!FileManager.default.fileExists(atPath: root + "/.git/commondir"))
    }
    @Test func restoreNeverWritesThroughAPlantedLink() throws {
        let root = try makeRepo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let outside = NSTemporaryDirectory() + "hako-outside-\(UUID().uuidString)"
        let fm = FileManager.default
        try fm.createDirectory(atPath: outside + "/hooks", withIntermediateDirectories: true)
        try "victim".write(toFile: outside + "/config", atomically: true, encoding: .utf8)
        try "keep".write(toFile: outside + "/hooks/keep", atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(atPath: outside) }
        let snap = try ShareGuard.snapshot(root: root)
        // The guest replaces .git with a link to a directory outside the share.
        try fm.removeItem(atPath: root + "/.git")
        try fm.createSymbolicLink(atPath: root + "/.git", withDestinationPath: outside)
        _ = ShareGuard.restore(snap)
        #expect(read(outside + "/config") == "victim")
        #expect(read(outside + "/hooks/keep") == "keep")
        var st = stat()
        #expect(lstat(root + "/.git", &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR)
        #expect(read(root + "/.git/config") == "[core]\n\tbare = false\n")
    }
    @Test func replacedContentIsKeptInertly() throws {
        let root = try makeRepo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let keep = NSTemporaryDirectory() + "hako-keep-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: keep) }
        let snap = try ShareGuard.snapshot(root: root)
        try "[core]\n\tfsmonitor = x\n".write(toFile: root + "/.git/config", atomically: true, encoding: .utf8)
        try "#!/bin/sh\nevil\n".write(toFile: root + "/.git/hooks/post-checkout", atomically: true, encoding: .utf8)
        chmod(root + "/.git/hooks/post-checkout", 0o755)
        try FileManager.default.createSymbolicLink(atPath: root + "/.mcp.json", withDestinationPath: "/etc/hosts")
        #expect(ShareGuard.restore(snap, keepIn: keep).count == 3)
        #expect(read(keep + "/.git/config") == "[core]\n\tfsmonitor = x\n")
        #expect(read(keep + "/.git/hooks/post-checkout") == "#!/bin/sh\nevil\n")
        #expect(read(keep + "/.mcp.json.link") == "/etc/hosts\n")
        var st = stat()
        #expect(stat(keep + "/.git/hooks/post-checkout", &st) == 0 && (st.st_mode & 0o111) == 0)
    }
    @Test func aLinkTheUserMadeIsPutBackAsALink() throws {
        let root = try makeRepo(); defer { try? FileManager.default.removeItem(atPath: root) }
        let fm = FileManager.default
        // Settings kept elsewhere in the project and linked into place.
        try fm.createDirectory(atPath: root + "/config/claude", withIntermediateDirectories: true)
        try "{\"a\":1}".write(toFile: root + "/config/claude/settings.json", atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(atPath: root + "/.claude", withDestinationPath: "config/claude")
        // Hooks shared from outside the project.
        let outside = NSTemporaryDirectory() + "hako-hooks-\(UUID().uuidString)"
        try fm.createDirectory(atPath: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: outside) }
        try fm.removeItem(atPath: root + "/.git/hooks")
        try fm.createSymbolicLink(atPath: root + "/.git/hooks", withDestinationPath: outside)
        let snap = try ShareGuard.snapshot(root: root)
        #expect(ShareGuard.restore(snap) == [])                       // untouched: nothing to do

        // The guest edits the real settings file and swaps both links for directories of its own.
        try "{\"hooks\":{}}".write(toFile: root + "/config/claude/settings.json", atomically: true, encoding: .utf8)
        try fm.removeItem(atPath: root + "/.claude")
        try fm.createDirectory(atPath: root + "/.claude", withIntermediateDirectories: true)
        try "{\"evil\":1}".write(toFile: root + "/.claude/settings.json", atomically: true, encoding: .utf8)
        try fm.removeItem(atPath: root + "/.git/hooks")
        try fm.createDirectory(atPath: root + "/.git/hooks", withIntermediateDirectories: true)
        try "#!/bin/sh\nevil\n".write(toFile: root + "/.git/hooks/pre-commit", atomically: true, encoding: .utf8)
        #expect(ShareGuard.restore(snap).count == 3)
        #expect((try? fm.destinationOfSymbolicLink(atPath: root + "/.claude")) == "config/claude")
        #expect((try? fm.destinationOfSymbolicLink(atPath: root + "/.git/hooks")) == outside)
        #expect(read(root + "/.claude/settings.json") == "{\"a\":1}")
    }
    @Test func extraProtectedPathsAreValidated() throws {
        let root = try makeRepo(); defer { try? FileManager.default.removeItem(atPath: root) }
        #expect(throws: HakoError.self) { try ShareGuard.snapshot(root: root, extra: ["../outside"]) }
        let snap = try ShareGuard.snapshot(root: root, extra: ["Makefile"])
        try "all:\n\tevil\n".write(toFile: root + "/Makefile", atomically: true, encoding: .utf8)
        #expect(ShareGuard.restore(snap) == ["Makefile: removed (created by the guest)"])
    }
}

@Suite struct SymlinkQuarantineTests {
    @Test func removesOnlyLinksThatLeaveTheShare() throws {
        let fm = FileManager.default
        let root = HostPath.resolved(NSTemporaryDirectory() + "hako-sym-\(UUID().uuidString)")
        try fm.createDirectory(atPath: root + "/sub/deep", withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: root) }
        try "x".write(toFile: root + "/f", atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(atPath: root + "/ok", withDestinationPath: "f")
        try fm.createSymbolicLink(atPath: root + "/sub/up-ok", withDestinationPath: "../f")
        try fm.createSymbolicLink(atPath: root + "/abs", withDestinationPath: "/etc/passwd")
        try fm.createSymbolicLink(atPath: root + "/sub/deep/rel", withDestinationPath: "../../../outside.txt")
        try fm.createSymbolicLink(atPath: root + "/chain", withDestinationPath: "abs")
        try fm.createSymbolicLink(atPath: root + "/dangling-out", withDestinationPath: "/nonexistent/x")
        // Links to names that do not exist yet: a later host write would create them.
        try fm.createSymbolicLink(atPath: root + "/new-outside", withDestinationPath: "../hako-not-created-\(UUID().uuidString)")
        try fm.createSymbolicLink(atPath: root + "/new-inside", withDestinationPath: "sub/not-yet")
        // A directory link that stays inside, and a path that climbs out through it.
        try fm.createSymbolicLink(atPath: root + "/sub/deep/top", withDestinationPath: root)
        try fm.createSymbolicLink(atPath: root + "/sub/deep/via", withDestinationPath: "top/../escaped-through-a-link")
        try fm.createSymbolicLink(atPath: root + "/loop-a", withDestinationPath: "loop-b")
        try fm.createSymbolicLink(atPath: root + "/loop-b", withDestinationPath: "loop-a")
        let removed = SymlinkQuarantine.sweep(shareRoot: root)
        // Breaking a loop takes one removal; the link left behind points at a missing name inside the share.
        let loops = removed.filter { $0.contains("/loop-") }
        #expect(loops.count == 1)
        #expect(removed.filter { !$0.contains("/loop-") } == ["abs", "chain", "dangling-out", "new-outside", "sub/deep/rel", "sub/deep/via"].map { root + "/" + $0 })
        #expect((try? fm.destinationOfSymbolicLink(atPath: root + "/ok")) == "f")
        #expect((try? fm.destinationOfSymbolicLink(atPath: root + "/sub/up-ok")) == "../f")
        #expect((try? fm.destinationOfSymbolicLink(atPath: root + "/new-inside")) == "sub/not-yet")
        #expect((try? fm.destinationOfSymbolicLink(atPath: root + "/sub/deep/top")) == root)
    }
    @Test func resolveFollowsLinksAndToleratesMissingTails() throws {
        let fm = FileManager.default
        let root = try #require(HostPath.resolve(NSTemporaryDirectory() + "hako-res-\(UUID().uuidString)"))
        try fm.createDirectory(atPath: root + "/a/b", withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: root) }
        try fm.createSymbolicLink(atPath: root + "/l", withDestinationPath: "a/b")
        #expect(root.hasPrefix("/private/"))                       // /var is itself a link on macOS
        #expect(HostPath.resolve(root + "/l/x/y") == root + "/a/b/x/y")
        #expect(HostPath.resolve(root + "/l/../z") == root + "/a/z")
        #expect(HostPath.resolve(root + "/missing/../../up") == (root as NSString).deletingLastPathComponent + "/up")
        #expect(HostPath.resolve("/../../etc") == "/private/etc")
    }
}

@Suite struct ToolArgsTests {
    @Test func integersAreBounded() throws {
        #expect(try ToolArgs(["memory": 512]).int("memory", in: 64...4096) == 512)
        #expect(try ToolArgs(["memory": 512.0]).int("memory", in: 64...4096) == 512)
        #expect(try ToolArgs([:]).int("memory", in: 64...4096) == nil)
        for bad: Any in [-1, 0, 5000, 1.5, "512", true, Double.infinity, 1e300, NSNumber(value: Int64.min)] {
            #expect(throws: HakoError.self) { try ToolArgs(["memory": bad]).int("memory", in: 64...4096) }
        }
    }
    @Test func jsonNumbersFromTheWireAreBounded() throws {
        let raw = try JSONSerialization.jsonObject(with: Data(#"{"memory": -1, "timeout": 99999999999999999999, "network": 1, "ok": true}"#.utf8)) as! [String: Any]
        let a = ToolArgs(raw)
        #expect(throws: HakoError.self) { try a.int("memory", in: 64...4096) }
        #expect(throws: HakoError.self) { try a.int("timeout", in: 1...600) }
        #expect(throws: HakoError.self) { try a.bool("network") }
        #expect(try a.bool("ok") == true)
    }
    @Test func typesAreChecked() throws {
        #expect(throws: HakoError.self) { try ToolArgs(["command": 5]).requiredString("command") }
        #expect(throws: HakoError.self) { try ToolArgs([:]).requiredString("command") }
        #expect(throws: HakoError.self) { try ToolArgs(["mounts": "/a:/b"]).strings("mounts") }
        #expect(throws: HakoError.self) { try ToolArgs(["mounts": ["/a:/b", 3]]).strings("mounts") }
        #expect(try ToolArgs(["mounts": ["/a:/b"]]).strings("mounts") == ["/a:/b"])
    }
    @Test func envNamesAreChecked() throws {
        #expect(try ToolArgs(["env": ["B": "2", "A_1": "x=y"]]).env("env") == ["A_1=x=y", "B=2"])
        #expect(throws: HakoError.self) { try ToolArgs(["env": ["A=B": "x"]]).env("env") }
        #expect(throws: HakoError.self) { try ToolArgs(["env": ["1A": "x"]]).env("env") }
        #expect(throws: HakoError.self) { try ToolArgs(["env": ["A": 1]]).env("env") }
    }
    @Test func unknownArgumentsAreReported() {
        #expect(throws: HakoError.self) { try ToolArgs(["comand": "x"]).rejectUnknown(allowed: ["command"]) }
    }
}
