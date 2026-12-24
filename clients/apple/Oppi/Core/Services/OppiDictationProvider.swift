import DictationAudio
import DictationCore
import DictationRemote
import Foundation

/// Server dictation: the kit's `RemoteDictationEngine` over Oppi's `/dictation/stream` wire
/// (`OppiDictationStreamTransport`). The engine owns the take: the microphone before
/// `dictation_ready`, the ready timeout, Stop's bounded wait for the final, and Apple's
/// offline pass over the kept audio when the server is lost mid-take.
@MainActor
final class OppiDictationProvider: DictationEngine, VoiceEnginePreparationControl, VoiceEngineServerContextBinding {
    nonisolated let id: DictationEngineID = .oppiServer
    nonisolated let capabilities = DictationEngineCapabilities(
        onDevice: false,
        pausePass: false,
        finalPass: true,
        wordTiming: false,
        vocabulary: true,
        lateVocabulary: false
    )
    var lastPreparedModelPath: TelemetryTag.ModelPath { .dictationAudioWs }

    private var serverCredentials: ServerCredentials?
    private weak var serverConnection: ServerConnection?

    /// Opened at prepare and handed to the take's session in `makeSession`; once handed off,
    /// the session owns it.
    private var preparedTransport: OppiDictationStreamTransport?

    private let audioSourceFactory: DictationAudioSourceFactory
    private let offlineFallback: any DictationOfflineFallback
    private let readyTimeout: Duration

#if DEBUG
    var _makeDictationSocketForTesting: (() -> (socket: any DictationSocket, messages: AsyncStream<ServerMessage>))?
#endif

    init(
        audioSourceFactory: @escaping DictationAudioSourceFactory = OppiDictationAudioSession.sourceFactory(voiceEngine: .server),
        offlineFallback: any DictationOfflineFallback = AppleOfflineSpeechTranscriber.live,
        readyTimeout: Duration = RemoteDictationEngine.defaultReadyTimeout
    ) {
        self.audioSourceFactory = audioSourceFactory
        self.offlineFallback = offlineFallback
        self.readyTimeout = readyTimeout
    }

    func bindServerContext(credentials: ServerCredentials?, connection: ServerConnection?) {
        serverCredentials = credentials
        serverConnection = connection
    }

    func invalidateCache() {
        // Only an un-handed-off preparation: a live take owns its own transport.
        clearPreparedTake()
        serverCredentials = nil
        serverConnection = nil
    }

    func cancelPreparation() {
        clearPreparedTake()
    }

    func unload() async {
        invalidateCache()
    }

    private func clearPreparedTake() {
        preparedTransport?.cancel()
        preparedTransport = nil
    }

    func prewarm(_: DictationTakeRequest) async throws {
        // No warm connection: dictation opens its ASR stream on demand.
    }

    /// Opens the take's `/dictation/stream` socket and sends `dictation_start`, so the server
    /// sets up while the app starts the microphone.
    func prepare(_ request: DictationTakeRequest) async throws -> DictationPreparation {
        guard serverCredentials != nil, let connection = serverConnection else {
            throw VoiceInputError.serverNotConnected
        }
        let (socket, messages) = try makeSocket(connection)
        clearPreparedTake()
        preparedTransport = OppiDictationStreamTransport(
            socket: socket,
            messages: messages,
            contextualStrings: DictationContextualStrings.prepared(request.vocabulary.phrases),
            aiSharing: connection.aiSharing
        )
        return DictationPreparation(
            transcriptionLocale: nil,
            info: DictationEngineInfo(backend: TelemetryName.fallback, model: TelemetryName.fallback)
        )
    }

    private func makeSocket(
        _ connection: ServerConnection
    ) throws -> (socket: any DictationSocket, messages: AsyncStream<ServerMessage>) {
#if DEBUG
        if let makeSocket = _makeDictationSocketForTesting {
            return makeSocket()
        }
#endif
        guard let client = connection.makeDictationStreamClient() else {
            throw VoiceInputError.serverNotConnected
        }
        return (client, client.connect())
    }

    nonisolated func makeSession(
        _ request: DictationTakeRequest,
        preparation: DictationPreparation,
        clock: any DictationClock
    ) throws -> any DictationEngineSession {
        // The session is main-actor bound; the box only carries it out of `assumeIsolated`.
        struct SessionBox: @unchecked Sendable { let session: any DictationEngineSession }
        return try MainActor.assumeIsolated { () throws -> SessionBox in
            guard serverConnection != nil else {
                throw VoiceInputError.serverNotConnected
            }
            guard let transport = preparedTransport else {
                throw VoiceInputError.internalError("Dictation take not prepared")
            }
            preparedTransport = nil
            return SessionBox(session: try Self.makeTakeSession(
                transport: transport,
                request: request,
                preparation: preparation,
                clock: clock,
                audioSourceFactory: audioSourceFactory,
                offlineFallback: offlineFallback,
                readyTimeout: readyTimeout
            ))
        }.session
    }

    /// One take's session: the kit's remote engine over `transport`, capturing through
    /// `audioSourceFactory`. Apple's offline pass hears the take's dictionary phrases.
    static func makeTakeSession(
        transport: OppiDictationStreamTransport,
        request: DictationTakeRequest,
        preparation: DictationPreparation,
        clock: any DictationClock,
        audioSourceFactory: @escaping DictationAudioSourceFactory,
        offlineFallback: any DictationOfflineFallback,
        readyTimeout: Duration
    ) throws -> any DictationEngineSession {
        let engine = RemoteDictationEngine(
            id: .oppiServer,
            audio: { @MainActor in
                let source = audioSourceFactory()
                transport.captureSource = source
                return source
            },
            transport: { transport },
            fallback: TakeVocabularyFallback(base: offlineFallback, vocabulary: request.vocabulary),
            readyTimeout: readyTimeout
        )
        return try engine.makeSession(request, preparation: preparation, clock: clock)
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
