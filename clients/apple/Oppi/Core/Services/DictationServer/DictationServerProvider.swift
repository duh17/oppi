import DictationAudio
import DictationCore
import DictationRemote
import Foundation

/// Dictation to the person's own choice of server: the kit's `RemoteDictationEngine` over a live
/// transcription session. A take sends this device's Words as keywords and no language. Its phrases,
/// which hold a paired server's dictionary too, serve only Apple's offline pass, when the server is
/// lost and does not take the whole recording either.
@MainActor
final class DictationServerProvider: DictationEngine, VoiceEnginePreparationControl {
    nonisolated let id: DictationEngineID = .dictationServer
    nonisolated let capabilities = DictationEngineCapabilities(
        onDevice: false,
        pausePass: false,
        finalPass: true,
        wordTiming: false,
        vocabulary: false,
        lateVocabulary: false
    )
    var lastPreparedModelPath: TelemetryTag.ModelPath { .dictationAudioWs }

    private let store: DictationServerStore
    private let audioSourceFactory: DictationAudioSourceFactory
    private let offlineFallback: any DictationOfflineFallback
    private let readyTimeout: Duration
    /// Read at prepare, on the main actor, for the take `makeSession` builds.
    private var target: DictationServerTarget?

    init(
        store: DictationServerStore = .shared,
        audioSourceFactory: @escaping DictationAudioSourceFactory = OppiDictationAudioSession.sourceFactory(voiceEngine: .server),
        offlineFallback: any DictationOfflineFallback = AppleOfflineSpeechTranscriber.live,
        readyTimeout: Duration = RemoteDictationEngine.defaultReadyTimeout
    ) {
        self.store = store
        self.audioSourceFactory = audioSourceFactory
        self.offlineFallback = offlineFallback
        self.readyTimeout = readyTimeout
    }

    func cancelPreparation() { target = nil }
    func invalidateCache() { target = nil }
    func unload() async { target = nil }
    func prewarm(_: DictationTakeRequest) async throws {}

    func prepare(_: DictationTakeRequest) async throws -> DictationPreparation {
        let target = try store.takeTarget()
        self.target = target
        return DictationPreparation(
            transcriptionLocale: nil,
            info: DictationEngineInfo(backend: "realtime", model: target.server.model ?? TelemetryName.fallback)
        )
    }

    nonisolated func makeSession(
        _ request: DictationTakeRequest,
        preparation: DictationPreparation,
        clock: any DictationClock
    ) throws -> any DictationEngineSession {
        try RemoteDictationTake.onMainActor {
            guard let target else { throw VoiceInputError.internalError("Dictation take not prepared") }
            self.target = nil
            return try RemoteDictationTake.makeSession(
                id: .dictationServer,
                request: request,
                sendsPhrases: false,
                preparation: preparation,
                clock: clock,
                audioSourceFactory: audioSourceFactory,
                offlineFallback: WholeRecordingFallback(
                    target: target, device: offlineFallback, clock: clock,
                    note: { [store] in store.noteRecording($0) },
                    notePass: { [store] in store.noteRecordingPass(cut: $0, heard: $1) },
                    tookOver: { [store] in store.noteDeviceTookOver() },
                    keywordsRefused: { [store] in store.noteKeywordsRefused() }
                ),
                readyTimeout: readyTimeout
            ) { [store] in
                DictationServerTarget.live(try await target.connect(), clock: clock) {
                    await store.noteKeywordsRefused()
                }
            }
        }
    }
}

/// Sends the whole recording of a take that lost its live text, and lets this device transcribe
/// it when the server does not. The kit's fallback would chain the two by itself, but keeps to
/// itself why the server did not; `note` tells.
private struct WholeRecordingFallback: DictationVocabularyOfflineFallback {
    let target: DictationServerTarget
    let device: any DictationOfflineFallback
    let clock: any DictationClock
    let note: @MainActor @Sendable (DictationServerProblem?) -> Void
    /// A pass worked: whether the recording was cut, and whether it heard anything.
    let notePass: @MainActor @Sendable (_ cut: Bool, _ heard: Bool) -> Void
    let tookOver: @MainActor @Sendable () -> Void
    let keywordsRefused: @MainActor @Sendable () -> Void

    func transcribe(_ kept: DictationKeptAudio, locale: Locale) async throws -> String {
        try await transcribe(kept, locale: locale, vocabulary: DictationVocabulary())
    }

    func transcribe(
        _ kept: DictationKeptAudio, locale: Locale, vocabulary: DictationVocabulary
    ) async throws -> String {
        do {
            // The person waits by now, and the live session already had its chance at a route.
            let connection = try await target.connect(tailnetWait: .seconds(2))
            defer { connection.session.finishTasksAndInvalidate() }
            let text: String
            do {
                text = try await send(kept, to: connection.server, locale: locale)
            } catch where KeywordFallbackTransport.mayRefuseKeywords(error) {
                guard let plain = connection.withoutKeywords else { throw error }
                text = try await send(kept, to: plain, locale: locale)
                await keywordsRefused()
            }
            await note(nil)
            await notePass(wasCut(kept), !text.allSatisfy(\.isWhitespace))
            return text
        } catch {
            try Task.checkCancellation()
            await note(DictationServerProblem(error))
            let text = try await device.transcribeWithVocabulary(kept, locale: locale, vocabulary: vocabulary)
            let heard = !text.allSatisfy(\.isWhitespace)
            await notePass(wasCut(kept), heard)
            if heard { await tookOver() }
            return text
        }
    }

    /// The package keeps the first 30 minutes of a take's sound and nothing after.
    private func wasCut(_ kept: DictationKeptAudio) -> Bool { kept.duration >= .seconds(30 * 60) }

    private func send(_ kept: DictationKeptAudio, to server: TranscriptionServer, locale: Locale) async throws -> String {
        try await RecordingTranscriptionFallback(server: server, next: nil, clock: clock).transcribe(kept, locale: locale)
    }
}
