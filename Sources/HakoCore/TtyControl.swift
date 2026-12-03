import Foundation

/// One line a `hako exec -t` client sends after its request: keystrokes, end of
/// input, or a new window size. `parse` returns nil for anything else, so a bad
/// line is dropped and never reaches the guest.
public enum TtyControl: Equatable, Sendable {
    case stdin(Data)
    case eof
    case resize(cols: UInt16, rows: UInt16)

    public static let maxStdinBytes = 64 << 10

    public static func parse(_ line: String) -> TtyControl? {
        guard line.utf8.count <= maxStdinBytes / 3 * 4 + 64,
              let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              o.count == 1, let (key, value) = o.first else { return nil }
        switch key {
        case "stdin":
            guard let s = value as? String, let d = Data(base64Encoded: s), !d.isEmpty, d.count <= maxStdinBytes else { return nil }
            return .stdin(d)
        case "eof":
            guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID(), n.boolValue else { return nil }
            return .eof
        case "resize":
            guard let a = value as? [Any], a.count == 2, let cols = dimension(a[0]), let rows = dimension(a[1]) else { return nil }
            return .resize(cols: cols, rows: rows)
        default:
            return nil
        }
    }

    private static func dimension(_ v: Any) -> UInt16? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        guard d == d.rounded(), d >= 1, d <= 65535 else { return nil }
        return UInt16(d)
    }
}
