@preconcurrency import AVFoundation
import Foundation
import DictationCore
import OSLog
import Synchronization
@_spi(Testing) import DictationAudio

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "DictationSession")

/// Readiness shares the PCM drain's ordering lane; only that drain sends audio.
enum DictationAudioInput: Sendable {
    case pcm(Data)
    case ready(DictationProviderInfo?)
}

/// Voice transcription session that streams raw PCM audio over a dictation transport
/// and receives full transcript replacements from the server.
///
/// Streams raw PCM continuously — no client-side chunk timing.
/// Binary frames carry audio; dictation results arrive as `ServerMessage` text frames.
/// - `dictation_result` maps to `.replaceFinalTranscript`, forwarding the
///   backend's committed/active split when available
/// - `dictation_final` maps to a settled `.replaceFinalTranscript(..., snap: true)`
///   when needed, then `.transcriptIncomplete` when the server marked it, then
///   completes the stream
///
/// **Optimistic recording:** Audio capture starts immediately on `start()`. A background
/// drain task retains PCM losslessly until `readinessTask` (WS `dictation_ready`) resolves,
/// so the UI shows `.recording` with live waveform while the network round-trip completes.
///
/// **A lost server ends like Stop:** the take also keeps its PCM on device. When the
/// connection or the server fails mid-take (or Stop's final does not come within
/// `finalLimit`), the session reports `.engineLost` and Stop runs Apple's offline pass over
/// that PCM instead of the server's final.
@MainActor
final class OppiDictationSession: DictationEngineSession {
    let events: AsyncThrowingStream<DictationEvent, Error>
    let levels: AsyncStream<DictationLevelFrame>
    var metrics: DictationEngineMetrics? { nil }
    private(set) var keptAudio: DictationKeptAudio?

    private let transport: any DictationTransport
    /// Resolves once the server sends `dictation_ready`. Audio is buffered until then.
    private let readinessTask: Task<DictationProviderInfo?, Error>
    /// Recording-scoped message stream, routed from the active dictation transport.
    private let recordingMessages: AsyncStream<ServerMessage>
    /// Releases the provider-created message route when this session finishes.
    private var onCleanup: (() -> Void)?
    private let eventContinuation: AsyncThrowingStream<DictationEvent, Error>.Continuation
    private let audioSource: any DictationAudioSource
    private var messageListenTask: Task<Void, Never>?
    /// Consumes immediately, retaining pre-ready PCM before sending on the WS.
    private var audioDrainTask: Task<Void, Never>?
    /// Cancels the in-flight audioSource.start or rebuild when the take fails terminally.
    private var cancelCaptureAttempt: (() -> Void)?
    private var audioReadinessTask: Task<Void, Never>?
    /// Both tap PCM and readiness enter the same serial drain.
    private var audioContinuation: AsyncStream<DictationAudioInput>.Continuation?
    private var pendingAudioStream: AsyncStream<DictationAudioInput>?
    /// 16 seconds of 16kHz mono Int16, covering the provider's 10s ready timeout
    /// plus scheduling slack. Crossing either queue bound fails the whole take.
    nonisolated static let preReadyPCMByteLimit = 512 * 1024
    /// Tap chunks the drain may lag behind before the take fails as an overflow.
    nonisolated static let pcmBufferLimit = 32
    private let locale: Locale
    private let contextualStrings: [String]
    private let keepAudio: Bool
    private let finalLimit: @Sendable (_ audioSeconds: Double) -> Duration
    private let offlineFallback: any DictationOfflineFallback
    /// The take's PCM, for Apple's offline pass when the server is lost.
    private let keptPCM = DictationKeptPCM()
    /// The take started: a server failure from here on ends it like Stop instead of failing it.
    private var recording = false
    /// Why the server can no longer finish this take.
    private var backendLost: Error?
    private(set) var finalPassReport = DictationFinalPassReport()
    /// Actual route/formats observed after this engine started, not a requested preference.
    private var captureMetadata: [String: String]?
    private var stopped = false
    private var readinessResolved = false
    private var terminalError: Error?
    private struct TranscriptUpdate: Equatable {
        let text: String
        let snap: Bool
        let committedText: String?
        let activeText: String?
    }

    /// Last transcript replacement yielded to the UI. Includes settle state and
    /// the backend committed/active split so same-text updates still propagate
    /// when their semantic split changes.
    private var lastTranscriptUpdate: TranscriptUpdate?

