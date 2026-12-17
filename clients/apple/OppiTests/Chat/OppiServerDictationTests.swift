@preconcurrency import AVFoundation
import DictationAudio
import DictationCore
import DictationRemote
import DictationTesting
import Foundation
import Synchronization
import Testing

@testable import Oppi

// MARK: - Server take test doubles

/// The `/dictation/stream` socket of one take: records what the take sent and lets a test
/// answer it.
@MainActor
final class TestDictationSocket: DictationSocket {
    var sentMessages: [ClientMessage] = []
    var sentAudio: [Data] = []
    var closeCount = 0
    var onSendDictation: ((ClientMessage) async throws -> Void)?
    var onSendAudio: ((Data) async throws -> Void)?

    var sentStop: Bool { sentMessages.contains { if case .dictationStop = $0 { true } else { false } } }
    var cancelCount: Int { sentMessages.count { if case .dictationCancel = $0 { true } else { false } } }
    var sentCancel: Bool { cancelCount > 0 }
    var startPhrases: [String]? {
        sentMessages.lazy.compactMap { if case .dictationStart(let phrases) = $0 { phrases } else { nil } }.first
    }
    var sentAudioBytes: Int { sentAudio.reduce(0) { $0 + $1.count } }

    func sendDictation(_ message: ClientMessage) async throws {
        sentMessages.append(message)
        try await onSendDictation?(message)
    }

    func sendDictationAudio(_ data: Data) async throws {
        sentAudio.append(data)
        try await onSendAudio?(data)
    }

    func closeDictationTransport() {
        closeCount += 1
    }
}

/// A microphone for a real server take: each push sends a 16 kHz tone through the take's
/// feed (the PCM stream and the kept audio) and reports its level.
@MainActor
final class ServerTestMicrophone: DictationAudioSource, @unchecked Sendable {
    let levels: AsyncStream<DictationLevelFrame>
    var metadata: [String: String] { [:] }
    var hearsReadyHaptic: Bool { false }
    private let levelContinuation: AsyncStream<DictationLevelFrame>.Continuation
    private var feed: (any DictationCaptureFeed)?
    private let initialSeconds: Double
    private let inputRate: Double
    private let lock = NSLock()
    private var stopFlushes: [Bool] = []
    var rebuildError: Error?
    var stops: [Bool] { lock.withLock { stopFlushes } }
    var isRunning: Bool { lock.withLock { stopFlushes.isEmpty } }

    init(initialSeconds: Double = 0, inputRate: Double = 16_000) {
        self.initialSeconds = initialSeconds
        self.inputRate = inputRate
        (levels, levelContinuation) = AsyncStream.makeStream(of: DictationLevelFrame.self)
    }

    func start(
        feeding makeFeed: @escaping @MainActor (AVAudioFormat) throws -> any DictationCaptureFeed,
        format _: DictationCaptureFormat
    ) async throws -> DictationStartTimings {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: inputRate, channels: 1) else {
            throw DictationCaptureError.invalidAudioFormat("test format")
        }
        self.feed = try makeFeed(format)
        if initialSeconds > 0 { push(seconds: initialSeconds) }
        return DictationStartTimings(analyzerStartMs: 0, audioStartMs: 0)
    }

    func rebuild() async throws {
        if let rebuildError { throw rebuildError }
    }

    /// Speech-level 440 Hz tone, half a second by default, in ~100 ms tap buffers.
    func push(seconds: Double = 0.5) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: inputRate, channels: 1) else { return }
        var remaining = Int(inputRate * seconds)
        var phase = 0.0
        while remaining > 0 {
            let frames = min(remaining, Int(inputRate / 10))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
                  let samples = buffer.floatChannelData?[0] else { return }
            buffer.frameLength = AVAudioFrameCount(frames)
            for i in 0..<frames {
                samples[i] = 0.5 * Float(sin(phase))
                phase += 2 * .pi * 440 / inputRate
            }
            if feed?.feed(buffer, at: nil, nativeLevel: 0.3) != nil {
                levelContinuation.yield(DictationLevelFrame(level: 0.3))
            }
            remaining -= frames
        }
    }

    func stop(flush: Bool) {
        lock.withLock { stopFlushes.append(flush) }
        if flush { feed?.flush() }
        levelContinuation.finish()
    }
}

