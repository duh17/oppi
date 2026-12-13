import Foundation
@testable import Oppi

/// Controllable clock for `LiveSourceClock` tests: advancing virtual time expires
/// cached answers and wakes the waits that ask again (`LiveSourceRefresh`, a read's retry and
/// settle) without sleeping wall clock.
final class ManualLiveSourceClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: ContinuousClock.Instant = .now
    private var waiters: [(id: UUID, due: ContinuousClock.Instant, continuation: CheckedContinuation<Void, any Error>)] = []

    var now: ContinuousClock.Instant { lock.withLock { current } }
    var waiterCount: Int { lock.withLock { waiters.count } }

    var liveSourceClock: LiveSourceClock {
        LiveSourceClock(
            now: { [self] in self.now },
            sleepUntil: { [self] due in try await self.sleepUntil(due) }
        )
    }

    func advance(by duration: Duration) {
        let ready: [CheckedContinuation<Void, any Error>] = lock.withLock {
            current += duration
            var resumed: [CheckedContinuation<Void, any Error>] = []
            waiters.removeAll { waiter in
                guard waiter.due <= current else { return false }
                resumed.append(waiter.continuation)
                return true
            }
            return resumed
        }
        for continuation in ready {
            continuation.resume()
        }
    }

    private func sleepUntil(_ due: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action { case resume, cancel, parked }
                let action: Action = lock.withLock {
                    if Task.isCancelled { return .cancel }
                    if current >= due { return .resume }
                    waiters.append((id, due, continuation))
                    return .parked
                }
                switch action {
                case .resume: continuation.resume()
                case .cancel: continuation.resume(throwing: CancellationError())
                case .parked: break
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, any Error>? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: index).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }
}
