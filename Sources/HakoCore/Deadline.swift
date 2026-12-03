import Foundation

/// The result of an operation run under a deadline.
public enum Bounded<T: Sendable>: Sendable {
    case done(T)
    case failed(String)
    /// The time ran out, or the surrounding task was cancelled first.
    case expired

    public var value: T? { if case .done(let v) = self { return v } else { return nil } }
    public var finished: Bool { if case .expired = self { return false } else { return true } }
}

/// Run `op` for at most `seconds`. Cancelling the surrounding task ends the wait at once.
///
/// The deadline holds even when `op` ignores cancellation, such as a call into a
/// guest agent that no longer answers. Such an operation is cancelled and left
/// to finish on its own; its result is dropped.
public func withDeadline<T: Sendable>(_ seconds: Double, _ op: @escaping @Sendable () async throws -> T) async -> Bounded<T> {
    if Task.isCancelled { return .expired }
    let race = DeadlineRace<T>()
    return await withTaskCancellationHandler {
        await withCheckedContinuation { (waiter: CheckedContinuation<Bounded<T>, Never>) in
            race.wait(waiter)
            race.add(Task.detached {
                let r: Bounded<T>
                do { r = .done(try await op()) } catch { r = .failed(String(describing: error)) }
                race.finish(r)
            })
            race.add(Task.detached {
                try? await Task.sleep(for: .seconds(seconds))
                race.finish(.expired)
            })
        }
    } onCancel: {
        race.finish(.expired)
    }
}

/// `withDeadline` for cleanup: it runs to its own deadline even when the caller was cancelled.
public func shielded<T: Sendable>(_ seconds: Double, _ op: @escaping @Sendable () async throws -> T) async -> Bounded<T> {
    await Task.detached { await withDeadline(seconds, op) }.value
}

/// The first of the operation, the timer and cancellation to finish wins; the
/// others are cancelled and their results ignored.
private final class DeadlineRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Bounded<T>, Never>?
    private var result: Bounded<T>?
    private var tasks: [Task<Void, Never>] = []

    func wait(_ c: CheckedContinuation<Bounded<T>, Never>) {
        lock.lock()
        if let r = result { lock.unlock(); c.resume(returning: r); return }
        waiter = c
        lock.unlock()
    }

    func add(_ t: Task<Void, Never>) {
        lock.lock()
        let late = result != nil
        if !late { tasks.append(t) }
        lock.unlock()
        if late { t.cancel() }
    }

    func finish(_ r: Bounded<T>) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = r
        let c = waiter
        waiter = nil
        let pending = tasks
        tasks = []
        lock.unlock()
        for t in pending { t.cancel() }
        c?.resume(returning: r)
    }
}
