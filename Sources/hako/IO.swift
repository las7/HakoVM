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

