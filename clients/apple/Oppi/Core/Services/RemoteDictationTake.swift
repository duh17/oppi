import DictationAudio
import DictationCore
import DictationRemote
import Foundation

/// The set-up every remote take shares, whichever transport carries it: the kit's
/// `RemoteDictationEngine` owns the microphone before the transport is ready, the ready
/// timeout, Stop's bounded wait for the final, and Apple's offline pass over the kept audio
/// when the transport is lost mid-take.
enum RemoteDictationTake {
    /// `sendsPhrases` false keeps the take's phrases on this device: Apple's offline pass still
    /// hears them, the transport gets none.
    static func makeSession(
        id: DictationEngineID,
        request: DictationTakeRequest,
        sendsPhrases: Bool = true,
        preparation: DictationPreparation,
        clock: any DictationClock,
        audioSourceFactory: @escaping DictationAudioSourceFactory,
        offlineFallback: any DictationOfflineFallback,
        readyTimeout: Duration,
        transport: @escaping @Sendable () async throws -> any DictationTransport
    ) throws -> any DictationEngineSession {
        let engine = RemoteDictationEngine(
            id: id,
            audio: audioSourceFactory,
            transport: transport,
            fallback: TakeVocabularyFallback(base: offlineFallback, vocabulary: request.vocabulary),
            readyTimeout: readyTimeout
        )
        var sent = request
        if !sendsPhrases { sent.vocabulary = DictationVocabulary() }
        return try engine.makeSession(sent, preparation: preparation, clock: clock)
    }

    /// Runs a provider's nonisolated `makeSession` on the main actor it is called on. The
    /// session is main-actor bound; the box only carries it out of `assumeIsolated`.
    static func onMainActor(
        _ make: @MainActor () throws -> any DictationEngineSession
    ) throws -> any DictationEngineSession {
        struct SessionBox: @unchecked Sendable { let session: any DictationEngineSession }
        return try MainActor.assumeIsolated { try SessionBox(session: make()) }.session
    }
}

/// Apple's offline pass with the take's dictionary phrases, which the kit's fallback call
/// does not carry.
private struct TakeVocabularyFallback: DictationOfflineFallback {
    let base: any DictationOfflineFallback
    let vocabulary: DictationVocabulary

    func transcribe(_ kept: DictationKeptAudio, locale: Locale) async throws -> String {
        try await base.transcribeWithVocabulary(kept, locale: locale, vocabulary: vocabulary)
    }
}
