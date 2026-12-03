import Foundation
import Testing
@testable import HakoCore

/// hako must never accept a config that git reads differently. Each input goes
/// through both hako's parser and `git config --list`; set HAKO_GITCONFIG_FUZZ
/// to run more generated inputs than the default.
@Suite(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/git")))
struct GitConfigDifferentialTests {
    static let handwritten: [String] = [
        "", "\n", "[core]\n", "[core]\n\tbare\n", "[core] bare = true\n", "[core]\n\tbare = true", "[Core]\n\tBare = TRUE\n",
        "[branch \"Main\"]\n\tremote = origin\n", "[branch.Main]\n\tremote = origin\n", "[a \"b]c\"]\n\tk = v\n",
        "[a \"b\\\"c\"]\n\tk = v\n", "[a \"b\\xc\"]\n\tk = v\n", "[a \"b\" ]\n", "[a  \"b\"]\n\tk\n", "[a\t\"b\"]\n\tk\n",
        "[ \"x\"]\n\tk = v\n", "[a..b]\n\tk = v\n", "[.a]\n\tk = v\n", "[a-b]\n\tk-1 = v\n", "[]\n", "[a\n", "[a \"b\n",
        "[core]fsmonitor=/x]\n", "[core]\n\tname = x ;\\\n[core] fsmonitor = /x\n", "[user][core] fsmonitor = x\n",
        "[core]\n\tk = a ; c\n", "[core]\n\tk = \"a ; c\"\n", "[core]\n\tk = a\\\n b\n", "[core]\n\tk = \"a\\\n b\"\n",
        "[core]\n\tk = a  b  \n", "[core]\n\tk =   \n", "[core]\n\tk=\n", "[core]\n\tk = \\n\\t\\b\\\\\\\"\n",
        "[core]\n\tk = \\q\n", "[core]\n\tk = \"a\n", "[core]\n\tk # c\n", "[core]\n\tk\t\n", "[core]\n\t1k = v\n",
        "[core]\n\tk_x = v\n", "k = v\n", "# c\n[core]\n\tk = v\n", "; c \\\n[core]\n", "[core] ; c\n\tk = v\n",
        "[core]\r\n\tk = v\r\n", "[core]\r\tk = v\n", "[core]\n\tk = a\rb\n", "[core]\n\tk = v\r", "\u{FEFF}[core]\n\tk = v\n",
        "[core]\n\u{FEFF}k = v\n", "\u{0C}[core]\n", "[core]\n\tk = \u{0B}v\n", "[core]\n\tk = é\n", "[cöre]\n", "[a \"é\"]\n\tk = v\n",
        "[include]\n\tpath = x\n", "[core]\n\tk = a\n\tk = b\n\tK = c\n", "[a \"B\"]\n\tk = 1\n[a \"b\"]\n\tk = 2\n",
    ]

    static let pieces: [String] = [
        "[", "]", "\"", "\\", ";", "#", "=", "\n", "\r\n", "\r", " ", "\t", "core", "Core", "fsmonitor", "user", "name", ".", "-",
        "x", "1", "é", "\\n", "\\q", "[core]", "[user]", "[branch \"m\"]", " = ", "k", "\\\n", "\u{FEFF}", "\u{0C}",
    ]

    /// What git reads from `bytes`, or nil when git refuses them.
    static func gitReads(_ bytes: [UInt8], in dir: URL) throws -> [String: [String]]? {
        let file = dir.appendingPathComponent("config")
        try Data(bytes).write(to: file)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["config", "-f", file.path, "--list", "--null"]
        p.environment = ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "HOME": dir.path, "PATH": "/usr/bin:/bin"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        try? out.fileHandleForReading.close()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        var result: [String: [String]] = [:]
        for rec in data.split(separator: 0) {
            let r = [UInt8](rec)
            if let nl = r.firstIndex(of: 0x0A) {
                result[String(decoding: r[..<nl], as: UTF8.self), default: []].append(String(decoding: r[(nl + 1)...], as: UTF8.self))
            } else {
                result[String(decoding: r, as: UTF8.self), default: []].append("true")   // a key with no value
            }
        }
        return result
    }

    /// Runs one input through both parsers; returns a description of any disagreement.
    static func compare(_ text: String, in dir: URL) throws -> String? {
        let bytes = Array(text.utf8)
        let ours = GitConfig.parse(bytes: bytes)
        let git = try gitReads(bytes, in: dir)
        if ours == git { return nil }
        if ours == nil { return "hako refuses what git reads: \(text.debugDescription) git=\(git!)" }
        return "hako reads \(ours!) but git reads \(git.map { "\($0)" } ?? "nothing (error)"): \(text.debugDescription)"
    }

    // The git runs block, so they go off Swift's thread pool (see `blocking`);
    // issues are recorded back here, where the test's context is.
    @Test func agreesWithGitOnHandwrittenInputs() async throws {
        let (problems, parsedByBoth) = try await blocking { () throws -> ([String], Int) in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hako-gitcfg-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            var problems: [String] = [], parsedByBoth = 0
            for text in Self.handwritten {
                if let problem = try Self.compare(text, in: dir) { problems.append(problem) }
                if GitConfig.parse(text) != nil { parsedByBoth += 1 }
            }
            return (problems, parsedByBoth)
        }
        for p in problems { Issue.record("\(p)") }
        #expect(parsedByBoth > Self.handwritten.count / 3, "most handwritten inputs should parse; otherwise the test proves little")
    }

    @Test func agreesWithGitOnGeneratedInputs() async throws {
        let count = Int(ProcessInfo.processInfo.environment["HAKO_GITCONFIG_FUZZ"] ?? "") ?? 300
        let (problems, failures, parsedByBoth) = try await blocking { () throws -> ([String], Int, Int) in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hako-gitcfg-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            var state: UInt64 = 0x9E37_79B9_7F4A_7C15
            func next() -> UInt64 {   // SplitMix64, so failures reproduce
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
            var problems: [String] = [], failures = 0, parsedByBoth = 0
            for _ in 0..<count {
                var text = ""
                for _ in 0..<(1 + Int(next() % 14)) { text += Self.pieces[Int(next() % UInt64(Self.pieces.count))] }
                if let problem = try Self.compare(text, in: dir) {
                    failures += 1
                    if failures <= 10 { problems.append(problem) }
                }
                if GitConfig.parse(text) != nil { parsedByBoth += 1 }
            }
            return (problems, failures, parsedByBoth)
        }
        for p in problems { Issue.record("\(p)") }
        #expect(failures == 0, "\(failures) of \(count) generated inputs disagree with git")
        #expect(parsedByBoth > count / 20, "too few generated inputs parse for the comparison to mean much")
    }
}
