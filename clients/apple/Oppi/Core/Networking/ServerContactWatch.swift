import Foundation

/// Whether a server with an installed client has gone away. Its app-event stream retries a dropped
/// socket by itself and an HTTP client never says it is cut off, so without this a server that stopped
/// reads as connected for as long as nobody asks it anything.
///
/// While the stream is down, `/health` is asked every `grace`: two misses in a row are lost contact
/// (one may be a slow tunnel), and an answer ends it, so a stream that alone cannot open never calls a
/// working server offline.
@MainActor @Observable
final class ServerContactWatch {
    nonisolated static let grace: Duration = .seconds(10)
    /// The wait after a first miss.
    nonisolated static let recheck: Duration = .seconds(5)

    private(set) var isLost = false

    /// The wait before each question; tests replace it.
    @ObservationIgnored var sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var misses = 0

    isolated deinit { watch?.cancel() }

    /// The stream is down. `unanswered`: its pings were not answered, so the server is asked at once.
    func streamDropped(unanswered: Bool = false, probe: @escaping @MainActor () async -> Bool) {
        if unanswered {
            watch?.cancel()
        } else if watch != nil {
            return
        }
        let sleep = sleep
        watch = Task { [weak self] in
            var waits = !unanswered
            while !Task.isCancelled {
                if waits { do { try await sleep(self?.misses == 1 ? Self.recheck : Self.grace) } catch { return } }
                waits = true
                let answers = await probe()
                guard !Task.isCancelled, let self else { return }
                if answers {
                    serverAnswered()
                } else {
                    misses += 1
                    if misses > 1, !isLost { isLost = true }
                }
            }
        }
    }

    /// A request got through while the stream is still down.
    func serverAnswered() {
        misses = 0
        if isLost { isLost = false }
    }

    /// The stream is up, or over: closed on purpose, or refused by a server that answers.
    func stop() {
        watch?.cancel()
        watch = nil
        serverAnswered()
    }
}
