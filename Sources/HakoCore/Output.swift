import Foundation

/// Collects process output up to a byte limit. Past the limit it keeps the first
/// and last halves and counts what was dropped, so a guest cannot grow the host
/// process without bound and the end of the output (usually the error) survives.
public final class CappedBuffer: @unchecked Sendable {
    public let limit: Int
    private let lock = NSLock()
    private var head: [UInt8] = []
    // The tail is a ring: it is written in place and never reallocated once full,
    // so a guest that prints gigabytes costs the host `limit` bytes and no more.
    private var ring: [UInt8] = []
    private var ringStart = 0
    private var total = 0

    public init(limit: Int) { self.limit = max(0, limit) }

    private var headLimit: Int { limit - limit / 2 }
    private var tailLimit: Int { limit / 2 }

    public func append(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.withLock {
            total += data.count
            data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                var rest = buf[...]
                if head.count < headLimit {
                    let n = min(headLimit - head.count, rest.count)
                    head.append(contentsOf: rest.prefix(n))
                    rest = rest.dropFirst(n)
                }
                guard !rest.isEmpty, tailLimit > 0 else { return }
                // Only the last tailLimit bytes of this chunk can matter.
                if rest.count > tailLimit { rest = rest.suffix(tailLimit) }
                for byte in rest {
                    if ring.count < tailLimit {
                        ring.append(byte)
                    } else {
                        ring[ringStart] = byte
                        ringStart = (ringStart + 1) % tailLimit
                    }
                }
            }
        }
    }

    private var tailBytes: [UInt8] { Array(ring[ringStart...]) + Array(ring[..<ringStart]) }

    /// Bytes received in total, kept or not.
    public var totalBytes: Int { lock.withLock { total } }
    /// Bytes that were received and not kept.
    public var droppedBytes: Int { lock.withLock { total - head.count - ring.count } }
    public var truncated: Bool { droppedBytes > 0 }

    /// The kept bytes: all of them, or the first and last halves around the gap.
    public var data: Data { lock.withLock { Data(head + tailBytes) } }

    /// The kept output as text, with a one-line marker where bytes were dropped.
    public var text: String {
        let (h, t, dropped): ([UInt8], [UInt8], Int) = lock.withLock { (head, tailBytes, total - head.count - ring.count) }
        if dropped == 0 { return String(decoding: h + t, as: UTF8.self) }
        return String(decoding: h, as: UTF8.self)
            + "\n[hako: \(dropped) bytes of output dropped here]\n"
            + String(decoding: t, as: UTF8.self)
    }
}

/// Removes terminal control sequences from guest output before it reaches a
/// host terminal. Text, newline, carriage return, tab, backspace and colour
/// (SGR) sequences pass. Everything else that a terminal would act on is
/// dropped: window title and clipboard writes (OSC), device queries whose
/// answers are typed into the host shell, cursor movement, mode changes.
///
/// `interactive` is for a guest attached to the terminal (`hako run -t`): what
/// a shell or a full-screen program needs to draw also passes (cursor movement,
/// erasing, scrolling regions, modes such as the alternate screen, two-byte
/// escapes, bell). Still dropped: OSC, DCS, APC, PM and SOS strings (clipboard,
/// title, hyperlinks, graphics, settings queries), every CSI sequence that makes
/// the terminal send a reply, ESC Z (identify) and ENQ (answerback).
///
/// Feed it chunks in order; state carries across chunk boundaries.
public struct TerminalFilter: Sendable {
    private enum State: Sendable {
        case ground
        case esc                 // saw ESC
        case escIntermediate(UInt8)  // ESC followed by 0x20-0x2F, e.g. ESC ( B (interactive only)
        case csi([UInt8])        // ESC [ ... (collecting to decide on the final byte)
        case string              // OSC / DCS / APC / PM / SOS body, dropped until BEL or ST
        case stringEsc           // saw ESC inside a string (possible ST)
        case c2                  // saw 0xC2, next byte decides (C1 controls are C2 80..9F in UTF-8)
    }
    private var state: State = .ground
    private let interactive: Bool

