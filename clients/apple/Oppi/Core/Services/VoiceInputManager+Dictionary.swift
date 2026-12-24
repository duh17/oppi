import DictationCore
import Foundation

/// Take-scoped fan-out for a background dictionary refresh. Each `makeSession` attempt gets a
/// fresh `AsyncStream<DictationVocabulary>` so a built-in-mic capture retry still receives
/// phrases whether the fetch landed before or after attempt 1 was cancelled.
@MainActor
final class LateVocabularyRelay {
    private var latest: DictationVocabulary?
    private var completed = false
    private var nextID = 0
    private var continuations: [Int: AsyncStream<DictationVocabulary>.Continuation] = [:]

    func deliver(_ vocabulary: DictationVocabulary) {
        latest = vocabulary
        for continuation in continuations.values {
            continuation.yield(vocabulary)
        }
    }

    func finish() {
        guard !completed else { return }
        completed = true
        let active = continuations.values
        continuations.removeAll()
        for continuation in active {
            continuation.finish()
        }
    }

    func makeStream() -> AsyncStream<DictationVocabulary> {
        let (stream, continuation) = AsyncStream.makeStream(of: DictationVocabulary.self)
        if let latest {
            continuation.yield(latest)
        }
        if completed {
            continuation.finish()
            return stream
        }
        let id = nextID
        nextID += 1
        continuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.continuations.removeValue(forKey: id)
            }
        }
        return stream
    }
}

/// A take's Dictation Dictionary phrases: what each engine may use, and the device's copy
/// (`DictationDictionaryCache`) that on-device takes fall back on.
extension VoiceInputManager {
    /// A Cohere take's late-arriving phrases without holding the take: refreshes the device's
    /// copy in the background and replays/forwards the updated `DictationVocabulary` to each
    /// session attempt.
    func makeLateVocabularyRelay(
        connection: ServerConnection?,
        workspaceId: String?,
        serverId: String?
    ) -> LateVocabularyRelay? {
        guard connection?.apiClient != nil else { return nil }
        let relay = LateVocabularyRelay()
        refreshDictionaryCache(
            connection: connection,
            workspaceId: workspaceId,
            serverId: serverId,
            delivering: relay
        )
        return relay
    }

    /// Reads the dictionary within `lateDictionaryFetchTimeout` without holding a take; a read
    /// that succeeds updates the device's copy and delivers to `relay`.
    func refreshDictionaryCache(
        connection: ServerConnection?,
        workspaceId: String?,
        serverId: String?,
        delivering relay: LateVocabularyRelay? = nil
    ) {
        guard let api = connection?.apiClient else {
            relay?.finish()
            return
        }
        let timeout = lateDictionaryFetchTimeout
        let cache = dictionaryCache
        let words = words
        Task {
            defer { relay?.finish() }
            guard let fetched = await api.fetchDictationTakeDictionary(
                workspaceId: workspaceId, serverId: serverId, timeout: timeout
            ) else { return }
            if let serverId { cache.store(fetched.selected, serverId: serverId, workspaceId: workspaceId) }
            relay?.deliver(DictationVocabulary(phrases: words.adding(to: fetched.selected)))
        }
    }

    /// Called with the frozen selection only; nil means the fetch failed and, for an on-device
    /// take, the device keeps no copy.
    /// Consent controls network hints, not on-device SpeechAnalyzer hints.
    static func contextualStringsForTake(
        selected: [String]?, engine: TranscriptionEngine, sendToServer: Bool, provider: String?
    ) -> [String] {
        guard let selected else { return [] }
        guard engine == .serverDictation else { return selected }
        guard sendToServer else { return [] }
        return provider == "xai"
            ? selected.filter { $0.unicodeScalars.count <= 50 }
            : selected
    }
}
