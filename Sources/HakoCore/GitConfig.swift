import Foundation

/// A reader for git's config file format, used only to decide whether a guest's
/// edit to `.git/config` is harmless. It follows git's own parser (config.c in
/// git 2.50) byte for byte, and gives up wherever git would report an error.
public enum GitConfig {
    /// Parses config text into `section[.subsection].key` → values, keys spelled
    /// the way git compares them (section and key lowercased, subsection kept).
    /// A key with no `=` has the value "true". Returns nil when git would refuse
    /// the file, or when hako cannot be sure it reads the file the way git does.
    public static func parse(_ text: String) -> [String: [String]]? { parse(bytes: Array(text.utf8)) }

    public static func parse(bytes: [UInt8]) -> [String: [String]]? {
        // git builds key names as C strings, so a NUL inside a subsection cuts the
        // name short: `[core "fsmonitor\0"] k = x` sets core.fsmonitor.
        if bytes.contains(0) { return nil }
        var r = Reader(bytes: bytes)
        var result: [String: [String]] = [:]
        var stem: [UInt8] = []           // "section." or "section.subsection."; git allows keys before any section
        var comment = false
        var bomMatched = 0, bomOpen = true
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        while true {
            let c = r.next()
            if bomOpen {
                if c == bom[bomMatched] {
                    bomMatched += 1
                    if bomMatched == bom.count { bomOpen = false }
                    continue
                }
                if bomMatched > 0 { return nil }  // git refuses a partial byte order mark
                bomOpen = false
            }
            if c == lf {
                if r.eof { return result }
                comment = false
                continue
            }
            if comment || isSpace(c) { continue }
            if c == UInt8(ascii: "#") || c == UInt8(ascii: ";") { comment = true; continue }
            if c == UInt8(ascii: "[") {
                guard let name = sectionName(&r), !name.isEmpty else { return nil }
                stem = name + [UInt8(ascii: ".")]
                continue
            }
            guard isAlpha(c) else { return nil }
            guard let (key, value) = entry(&r, first: c),
                  let name = String(validating: stem + key, as: UTF8.self) else { return nil }
            let v: String
            if let value {
                guard let s = String(validating: value, as: UTF8.self) else { return nil }
                v = s
            } else {
                v = "true"
            }
            result[name, default: []].append(v)
        }
    }