/// What Apple's offline pass was given, and what it answers.
final class TestOfflinePass: DictationVocabularyOfflineFallback {
    private let calls = Mutex<[(samples: Int, phrases: [String])]>([])
    private let answer: Result<String, TestVoiceError>

    init(answer: Result<String, TestVoiceError>) {
        self.answer = answer
    }

    var sampleCounts: [Int] { calls.withLock { $0.map(\.samples) } }
    var phrases: [[String]] { calls.withLock { $0.map(\.phrases) } }

    func transcribe(_ kept: DictationKeptAudio, locale: Locale) async throws -> String {
        try await transcribe(kept, locale: locale, vocabulary: DictationVocabulary())
    }

    func transcribe(
        _ kept: DictationKeptAudio,
        locale _: Locale,
        vocabulary: DictationVocabulary
    ) async throws -> String {
        calls.withLock { $0.append((kept.sampleCount, vocabulary.phrases)) }
        return try answer.get()
    }
}

/// One server take as production builds it: the take's stream transport over a test socket,
/// under the kit's `RemoteDictationEngine`. `ready` answers `dictation_start` with
/// `dictation_ready`.
@MainActor
final class ServerTake {
    let socket: TestDictationSocket
    let messages: (stream: AsyncStream<ServerMessage>, continuation: AsyncStream<ServerMessage>.Continuation)
    let session: any DictationEngineSession
    private let made: MicrophoneSlot
    var microphone: ServerTestMicrophone? { made.source as? ServerTestMicrophone }

    @MainActor
    private final class MicrophoneSlot {
        var source: (any DictationAudioSource)?
    }

    init(
        ready: DictationProviderInfo?? = .some(nil),
        request: DictationTakeRequest = DictationTakeRequest(locale: Locale(identifier: "en-US")),
        offline: any DictationOfflineFallback = TestOfflinePass(answer: .success("")),
        clock: any DictationClock = SystemDictationClock(),
        audio makeSource: @escaping DictationAudioSourceFactory = { ServerTestMicrophone(initialSeconds: 0.5) }
    ) throws {
        let socket = TestDictationSocket()
        let messages = AsyncStream<ServerMessage>.makeStream()
        let made = MicrophoneSlot()
        self.socket = socket
        self.messages = messages
        self.made = made
        if let ready {
            socket.onSendDictation = { message in
                if case .dictationStart = message { messages.continuation.yield(.dictationReady(provider: ready)) }
            }
        }
        let transport = OppiDictationStreamTransport(
            socket: socket,
            messages: messages.stream,
            contextualStrings: DictationContextualStrings.prepared(request.vocabulary.phrases)
        )
        session = try OppiDictationProvider.makeTakeSession(
            transport: transport,
            request: request,
            preparation: DictationPreparation(),
            clock: clock,
            audioSourceFactory: {
                let source = makeSource()
                made.source = source
                return source
            },
            offlineFallback: offline,
            readyTimeout: RemoteDictationEngine.defaultReadyTimeout
        )
        _ = session.levels
    }

    /// Answers `dictation_stop` with `final`.
    func answerStop(with final: ServerMessage) {
        let messages = self.messages
        let previous = socket.onSendDictation
        socket.onSendDictation = { message in
            try await previous?(message)
            if case .dictationStop = message { messages.continuation.yield(final) }
        }
    }
}

/// The take's events as they arrive, readable while it runs.
@MainActor
final class ServerTakeEventLog {
    var events: [DictationEvent] = []
    var error: Error?
    var finished = false

    init(_ events: AsyncThrowingStream<DictationEvent, Error>) {
        Task { @MainActor in
            do {
                for try await event in events { self.events.append(event) }
            } catch {
                self.error = error
            }
            self.finished = true
        }
    }

    var transcripts: [DictationEvent] {
        events.filter { if case .replaceFinalTranscript = $0 { true } else { false } }
    }
}

// MARK: - Server take

