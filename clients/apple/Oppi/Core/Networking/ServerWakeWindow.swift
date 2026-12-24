import Foundation

/// The time a server that stopped answering gets to wake up while the app is in
/// front. A sleeping Mac takes 36–80 s to answer again; for `length` after the
/// first attempt it did not answer, every automatic retry of this connection
/// waits at most `retryCap`. For the first `wordsLength` screens say they are
/// connecting to it; then they say it is offline, and the retries go on. Past
/// `length` an active scene still keeps retries within `foregroundRetryCap`;
/// only a backgrounded app uses the full backoff. A server that answers closes
/// the window; the window opens only while the scene is active.
@MainActor @Observable
final class ServerWakeWindow {
    nonisolated static let length: Duration = .seconds(90)
    /// How long screens say the server is waking before they call it offline.
    nonisolated static let wordsLength: Duration = .seconds(10)
    nonisolated static let retryCap: Duration = .seconds(2)
    /// No automatic retry waits longer than this while the scene is active: a
    /// server that becomes ready is attempted again within a look, not after the
    /// setup backoff's 30 s.
    nonisolated static let foregroundRetryCap: Duration = .seconds(4)

    /// The server has not answered since an attempt failed, in the foreground,
    /// less than `length` ago.
    private(set) var isWaking = false
    /// The window is in its first `wordsLength`.
    private(set) var showsWaking = false

    /// Set by `ConnectionCoordinator` on every scene change. Going inactive closes
    /// the window; the next foreground opens a new one on its first failure.
    @ObservationIgnored var sceneIsActive = false {
        didSet { if !sceneIsActive { close(spent: false) } }
    }

    /// The waits for the window's two parts and between `watch` probes; tests replace it.
    @ObservationIgnored var sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var watcher: Task<Void, Never>?
    /// This foreground's window ran out with no answer: no new one opens until
    /// the server answers or the scene comes back.
    @ObservationIgnored private var spent = false

    /// An attempt got no answer the waiting can change (unreachable, timed out, 5xx).
    func serverDidNotAnswer() {
        guard sceneIsActive, !isWaking, !spent else { return }
        isWaking = true
        showsWaking = true
        expiry = Task { [weak self] in
            guard let sleep = self?.sleep else { return }
            do { try await sleep(Self.wordsLength) } catch { return }
            guard !Task.isCancelled else { return }
            self?.showsWaking = false
            do { try await sleep(Self.length - Self.wordsLength) } catch { return }
            guard !Task.isCancelled else { return }
            self?.close(spent: true)
        }
    }

    func serverAnswered() { close(spent: false) }

    /// While the window is open, asks `probe` every `retryCap`. The first answer
    /// closes the window and runs `answered`; closing the window ends the watch.
    /// For a connection whose own requests and streams hold for their full
    /// timeout against a sleeping server.
    func watch(
        probe: @escaping @MainActor () async -> Bool,
        answered: @escaping @MainActor () async -> Void
    ) {
        guard isWaking, watcher == nil else { return }
        let sleep = sleep
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                do { try await sleep(Self.retryCap) } catch { return }
                guard !Task.isCancelled, self?.isWaking == true else { return }
                guard await probe() else { continue }
                guard !Task.isCancelled else { return }
                // Not cancelled by the close: `answered` runs its requests in this task.
                self?.watcher = nil
                self?.close(spent: false)
                await answered()
                return
            }
        }
    }

    /// `delay`, capped to `retryCap` while the server is waking and to
    /// `foregroundRetryCap` while the scene is active. Inactive keeps `delay`.
    func retryDelay(_ delay: Duration) -> Duration {
        if isWaking { return min(delay, Self.retryCap) }
        return sceneIsActive ? min(delay, Self.foregroundRetryCap) : delay
    }

    /// `retryDelay(_:)` in seconds, for the streams' reconnect waits.
    func retryDelay(seconds: TimeInterval) -> TimeInterval {
        if isWaking { return min(seconds, Double(Self.retryCap.components.seconds)) }
        guard sceneIsActive else { return seconds }
        return min(seconds, Double(Self.foregroundRetryCap.components.seconds))
    }

    private func close(spent: Bool) {
        expiry?.cancel()
        expiry = nil
        watcher?.cancel()
        watcher = nil
        self.spent = spent
        if isWaking { isWaking = false }
        if showsWaking { showsWaking = false }
    }
}
