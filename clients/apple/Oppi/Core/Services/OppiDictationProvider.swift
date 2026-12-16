@preconcurrency import AVFoundation
import Foundation
import OSLog
import DictationCore

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "DictationProvider")

/// Per-take dictation message router. Created during `prepare`, then handed off
/// to `OppiDictationSession` in `makeSession` so provider-level cache invalidation never
/// tears down a live take's transport routing.
@MainActor
private final class DictationMessageRoute {
    let transport: any DictationTransport
    let recordingMessages: AsyncStream<ServerMessage>

    private var recordingContinuation: AsyncStream<ServerMessage>.Continuation?
    private var routeTask: Task<Void, Never>?
    private var readyContinuation: CheckedContinuation<DictationProviderInfo?, Error>?
    private var readyTimeoutTask: Task<Void, Never>?
    private var readyResult: Result<DictationProviderInfo?, Error>?
    private var stopped = false

    init(transport: any DictationTransport, messages: AsyncStream<ServerMessage>) {
        self.transport = transport
        let (recordingStream, recordingContinuation) = AsyncStream.makeStream(of: ServerMessage.self)
        self.recordingMessages = recordingStream
        self.recordingContinuation = recordingContinuation
        startRouting(messages: messages)
    }

    private func startRouting(messages: AsyncStream<ServerMessage>) {
        routeTask = Task { [weak self] in
            for await message in messages {
                guard !Task.isCancelled, let self, !self.stopped else { break }

                // Resolve or latch readiness
                if case .dictationReady(let provider, _) = message {
                    resolveReadiness(.success(provider))
                }

                // Resolve or latch readiness on fatal error too
                if case .dictationError(let errorMsg, let fatal) = message, fatal {
                    resolveReadiness(.failure(VoiceInputError.remoteServerError("Server: \(errorMsg)")))
                }

                // Forward to recording stream
                recordingContinuation?.yield(message)

                // dictation_final ends this recording's stream
                if case .dictationFinal = message {
                    recordingContinuation?.finish()
                    recordingContinuation = nil
                }
            }
            // Explicit stop() cancels this task. Only a live route may terminate
            // its recording on upstream EOF.
            guard !Task.isCancelled, let self, !self.stopped else { return }
            resolveReadiness(.failure(VoiceInputError.dictationConnectionLost))
            recordingContinuation?.finish()
            recordingContinuation = nil
        }
    }

    private func resolveReadiness(_ result: Result<DictationProviderInfo?, Error>) {
        guard !stopped, readyResult == nil else { return }
        readyResult = result
        readyTimeoutTask?.cancel()
        readyTimeoutTask = nil
        if let cont = readyContinuation {
            readyContinuation = nil
            cont.resume(with: result)
        }
    }

    private func cancelWaitForReady() {
        readyTimeoutTask?.cancel()
        readyTimeoutTask = nil
        if let cont = readyContinuation {
            readyContinuation = nil
            cont.resume(throwing: CancellationError())
        }
    }

    /// Wait for `dictation_ready` from the server. Latches the per-take result so
    /// messages arriving before `waitForReady` installs `readyContinuation` resolve
    /// immediately instead of waiting out the timeout.
    func waitForReady(timeout: Duration) async throws -> DictationProviderInfo? {
        try Task.checkCancellation()
        guard !stopped else {
            throw VoiceInputError.dictationRoutingStopped
        }
        if let readyResult {
            return try readyResult.get()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<DictationProviderInfo?, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard !stopped else {
                    continuation.resume(throwing: VoiceInputError.dictationRoutingStopped)
                    return
                }
                if let readyResult {
                    continuation.resume(with: readyResult)
                    return
                }
                readyContinuation = continuation

                readyTimeoutTask = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    self?.resolveReadiness(.failure(VoiceInputError.remoteRequestTimedOut))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaitForReady()
            }
        }
    }

    func stop(closeTransport: Bool) {
        guard !stopped else { return }
        stopped = true
        readyResult = nil
        routeTask?.cancel()
        routeTask = nil
        recordingContinuation?.finish()
        recordingContinuation = nil
        readyTimeoutTask?.cancel()
        readyTimeoutTask = nil
        if closeTransport {
            transport.closeDictationTransport()
        }
        if let cont = readyContinuation {
            readyContinuation = nil
            cont.resume(throwing: VoiceInputError.dictationRoutingStopped)
        }
    }
}

