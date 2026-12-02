import Containerization
import ContainerizationOS
import Foundation
import HakoCore

/// Collects process output in memory, up to a limit.
final class BufferWriter: Writer, @unchecked Sendable {
    let buffer: CappedBuffer
    init(limit: Int) { buffer = CappedBuffer(limit: limit) }
    func write(_ data: Data) throws { buffer.append(data) }
    func close() throws {}
}

/// Streams process output to a host file handle. When the handle is a terminal
/// the bytes pass through `TerminalFilter` first, unless `raw` is set;
/// `interactive` selects the filter's mode for a guest attached with `-t`.
final class HandleWriter: Writer, @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var filter: TerminalFilter?

    init(_ handle: FileHandle, raw: Bool = false, interactive: Bool = false) {
        self.handle = handle
        self.filter = (!raw && isatty(handle.fileDescriptor) == 1) ? TerminalFilter(interactive: interactive) : nil
    }

    func write(_ data: Data) throws {
        let out: Data = lock.withLock { filter?.filter(data) ?? data }
        if !out.isEmpty { try handle.write(contentsOf: out) }
    }
    func close() throws {}
}

/// Feeds a fixed buffer to a guest process as its standard input.
struct DataStream: ReaderStream {
    let data: Data
    func stream() -> AsyncStream<Data> {
        AsyncStream { c in
            if !data.isEmpty { c.yield(data) }
            c.finish()
        }
    }
}

/// Feeds a host file handle to a guest process as its standard input.
struct HandleStream: ReaderStream {
    let handle: FileHandle
    func stream() -> AsyncStream<Data> {
        AsyncStream { c in
            handle.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; c.finish() } else { c.yield(d) }
            }
            c.onTermination = { _ in handle.readabilityHandler = nil }
        }
    }
}

/// Raw mode for the host terminal while a guest process is attached to it
/// (`hako run -t`). The terminal is put back however hako ends: normally, on an
/// error, by the timeout watchdog, or by SIGTERM, SIGHUP, SIGINT or SIGQUIT.
/// A signal is re-raised after the reset, so hako still dies of it.
enum RawTerminal {
    private static let saved = NSLockBox<Terminal?>(nil)
    private static let sources = NSLockBox<[DispatchSourceSignal]>([])

    static func enter(_ term: Terminal) throws {
        saved.withLock { $0 = term }
        sources.withLock { list in
            guard list.isEmpty else { return }
            for sig in [SIGTERM, SIGHUP, SIGINT, SIGQUIT] {
                signal(sig, SIG_IGN)
                let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
                src.setEventHandler {
                    restore()
                    signal(sig, SIG_DFL)
                    kill(getpid(), sig)
                }
                src.resume()
                list.append(src)
            }
        }
        try term.setraw()
    }

    /// Puts the terminal back as it was before `enter`. Safe to call at any time, more than once.
    static func restore() {
        saved.withLock { $0?.tryReset() }
    }
}

/// How a bounded operation ended.
enum Bounded<T: Sendable>: Sendable {
    case done(T)
    case failed(String)
    /// The time ran out, or the surrounding task was cancelled first.
    case expired

    var value: T? { if case .done(let v) = self { return v } else { return nil } }
    var finished: Bool { if case .expired = self { return false } else { return true } }
}

/// Run `op` for at most `seconds`. Cancelling the surrounding task ends the wait at once.
func withDeadline<T: Sendable>(_ seconds: Double, _ op: @escaping @Sendable () async throws -> T) async -> Bounded<T> {
    await withTaskGroup(of: Bounded<T>.self) { group in
        group.addTask {
            do { return .done(try await op()) } catch { return .failed(String(describing: error)) }
        }
        group.addTask {
            try? await Task.sleep(for: .seconds(seconds))
            return .expired
        }
        let first = await group.next() ?? .expired
        group.cancelAll()
        return first
    }
}

/// `withDeadline` for cleanup: it runs to its own deadline even when the caller was cancelled.
func shielded<T: Sendable>(_ seconds: Double, _ op: @escaping @Sendable () async throws -> T) async -> Bounded<T> {
    await Task.detached { await withDeadline(seconds, op) }.value
}
