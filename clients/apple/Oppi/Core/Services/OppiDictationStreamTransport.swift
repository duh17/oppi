import DictationAudio
import DictationCore
import Foundation
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "DictationStream")

/// One server take over Oppi's `/dictation/stream` wire, as the kit's `DictationTransport`
/// that `RemoteDictationEngine` drives. The wire is Oppi's: `dictation_start` with the take's
/// contextual strings, binary PCM frames, `dictation_stop` or `dictation_cancel`, and
/// `dictation_ready`, `dictation_result`, `dictation_final` and `dictation_error` back.
///
/// The provider opens it at prepare, so the socket and the server's STT setup overlap the
/// audio session setup; the engine's `start` then waits for `dictation_ready`. The socket
/// closes on the take's terminal frame, a lost connection, cancel, or release of a take that
/// never ended (one prepared or made but never started), so the server's ASR stream ends too.
@MainActor
final class OppiDictationStreamTransport: DictationTransport {
    nonisolated let updates: AsyncStream<DictationEvent>

    /// The take's microphone, for the route snapshot logged with the first PCM chunk.
    weak var captureSource: (any DictationAudioSource)?

    private let updatesContinuation: AsyncStream<DictationEvent>.Continuation
    private let socket: any DictationSocket
    private let start: ClientMessage
    private let aiSharing: AISharingGate?
    /// The last yes for this take (`AISharingGate.allows(_:after:)`).
    private var allowed: AISharingRequired?
    private var routeTask: Task<Void, Never>?
    private var readyResult: Result<DictationEngineInfo?, Error>?
    private var readyWaiter: CheckedContinuation<DictationEngineInfo?, Error>?
    private var finalResult: Result<DictationTransportFinal, Error>?
    private var finalWaiter: CheckedContinuation<DictationTransportFinal, Error>?
    private var stopping = false
    private var closed = false
    private var loggedFirstAudio = false

    /// Sends `dictation_start` with `contextualStrings` at once and starts reading `messages`.
    init(
        socket: any DictationSocket,
        messages: AsyncStream<ServerMessage>,
        contextualStrings: [String],
        aiSharing: AISharingGate? = nil
    ) {
        self.socket = socket
        self.aiSharing = aiSharing
        start = .dictationStart(contextualStrings: contextualStrings)
        (updates, updatesContinuation) = AsyncStream.makeStream(of: DictationEvent.self)
        routeTask = Task { [weak self] in
            for await message in messages {
                guard !Task.isCancelled, let self, !self.closed else { return }
                self.handle(message)
            }
            guard !Task.isCancelled, let self else { return }
            self.lose(
                VoiceInputError.dictationConnectionLost,
                beforeReady: VoiceInputError.dictationConnectionLost
            )
        }
        sendStart()
    }

    private func sendStart() {
        Task { [weak self, socket, start] in
            do {
                try await socket.sendDictation(start)
            } catch {
                logger.error("Failed to send dictation_start: \(error.localizedDescription, privacy: .public)")
                let surfaced = Self.surfaced(error)
                self?.lose(surfaced, beforeReady: surfaced)
            }
        }
    }

    // MARK: - DictationTransport

    /// Waits for `dictation_ready`. `dictation_start` already went out at prepare with the same
    /// take's phrases; the Oppi wire has no language field.
    func start(vocabulary _: [String], language _: String?) async throws -> DictationEngineInfo? {
        if let readyResult { return try readyResult.get() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let readyResult {
                    continuation.resume(with: readyResult)
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    readyWaiter = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resumeReadyWaiter(.failure(CancellationError())) }
        }
    }

    func sendAudio(_ pcm16: Data) async throws {
        do {
            try await socket.sendDictationAudio(pcm16)
        } catch {
            throw Self.surfaced(error)
        }
        if !loggedFirstAudio, !pcm16.isEmpty, var metadata = captureSource?.metadata {
            loggedFirstAudio = true
            metadata["pcm_bytes"] = String(pcm16.count)
            ClientLog.info("VoiceInput", "Dictation first PCM chunk sent", metadata: metadata)
        }
    }

    /// Sends `dictation_stop` and waits for `dictation_final`. A fatal error or a lost
    /// connection before the final throws, so the engine finishes from the kept audio.
    func stop() async throws -> DictationTransportFinal {
        stopping = true
        do {
            try await socket.sendDictation(.dictationStop)
            logger.info("Sent dictation_stop, waiting for final")
        } catch {
            logger.error("Failed to send dictation_stop: \(error.localizedDescription, privacy: .public)")
            let surfaced = Self.surfaced(error)
            lose(surfaced, beforeReady: surfaced)
            throw surfaced
        }
        if let finalResult { return try finalResult.get() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let finalResult {
                    continuation.resume(with: finalResult)
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    finalWaiter = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resumeFinalWaiter(.failure(CancellationError())) }
        }
    }