    init(
        transport: any DictationTransport,
        readinessTask: Task<DictationProviderInfo?, Error>,
        messages: AsyncStream<ServerMessage>,
        onCleanup: (() -> Void)? = nil,
        locale: Locale = .current,
        contextualStrings: [String] = [],
        keepAudio: Bool = false,
        finalLimit: @escaping @Sendable (_ audioSeconds: Double) -> Duration = OppiDictationSession.finalLimit(audioSeconds:),
        offlineFallback: any DictationOfflineFallback = AppleOfflineSpeechTranscriber.live,
        audioSourceFactory: @escaping DictationAudioSourceFactory = OppiDictationAudioSession.sourceFactory(voiceEngine: .server)
    ) {
        self.transport = transport
        self.readinessTask = readinessTask
        self.recordingMessages = messages
        self.onCleanup = onCleanup
        self.locale = locale
        self.contextualStrings = contextualStrings
        self.keepAudio = keepAudio
        self.finalLimit = finalLimit
        self.offlineFallback = offlineFallback

        let (events, eventContinuation) = AsyncThrowingStream.makeStream(of: DictationEvent.self)
        self.events = events
        self.eventContinuation = eventContinuation

        let audioSource = audioSourceFactory()
        self.audioSource = audioSource
        self.levels = audioSource.levels

        // Capture/converter failures can originate on the audio thread. Events
        // remain the first terminal publisher; wake Stop's receive-side wait too.
        eventContinuation.onTermination = { [weak self] termination in
            guard case .finished(let error) = termination, let error else { return }
            Task { @MainActor [weak self] in self?.failSession(error) }
        }
    }

    func start() async throws -> DictationStartTimings {
        let analyzerStart = ContinuousClock.now

        // Start listening for server messages
        startMessageListener()
        let analyzerStartMs = analyzerStart.elapsedMs()

        // Start audio engine with conversion to 16kHz mono.
        // audio_start splits into route_settle, retry, engine_start, and
        // first_audio_wait so they sum to audio_start.
        // Only this first start may restart once on a headset that arrives under
        // it without spending its retry; rebuilds never do.
        let captureTimings: DictationStartTimings
        do {
            captureTimings = try await startAudioCapture(waitForPreferredRoute: true)
        } catch is CancellationError {
            if let terminalError { throw terminalError }
            throw CancellationError()
        } catch {
            throw VoiceInputError.surfacing(error)
        }
        if let terminalError { throw terminalError }

        // Consume tap audio immediately; readiness gates sending, not capture.
        startAudioDrainTask()
        recording = true

        return DictationStartTimings(
            analyzerStartMs: analyzerStartMs,
            audioStartMs: captureTimings.audioStartMs,
            routeSettleMs: captureTimings.routeSettleMs,
            retryMs: captureTimings.retryMs,
            engineStartMs: captureTimings.engineStartMs,
            firstAudioWaitMs: captureTimings.firstAudioWaitMs
        )
    }

    func rebuildCapture() async throws {
        guard !stopped, audioContinuation != nil else {
            throw VoiceInputError.audioCaptureUnavailable
        }
        guard terminalError == nil else { throw CancellationError() }
        let source = audioSource
        do {
            try await runCaptureAttempt { try await source.rebuild() }
        } catch {
            // A take that failed while rebuilding ends as a dead pipeline, as the guard above says.
            if error is CancellationError || terminalError != nil { throw CancellationError() }
            throw VoiceInputError.surfacing(error)
        }
        captureMetadata = audioSource.metadata
    }

    func stop() async {
        guard !stopped else { return }
        stopped = true
        defer { cleanup() }

        await audioSource.stop(flush: terminalError == nil)
        if keepAudio, keptPCM.sampleCount > 0 {
            keptAudio = keptPCM.snapshotKeptAudio()
        }
        if backendLost == nil, terminalError == nil {
            // A socket that died without closing could hold any of these waits forever:
            // readiness, the backlog drain, dictation_stop and the final share one limit.
            let limit = finalLimit(Double(keptPCM.sampleCount) / 16_000)
            let answered = await DictationBoundedWait.finishes(within: limit) { @MainActor [weak self] in
                await self?.finishOverConnection()
            }
            if !answered {
                logger.error("No dictation final within the limit; finishing from the kept audio")
                finalPassReport.result = .timedOut
                loseBackend(VoiceInputError.dictationConnectionLost)
            }
        }
        guard terminalError == nil else {
            finalPassReport = DictationFinalPassReport(result: .failed, fallback: .liveText)
            return
        }
        if backendLost != nil {
            if finalPassReport.result == .finished { finalPassReport.result = .failed }
            await finishFromKeptPCM()
        }
    }