/// Oppi's `/dictation/stream` take on the kit's `RemoteDictationEngine`: what goes over the
/// wire and what the take hears back. The engine's own buffering, deadlines and fallback
/// rules are covered in yuwp-kit.
@Suite("Server dictation take")
@MainActor
struct ServerDictationTakeTests {
    @Test func audioRecordedBeforeReadyReachesTheServerFirstThenTheBackendResolves() async throws {
        let take = try ServerTake(ready: nil)
        let log = ServerTakeEventLog(take.session.events)
        _ = try await take.session.start()
        take.microphone?.push()
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { take.socket.sentAudio.isEmpty })

        take.messages.continuation.yield(.dictationReady(
            provider: DictationProviderInfo(sttProvider: "streaming", sttModel: "live-model")
        ))
        #expect(await waitForMainActorCondition { take.socket.sentAudioBytes == 32_000 })
        #expect(await waitForMainActorCondition {
            log.events.first == .backendResolved(backend: "streaming", model: "live-model")
        })
        await take.session.cancel()
    }

    @Test func liveResultsAndTheFinalReachTheTakeAndStopSendsEveryByteFirst() async throws {
        let take = try ServerTake()
        let log = ServerTakeEventLog(take.session.events)
        _ = try await take.session.start()
        #expect(await waitForMainActorCondition { take.socket.sentAudioBytes == 16_000 })
        take.messages.continuation.yield(.dictationResult(
            text: "hello wor",
            snap: false,
            split: DictationTranscriptSplit(committedText: "hello", activeText: "wor")
        ))
        take.messages.continuation.yield(.dictationResult(text: "hello world", snap: true))
        #expect(await waitForMainActorCondition { log.transcripts.count == 2 })

        var bytesAtStop = 0
        take.socket.onSendDictation = { [socket = take.socket, messages = take.messages] message in
            guard case .dictationStop = message else { return }
            bytesAtStop = socket.sentAudioBytes
            messages.continuation.yield(.dictationFinal(text: "Hello, world.", incomplete: true))
        }
        take.microphone?.push()
        await take.session.stop()

        #expect(await waitForMainActorCondition { log.finished })
        #expect(log.error == nil)
        #expect(bytesAtStop == 32_000, "Stop sends the whole take before dictation_stop")
        #expect(log.events == [
            .replaceFinalTranscript("hello wor", snap: false, committedText: "hello", activeText: "wor"),
            .replaceFinalTranscript("hello world", snap: true),
            .replaceFinalTranscript("Hello, world.", snap: true),
            .transcriptIncomplete,
        ])
        #expect(take.session.finalPassReport == DictationFinalPassReport())
        #expect(take.session.finalWords == nil, "dictation_final carries no word times")
        #expect(take.socket.closeCount == 1)
        #expect(!take.socket.sentCancel)
    }

    @Test func dictationStartCarriesTheTakesPreparedPhrases() async throws {
        let take = try ServerTake(request: DictationTakeRequest(
            locale: Locale(identifier: "en-US"),
            vocabulary: DictationVocabulary(phrases: ["  Foo Bar  ", "", "Yuwp"])
        ))
        #expect(await waitForMainActorCondition { take.socket.startPhrases == ["Foo Bar", "Yuwp"] })
        await take.session.cancel()
    }

    /// The connection drops mid-take: the take hears it, records on, and Stop runs Apple's
    /// offline pass over every sample with the take's dictionary phrases.
    @Test func aConnectionLostMidTakeEndsLikeStopWithApplesPassOverTheKeptAudio() async throws {
        let offline = TestOfflinePass(answer: .success("offline words"))
        let take = try ServerTake(
            request: DictationTakeRequest(
                locale: Locale(identifier: "en-US"),
                vocabulary: DictationVocabulary(phrases: ["Yuwp"])
            ),
            offline: offline
        )
        let log = ServerTakeEventLog(take.session.events)
        _ = try await take.session.start()
        #expect(await waitForMainActorCondition { take.socket.sentAudioBytes == 16_000 })

        take.messages.continuation.finish()
        #expect(await waitForMainActorCondition { log.events == [.engineLost(VoiceInputError.dictationConnectionLost)] })
        if case .engineLost(let error) = log.events.first {
            #expect(TelemetryErrorKind.classify(error) == .notConnected)
        }
        #expect(take.microphone?.isRunning == true, "The take records on until it is ended")
        take.microphone?.push()
        await take.session.stop()

        #expect(await waitForMainActorCondition { log.finished })
        #expect(log.error == nil, "A lost connection never fails the take")
        #expect(log.events.last == .replaceFinalTranscript(
            "offline words", snap: true, committedText: "offline words", activeText: ""
        ))
        #expect(offline.sampleCounts == [16_000], "Both half-second pushes reach the offline pass")
        #expect(offline.phrases == [["Yuwp"]])
        #expect(take.session.finalPassReport == DictationFinalPassReport(result: .failed, fallback: .appleOffline))
        #expect(!take.socket.sentStop)
        #expect(take.microphone?.stops == [true])
        #expect(take.socket.closeCount == 1)
    }

    /// A fatal server error mid-take whose offline pass fails too: no new text, the live
    /// text stays.
    @Test func aFatalErrorWithAFailedOfflinePassKeepsTheLiveText() async throws {
        let offline = TestOfflinePass(answer: .failure(TestVoiceError("Speech assets missing")))
        let take = try ServerTake(offline: offline)
        let log = ServerTakeEventLog(take.session.events)
        _ = try await take.session.start()
        #expect(await waitForMainActorCondition { take.socket.sentAudioBytes == 16_000 })

        take.messages.continuation.yield(.dictationError(error: "transient", fatal: false))
        take.messages.continuation.yield(.dictationError(error: "upstream STT died", fatal: true))
        #expect(await waitForMainActorCondition { !log.events.isEmpty })
        if case .engineLost(VoiceInputError.remoteServerError(let message)) = log.events.first {
            #expect(message.contains("upstream STT died"))
        } else {
            Issue.record("Expected the fatal error as a lost engine, got \(log.events)")
        }
        await take.session.stop()

        #expect(await waitForMainActorCondition { log.finished })
        #expect(log.error == nil)
        #expect(log.events.count == 1)
        #expect(offline.sampleCounts == [8_000])
        #expect(take.session.finalPassReport == DictationFinalPassReport(result: .failed, fallback: .liveText))
    }

    /// A socket that died without closing never answers `dictation_stop`: Stop gives up after
    /// its limit (15 s for a short take) and finishes from the kept audio.
    @Test func aFinalThatNeverComesIsBoundedAndFinishedFromTheKeptAudio() async throws {
        let offline = TestOfflinePass(answer: .success("offline words"))
        let clock = ManualDictationClock()
        let take = try ServerTake(offline: offline, clock: clock)
        let log = ServerTakeEventLog(take.session.events)
        _ = try await take.session.start()
        #expect(await waitForMainActorCondition { take.socket.sentAudioBytes == 16_000 })

        let stop = Task { await take.session.stop() }
        #expect(await waitForMainActorCondition { take.socket.sentStop })
        clock.advance(by: .seconds(14))
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(100)) { !log.finished })
        clock.advance(by: .seconds(1))
        await stop.value

        #expect(await waitForMainActorCondition { log.finished })
        #expect(log.error == nil)
        #expect(log.events.last == .replaceFinalTranscript(
            "offline words", snap: true, committedText: "offline words", activeText: ""
        ))
        #expect(offline.sampleCounts == [8_000])
        #expect(take.session.finalPassReport == DictationFinalPassReport(result: .timedOut, fallback: .appleOffline))
    }

    /// No `dictation_ready` within 10 s while recording: the take hears a timed-out server
    /// and Stop finishes it from the kept audio.
    @Test func aServerThatNeverGetsReadyTimesOutAndStopFinishesFromTheKeptAudio() async throws {
        let offline = TestOfflinePass(answer: .success("offline words"))
        let clock = ManualDictationClock()
        let take = try ServerTake(ready: nil, offline: offline, clock: clock)
        let log = ServerTakeEventLog(take.session.events)
        _ = try await take.session.start()
        #expect(await waitForMainActorCondition { !take.socket.sentMessages.isEmpty })

        clock.advance(by: .seconds(10))
        #expect(await waitForMainActorCondition { !log.events.isEmpty })
        if case .engineLost(let error) = log.events.first {
            #expect(TelemetryErrorKind.classify(error) == .timeout)
        } else {
            Issue.record("Expected a timed-out server, got \(log.events)")
        }
        await take.session.stop()

        #expect(await waitForMainActorCondition { log.finished })
        #expect(take.socket.sentAudio.isEmpty)
        #expect(offline.sampleCounts == [8_000])
        #expect(take.socket.closeCount == 1)
    }

    /// A server error while the microphone is still starting rejects the start with that error
    /// and stops the pending microphone start.
    @Test func aServerErrorBeforeFirstAudioRejectsStartWithThatError() async throws {
        @MainActor
        final class SlowMicrophone: DictationAudioSource {
            let levels = AsyncStream<DictationLevelFrame> { $0.finish() }
            private(set) var startAttempts = 0
            private(set) var cancelled = false

            func start(
                feeding _: @escaping @MainActor (AVAudioFormat) throws -> any DictationCaptureFeed,
                format _: DictationCaptureFormat
            ) async throws -> DictationStartTimings {
                startAttempts += 1
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    cancelled = true
                    throw error
                }
                throw DictationCaptureError.audioCaptureUnavailable
            }

            func rebuild() async throws {}
            func stop(flush _: Bool) async {}
        }
        let microphone = SlowMicrophone()
        let socket = TestDictationSocket()
        let messages = AsyncStream<ServerMessage>.makeStream()
        let session = try OppiDictationProvider.makeTakeSession(
            transport: OppiDictationStreamTransport(socket: socket, messages: messages.stream, contextualStrings: []),
            request: DictationTakeRequest(locale: Locale(identifier: "en-US")),
            preparation: DictationPreparation(),
            clock: SystemDictationClock(),
            audioSourceFactory: { microphone },
            offlineFallback: TestOfflinePass(answer: .success("")),
            readyTimeout: RemoteDictationEngine.defaultReadyTimeout
        )
        let start = Task { @MainActor () -> Error? in
            do {
                _ = try await session.start()
                return nil
            } catch {
                return error
            }
        }
        #expect(await waitForMainActorCondition { microphone.startAttempts == 1 })
        messages.continuation.yield(.dictationError(error: "backend down", fatal: true))
        let error = await start.value
        if case VoiceInputError.remoteServerError(let message)? = error {
            #expect(message.contains("backend down"))
        } else {
            Issue.record("Expected the server error, got \(String(describing: error))")
        }
        #expect(microphone.cancelled)
        #expect(socket.closeCount == 1)
    }

    @Test func cancelSendsDictationCancelOnceAndKeepsNoAudio() async throws {
        let take = try ServerTake()
        _ = try await take.session.start()
        #expect(await waitForMainActorCondition { take.socket.sentAudioBytes == 16_000 })

        await take.session.cancel()
        await take.session.cancel()

        #expect(await waitForMainActorCondition { take.socket.sentCancel })
        #expect(take.socket.cancelCount == 1)
        #expect(!take.socket.sentStop)
        #expect(take.socket.closeCount == 1)
        #expect(take.microphone?.stops == [false])
        #expect(take.session.keptAudio == nil)
    }

    /// The kit cancels only a transport it started, so a take made but never started still
    /// cancels on the server and closes its socket once released.
    @Test func aTakeMadeButNeverStartedCancelsOnTheServerWhenReleased() async throws {
        var take: ServerTake? = try ServerTake()
        let socket = try #require(take?.socket)
        await take?.session.cancel()
        take = nil

        #expect(await waitForMainActorCondition { socket.sentCancel && socket.closeCount == 1 })
        #expect(socket.cancelCount == 1)
        #expect(!socket.sentStop)
    }

    /// The provider drops its prepared transport at once; the cancel must still reach the server.
    @Test func cancelPreparationCancelsThePreparedTakeOnTheServer() async throws {
        let connection = ServerConnection()
        let credentials = ServerCredentials(
            host: "localhost", port: 7749, token: "test-token", name: "test-server", scheme: .http
        )
        _ = await configureTestConnection(connection, credentials: credentials)
        let provider = OppiDictationProvider()
        provider.bindServerContext(credentials: credentials, connection: connection)
        let socket = TestDictationSocket()
        provider._makeDictationSocketForTesting = { (socket, AsyncStream { _ in }) }
        _ = try await provider.prepare(DictationTakeRequest(locale: Locale(identifier: "en-US")))

        provider.cancelPreparation()

        #expect(await waitForMainActorCondition { socket.sentCancel && socket.closeCount == 1 })
        #expect(socket.cancelCount == 1)
    }

    /// The server reads every byte as 16 kHz mono Int16 little-endian, whatever the
    /// microphone rate (a Bluetooth HFP headset reports 24 kHz). A mislabelled rate would
    /// shift pitch and duration; this sends a tone through the take and checks the bytes.
    @Test(arguments: [16_000.0, 24_000.0, 44_100.0, 48_000.0])
    func sentPCMIs16kMonoInt16AtAnyInputRate(inputRate: Double) async throws {
        let take = try ServerTake { ServerTestMicrophone(inputRate: inputRate) }
        take.answerStop(with: .dictationFinal(text: "tone"))
        _ = try await take.session.start()
        take.microphone?.push(seconds: 2)
        await take.session.stop()

        var pcm = Data()
        for chunk in take.socket.sentAudio { pcm.append(chunk) }
        #expect(pcm.count % 2 == 0)
        let samples: [Int16] = pcm.withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).map { Int16(littleEndian: $0) }
        }
        // Duration: 16 kHz output, the resampler tail flushed at Stop.
        #expect(abs(Double(samples.count) - 2 * 16_000) < 16_000 * 0.02)

        let settled = samples.dropFirst(1_600).dropLast(1_600).map { Double($0) / Double(Int16.max) }
        var crossings = 0
        for (a, b) in zip(settled, settled.dropFirst()) where (a < 0) != (b < 0) { crossings += 1 }
        let measuredHz = Double(crossings) / 2 / (Double(settled.count) / 16_000)
        #expect(abs(measuredHz - 440) < 5, "\(inputRate) Hz input played back at \(measuredHz) Hz")
        let rms = sqrt(settled.map { $0 * $0 }.reduce(0, +) / Double(settled.count))
        #expect(abs(rms - 0.5 / sqrt(2)) < 0.02, "RMS \(rms)")
    }

    /// The kit's rule: an empty server final keeps the take's live text as its text.
    @Test func anEmptyFinalKeepsTheLiveText() async throws {
        let take = try ServerTake()
        take.answerStop(with: .dictationFinal(text: ""))
        let log = ServerTakeEventLog(take.session.events)
        _ = try await take.session.start()
        take.messages.continuation.yield(.dictationResult(text: "kept words", snap: false))
        #expect(await waitForMainActorCondition { !log.events.isEmpty })
        await take.session.stop()

        #expect(await waitForMainActorCondition { log.finished })
        #expect(log.events.last == .replaceFinalTranscript(
            "kept words", snap: true, committedText: "kept words", activeText: ""
        ))
        #expect(take.session.finalPassReport == DictationFinalPassReport(result: .finished, fallback: .liveText))
    }

    @Test func remoteEngineErrorsMapToOppisErrors() {
        #expect(VoiceInputError.surfacing(RemoteDictationError.readyTimedOut) as? VoiceInputError == .remoteRequestTimedOut)
        #expect(VoiceInputError.surfacing(RemoteDictationError.transportClosed) as? VoiceInputError == .dictationConnectionLost)
        #expect(TelemetryErrorKind.classify(RemoteDictationError.readyTimedOut) == .timeout)
        #expect(TelemetryErrorKind.classify(RemoteDictationError.transportClosed) == .notConnected)
        #expect(VoiceInputTelemetry.userFacingMessage(for: RemoteDictationError.transportClosed)
            == VoiceInputError.dictationConnectionLost.errorDescription)
    }
}
