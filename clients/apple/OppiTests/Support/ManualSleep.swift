import Foundation

/// A sleep a test hands to what it tests: it keeps each duration asked for, and ends when the test says so.
@MainActor
final class ManualSleep {
    private(set) var durations: [Duration] = []
    private var pending: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    var hasPendingSleep: Bool { !pending.isEmpty }

    func sleep(_ duration: Duration) async throws {
        durations.append(duration)
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending.append((id, continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let index = self.pending.firstIndex(where: { $0.id == id }) else { return }
                let entry = self.pending.remove(at: index)
                entry.continuation.resume(throwing: CancellationError())
            }
        }
    }

    func releaseAll() {
        let ready = pending
        pending.removeAll()
        for entry in ready {
            entry.continuation.resume()
        }
    }

    func cancelAll() {
        let ready = pending
        pending.removeAll()
        for entry in ready {
            entry.continuation.resume(throwing: CancellationError())
        }
    }
}