    /// How long Stop waits for the server to take the rest of the take and send its final.
    /// The server gives its own final pass 3 s plus 0.2 s per audio second, at most 60 s
    /// (`computeStopDeadlineMs` in server/src/stt-provider.ts); this adds 5 s for the
    /// network, never waits less than 15 s, and stops just past the server's 60 s ceiling.
    nonisolated static func finalLimit(audioSeconds: Double) -> Duration {
        let serverMs = min(60_000, 3_000 + 200 * max(0, audioSeconds))
        return .milliseconds(Int(min(65_000, max(15_000, serverMs + 5_000))))
    }

    /// Sends the rest of the audio and `dictation_stop`, then waits for the final.
    private func finishOverConnection() async {
        // Readiness closes the drain after its marker when Stop arrives first.
        // A terminal failure can also close it immediately, without waiting for
        // a readiness task or receive stream that can no longer deliver a final.
        if readinessResolved || audioReadinessTask == nil || terminalError != nil {
            audioContinuation?.finish()
        }
        await audioDrainTask?.value
        audioDrainTask = nil
        guard terminalError == nil, backendLost == nil else { return }

        do {
            try await transport.sendDictation(.dictationStop)
            logger.info("Sent dictation_stop, waiting for final")
        } catch {
            logger.error("Failed to send dictation_stop: \(error.localizedDescription, privacy: .public)")
            loseBackend(Self.surfacedDisconnectError(for: error))
            return
        }

        // A final, a lost connection or a failure ends this listener.
        await messageListenTask?.value
    }

