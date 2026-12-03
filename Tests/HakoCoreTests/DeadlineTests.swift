import Foundation
import Testing
@testable import HakoCore

/// Sleeps without looking at cancellation, like a call into a guest agent that no longer answers.
private func ignoresCancellation(_ seconds: Double) async {
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { c.resume() }
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var set = false
    func raise() { lock.lock(); set = true; lock.unlock() }
    var raised: Bool { lock.lock(); defer { lock.unlock() }; return set }
}

private func seconds(since start: ContinuousClock.Instant) -> Double {
    let d = ContinuousClock.now - start
    return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
}

@Suite struct DeadlineTests {
    @Test func returnsTheResultWhenTheOperationFinishesFirst() async {
        let r = await withDeadline(5) { 42 }
        #expect(r.value == 42)
        let f = await withDeadline(5) { () throws -> Int in throw HakoError("boom") }
        guard case .failed(let why) = f else { Issue.record("expected .failed, got \(f)"); return }
        #expect(why.contains("boom"))
    }

    @Test func expiresWhenTheOperationIgnoresCancellation() async {
        let start = ContinuousClock.now
        let r = await withDeadline(0.3) { await ignoresCancellation(5); return 1 }
        #expect(!r.finished)
        #expect(seconds(since: start) < 2.5, "the deadline was 0.3 s; the operation took 5 s")
    }

    @Test func cancelsTheOperationAtTheDeadline() async throws {
        let cancelled = Flag()
        _ = await withDeadline(0.2) {
            await withTaskCancellationHandler { await ignoresCancellation(2) } onCancel: { cancelled.raise() }
            return 0
        }
        for _ in 0..<20 where !cancelled.raised { try await Task.sleep(for: .milliseconds(50)) }
        #expect(cancelled.raised)
    }

    @Test func cancellingTheCallerEndsTheWaitAtOnce() async throws {
        let start = ContinuousClock.now
        let t = Task { await withDeadline(30) { await ignoresCancellation(5); return 1 } }
        try await Task.sleep(for: .milliseconds(100))
        t.cancel()
        let r = await t.value
        #expect(!r.finished)
        #expect(seconds(since: start) < 2.5)
    }

    @Test func anAlreadyCancelledCallerDoesNotStartTheOperation() async {
        let ran = Flag()
        let t = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await withDeadline(5) { ran.raise(); return 1 }
        }
        let r = await t.value
        #expect(!r.finished)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!ran.raised)
    }

    @Test func shieldedRunsToItsOwnDeadlineWhenTheCallerIsCancelled() async {
        let t = Task { await shielded(5) { try await Task.sleep(for: .milliseconds(200)); return 7 } }
        t.cancel()
        #expect(await t.value.value == 7)
        let start = ContinuousClock.now
        let stuck = Task { await shielded(0.3) { await ignoresCancellation(5); return 1 } }
        stuck.cancel()
        #expect(await !stuck.value.finished)
        #expect(seconds(since: start) < 2.5)
    }
}
