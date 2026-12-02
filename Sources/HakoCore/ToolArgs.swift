import Foundation

/// Typed, bounded access to the JSON arguments of a tool call. Everything a
/// model sends is checked here, so a wrong type or an out-of-range number is an
/// error message and never a crash.
public struct ToolArgs {
    public let raw: [String: Any]
    public init(_ raw: [String: Any]) { self.raw = raw }

    public func string(_ key: String) throws -> String? {
        guard let v = raw[key], !(v is NSNull) else { return nil }
        guard let s = v as? String else { throw HakoError("'\(key)' must be a string") }
        return s
    }

    public func requiredString(_ key: String) throws -> String {
        guard let s = try string(key), !s.isEmpty else { throw HakoError("'\(key)' is required") }
        return s
    }

    public func bool(_ key: String) throws -> Bool? {
        guard let v = raw[key], !(v is NSNull) else { return nil }
        // JSONSerialization gives NSNumber for both; only a real boolean is accepted.
        guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw HakoError("'\(key)' must be true or false") }
        return n.boolValue
    }

    /// An integer within `range`. A whole number sent as a float is accepted.
    public func int(_ key: String, in range: ClosedRange<Int>) throws -> Int? {
        guard let v = raw[key], !(v is NSNull) else { return nil }
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { throw HakoError("'\(key)' must be a number") }
        let d = n.doubleValue
        guard d.isFinite, d == d.rounded(), abs(d) < 9e15 else { throw HakoError("'\(key)' must be a whole number") }
        let i = Int(d)
        guard range.contains(i) else { throw HakoError("'\(key)' must be between \(range.lowerBound) and \(range.upperBound), got \(i)") }
        return i
    }

    public func strings(_ key: String, max: Int = 64) throws -> [String] {
        guard let v = raw[key], !(v is NSNull) else { return [] }
        guard let a = v as? [Any], a.count <= max else { throw HakoError("'\(key)' must be a list of at most \(max) strings") }
        return try a.map {
            guard let s = $0 as? String else { throw HakoError("'\(key)' must contain only strings") }
            return s
        }
    }

    /// `{"KEY": "value"}` → `["KEY=value"]`, with names limited to what a shell accepts.
    public func env(_ key: String) throws -> [String] {
        guard let v = raw[key], !(v is NSNull) else { return [] }
        guard let d = v as? [String: Any], d.count <= 128 else { throw HakoError("'\(key)' must be an object of at most 128 string values") }
        return try d.keys.sorted().map { name in
            guard let value = d[name] as? String else { throw HakoError("'\(key).\(name)' must be a string") }
            guard let first = name.unicodeScalars.first, first == "_" || (first.isASCII && first.properties.isAlphabetic),
                  name.unicodeScalars.allSatisfy({ $0 == "_" || ($0.isASCII && (($0.properties.isAlphabetic) || ($0.value >= 0x30 && $0.value <= 0x39))) })
            else { throw HakoError("'\(key)': '\(name)' is not a valid variable name") }
            return "\(name)=\(value)"
        }
    }

    /// Rejects argument names the tool does not define, so a typo is reported
    /// and not silently ignored.
    public func rejectUnknown(allowed: Set<String>) throws {
        let unknown = raw.keys.filter { !allowed.contains($0) }.sorted()
        guard unknown.isEmpty else { throw HakoError("unknown argument\(unknown.count > 1 ? "s" : ""): \(unknown.joined(separator: ", "))") }
    }
}
