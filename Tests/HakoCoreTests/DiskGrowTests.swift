import Foundation
import Testing
@testable import HakoCore

@Suite struct E2fsPackageDirTests {
    @Test func homebrewKeg() {
        #expect(E2fsSandbox.packageDir(ofTool: "/opt/homebrew/Cellar/e2fsprogs/1.47.4/sbin/e2fsck") == "/opt/homebrew/Cellar/e2fsprogs/1.47.4")
        #expect(E2fsSandbox.packageDir(ofTool: "/usr/local/Cellar/e2fsprogs/1.47.4/sbin/resize2fs") == "/usr/local/Cellar/e2fsprogs/1.47.4")
    }

    @Test func nixStorePath() {
        #expect(E2fsSandbox.packageDir(ofTool: "/nix/store/abc123-e2fsprogs-1.47.4-bin/bin/e2fsck") == "/nix/store/abc123-e2fsprogs-1.47.4-bin")
    }

    @Test func toolDirectoryUnderAPrefix() {
        #expect(E2fsSandbox.packageDir(ofTool: "/opt/local/sbin/e2fsck") == "/opt/local/sbin")
        #expect(E2fsSandbox.packageDir(ofTool: "/usr/local/sbin/e2fsck") == "/usr/local/sbin")
    }

    @Test func neverAWholePrefixOrStore() {
        for exe in ["/usr/local/e2fsck", "/opt/local/e2fsck", "/opt/homebrew/e2fsck", "/nix/store/e2fsck",
                    "/nix/store/abc-e2fsprogs", "/opt/homebrew/Cellar/e2fsck", "/opt/homebrew/Cellar/e2fsprogs/e2fsck"] {
            #expect(E2fsSandbox.packageDir(ofTool: exe) == nil, "\(exe)")
        }
    }

    @Test func outsidePackageRootsOrNotResolved() {
        for exe in ["/usr/sbin/e2fsck", "/Users/me/bin/e2fsck", "e2fsck", "", "/", "/tmp/opt/homebrew/Cellar/e2fsprogs/1/sbin/e2fsck",
                    "/opt/homebrew/../../Users/me/e2fsck", "/opt/homebrew/Cellar/e2fsprogs/../../../../Users/me/sbin/e2fsck",
                    "/usr/local/./e2fsck", "/opt/homebrewx/sbin/e2fsck"] {
            #expect(E2fsSandbox.packageDir(ofTool: exe) == nil, "\(exe)")
        }
    }
}

@Suite struct E2fsOtoolTests {
    @Test func realOutput() {
        let out = """
            /opt/homebrew/Cellar/e2fsprogs/1.47.4/sbin/e2fsck:
            \t/opt/homebrew/opt/gettext/lib/libintl.8.dylib (compatibility version 13.0.0, current version 13.6.0)
            \t/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation (compatibility version 150.0.0, current version 5027.0.69)
            \t/opt/homebrew/Cellar/e2fsprogs/1.47.4/lib/libext2fs.2.1.dylib (compatibility version 1.0.0, current version 2.1.0)
            \t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1359.0.0)

            """
        #expect(E2fsSandbox.linkedLibraries(otoolOutput: out) == [
            "/opt/homebrew/opt/gettext/lib/libintl.8.dylib",
            "/opt/homebrew/Cellar/e2fsprogs/1.47.4/lib/libext2fs.2.1.dylib",
        ])
    }

    @Test func universalBinaryHeadersAndRpath() {
        let out = """
            /opt/local/sbin/e2fsck (architecture x86_64):
            \t@rpath/libext2fs.2.dylib (compatibility version 1.0.0, current version 2.1.0)
            \t/opt/local/lib/libintl.8.dylib (compatibility version 13.0.0, current version 13.6.0, weak)
            /opt/local/sbin/e2fsck (architecture arm64):
            \t/opt/local/lib/libintl.8.dylib (compatibility version 13.0.0, current version 13.6.0)
            """
        #expect(E2fsSandbox.linkedLibraries(otoolOutput: out) == ["/opt/local/lib/libintl.8.dylib", "/opt/local/lib/libintl.8.dylib"])
    }

    @Test func pathsWithParenthesesAndSpaces() {
        let out = "x:\n\t/opt/homebrew/lib/odd (dir)/lib x.dylib (compatibility version 1.0.0, current version 1.0.0)\n"
        #expect(E2fsSandbox.linkedLibraries(otoolOutput: out) == ["/opt/homebrew/lib/odd (dir)/lib x.dylib"])
    }

    @Test func errorsAndGarbageGiveNothing() {
        #expect(E2fsSandbox.linkedLibraries(otoolOutput: "") == [])
        #expect(E2fsSandbox.linkedLibraries(otoolOutput: "error: /x: file not found\n") == [])
        #expect(E2fsSandbox.linkedLibraries(otoolOutput: "/x:\n\tnot a path\n\t\n") == [])
    }
}

@Suite struct E2fsProfileTests {
    let exe = "/opt/homebrew/Cellar/e2fsprogs/1.47.4/sbin/e2fsck"

