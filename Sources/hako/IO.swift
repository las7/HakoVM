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

/// Feeds an async stream to a guest process as its standard input.
struct ChannelStream: ReaderStream {
    let data: AsyncStream<Data>
    func stream() -> AsyncStream<Data> { data }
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

/// A value set once by whichever side gets there first; `value` waits for it.
final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: T?
    private var done = false
    private var waiters: [CheckedContinuation<T, Never>] = []

    func resolve(_ v: T) {
        let ws: [CheckedContinuation<T, Never>] = lock.withLock {
            guard !done else { return [] }
            done = true; result = v
            defer { waiters = [] }
            return waiters
        }
        for w in ws { w.resume(returning: v) }
    }

    var value: T {
        get async {
            await withCheckedContinuation { c in
                let ready: T? = lock.withLock {
                    if done { return result }
                    waiters.append(c)
                    return nil
                }
                if let ready { c.resume(returning: ready) }
            }
        }
    }
}

