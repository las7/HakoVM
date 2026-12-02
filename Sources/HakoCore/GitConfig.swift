import Foundation

/// A tolerant reader for git's config file format, used only to decide whether a
/// guest's edit to `.git/config` is harmless. It does not need to round-trip.
public enum GitConfig {
    /// Parses config text into `section[.subsection].key` → values, keys lowercased
    /// the way git compares them (section and key case-insensitive, subsection kept).
    /// Returns nil when the text is not something git would read the same way.
    public static func parse(_ text: String) -> [String: [String]]? {
        var result: [String: [String]] = [:]
        var section: String? = nil
        var lines = text.components(separatedBy: "\n")[...]
        while var line = lines.popFirst() {
            if line.hasSuffix("\r") { line.removeLast() }
            var t = line.trimmingCharacters(in: .whitespaces)
            // Comments end at the newline; a trailing backslash does not extend them.
            if t.isEmpty || t.hasPrefix("#") || t.hasPrefix(";") { continue }
            if !t.hasPrefix("[") {
                // In a value, a trailing backslash continues on the next line.
                while line.hasSuffix("\\"), !line.hasSuffix("\\\\"), let next = lines.popFirst() {
                    line.removeLast(); line += next
                    if line.hasSuffix("\r") { line.removeLast() }
                }
                t = line.trimmingCharacters(in: .whitespaces)
            }
            if t.hasPrefix("[") {
                guard let close = t.lastIndex(of: "]") else { return nil }
                let header = t[t.index(after: t.startIndex)..<close]
                let rest = t[t.index(after: close)...].trimmingCharacters(in: .whitespaces)
                if let q = header.firstIndex(of: "\"") {
                    let name = header[..<q].trimmingCharacters(in: .whitespaces).lowercased()
                    var sub = String(header[header.index(after: q)...])
                    guard sub.hasSuffix("\"") else { return nil }
                    sub.removeLast()
                    sub = sub.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
                    guard !name.isEmpty else { return nil }
                    section = "\(name).\(sub)"
                } else {
                    let name = header.trimmingCharacters(in: .whitespaces).lowercased()
                    guard !name.isEmpty, !name.contains(" ") else { return nil }
                    section = name
                }
                // git allows `[section] key = value` on one line.
                if !rest.isEmpty && !rest.hasPrefix("#") && !rest.hasPrefix(";") {
                    guard let s = section, add(rest, to: s, &result) else { return nil }
                }
                continue
            }
            guard let s = section, add(t, to: s, &result) else { return nil }
        }
        return result
    }

    private static func add(_ entry: String, to section: String, _ result: inout [String: [String]]) -> Bool {
        let key: String, value: String
        if let eq = entry.firstIndex(of: "=") {
            key = entry[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            value = entry[entry.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        } else {
            key = entry.lowercased(); value = "true"
        }
        guard !key.isEmpty, key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return false }
        result["\(section).\(key)", default: []].append(value)
        return true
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

    /// The keys a guest changed that it is not allowed to change, or nil when
    /// either text cannot be parsed. Empty means the edit is acceptable.
    public static func blockedChanges(from before: String, to after: String) -> [String]? {
        guard let a = parse(before), let b = parse(after) else { return nil }
        return Set(a.keys).union(b.keys)
            .filter { a[$0] != b[$0] && !isHarmless(key: $0, values: b[$0] ?? []) }
            .sorted()
    }
}