    @Test func deniesByDefaultAndScopesWrites() throws {
        let p = try E2fsSandbox.profile(tool: exe, libraries: [], image: "/Users/me/.hako/commits/a.ext4")
        #expect(p.hasPrefix("(version 1)(deny default)"))
        #expect(p.contains("(allow process-exec (literal \"\(exe)\"))"))
        #expect(p.contains("(subpath \"/opt/homebrew/Cellar/e2fsprogs/1.47.4\")"))
        #expect(p.contains("(allow file-write* (literal \"/Users/me/.hako/commits/a.ext4\") (literal \"/dev/null\"))"))
        #expect(!p.contains("/Users/me\")"))
        #expect(!p.contains("allow default"))
    }

    @Test func librariesOnlyFromPackageRoots() throws {
        let p = try E2fsSandbox.profile(tool: exe, libraries: [
            "/opt/homebrew/Cellar/gettext/0.26/lib/libintl.8.dylib",
            "/Users/me/.ssh/id_ed25519",
            "/opt/homebrew/../../Users/me/.ssh/id_ed25519",
        ], image: "/i.ext4")
        #expect(p.contains("(literal \"/opt/homebrew/Cellar/gettext/0.26/lib/libintl.8.dylib\")"))
        #expect(!p.contains(".ssh"))
    }

    @Test func refusesToolsOutsidePackageRoots() {
        #expect(throws: HakoError.self) { try E2fsSandbox.profile(tool: "/Users/me/e2fsck", libraries: [], image: "/i.ext4") }
        #expect(throws: HakoError.self) { try E2fsSandbox.profile(tool: "/usr/local/e2fsck", libraries: [], image: "/i.ext4") }
    }

    @Test func quotesAndBackslashesStayInsideTheLiteral() throws {
        let image = #"/Users/me/x") (allow default) (literal "\.ext4"#
        let p = try E2fsSandbox.profile(tool: exe, libraries: [], image: image)
        #expect(p.contains(#"(literal "/Users/me/x\") (allow default) (literal \"\\.ext4")"#))
        #expect(try E2fsSandbox.literal(#"a"b\c"#) == #""a\"b\\c""#)
        #expect(try E2fsSandbox.literal(#"\""#) == #""\\\"""#)
    }

    @Test func refusesControlCharacters() {
        for bad in ["/i\n.ext4", "/i\r.ext4", "/i\u{1B}.ext4", "/i\u{0}.ext4", "/i\u{7F}.ext4", "/i\u{9B}.ext4"] {
            #expect(throws: HakoError.self, "\(bad.debugDescription)") { try E2fsSandbox.profile(tool: exe, libraries: [], image: bad) }
        }
        #expect(throws: HakoError.self) {
            try E2fsSandbox.profile(tool: exe, libraries: ["/opt/homebrew/lib/a\n(allow default)"], image: "/i.ext4")
        }
    }
}

@Suite struct E2fsOutputTests {
    func printable(_ s: String, limit: Int = E2fsSandbox.outputLimit) -> String {
        let b = CappedBuffer(limit: limit)
        b.append(Data(s.utf8))
        return E2fsSandbox.printable(b)
    }

    @Test func keepsOrdinaryOutput() {
        let s = "e2fsck 1.47.4 (6-Mar-2025)\nPass 1: Checking inodes\n\tbad block\n"
        #expect(printable(s) == "e2fsck 1.47.4 (6-Mar-2025)\nPass 1: Checking inodes\n\tbad block")
    }

    @Test func removesEscapeSequencesAndControls() {
        let hostile = "ok\u{1B}]52;c;cm0gLXJmIH4=\u{07}\u{1B}[2J\u{1B}[31mred\u{1B}[0m\u{1B}P+q544e\u{1B}\\\r\u{8}fake\u{5}\u{9B}6n\u{202E}evil"
        let out = printable(hostile)
        #expect(!out.unicodeScalars.contains { $0.value < 0x20 && $0 != "\n" && $0 != "\t" })
        #expect(!out.unicodeScalars.contains { $0.value == 0x7F || (0x80...0x9F).contains($0.value) || $0 == "\u{202E}" })
        #expect(out.contains("red") && out.contains("fake") && out.contains("evil"))
    }

    @Test func invalidUTF8IsReplaced() {
        let b = CappedBuffer(limit: 100)
        b.append(Data([0x61, 0xC2, 0x9B, 0x36, 0x6E, 0xFF, 0x1B, 0x62]))
        let out = E2fsSandbox.printable(b)
        #expect(!out.unicodeScalars.contains { $0.value == 0x1B || $0.value == 0x9B })
        #expect(out.hasPrefix("a") && out.hasSuffix("b"))
    }

    @Test func isBounded() {
        let out = printable(String(repeating: "x", count: 1_000_000) + "\nthe real error")
        #expect(out.utf8.count < E2fsSandbox.outputLimit + 100)
        #expect(out.hasSuffix("the real error"))
        #expect(out.contains("bytes of output dropped"))
    }
}