/// Voice transcription provider that streams audio to the Oppi server.
///
/// Dictation uses the server-level `/dictation/stream` WebSocket directly.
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

    private struct PreparedTake {
        let route: DictationMessageRoute
        let readinessTask: Task<DictationProviderInfo?, Error>
    }

    private var serverCredentials: ServerCredentials?
    private weak var serverConnection: ServerConnection?

    /// Prepared but not yet handed off to an `OppiDictationSession`.
    /// Cleared in `makeSession`; once handed off, the session owns the route.
    private var preparedTake: PreparedTake?

#if DEBUG
    var _makeDictationTransportForTesting: (() -> (transport: any DictationTransport, messages: AsyncStream<ServerMessage>))?
    var _readyTimeoutForTesting: Duration?
#endif

    func bindServerContext(credentials: ServerCredentials?, connection: ServerConnection?) {
        serverCredentials = credentials
        serverConnection = connection
    }

    func invalidateCache() {
        // Only clear an un-handed-off preparation. Already handed-off live
        // sessions own their own route and must not be torn down here.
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
        guard let prepared = preparedTake else { return }
        preparedTake = nil
        prepared.readinessTask.cancel()
        prepared.route.stop(closeTransport: true)
    }

    func prewarm(_: DictationTakeRequest) async throws {
        // No warm connection: dictation opens its ASR stream on demand.
    }

    func prepare(_ request: DictationTakeRequest) async throws -> DictationPreparation {
        guard serverCredentials != nil else {
            throw VoiceInputError.serverNotConnected
        }
        guard let connection = serverConnection else {
            throw VoiceInputError.serverNotConnected
        }

        let transport: any DictationTransport
        let messageStream: AsyncStream<ServerMessage>
#if DEBUG
        if let makeDictationTransport = _makeDictationTransportForTesting {
            let prepared = makeDictationTransport()
            transport = prepared.transport
            messageStream = prepared.messages
        } else {
            guard let client = connection.makeDictationStreamClient() else {
                throw VoiceInputError.serverNotConnected
            }
            transport = client
            messageStream = client.connect()
        }
#else
        guard let client = connection.makeDictationStreamClient() else {
            throw VoiceInputError.serverNotConnected
        }
        transport = client
        messageStream = client.connect()
#endif
        clearPreparedTake()

        // Route incoming transport messages into a per-take stream owned by this route.
        let route = DictationMessageRoute(transport: transport, messages: messageStream)

        // Fire readiness in the background. The session awaits this task before
        // flushing buffered audio, so the UI transitions to .recording immediately
        // while the server-side ASR setup completes (~one RTT).
#if DEBUG
        let readyTimeout = _readyTimeoutForTesting ?? .seconds(10)
#else
        let readyTimeout: Duration = .seconds(10)
#endif
        let phrases = request.vocabulary.phrases
        let readinessTask: Task<DictationProviderInfo?, Error> = Task {
            try await transport.sendDictation(
                .dictationStart(
                    contextualStrings: DictationContextualStrings.prepared(phrases)
                )
            )

            // Wait for dictation_ready to arrive in the recording stream.
            // The message routing task yields it; we consume a copy here.
            let info = try await route.waitForReady(timeout: readyTimeout)
            logger.info(
                "Dictation recording ready (stt=\(info?.sttProvider ?? "unknown", privacy: .public), model=\(info?.sttModel ?? "unknown", privacy: .public))"
            )
            return info
        }
        self.preparedTake = PreparedTake(route: route, readinessTask: readinessTask)

        return DictationPreparation(
            transcriptionLocale: nil,
            info: DictationEngineInfo(
                backend: TelemetryName.fallback,
                model: TelemetryName.fallback
            )
        )
    }

    nonisolated func makeSession(
        _ request: DictationTakeRequest,
        preparation _: DictationPreparation,
        clock _: any DictationClock
    ) throws -> any DictationEngineSession {
        try MainActor.assumeIsolated { () throws -> OppiDictationSession in
            guard serverConnection != nil else {
                throw VoiceInputError.serverNotConnected
            }
            guard let prepared = preparedTake else {
                throw VoiceInputError.internalError("Dictation take not prepared")
            }
            // Clear per-recording state — session now owns the route and readiness task.
            preparedTake = nil
            let route = prepared.route
            return OppiDictationSession(
                transport: route.transport,
                readinessTask: prepared.readinessTask,
                messages: route.recordingMessages,
                onCleanup: { route.stop(closeTransport: false) },
                locale: request.locale,
                contextualStrings: request.vocabulary.phrases,
                keepAudio: request.keepAudio
            )
        }
    }

}