    // git's character classes (ctype.c): ASCII only; whitespace is space, tab, CR, LF.
    private static let lf = UInt8(ascii: "\n")
    private static func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D }
    private static func isAlpha(_ c: UInt8) -> Bool { (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c) }
    private static func isKeyChar(_ c: UInt8) -> Bool { isAlpha(c) || (0x30...0x39).contains(c) || c == UInt8(ascii: "-") }
    private static func lower(_ c: UInt8) -> UInt8 { (0x41...0x5A).contains(c) ? c + 0x20 : c }

    /// get_next_char: CRLF reads as LF, and the end of the text reads as LF with `eof` set.
    private struct Reader {
        let bytes: [UInt8]
        var i = 0
        var eof = false
        mutating func next() -> UInt8 {
            guard i < bytes.count else { eof = true; return lf }
            var c = bytes[i]
            i += 1
            if c == 0x0D, i < bytes.count, bytes[i] == lf { i += 1; c = lf }
            return c
        }
    }

    /// get_base_var, after the `[`: `[name]` or `[name "subsection"]`.
    private static func sectionName(_ r: inout Reader) -> [UInt8]? {
        var name: [UInt8] = []
        while true {
            let c = r.next()
            if r.eof { return nil }
            if c == UInt8(ascii: "]") { return name }
            if isSpace(c) { return subsection(&r, base: name, first: c) }
            if !isKeyChar(c) && c != UInt8(ascii: ".") { return nil }
            name.append(lower(c))
        }
    }

    /// get_extended_base_var: spaces, a quoted subsection, then `]` straight after.
    private static func subsection(_ r: inout Reader, base: [UInt8], first: UInt8) -> [UInt8]? {
        var c = first
        repeat {
            if c == lf { return nil }
            c = r.next()
        } while isSpace(c)
        guard c == UInt8(ascii: "\"") else { return nil }
        var name = base + [UInt8(ascii: ".")]
        while true {
            var c = r.next()
            if c == lf { return nil }
            if c == UInt8(ascii: "\"") { break }
            if c == UInt8(ascii: "\\") {
                c = r.next()
                if c == lf { return nil }
            }
            name.append(c)
        }
        return r.next() == UInt8(ascii: "]") ? name : nil
    }

    /// get_value: the rest of the key name, then nothing (a value of true) or `=` and a value.
    private static func entry(_ r: inout Reader, first: UInt8) -> ([UInt8], [UInt8]?)? {
        var key = [lower(first)]
        var c: UInt8
        while true {
            c = r.next()
            if r.eof || !isKeyChar(c) { break }
            key.append(lower(c))
        }
        while c == UInt8(ascii: " ") || c == UInt8(ascii: "\t") { c = r.next() }
        if c == lf { return (key, nil) }
        guard c == UInt8(ascii: "="), let value = value(&r) else { return nil }
        return (key, value)
    }

    /// parse_value: quotes, the escapes git knows, `#`/`;` comments outside quotes,
    /// backslash-newline continuation, leading and trailing blanks dropped.
    private static func value(_ r: inout Reader) -> [UInt8]? {
        var out: [UInt8] = []
        var quote = false, comment = false
        var trim = 0
        while true {
            var c = r.next()
            if c == lf {
                if quote { return nil }
                if trim > 0 { out.removeLast(out.count - trim) }
                return out
            }
            if comment { continue }
            if isSpace(c) && !quote {
                if trim == 0 { trim = out.count }
                if !out.isEmpty { out.append(c) }
                continue
            }
            if !quote && (c == UInt8(ascii: ";") || c == UInt8(ascii: "#")) { comment = true; continue }
            trim = 0
            if c == UInt8(ascii: "\\") {
                c = r.next()
                switch c {
                case lf: continue
                case UInt8(ascii: "t"): c = 0x09
                case UInt8(ascii: "b"): c = 0x08
                case UInt8(ascii: "n"): c = lf
                case UInt8(ascii: "\\"), UInt8(ascii: "\""): break
                default: return nil
                }
                out.append(c)
                continue
            }
            if c == UInt8(ascii: "\"") { quote.toggle(); continue }
            out.append(c)
        }
    }

    /// Whether a guest may set `key` to `values` in a shared repository's config.
    /// Only branch tracking and commit identity qualify, and only with values that
    /// cannot name a program, a URL or a file for git to act on.
    public static func isHarmless(key: String, values: [String]) -> Bool {
        if key == "user.name" || key == "user.email" { return true }
        // What `git init` writes. Booleans and a format number, nothing git runs.
        let bools = ["core.filemode", "core.bare", "core.logallrefupdates", "core.ignorecase", "core.precomposeunicode", "core.symlinks"]
        if bools.contains(key) { return values.allSatisfy { ["true", "false"].contains($0.lowercased()) } }
        if key == "core.repositoryformatversion" { return values.allSatisfy { $0 == "0" || $0 == "1" } }
        guard key.hasPrefix("branch."), let last = key.split(separator: ".").last else { return false }
        func plain(_ v: String, extra: String) -> Bool {
            !v.isEmpty && !v.hasPrefix("-") && v.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0)) }
        }
        switch last {
        case "remote": return values.allSatisfy { plain($0, extra: "._-") }           // a remote's name, never a URL
        case "merge": return values.allSatisfy { $0.hasPrefix("refs/") && plain($0, extra: "._-/") }
        case "rebase": return values.allSatisfy { ["true", "false", "merges"].contains($0) }
        case "description": return true
        default: return false
        }
    }

    /// Whether `key` may stay in a git directory the guest created or changed
    /// somewhere in a share (a nested clone, a new submodule or worktree). The
    /// harmless keys, plus what `git clone`, `git submodule` and `git worktree`
    /// write; nothing that names a program, a transport helper or an option.
    /// `core.worktree` is allowed only where `worktreeInside` accepts each value:
    /// a work tree elsewhere would let a checkout there write the user's files.
    public static func isSafeInNewRepository(key: String, values: [String], worktreeInside: (String) -> Bool = { _ in false }) -> Bool {
        if key == "core.worktree" { return values.allSatisfy { !$0.isEmpty && worktreeInside($0) } }
        if isHarmless(key: key, values: values) { return true }
        let parts = key.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, let last = parts.last else { return false }
        func plain(_ v: String, extra: String) -> Bool {
            !v.isEmpty && !v.hasPrefix("-") && v.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0)) }
        }
        func url(_ v: String) -> Bool {
            // `<transport>::<address>` runs a helper (ext:: runs any command); a leading dash is an option.
            !v.isEmpty && !v.hasPrefix("-") && !v.contains("::") && v.unicodeScalars.allSatisfy { $0.isASCII && $0.value > 0x20 && $0.value < 0x7F }
        }
        let bools = values.allSatisfy { ["true", "false"].contains($0.lowercased()) }
        switch (parts[0], parts.count >= 3, last) {
        case ("core", false, "sparsecheckout"), ("core", false, "sparsecheckoutcone"): return bools
        case ("extensions", false, _): return values.allSatisfy { plain($0, extra: "-_.") }
        case ("init", false, "defaultbranch"): return values.allSatisfy { plain($0, extra: "._-/") }
        case ("remote", true, "url"), ("remote", true, "pushurl"), ("submodule", true, "url"): return values.allSatisfy(url)
        case ("remote", true, "fetch"), ("remote", true, "push"): return values.allSatisfy { plain($0, extra: "+*:/._-^") }
        case ("remote", true, "promisor"), ("submodule", true, "active"): return bools
        case ("remote", true, "partialclonefilter"): return values.allSatisfy { plain($0, extra: ":._-+") }
        default: return false
        }
    }

    /// Writes `config` (as `parse` returns it) back as config text.
    public static func render(_ config: [String: [String]]) -> String {
        func quote(_ v: String) -> String {
            var out = "\""
            for c in v {
                switch c {
                case "\\": out += "\\\\"
                case "\"": out += "\\\""
                case "\n": out += "\\n"
                case "\t": out += "\\t"
                case "\u{08}": out += "\\b"
                default: out.append(c)
                }
            }
            return out + "\""
        }
        var sections: [String: [(String, String)]] = [:]
        for (key, values) in config {
            let parts = key.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2 else { continue }
            let header: String
            if parts.count == 2 {
                header = "[\(parts[0])]"
            } else {
                let sub = parts[1..<(parts.count - 1)].joined(separator: ".")
                header = "[\(parts[0]) \"\(sub.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\"]"
            }
            for v in values { sections[header, default: []].append((parts[parts.count - 1], v)) }
        }
        return sections.keys.sorted().map { h in
            h + "\n" + sections[h]!.map { "\t\($0.0) = \(quote($0.1))\n" }.joined()
        }.joined()
    }


    /// either text cannot be parsed. Empty means the edit is acceptable.
    public static func blockedChanges(from before: String, to after: String) -> [String]? {
        blockedChanges(from: Array(before.utf8), to: Array(after.utf8))
    }

    public static func blockedChanges(from before: [UInt8], to after: [UInt8]) -> [String]? {
        guard let a = parse(bytes: before), let b = parse(bytes: after) else { return nil }
        return Set(a.keys).union(b.keys)
            .filter { a[$0] != b[$0] && !isHarmless(key: $0, values: b[$0] ?? []) }
            .sorted()
    }
}