    /// The server cannot finish the take: Apple's offline pass runs over the kept PCM. Its
    /// text replaces the live text; when it fails or hears nothing, the live text stays.
    private func finishFromKeptPCM() async {
        let kept = keptPCM.takeKeptAudio()
        var text = ""
        if kept.sampleCount > 0 {
            let fallback = offlineFallback
            let locale = locale
            let vocabulary = DictationVocabulary(phrases: contextualStrings)
            do {
                text = try await DictationBoundedWait.waitAtMost(
                    AppleOfflineSpeechTranscriber.timeLimit(for: kept)
                ) {
                    try await fallback.transcribeWithVocabulary(kept, locale: locale, vocabulary: vocabulary)
                } ?? ""
            } catch {
                logger.error("Offline pass over the kept audio failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            eventContinuation.yield(.replaceFinalTranscript(trimmed, snap: true, committedText: trimmed, activeText: ""))
        }
        finalPassReport.fallback = trimmed.isEmpty ? .liveText : .appleOffline
        eventContinuation.finish()
    }

    func cancel() async {
        guard !stopped else { return }
        stopped = true

        await audioSource.stop(flush: false)
        keptAudio = nil
        keptPCM.removeAll()
        audioContinuation?.finish()
        audioContinuation = nil

        // Cancel background setup and drain — no audio to flush on cancel
        readinessTask.cancel()
        audioReadinessTask?.cancel()
        audioReadinessTask = nil
        audioDrainTask?.cancel()
        audioDrainTask = nil

        do {
            try await transport.sendDictation(.dictationCancel)
        } catch {
            logger.debug("Failed to send dictation_cancel: \(error.localizedDescription, privacy: .public)")
        }

        messageListenTask?.cancel()
        messageListenTask = nil
        cleanup()
    }

    // MARK: - Audio Capture

    /// Creates the take's PCM stream once, then hands the source a per-attempt feed factory
    /// sharing the take's sink. A rebuild keeps the take's stream and gets a fresh feed. The
    /// microphone converts to 16 kHz mono and `DictationServerPCMSink` yields Int16 chunks
    /// into it from the real-time thread.
    @discardableResult
    private func startAudioCapture(
        replacingStream: Bool = true,
        waitForPreferredRoute: Bool = false
    ) async throws -> DictationStartTimings {
        if replacingStream || audioContinuation == nil {
            let (audioStream, audioContinuation) = Self.makeAudioInputStream()
            self.audioContinuation = audioContinuation
            self.pendingAudioStream = audioStream
        }
        guard let audioContinuation else {
            throw VoiceInputError.internalError("Dictation audio stream missing")
        }
        let sink = DictationServerPCMSink(audio: audioContinuation, events: eventContinuation, kept: keptPCM)
        let format = try DictationMicrophone.speechFormat()
        let source = audioSource
        let makeFeed: @MainActor (AVAudioFormat) throws -> any DictationCaptureFeed = { inputFormat in
            try DictationPCMFeed(from: inputFormat, to: format, sink: sink, level: .converted)
        }
        let captureFormat = DictationCaptureFormat(format: format, waitForPreferredRoute: waitForPreferredRoute)
        do {
            let timings = try await runCaptureAttempt {
                try await source.start(feeding: makeFeed, format: captureFormat)
            }
            captureMetadata = audioSource.metadata
            return timings
        } catch {
            if replacingStream {
                audioContinuation.finish()
                self.audioContinuation = nil
                pendingAudioStream = nil
            }
            throw error
        }
    }

    /// Runs a microphone start or rebuild in the slot `failSession` cancels, so a failed take
    /// stops waiting for audio instead of holding the microphone open. The caller's own
    /// cancellation reaches the attempt too.
    private func runCaptureAttempt<T: Sendable>(
        _ attempt: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        let task = Task { @MainActor in try await attempt() }
        cancelCaptureAttempt = { task.cancel() }
        defer { cancelCaptureAttempt = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    nonisolated private static func makeAudioInputStream() -> (
        stream: AsyncStream<DictationAudioInput>,
        continuation: AsyncStream<DictationAudioInput>.Continuation
    ) {
        AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(pcmBufferLimit))
    }

    /// Read PCM immediately so waiting for dictation_ready cannot look like a
    /// dead microphone. A bounded pre-ready backlog retains the beginning of the
    /// take; overflow is a terminal error, never a transient missing heartbeat.
    private func startAudioDrainTask() {
        guard let audioStream = pendingAudioStream, let audioContinuation else { return }
        pendingAudioStream = nil

        let transport = self.transport
        let readinessTask = self.readinessTask
        let eventContinuation = self.eventContinuation
        let captureMetadata = self.captureMetadata

        audioReadinessTask = Task { [weak self] in
            do {
                let info = try await readinessTask.value
                try Task.checkCancellation()
                guard let self else { return }
                readinessResolved = true
                _ = DictationMicrophone.enqueueCaptureInput(
                    DictationAudioInput.ready(info), into: audioContinuation, events: eventContinuation
                )
                if stopped { audioContinuation.finish() }
            } catch is CancellationError {
                audioContinuation.finish()
            } catch {
                logger.error("Dictation setup failed: \(error.localizedDescription, privacy: .public)")
                self?.loseBackend(error)
            }
        }

        audioDrainTask = Task { [weak self] in
            var ready = false
            var preReadyChunks: [Data] = []
            var preReadyBytes = 0
            var loggedFirstAudio = false

            @MainActor func send(_ chunk: Data) async throws {
                try Task.checkCancellation()
                try await transport.sendDictationAudio(chunk)
                if !loggedFirstAudio, !chunk.isEmpty, var metadata = captureMetadata {
                    loggedFirstAudio = true
                    metadata["pcm_bytes"] = String(chunk.count)
                    // The route snapshot belongs to this capture even if upload was delayed.
                    ClientLog.info("VoiceInput", "Dictation first PCM chunk sent", metadata: metadata)
                }
            }

            do {
                for await input in audioStream {
                    try Task.checkCancellation()
                    switch input {
                    case .ready(let info):
                        ready = true
                        if let info {
                            eventContinuation.yield(.backendResolved(
                                backend: info.sttProvider,
                                model: info.sttModel
                            ))
                        }
                        for chunk in preReadyChunks { try await send(chunk) }
                        preReadyChunks.removeAll()
                        preReadyBytes = 0
                    case .pcm(let chunk):
                        if ready {
                            try await send(chunk)
                        } else {
                            guard chunk.count <= Self.preReadyPCMByteLimit - preReadyBytes else {
                                throw DictationMicrophone.captureOverflowError
                            }
                            preReadyChunks.append(chunk)
                            preReadyBytes += chunk.count
                        }
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                logger.error("Dictation audio drain failed: \(error.localizedDescription, privacy: .public)")
                self?.loseBackend(Self.surfacedDisconnectError(for: error))
            }
        }
    }

    // MARK: - PCM Conversion

    /// Convert float32 PCM buffer to 16-bit signed integer PCM data (little-endian).
    nonisolated static func convertToInt16PCM(buffer: AVAudioPCMBuffer) -> Data {
        guard let floatData = buffer.floatChannelData?[0] else { return Data() }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return Data() }

        var data = Data(count: frameLength * 2)
        data.withUnsafeMutableBytes { rawBuffer in
            guard let int16Ptr = rawBuffer.bindMemory(to: Int16.self).baseAddress else { return }
            for i in 0..<frameLength {
                // Clamp float [-1.0, 1.0] to Int16 range
                let sample = max(-1.0, min(1.0, floatData[i]))
                int16Ptr[i] = Int16(sample * Float(Int16.max))
            }
        }
        return data
    }

    // MARK: - Server Message Handling

    private func startMessageListener() {
        // Use the recording-scoped stream from OppiDictationProvider.
        // It ends when the provider finishes it (on dictation_final or transport disconnect).
        let stream = recordingMessages
        messageListenTask = Task { [weak self] in
            for await message in stream {
                guard !Task.isCancelled else { break }
                guard let self else { break }

                switch message {
                case .dictationReady:
                    logger.debug("dictation_ready received (recording started)")

                case .dictationResult(let text, let snap, let split):
                    logger.debug("Dictation result: \(text.count) chars\(snap ? " (snap)" : "")")
                    yieldTranscriptIfChanged(
                        text,
                        snap: snap,
                        committedText: split?.committedText,
                        activeText: split?.activeText
                    )

                case .dictationFinal(let text, let split, let incomplete):
                    logger.info("Dictation final: \(text.count) chars\(incomplete ? " (incomplete)" : "")")
                    yieldTranscriptIfChanged(
                        text,
                        snap: true,
                        committedText: split?.committedText,
                        activeText: split?.activeText
                    )
                    if incomplete {
                        eventContinuation.yield(.transcriptIncomplete)
                    }
                    eventContinuation.finish()
                    return

                case .dictationError(let error, let fatal):
                    logger.error("Dictation error (fatal=\(fatal)): \(error, privacy: .public)")
                    if fatal {
                        loseBackend(VoiceInputError.remoteServerError("Server error: \(error)"))
                        return
                    }

                default:
                    break // Ignore non-dictation messages
                }
            }

            guard let self else { return }
            if Task.isCancelled {
                return
            }

            // Stream ended without dictation_final (WS dropped, provider routing ended, etc.).
            logger.error("Dictation message stream ended before final transcript")
            self.loseBackend(Self.disconnectError())
        }
    }

    private func yieldTranscriptIfChanged(
        _ text: String,
        snap: Bool = false,
        committedText: String? = nil,
        activeText: String? = nil
    ) {
        guard !text.isEmpty else { return }
        if let lastTranscriptUpdate,
           lastTranscriptUpdate.text == text,
           lastTranscriptUpdate.snap == snap,
           lastTranscriptUpdate.committedText == committedText,
           lastTranscriptUpdate.activeText == activeText {
            return
        }
        lastTranscriptUpdate = TranscriptUpdate(
            text: text,
            snap: snap,
            committedText: committedText,
            activeText: activeText
        )
        eventContinuation.yield(
            .replaceFinalTranscript(
                text,
                snap: snap,
                committedText: committedText,
                activeText: activeText
            )
        )
    }

    nonisolated private static func disconnectError() -> VoiceInputError {
        .dictationConnectionLost
    }

    nonisolated private static func surfacedDisconnectError(for error: Error) -> Error {
        if let wsError = error as? WebSocketError,
           case .notConnected = wsError {
            return disconnectError()
        }
        return error
    }

    /// The server or its connection failed. Before the take started this is a setup failure;
    /// after, the take keeps its PCM and ends like Stop, finished by Apple's offline pass.
    private func loseBackend(_ error: Error) {
        guard recording, terminalError == nil else {
            failSession(error)
            return
        }
        guard backendLost == nil else { return }
        backendLost = error
        logger.error("Dictation server lost mid-take: \(error.localizedDescription, privacy: .public)")
        audioContinuation?.finish()
        readinessTask.cancel()
        audioReadinessTask?.cancel()
        audioDrainTask?.cancel()
        messageListenTask?.cancel()
        // Stop already finishing the take runs the offline pass itself.
        guard !stopped else { return }
        eventContinuation.yield(.engineLost(error))
    }

    private func failSession(_ error: Error) {
        guard terminalError == nil else { return }
        terminalError = error
        cancelCaptureAttempt?()
        eventContinuation.finish(throwing: error)
        audioContinuation?.finish()
        readinessTask.cancel()
        audioReadinessTask?.cancel()
        audioDrainTask?.cancel()
        messageListenTask?.cancel()
        // Do not clean up here or call cancel(): Stop may already own teardown.
        // Cancelling its impossible waits lets that same owner release hardware.
    }

    private func cleanup() {
        audioReadinessTask?.cancel()
        audioReadinessTask = nil
        audioDrainTask = nil
        audioContinuation = nil
        pendingAudioStream = nil
        messageListenTask = nil
        lastTranscriptUpdate = nil
        keptPCM.removeAll()
        eventContinuation.finish()
        let cleanupHook = onCleanup
        onCleanup = nil
        cleanupHook?()
        transport.closeDictationTransport()
    }
}

#if DEBUG
extension OppiDictationSession {
    // periphery:ignore - used by OppiDictationProviderTests via @testable import
    func _startMessageListenerForTesting() {
        startMessageListener()
    }

    // periphery:ignore - used by OppiDictationProviderTests via @testable import
    func _setPendingAudioStreamForTesting(_ stream: AsyncStream<Data>) {
        _installPCMInputForTesting()
        guard let audioContinuation else { return }
        let events = eventContinuation
        let feeder = Task { [weak self] in
            for await chunk in stream {
                guard DictationMicrophone.enqueueCaptureInput(
                    DictationAudioInput.pcm(chunk), into: audioContinuation, events: events
                ) else { return }
            }
            await self?.audioReadinessTask?.value
            audioContinuation.finish()
        }
        audioContinuation.onTermination = { _ in feeder.cancel() }
    }

    // periphery:ignore - uses the production queue and enqueue boundary, without microphone hardware
    func _installPCMInputForTesting() {
        let pair = Self.makeAudioInputStream()
        audioContinuation = pair.continuation
        pendingAudioStream = pair.stream
    }

    // periphery:ignore - exercises tap delivery and its heartbeat
    func _enqueuePCMForTesting(_ data: Data) -> Bool {
        guard let audioContinuation else { return false }
        return DictationMicrophone.enqueueCaptureInput(
            DictationAudioInput.pcm(data), into: audioContinuation, events: eventContinuation
        )
    }

    // periphery:ignore - production tap conversion and terminal publisher, without microphone hardware
    func _makeCaptureFeedForTesting(
        converter: AVAudioConverter,
        allocateBuffer: @escaping (AVAudioFormat, AVAudioFrameCount) -> AVAudioPCMBuffer? = {
            AVAudioPCMBuffer(pcmFormat: $0, frameCapacity: $1)
        }
    ) -> DictationPCMFeed? {
        guard let audioContinuation else { return nil }
        return DictationPCMFeed(
            converter: DictationAudioConverter(converter: converter, allocateBuffer: allocateBuffer),
            sink: DictationServerPCMSink(audio: audioContinuation, events: eventContinuation),
            level: .converted
        )
    }

    // periphery:ignore - Stop's tail flush and cancel, without microphone hardware
    func _installCaptureEngineForTesting(_ engine: any DictationCaptureEngine) {
        (audioSource as? DictationMicrophone)?._installEngineForTesting(engine)
    }

    // periphery:ignore - deterministic drain barrier
    func _waitForAudioDrainForTesting() async {
        await audioReadinessTask?.value
        audioContinuation?.finish()
        await audioDrainTask?.value
    }

    // periphery:ignore - used by OppiDictationProviderTests via @testable import
    func _startAudioDrainTaskForTesting() {
        startAudioDrainTask()
    }
}
#endif

// MARK: - Server PCM sink

/// Frames converted 16 kHz audio as Int16 little-endian chunks on the take's bounded queue.
/// A failed tail flush is logged, not fatal: Stop still sends `dictation_stop` and keeps the
/// server's final.
final class DictationServerPCMSink: DictationPCMSink {
    private let audio: AsyncStream<DictationAudioInput>.Continuation
    private let events: AsyncThrowingStream<DictationEvent, Error>.Continuation
    private let kept: DictationKeptPCM?

    init(
        audio: AsyncStream<DictationAudioInput>.Continuation,
        events: AsyncThrowingStream<DictationEvent, Error>.Continuation,
        kept: DictationKeptPCM? = nil
    ) {
        self.audio = audio
        self.events = events
        self.kept = kept
    }

    func receive(_ buffer: AVAudioPCMBuffer) throws -> Bool {
        let pcmData = OppiDictationSession.convertToInt16PCM(buffer: buffer)
        guard !pcmData.isEmpty else {
            throw VoiceInputError.audioConverterFailed("Microphone PCM data unavailable")
        }
        kept?.append(pcmData)
        // A queued PCM chunk is real capture, including before readiness.
        return DictationMicrophone.enqueueCaptureInput(DictationAudioInput.pcm(pcmData), into: audio, events: events)
    }

    func conversionFailed(_ error: Error) {
        var metadata = DictationMicrophone.sessionRouteMetadata()
        metadata["error_domain"] = (error as NSError).domain
        metadata["error_code"] = String((error as NSError).code)
        ClientLog.error("VoiceInput", "Microphone audio conversion failed", metadata: metadata)
        DictationMicrophone.failCaptureConversion(error, into: audio, events: events)
    }

    func flushFailed(_ error: Error) {
        var metadata = DictationMicrophone.sessionRouteMetadata()
        metadata["error_domain"] = (error as NSError).domain
        metadata["error_code"] = String((error as NSError).code)
        ClientLog.warning("VoiceInput", "Dictation audio converter flush failed; continuing stop", metadata: metadata)
        logger.warning("Dictation audio converter flush failed: \(error.localizedDescription, privacy: .public)")
    }
}

/// The take's 16 kHz Int16 PCM, kept on device while the server streams it so a lost server
/// can still finish the take with Apple's offline pass. Bounded like Cohere's take buffer:
/// 30 minutes (about 58 MB); audio past that is streamed but not kept. Emptied when the take ends.
/// Kept in one-second chunks reserved up front, so the tap thread never copies earlier audio.
final class DictationKeptPCM: Sendable {
    static let maxSampleCount = 16_000 * 60 * 30
    static let chunkSampleCount = 16_000

    private struct Storage {
        var chunks: [[Int16]] = []
        var count = 0
    }

    private let storage = Mutex(Storage())

    var sampleCount: Int { storage.withLock { $0.count } }

    /// Called on the real-time audio thread.
    func append(_ pcm: Data) {
        pcm.withUnsafeBytes { raw in
            var incoming = raw.bindMemory(to: Int16.self)[...]
            storage.withLock { kept in
                incoming = incoming.prefix(max(0, Self.maxSampleCount - kept.count))
                kept.count += incoming.count
                while !incoming.isEmpty {
                    if kept.chunks.isEmpty || kept.chunks[kept.chunks.count - 1].count == Self.chunkSampleCount {
                        kept.chunks.append([])
                        kept.chunks[kept.chunks.count - 1].reserveCapacity(Self.chunkSampleCount)
                    }
                    let last = kept.chunks.count - 1
                    let room = Self.chunkSampleCount - kept.chunks[last].count
                    kept.chunks[last].append(contentsOf: incoming.prefix(room))
                    incoming = incoming.dropFirst(room)
                }
            }
        }
    }

    /// Empties the buffer and returns the kept audio as signed 16-bit little-endian PCM.
    func takeKeptAudio() -> DictationKeptAudio {
        var taken = Storage()
        storage.withLock { swap(&taken, &$0) }
        return Self.pack(taken)
    }

    /// Snapshots the kept audio without clearing it.
    func snapshotKeptAudio() -> DictationKeptAudio {
        let copy = storage.withLock { $0 }
        return Self.pack(copy)
    }

    private static func pack(_ taken: Storage) -> DictationKeptAudio {
        guard !taken.chunks.isEmpty else { return DictationKeptAudio(pcm16: Data(), sampleRate: 16_000) }
        var data = Data(count: taken.count * 2)
        data.withUnsafeMutableBytes { raw in
            guard let dst = raw.bindMemory(to: Int16.self).baseAddress else { return }
            var offset = 0
            for chunk in taken.chunks {
                chunk.withUnsafeBufferPointer { src in
                    guard let base = src.baseAddress else { return }
                    dst.advanced(by: offset).update(from: base, count: src.count)
                }
                offset += chunk.count
            }
        }
        return DictationKeptAudio(pcm16: data, sampleRate: 16_000)
    }

    func removeAll() {
        storage.withLock { $0 = Storage() }
    }
}
