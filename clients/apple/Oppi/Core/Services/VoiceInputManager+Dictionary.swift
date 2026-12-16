import Foundation

/// A take's Dictation Dictionary phrases: what each engine may use, and the device's copy
/// (`DictationDictionaryCache`) that on-device takes fall back on.
extension VoiceInputManager {
    /// A Cohere take's phrases without holding the take: the device's copy now, replaced by
    /// the fetch when it finishes.
    func lateDictionaryHints(connection: ServerConnection?, workspaceId: String?, serverId: String?) -> DictationLateHints {
        let hints = DictationLateHints(
            serverId.flatMap { dictionaryCache.selection(serverId: $0, workspaceId: workspaceId) } ?? []
        )
        refreshDictionaryCache(connection: connection, workspaceId: workspaceId, serverId: serverId, delivering: hints)
        return hints
    }

    /// Reads the dictionary within `lateDictionaryFetchTimeout` without holding a take; a read
    /// that succeeds updates the device's copy and `hints`.
    func refreshDictionaryCache(
        connection: ServerConnection?,
        workspaceId: String?,
        serverId: String?,
        delivering hints: DictationLateHints? = nil
    ) {
        guard let api = connection?.apiClient else { return }
        let timeout = lateDictionaryFetchTimeout
        let cache = dictionaryCache
        Task {
            guard let fetched = await api.fetchDictationTakeDictionary(
                workspaceId: workspaceId, serverId: serverId, timeout: timeout
            ) else { return }
            if let serverId { cache.store(fetched.selected, serverId: serverId, workspaceId: workspaceId) }
            hints?.deliver(fetched.selected)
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