    public init(interactive: Bool = false) { self.interactive = interactive }

    /// CSI sequences after which a terminal sends bytes back, as if typed: device
    /// attributes and status, window reports, mode and setting requests, and the
    /// version and keyboard-protocol queries. Those bytes would reach the guest,
    /// or the host shell once hako has exited.
    static func csiReplies(_ params: [UInt8], _ final: UInt8) -> Bool {
        let first = params.first
        switch final {
        case 0x63, 0x6E, 0x74, 0x78: return true                    // c n t x
        case 0x70, 0x77: return params.contains(0x24)               // $p DECRQM, $w DECRQPSR
        case 0x71: return first == 0x3E                             // >q XTVERSION
        case 0x6D, 0x75, 0x53: return first == 0x3F                 // ?m ?u ?S queries
        case 0x79: return params.contains(0x2A)                     // *y DECRQCRA
        default: return false
        }
    }

    public mutating func filter(_ input: Data) -> Data {
        var out = Data(capacity: input.count)
        for b in input { step(b, &out) }
        return out
    }

    private mutating func step(_ b: UInt8, _ out: inout Data) {
        switch state {
        case .ground:
            switch b {
            case 0x1B: state = .esc
            case 0xC2: state = .c2
            case 0x09, 0x0A, 0x0D, 0x08: out.append(b)
            case 0x07 where interactive, 0x0E where interactive, 0x0F where interactive:
                out.append(b)                                        // bell, charset shifts
            case 0x00...0x1F, 0x7F: break
            default: out.append(b)
            }
        case .esc:
            switch b {
            case 0x5B: state = .csi([])                              // [
            case 0x5D, 0x50, 0x5F, 0x5E, 0x58: state = .string       // ] P _ ^ X
            case 0x1B: state = .esc
            case 0x20...0x2F where interactive: state = .escIntermediate(b)
            case 0x5A: state = .ground                               // ESC Z asks the terminal to identify itself
            case 0x30...0x7E where interactive:                      // ESC 7, ESC 8, ESC M, ESC =, ...
                out.append(contentsOf: [0x1B, b]); state = .ground
            default: state = .ground                                 // two-byte escape, dropped
            }
        case .escIntermediate(let i):
            if b >= 0x30 && b <= 0x7E { out.append(contentsOf: [0x1B, i, b]); state = .ground }
            else if b == 0x1B { state = .esc }
            else { state = .ground }
        case .csi(var params):
            if b >= 0x40 && b <= 0x7E {
                // Final byte. Keep colour and style only, or in interactive mode
                // everything that does not make the terminal answer.
                let keep = interactive
                    ? !Self.csiReplies(params, b)
                    : b == 0x6D && params.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x3B || $0 == 0x3A })
                if keep { out.append(contentsOf: [0x1B, 0x5B]); out.append(contentsOf: params); out.append(b) }
                state = .ground
            } else if b == 0x1B {
                state = .esc
            } else if params.count < 64 && b >= 0x20 && b <= 0x3F {
                params.append(b); state = .csi(params)
            } else {
                state = .ground
            }
        case .string:
            if b == 0x07 { state = .ground } else if b == 0x1B { state = .stringEsc }
        case .stringEsc:
            state = (b == 0x5C) ? .ground : (b == 0x1B ? .stringEsc : .string)
        case .c2:
            state = .ground
            switch b {
            case 0x9B: state = .csi([])                              // 8-bit CSI
            case 0x9D, 0x90, 0x9F, 0x9E, 0x98: state = .string       // 8-bit OSC DCS APC PM SOS
            case 0x80...0x9F: break                                  // other 8-bit controls, dropped
            case 0xA0...0xBF: out.append(0xC2); out.append(b)        // an ordinary two-byte character
            default: step(b, &out)                                   // stray lead byte: judge b on its own
            }
        }
    }
}