    /// Best-effort `dictation_cancel`, then the socket closes. The task holds the transport,
    /// so a caller may drop it right after.
    nonisolated func cancel() {
        Task { @MainActor in await self.cancelTake() }
    }

    /// A take released before it ended still cancels on the server and closes its socket: the
    /// socket's receive loop keeps it open otherwise.
    isolated deinit {
        guard !closed else { return }
        routeTask?.cancel()
        updatesContinuation.finish()
        let socket = socket
        Task { @MainActor in await Self.cancelOnServer(socket) }
    }

    // MARK: - Messages

    private func handle(_ message: ServerMessage) {
        switch message {
        case .dictationReady(let provider, let contextApplied):
            logger.info(
                "Dictation recording ready (stt=\(provider?.sttProvider ?? "unknown", privacy: .public), model=\(provider?.sttModel ?? "unknown", privacy: .public))"
            )
            resolveReady(.success(provider.map {
                DictationEngineInfo(backend: $0.sttProvider, model: $0.sttModel, vocabularyApplied: contextApplied)
            }))

        case .dictationResult(let text, let snap, let split):
            updatesContinuation.yield(.replaceFinalTranscript(
                text,
                snap: snap,
                committedText: split?.committedText,
                activeText: split?.activeText
            ))

        case .dictationFinal(let text, let split, let incomplete):
            logger.info("Dictation final: \(text.count) chars\(incomplete ? " (incomplete)" : "")")
            finalResult = .success(DictationTransportFinal(
                text: text,
                committedText: split?.committedText,
                activeText: split?.activeText,
                incomplete: incomplete
            ))
            close()

        case .sharingRequired(_, _, let required):
            // The backend heard nothing yet: after a yes the same take starts on this socket.
            Task { [weak self] in
                guard let self, !closed else { return }
                if let aiSharing, await aiSharing.allows(required, after: allowed) {
                    allowed = required
                    if !closed { sendStart() }
                } else {
                    let error = AISharingRequiredError(required: required)
                    lose(error, beforeReady: error)
                }
            }

        case .dictationError(let error, let fatal):
            logger.error("Dictation error (fatal=\(fatal)): \(error, privacy: .public)")
            guard fatal else { return }
            lose(
                VoiceInputError.remoteServerError("Server error: \(error)"),
                beforeReady: VoiceInputError.remoteServerError("Server: \(error)")
            )

        default:
            break
        }
    }

    /// The server or its connection failed: before `dictation_ready` the start fails; during
    /// Stop the final fails; otherwise the take hears `.engineLost` and records on until Stop.
    private func lose(_ error: Error, beforeReady readinessError: Error) {
        guard !closed else { return }
        if readyResult == nil {
            resolveReady(.failure(readinessError))
        } else if stopping {
            finalResult = .failure(error)
        } else {
            logger.error("Dictation server lost mid-take: \(error.localizedDescription, privacy: .public)")
            updatesContinuation.yield(.engineLost(error))
        }
        close()
    }

    private func cancelTake() async {
        guard !closed else { return }
        resolveReady(.failure(CancellationError()))
        if finalResult == nil { finalResult = .failure(CancellationError()) }
        endRouting()
        await Self.cancelOnServer(socket)
    }

    private static func cancelOnServer(_ socket: any DictationSocket) async {
        do {
            try await socket.sendDictation(.dictationCancel)
        } catch {
            logger.debug("Failed to send dictation_cancel: \(error.localizedDescription, privacy: .public)")
        }
        socket.closeDictationTransport()
    }

    /// The take's terminal frame or failure: routing ends and the socket closes.
    private func close() {
        guard !closed else { return }
        endRouting()
        socket.closeDictationTransport()
    }

    /// Any waiter gets its result and `updates` finishes, so the engine drains it.
    private func endRouting() {
        closed = true
        routeTask?.cancel()
        routeTask = nil
        resolveReady(.failure(VoiceInputError.dictationRoutingStopped))
        resumeFinalWaiter(finalResult ?? .failure(VoiceInputError.dictationConnectionLost))
        updatesContinuation.finish()
    }

    private func resolveReady(_ result: Result<DictationEngineInfo?, Error>) {
        guard readyResult == nil else { return }
        readyResult = result
        resumeReadyWaiter(result)
    }

    private func resumeReadyWaiter(_ result: Result<DictationEngineInfo?, Error>) {
        readyWaiter?.resume(with: result)
        readyWaiter = nil
    }

    private func resumeFinalWaiter(_ result: Result<DictationTransportFinal, Error>) {
        finalWaiter?.resume(with: result)
        finalWaiter = nil
    }

    nonisolated private static func surfaced(_ error: Error) -> Error {
        if case WebSocketError.notConnected = error {
            return VoiceInputError.dictationConnectionLost
        }
        return error
    }
}
