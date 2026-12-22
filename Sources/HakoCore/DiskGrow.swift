import Foundation

/// Rules for running e2fsprogs on the host against a disk image a guest wrote.
/// The image's metadata is hostile, so each tool runs under `sandbox-exec` with a
/// profile that denies by default: the tool may read the system, its own package
/// and the libraries it links, and may read and write only the image.
public enum E2fsSandbox {
    /// Package-manager prefixes a tool may come from: Homebrew, MacPorts, Nix.
    public static let packageRoots = ["/opt/homebrew/", "/usr/local/", "/opt/local/", "/nix/store/"]

    /// Bytes of a failed tool's output kept for the error message.
    public static let outputLimit = 4096

    /// The directory of the tool's own package, which the tool may read: a Homebrew
    /// keg (`<prefix>/Cellar/<name>/<version>`), a Nix store path, or else the
    /// tool's directory. nil when that would be a whole package-manager prefix, or
    /// is outside every one of them. `exe` must already be resolved.
    public static func packageDir(ofTool exe: String) -> String? {
        let parts = exe.split(separator: "/").map(String.init)
        guard exe.hasPrefix("/"), !parts.contains("."), !parts.contains("..") else { return nil }
        func join(_ p: ArraySlice<String>) -> String { "/" + p.joined(separator: "/") }
        if parts.starts(with: ["nix", "store"]) {
            return parts.count >= 4 ? join(parts[..<3]) : nil
        }
        for prefix in [["opt", "homebrew"], ["usr", "local"]] where parts.starts(with: prefix + ["Cellar"]) {
            return parts.count >= prefix.count + 4 ? join(parts[..<(prefix.count + 3)]) : nil
        }
        let dir = join(parts.dropLast()) + "/"
        guard packageRoots.contains(where: { dir.hasPrefix($0) && dir != $0 }) else { return nil }
        return String(dir.dropLast())
    }

    /// The non-system libraries in `otool -L` output. /usr/lib and /System are
    /// readable under the profile already; `@rpath` entries are not paths.
    public static func linkedLibraries(otoolOutput: String) -> [String] {
        otoolOutput.split(separator: "\n").compactMap { line in
            guard line.first == "\t" || line.first == " " else { return nil }
            var path = line.trimmingCharacters(in: .whitespaces)
            if let r = path.range(of: " (compatibility version", options: .backwards) { path = String(path[..<r.lowerBound]) }
            return path.hasPrefix("/") && !path.hasPrefix("/usr/lib/") && !path.hasPrefix("/System/") ? path : nil
        }
    }

    /// The sandbox profile for one tool run. The sandbox matches resolved paths
    /// (/private/tmp, not /tmp), so every argument must already be resolved.
    /// Libraries outside the package roots are left out; the tool then fails to load.
    public static func profile(tool exe: String, libraries: [String], image: String) throws -> String {
        guard let pkg = packageDir(ofTool: exe) else {
            throw HakoError("\(exe.debugDescription) is not in a package manager's directory; install e2fsprogs with Homebrew")
        }
        let libs = try libraries.filter(isUnderPackageRoot).map { "(literal \(try literal($0)))" }.joined(separator: " ")
        return """
            (version 1)(deny default)
            (allow process-exec (literal \(try literal(exe))))
            (allow file-read* (literal "/") (subpath "/usr/lib") (subpath "/System") (subpath "/usr/share")
                (subpath "/private/var/db/timezone") (subpath \(try literal(pkg))) \(libs)
                (literal "/dev/null") (literal "/dev/urandom") (literal "/dev/random") (literal \(try literal(image))))
            (allow file-read-metadata)
            (allow file-write* (literal \(try literal(image))) (literal "/dev/null"))
            (allow sysctl-read)
            """
    }

    /// `s` as a profile string literal. A path with control characters is refused
    /// instead of escaped: the profile reader's escapes are not documented.
    static func literal(_ s: String) throws -> String {
        guard !s.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw HakoError("cannot sandbox a path with control characters: \(s.debugDescription)")
        }
        return "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func isUnderPackageRoot(_ path: String) -> Bool {
        packageRoots.contains(where: { path.hasPrefix($0) }) && !path.split(separator: "/").contains("..")
    }

    /// A failed tool's output, safe to print to a terminal: it describes a
    /// guest-written image, so the guest controls it. Bounded by the buffer's
    /// limit; control characters (escape sequences, carriage returns) and
    /// invisible format characters (bidi overrides) are removed, newline and tab kept.
    public static func printable(_ output: CappedBuffer) -> String {
        var kept = String.UnicodeScalarView()
        for c in output.text.unicodeScalars {
            switch c.properties.generalCategory {
            case .control where c != "\n" && c != "\t", .format: continue
            default: kept.append(c)
            }
        }
        return String(kept).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
