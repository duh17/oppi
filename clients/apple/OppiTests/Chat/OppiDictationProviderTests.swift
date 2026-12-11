@preconcurrency import AVFoundation
import Foundation
import Testing

@testable import Oppi

@MainActor
final class TestDictationTransport: DictationTransport {
    var sentMessages: [ClientMessage] = []
    var sentAudio: [Data] = []
    var closeCount = 0
    var onSendDictation: ((ClientMessage) async throws -> Void)?
    var onSendAudio: ((Data) async throws -> Void)?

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

@MainActor
@discardableResult
private func installTestDictationTransport(
    on provider: OppiDictationProvider,
    transport: TestDictationTransport = TestDictationTransport(),
    messages: AsyncStream<ServerMessage> = AsyncStream<ServerMessage> { _ in }
) -> TestDictationTransport {
    provider._makeDictationTransportForTesting = { (transport, messages) }
    return transport
}

/// Substitute only the microphone startup; Stop, events, PCM drain and cleanup
/// are the real OppiDictationSession, including an indefinitely open receive side.
@MainActor
final class TestPCMDictationSession: VoiceTranscriptionSession {
    let session: OppiDictationSession
    var events: AsyncThrowingStream<VoiceSessionEvent, Error> { session.events }
    var audioLevels: AsyncStream<VoiceSpectrumFrame> { session.audioLevels }

    init(_ session: OppiDictationSession) { self.session = session }

    func start() async throws -> VoiceSessionStartTimings {
        session._installPCMInputForTesting()
        session._startMessageListenerForTesting()
        session._startAudioDrainTaskForTesting()
        return VoiceSessionStartTimings(analyzerStartMs: 0, audioStartMs: 0)
    }

    func stop() async { await session.stop() }
    func cancel() async { await session.cancel() }
    func rebuildAudioCapture() async throws { try await session.rebuildAudioCapture() }
}

// MARK: - Dictation ServerMessage Decoding

@Suite("Dictation ServerMessage decoding")
struct DictationServerMessageDecodingTests {

    @Test func decodesReadyMinimal() throws {
        let message = try decode(#"{"type":"dictation_ready"}"#)
        #expect(message == .dictationReady(provider: nil, contextApplied: nil))
    }

    @Test func decodesReadyWithProviderInfo() throws {
        let json = #"{"type":"dictation_ready","sttProvider":"mlx-server","sttModel":"Qwen3-ASR-1.7B"}"#
        let message = try decode(json)
        let expected = DictationProviderInfo(
            sttProvider: "mlx-server",
            sttModel: "Qwen3-ASR-1.7B"
        )
        #expect(message == .dictationReady(provider: expected, contextApplied: nil))
    }

    @Test func decodesReadyWithContextApplied() throws {
        let json = #"{"type":"dictation_ready","sttProvider":"mlx-server","sttModel":"Qwen3-ASR-1.7B","contextApplied":true}"#
        let message = try decode(json)
        let expected = DictationProviderInfo(
            sttProvider: "mlx-server",
            sttModel: "Qwen3-ASR-1.7B"
        )
        #expect(message == .dictationReady(provider: expected, contextApplied: true))
    }

    @Test func decodesReadyWithContextAppliedFalse() throws {
        let json = #"{"type":"dictation_ready","contextApplied":false}"#
        let message = try decode(json)
        #expect(message == .dictationReady(provider: nil, contextApplied: false))
    }

    @Test func decodesReadyWithPartialProviderInfo() throws {
        // If only sttProvider is present but not sttModel, provider should be nil
        let json = #"{"type":"dictation_ready","sttProvider":"openai"}"#
        let message = try decode(json)
        #expect(message == .dictationReady(provider: nil))
    }

    @Test func decodesResult() throws {
        let json = #"{"type":"dictation_result","text":"Hello world"}"#
        let message = try decode(json)
        #expect(message == .dictationResult(text: "Hello world", snap: false))
    }

    @Test func decodesResultWithCommittedAndActiveSplit() throws {
        let json = #"{"type":"dictation_result","text":"Hello world","committedText":"Hello","activeText":"world"}"#
        let message = try decode(json)
        #expect(message == .dictationResult(
            text: "Hello world",
            snap: false,
            split: DictationTranscriptSplit(committedText: "Hello", activeText: "world")
        ))
    }

    @Test func decodesFinal() throws {
        let json = #"{"type":"dictation_final","text":"Hello world how are you"}"#
        let message = try decode(json)
        #expect(message == .dictationFinal(text: "Hello world how are you"))
    }

    @Test func decodesFinalMinimal() throws {
        let json = #"{"type":"dictation_final","text":"Hello"}"#
        let message = try decode(json)
        #expect(message == .dictationFinal(text: "Hello"))
    }

    @Test func decodesIncompleteFinal() throws {
        let json = #"{"type":"dictation_final","text":"Hello wor","incomplete":true}"#
        let message = try decode(json)
        #expect(message == .dictationFinal(text: "Hello wor", incomplete: true))
    }

    @Test func decodesError() throws {
        let json = #"{"type":"dictation_error","error":"STT backend unreachable","fatal":true}"#
        let message = try decode(json)
        #expect(message == .dictationError(error: "STT backend unreachable", fatal: true))
    }

    @Test func decodesErrorDefaultsFatalToFalse() throws {
        let json = #"{"type":"dictation_error","error":"transient failure"}"#
        let message = try decode(json)
        #expect(message == .dictationError(error: "transient failure", fatal: false))
    }

    private func decode(_ json: String) throws -> ServerMessage {
        let data = try #require(json.data(using: .utf8))
        return try JSONDecoder().decode(ServerMessage.self, from: data)
    }
}

// MARK: - Dictation ClientMessage Encoding

@Suite("Dictation ClientMessage encoding")
struct DictationClientMessageEncodingTests {

    @Test func encodesStart() throws {
        let message = ClientMessage.dictationStart()
        let json = try encode(message)
        #expect(json.contains("\"type\":\"dictation_start\""))
        #expect(!json.contains("contextualStrings"))
    }

    @Test func encodesStartWithContextualStrings() throws {
        let json = try encode(.dictationStart(contextualStrings: ["Foo Bar", "Yuwp"]))
        #expect(json.contains("\"type\":\"dictation_start\""))
        #expect(json.contains("\"contextualStrings\""))
        #expect(json.contains("Foo Bar"))
        #expect(json.contains("Yuwp"))
    }

    @Test func encodingDropsIllegalContextualStrings() throws {
        let json = try encode(.dictationStart(contextualStrings: ["", "  ", "ok\nno"]))
        #expect(json.contains("\"type\":\"dictation_start\""))
        #expect(!json.contains("contextualStrings"))
    }

    @Test func encodesStop() throws {
        let message = ClientMessage.dictationStop
        let json = try encode(message)
        #expect(json.contains("\"type\":\"dictation_stop\""))
    }

    @Test func encodesCancel() throws {
        let message = ClientMessage.dictationCancel
        let json = try encode(message)
        #expect(json.contains("\"type\":\"dictation_cancel\""))
    }

    private func encode(_ message: ClientMessage) throws -> String {
        let data = try JSONEncoder().encode(message)
        return try #require(String(data: data, encoding: .utf8))
    }
}

// MARK: - PCM Conversion

@Suite("PCM conversion")
struct PCMConversionTests {

    @Test func convertsFloat32ToInt16PCM() throws {
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            channels: 1,
            interleaved: false
        ))

        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        buffer.frameLength = 4

        let floatData = try #require(buffer.floatChannelData?[0])
        floatData[0] = 0.0      // silence
        floatData[1] = 1.0      // max positive
        floatData[2] = -1.0     // max negative
        floatData[3] = 0.5      // mid positive

        let pcmData = OppiDictationSession.convertToInt16PCM(buffer: buffer)

        // 4 samples * 2 bytes each = 8 bytes
        #expect(pcmData.count == 8)

        // Verify sample values (little-endian Int16)
        pcmData.withUnsafeBytes { raw in
            let int16Ptr = raw.bindMemory(to: Int16.self)
            #expect(int16Ptr[0] == 0)           // silence
            #expect(int16Ptr[1] == Int16.max)   // max positive
            #expect(int16Ptr[2] == -Int16.max)  // max negative
            #expect(int16Ptr[3] == Int16(0.5 * Float(Int16.max)))  // mid positive
        }
    }

    @Test func closedOrBackpressuredPCMStreamStopsDeliveryHeartbeat() {
        let (stream, continuation) = AsyncStream.makeStream(
            of: Data.self,
            bufferingPolicy: .bufferingOldest(1)
        )
        let events = AsyncThrowingStream<VoiceSessionEvent, Error>.makeStream()
        withExtendedLifetime(stream) {
            #expect(AudioEngineHelper.enqueueCaptureInput(Data([1]), into: continuation, events: events.continuation))
            #expect(!AudioEngineHelper.enqueueCaptureInput(Data([2]), into: continuation, events: events.continuation))
            #expect(!AudioEngineHelper.enqueueCaptureInput(Data([3]), into: continuation, events: events.continuation))
        }
    }

    @Test func emptyBufferReturnsEmptyData() throws {
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            channels: 1,
            interleaved: false
        ))

        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 0))
        buffer.frameLength = 0

        let pcmData = OppiDictationSession.convertToInt16PCM(buffer: buffer)
        #expect(pcmData.isEmpty)
    }

    @Test func clampsOutOfRangeValues() throws {
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            channels: 1,
            interleaved: false
        ))

        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2))
        buffer.frameLength = 2

        let floatData = try #require(buffer.floatChannelData?[0])
        floatData[0] = 2.0    // over max
        floatData[1] = -3.0   // under min

        let pcmData = OppiDictationSession.convertToInt16PCM(buffer: buffer)

        pcmData.withUnsafeBytes { raw in
            let int16Ptr = raw.bindMemory(to: Int16.self)
            #expect(int16Ptr[0] == Int16.max)    // clamped to max
            #expect(int16Ptr[1] == -Int16.max)   // clamped to min
        }
    }
}

// MARK: - Event Mapping

@Suite("Dictation event mapping")
struct DictationEventMappingTests {

    @Test func resultMapsToReplaceFinalTranscript() {
        let event = mapServerMessage(.dictationResult(text: "Hello world", snap: false))
        #expect(event == .replaceFinalTranscript("Hello world"))
    }

    @Test func resultMapsCommittedAndActiveSplit() {
        let event = mapServerMessage(
            .dictationResult(
                text: "Hello world",
                snap: false,
                split: DictationTranscriptSplit(committedText: "Hello", activeText: "world")
            )
        )
        #expect(event == .replaceFinalTranscript(
            "Hello world",
            snap: false,
            committedText: "Hello",
            activeText: "world"
        ))
    }

    @Test func finalMapsToSettledReplaceFinalTranscript() {
        let event = mapServerMessage(.dictationFinal(text: "Complete transcript"))
        #expect(event == .replaceFinalTranscript("Complete transcript", snap: true))
    }

    @Test func readyMapsToNil() {
        let event = mapServerMessage(.dictationReady(provider: nil))
        #expect(event == nil)
    }

    @Test func nonFatalErrorMapsToNil() {
        let event = mapServerMessage(.dictationError(error: "transient", fatal: false))
        #expect(event == nil)
    }

    /// Map a server message to the VoiceSessionEvent it would produce,
    /// following the same logic as OppiDictationSession's message listener.
    private func mapServerMessage(_ message: ServerMessage) -> VoiceSessionEvent? {
        switch message {
        case .dictationReady:
            return nil
        case .dictationResult(let text, let snap, let split):
            return .replaceFinalTranscript(
                text,
                snap: snap,
                committedText: split?.committedText,
                activeText: split?.activeText
            )
        case .dictationFinal(let text, let split, _):
            return text.isEmpty ? nil : .replaceFinalTranscript(
                text,
                snap: true,
                committedText: split?.committedText,
                activeText: split?.activeText
            )
        case .dictationError(_, let fatal):
            return fatal ? nil : nil
        default:
            return nil
        }
    }
}

// MARK: - Provider Tests

@Suite("OppiDictationProvider")
@MainActor
struct OppiDictationProviderTests {

    @Test func providerIdAndEngine() {
        let provider = OppiDictationProvider()
        #expect(provider.id == .oppiServer)
        #expect(provider.engine == .serverDictation)
    }

    @Test func prepareSessionThrowsWithoutCredentials() async {
        let provider = OppiDictationProvider()
        let context = VoiceProviderContext(
            locale: Locale(identifier: "en-US"),
            source: "test",
            serverCredentials: nil
        )

        await #expect(throws: VoiceInputError.self) {
            try await provider.prepareSession(context: context)
        }
    }

    @Test func prepareSessionThrowsWithoutConnection() async {
        let provider = OppiDictationProvider()
        // Has credentials but no connection
        let context = VoiceProviderContext(
            locale: Locale(identifier: "en-US"),
            source: "test",
            serverCredentials: ServerCredentials(
                host: "localhost", port: 7749,
                token: "test-token",
                name: "test-server",
                scheme: .http
            )
        )

        await #expect(throws: VoiceInputError.self) {
            try await provider.prepareSession(context: context)
        }
    }

    @Test func makeSessionThrowsWithoutPrepare() {
        let provider = OppiDictationProvider()
        let context = VoiceProviderContext(
            locale: Locale(identifier: "en-US"),
            source: "test"
        )
        let preparation = VoiceProviderPreparation(
            audioFormat: nil,
            modelPath: .cold
        )

        #expect(throws: VoiceInputError.self) {
            try provider.makeSession(context: context, preparation: preparation)
        }
    }

    @Test func registryIncludesOppiDictationProvider() {
        let registry = VoiceProviderRegistry.makeDefault()
        let provider = registry.provider(for: .serverDictation)
        #expect(provider is OppiDictationProvider)
    }
}

// MARK: - Disconnect Regression Tests

@Suite("Dictation disconnect regression")
@MainActor
struct DictationDisconnectRegressionTests {

    @Test func unexpectedMessageStreamEndSurfacesDisconnectError() async {
        let transport = TestDictationTransport()
        let recordingPair = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: recordingPair.stream
        )

        let errorTask = Task {
            await consumeStreamError(from: session.events)
        }

        session._startMessageListenerForTesting()
        recordingPair.continuation.finish()

        let error = await errorTask.value
        #expect(error?.localizedDescription == "Dictation connection lost")
    }

    @Test func audioDrainSendFailureSurfacesDisconnectError() async {
        let transport = TestDictationTransport()
        transport.onSendAudio = { _ in
            throw WebSocketError.notConnected
        }

        let recordingPair = AsyncStream.makeStream(of: ServerMessage.self)
        let audioPair = AsyncStream.makeStream(of: Data.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: recordingPair.stream
        )

        let errorTask = Task {
            await consumeStreamError(from: session.events)
        }

        session._setPendingAudioStreamForTesting(audioPair.stream)
        session._startAudioDrainTaskForTesting()
        audioPair.continuation.yield(Data([0x01, 0x02]))
        audioPair.continuation.finish()

        let error = await errorTask.value
        #expect(error?.localizedDescription == "Dictation connection lost")
    }

    private func consumeStreamError(
        from events: AsyncThrowingStream<VoiceSessionEvent, Error>
    ) async -> Error? {
        do {
            for try await _ in events {}
            return nil
        } catch {
            return error
        }
    }
}

// MARK: - Crash Regression Tests

@Suite("Dictation crash regression")
@MainActor
struct DictationCrashRegressionTests {

    /// Regression: provider(for:) used fatalError on missing provider,
    /// crashing the app when server returned 404 for /dictation.
    /// Now throws VoiceInputError instead.
    @Test func providerLookupDoesNotCrashOnMissingEngine() {
        let registry = VoiceProviderRegistry(providers: [])
        let provider = registry.provider(for: .serverDictation)
        #expect(provider == nil, "Missing provider should return nil, not crash")
    }

    /// Regression: VoiceInputManager.provider(for:) used fatalError.
    /// Verify it throws a recoverable error instead.
    @Test func managerHandlesMissingProviderGracefully() async throws {
        let emptyRegistry = VoiceProviderRegistry(providers: [])
        let manager = VoiceInputManager(
            providerRegistry: emptyRegistry,
            systemAccess: MockSystemAccess(hasPermissions: true)
        )
        manager.setEngineMode(.remote)

        do {
            try await manager.startRecording(source: "test")
            Issue.record("Expected startRecording to throw for missing provider")
        } catch {
            #expect(manager.state != .recording)
        }
    }
}

// MARK: - Mock System Access (for crash regression tests)

private struct MockSystemAccess: VoiceInputSystemAccessing {
    let hasPermissions: Bool
    var hasMicPermission: Bool { hasPermissions }
    func requestMicPermission() async -> Bool { hasPermissions }
    func activateAudioSession(inAppPlaybackActive _: Bool) throws {}
    func activateBuiltInAudioSession(inAppPlaybackActive _: Bool) throws {}
    func deactivateAudioSession() {}
    func allowSystemAlertInterruptions() {}
    func allowServerDictation(to _: AISharingConsent.Recipient, serverId _: String?) async -> Bool { true }
}

// MARK: - Provider Lifecycle Tests

@Suite("OppiDictationProvider lifecycle")
@MainActor
struct OppiDictationProviderLifecycleTests {

    private static func makeCredentials() -> ServerCredentials {
        ServerCredentials(
            host: "localhost", port: 7749,
            token: "test-token",
            name: "test-server",
            scheme: .http
        )
    }

    private static func makeContextWithConnection() async -> (VoiceProviderContext, ServerConnection) {
        let connection = ServerConnection()
        let credentials = makeCredentials()
        _ = await configureTestConnection(connection, credentials: credentials)
        connection.setSplitStreamCapabilitiesForTesting(dictationStream: true)
        connection.focusedSessionStore.focus(sessionId: "s1")
        let context = VoiceProviderContext(
            locale: Locale(identifier: "en-US"),
            source: "test",
            serverCredentials: credentials,
            serverConnection: connection
        )
        return (context, connection)
    }

    // MARK: - prewarm

    @Test func prewarmIsNoOp() async throws {
        let provider = OppiDictationProvider()
        let context = VoiceProviderContext(locale: Locale(identifier: "en-US"), source: "test")
        // Should complete without throwing — it's a no-op for server dictation
        try await provider.prewarm(context: context)
    }

    // MARK: - invalidateCache

    @Test func invalidateCacheDoesNotCrashWhenClean() {
        let provider = OppiDictationProvider()
        // Should not crash when called with no active state
        provider.invalidateCache()
    }

    // MARK: - cancelPreparation

    @Test func cancelPreparationDoesNotCrashWhenClean() {
        let provider = OppiDictationProvider()
        // Should not crash when called with no active preparation
        provider.cancelPreparation()
    }

    @Test func cancelPreparationIsIdempotent() {
        let provider = OppiDictationProvider()
        provider.cancelPreparation()
        provider.cancelPreparation()
        // No crash, no assertion failure — idempotent cleanup
    }

    @Test func invalidateCacheIsIdempotent() {
        let provider = OppiDictationProvider()
        provider.invalidateCache()
        provider.invalidateCache()
        // No crash, no assertion failure — idempotent cleanup
    }

    // MARK: - prepareSession + makeSession happy path

    @Test func prepareSessionUsesServerBoundStreamWithoutCapabilityPreflight() async throws {
        let connection = ServerConnection()
        let credentials = Self.makeCredentials()
        _ = await configureTestConnection(connection, credentials: credentials)
        let context = VoiceProviderContext(
            locale: Locale(identifier: "en-US"),
            source: "test",
            serverCredentials: credentials,
            serverConnection: connection
        )
        let provider = OppiDictationProvider()

        _ = installTestDictationTransport(on: provider)
        let preparation = try await provider.prepareSession(context: context)

        #expect(preparation.modelPath == .dictationAudioWs)
        provider.invalidateCache()
    }

    @Test func prepareSessionOmitsEmptyContextualStrings() async throws {
        let connection = ServerConnection()
        let credentials = Self.makeCredentials()
        _ = await configureTestConnection(connection, credentials: credentials)
        let context = VoiceProviderContext(
            locale: Locale(identifier: "en-US"),
            source: "test",
            serverCredentials: credentials,
            serverConnection: connection,
            contextualStrings: []
        )
        let provider = OppiDictationProvider()
        let transport = installTestDictationTransport(on: provider)
        _ = try await provider.prepareSession(context: context)

        #expect(await waitForMainActorCondition {
            transport.sentMessages.contains { message in
                if case .dictationStart(let phrases) = message {
                    return phrases.isEmpty
                }
                return false
            }
        })
        provider.invalidateCache()
    }

    @Test func prepareSessionSendsPreparedContextualStringsFromContext() async throws {
        let connection = ServerConnection()
        let credentials = Self.makeCredentials()
        _ = await configureTestConnection(connection, credentials: credentials)
        let context = VoiceProviderContext(
            locale: Locale(identifier: "en-US"),
            source: "test",
            serverCredentials: credentials,
            serverConnection: connection,
            contextualStrings: ["  Foo Bar  ", "", "Yuwp"]
        )
        let provider = OppiDictationProvider()
        let transport = installTestDictationTransport(on: provider)
        _ = try await provider.prepareSession(context: context)

        #expect(await waitForMainActorCondition {
            transport.sentMessages.contains { message in
                if case .dictationStart(let phrases) = message {
                    return phrases == ["Foo Bar", "Yuwp"]
                }
                return false
            }
        })
        provider.invalidateCache()
    }

    @Test func prepareSessionReturnsPreparationWithCorrectPathTag() async throws {
        let (context, _) = await Self.makeContextWithConnection()
        let provider = OppiDictationProvider()

        _ = installTestDictationTransport(on: provider)

        let preparation = try await provider.prepareSession(context: context)
        #expect(preparation.modelPath == .dictationAudioWs)
        #expect(preparation.audioFormat == nil)
        #expect(preparation.provider.sttProvider == "oppi_server_dictation")
        #expect(preparation.provider.sttProviderKind == .localServer)

        // Cleanup
        provider.invalidateCache()
    }

    @Test func makeSessionSucceedsAfterPrepare() async throws {
        let (context, _) = await Self.makeContextWithConnection()
        let provider = OppiDictationProvider()

        _ = installTestDictationTransport(on: provider)

        let preparation = try await provider.prepareSession(context: context)
        let session = try provider.makeSession(context: context, preparation: preparation)
        #expect(session is OppiDictationSession)

        // After makeSession, internal state should be transferred
        // A second makeSession should fail (readiness task consumed)
        #expect(throws: VoiceInputError.self) {
            try provider.makeSession(context: context, preparation: preparation)
        }

        // Cleanup
        provider.invalidateCache()
    }

    @Test func cancelledTakeCanBeRepreparedWithFreshTransport() async throws {
        let (context, _) = await Self.makeContextWithConnection()
        let provider = OppiDictationProvider()
        let firstTransport = installTestDictationTransport(on: provider)
        let firstPreparation = try await provider.prepareSession(context: context)
        let first = try provider.makeSession(context: context, preparation: firstPreparation)
        #expect(await waitForMainActorCondition { !firstTransport.sentMessages.isEmpty })
        await first.cancel()
        provider.cancelPreparation()
        #expect(firstTransport.closeCount == 1)

        let secondTransport = installTestDictationTransport(on: provider)
        let secondPreparation = try await provider.prepareSession(context: context)
        let second = try provider.makeSession(context: context, preparation: secondPreparation)
        #expect(await waitForMainActorCondition { !secondTransport.sentMessages.isEmpty })
        #expect(secondTransport.closeCount == 0)
        #expect(firstTransport.closeCount == 1)
        await second.cancel()
        provider.cancelPreparation()
        #expect(secondTransport.closeCount == 1)
    }

    @Test(arguments: [false, true])
    func upstreamEndFinishesRecordingAndReadiness(beforeReady: Bool) async throws {
        let (context, _) = await Self.makeContextWithConnection()
        let provider = OppiDictationProvider()
        let incoming = AsyncStream<ServerMessage>.makeStream()
        let transport = installTestDictationTransport(on: provider, messages: incoming.stream)
        let preparation = try await provider.prepareSession(context: context)
        let session = try #require(
            provider.makeSession(context: context, preparation: preparation) as? OppiDictationSession
        )
        session._installPCMInputForTesting()
        session._startMessageListenerForTesting()
        session._startAudioDrainTaskForTesting()
        #expect(await waitForMainActorCondition { !transport.sentMessages.isEmpty })
        if !beforeReady {
            incoming.continuation.yield(.dictationReady(provider: nil))
            #expect(session._enqueuePCMForTesting(Data([1])))
            #expect(await waitForMainActorCondition { !transport.sentAudio.isEmpty })
        }
        var failed = false
        let events = Task {
            do { for try await _ in session.events {} } catch { failed = true }
        }
        incoming.continuation.finish()
        let didFail = await waitForMainActorCondition { failed }
        #expect(didFail, "Transport EOF must terminate the recording, not leave readiness/final waiting")
        // Cleanup after the assertion is not the source of the failure signal.
        events.cancel()
        await session.cancel()
        provider.cancelPreparation()
    }

    @Test func makeSessionThrowsWhenConnectionMissing() async throws {
        let (context, _) = await Self.makeContextWithConnection()
        let provider = OppiDictationProvider()

        _ = installTestDictationTransport(on: provider)
        let preparation = try await provider.prepareSession(context: context)

        // Create context without connection
        let noConnectionContext = VoiceProviderContext(
            locale: Locale(identifier: "en-US"),
            source: "test",
            serverCredentials: Self.makeCredentials()
        )

        #expect(throws: VoiceInputError.self) {
            try provider.makeSession(context: noConnectionContext, preparation: preparation)
        }

        // Cleanup
        provider.invalidateCache()
    }

    // MARK: - invalidateCache after prepare

    @Test func invalidateCacheClearsActiveState() async throws {
        let (context, _) = await Self.makeContextWithConnection()
        let provider = OppiDictationProvider()

        _ = installTestDictationTransport(on: provider)
        let preparation = try await provider.prepareSession(context: context)

        // Invalidate clears readiness task and recording state
        provider.invalidateCache()

        // makeSession should now fail because state was cleared
        #expect(throws: VoiceInputError.self) {
            try provider.makeSession(context: context, preparation: preparation)
        }
    }

    @Test func invalidateCacheLeavesHandedOffLiveSessionRoutingIntact() async throws {
        let (context, _) = await Self.makeContextWithConnection()
        let provider = OppiDictationProvider()
        let incoming = AsyncStream<ServerMessage>.makeStream()
        let transport = TestDictationTransport()
        transport.onSendDictation = { message in
            switch message {
            case .dictationStart:
                incoming.continuation.yield(.dictationReady(
                    provider: DictationProviderInfo(sttProvider: "streaming", sttModel: "live-model")
                ))
            case .dictationStop:
                incoming.continuation.yield(.dictationFinal(text: "still alive"))
            default:
                break
            }
        }
        _ = installTestDictationTransport(on: provider, transport: transport, messages: incoming.stream)

        let preparation = try await provider.prepareSession(context: context)
        let session = try #require(
            provider.makeSession(context: context, preparation: preparation) as? OppiDictationSession
        )
        session._installPCMInputForTesting()
        session._startMessageListenerForTesting()
        session._startAudioDrainTaskForTesting()

        // Calling invalidateCache after makeSession handed off the live session must
        // leave its transport and message routing untouched.
        provider.invalidateCache()
        #expect(transport.closeCount == 0)

        var receivedTexts: [String] = []
        var receivedError: Error?
        let collectTask = Task {
            do {
                for try await event in session.events {
                    if case .replaceFinalTranscript(let text, _, _, _) = event {
                        receivedTexts.append(text)
                    }
                }
            } catch {
                receivedError = error
            }
        }

        #expect(session._enqueuePCMForTesting(Data([0x01, 0x02])))
        #expect(await waitForMainActorCondition(timeout: .seconds(1)) {
            transport.sentAudio == [Data([0x01, 0x02])]
        })
        incoming.continuation.yield(.dictationResult(text: "hello", snap: false))
        #expect(await waitForMainActorCondition(timeout: .seconds(1)) {
            receivedTexts.contains("hello")
        })

        await session.stop()
        await collectTask.value

        #expect(receivedError == nil)
        #expect(receivedTexts.last == "still alive")
        #expect(transport.closeCount == 1)
    }

    // MARK: - cancelPreparation after prepare

    @Test func cancelPreparationClearsActiveState() async throws {
        let (context, _) = await Self.makeContextWithConnection()
        let provider = OppiDictationProvider()

        _ = installTestDictationTransport(on: provider)
        let preparation = try await provider.prepareSession(context: context)

        provider.cancelPreparation()

        #expect(throws: VoiceInputError.self) {
            try provider.makeSession(context: context, preparation: preparation)
        }
    }

    // MARK: - metricTags

    @Test func backendIsUnknownUntilTheServerReportsReadiness() async throws {
        let (context, _) = await Self.makeContextWithConnection()
        let provider = OppiDictationProvider()

        _ = installTestDictationTransport(on: provider)
        let preparation = try await provider.prepareSession(context: context)

        // At setup time, stt_backend and model are unknown
        #expect(preparation.provider.sttBackend == "unknown")
        #expect(preparation.provider.sttModel == "unknown")

        provider.invalidateCache()
    }

    @Test func dictationReadyBeforeWaitForReadyResolvesImmediately() async throws {
        let (context, _) = await Self.makeContextWithConnection()
        let provider = OppiDictationProvider()
        provider._readyTimeoutForTesting = .seconds(30)
        let incoming = AsyncStream<ServerMessage>.makeStream()
        let transport = TestDictationTransport()
        let expectedInfo = DictationProviderInfo(sttProvider: "streaming", sttModel: "fast-model")
        transport.onSendDictation = { message in
            if case .dictationStart = message {
                // Deliver dictation_ready BEFORE sendDictation returns (so before waitForReady installs readyContinuation).
                incoming.continuation.yield(.dictationReady(provider: expectedInfo))
                await Task.yield()
                await Task.yield()
            }
        }
        _ = installTestDictationTransport(on: provider, transport: transport, messages: incoming.stream)
        let preparation = try await provider.prepareSession(context: context)
        let session = try #require(
            provider.makeSession(context: context, preparation: preparation) as? OppiDictationSession
        )
        session._installPCMInputForTesting()
        session._startMessageListenerForTesting()
        session._startAudioDrainTaskForTesting()

        let resolvedTask = Task { () -> (String, String)? in
            do {
                for try await event in session.events {
                    if case .sttResolved(let backend, let model) = event {
                        return (backend, model)
                    }
                }
            } catch {}
            return nil
        }

        #expect(session._enqueuePCMForTesting(Data([0x11, 0x22])))
        let sentPCM = await waitForMainActorCondition(timeout: .seconds(1)) {
            transport.sentAudio == [Data([0x11, 0x22])]
        }
        #expect(sentPCM, "Pre-latched dictation_ready must flush PCM immediately instead of hanging 10 s")

        let resolved = await resolvedTask.value
        #expect(resolved?.0 == "streaming")
        #expect(resolved?.1 == "fast-model")

        await session.cancel()
        provider.cancelPreparation()
    }

    @Test func fatalErrorBeforeWaitForReadyFailsImmediately() async throws {
        let (context, _) = await Self.makeContextWithConnection()
        let provider = OppiDictationProvider()
        provider._readyTimeoutForTesting = .seconds(30)
        let incoming = AsyncStream<ServerMessage>.makeStream()
        let transport = TestDictationTransport()
        transport.onSendDictation = { message in
            if case .dictationStart = message {
                // Deliver fatal error BEFORE waitForReady runs.
                incoming.continuation.yield(.dictationError(error: "Backend down", fatal: true))
                await Task.yield()
                await Task.yield()
            }
        }
        _ = installTestDictationTransport(on: provider, transport: transport, messages: incoming.stream)
        let preparation = try await provider.prepareSession(context: context)
        let session = try #require(
            provider.makeSession(context: context, preparation: preparation) as? OppiDictationSession
        )
        session._installPCMInputForTesting()
        session._startAudioDrainTaskForTesting()

        let errorTask = Task { () -> Error? in
            do {
                for try await _ in session.events {}
                return nil
            } catch {
                return error
            }
        }

        let error = await errorTask.value
        #expect(error?.localizedDescription.contains("Backend down") == true)
        await session.cancel()
        provider.cancelPreparation()
    }

    @Test func cancellingReadinessTaskUnblocksWaitForReadyWithoutTimeout() async throws {
        let (context, _) = await Self.makeContextWithConnection()
        let provider = OppiDictationProvider()
        provider._readyTimeoutForTesting = .seconds(30)
        let incoming = AsyncStream<ServerMessage>.makeStream()
        let transport = installTestDictationTransport(on: provider, messages: incoming.stream)
        let preparation = try await provider.prepareSession(context: context)
        let session = try #require(
            provider.makeSession(context: context, preparation: preparation) as? OppiDictationSession
        )
        session._installPCMInputForTesting()
        session._startAudioDrainTaskForTesting()

        // Wait until dictation_start has been sent so waitForReady is suspended on readyContinuation.
        #expect(await waitForMainActorCondition { !transport.sentMessages.isEmpty })
        await Task.yield()

        // Cancel session (which cancels readinessTask directly, without calling provider.cancelPreparation first).
        let started = ContinuousClock.now
        await session.cancel()
        #expect(started.elapsedMs() < 1_000)
        provider.cancelPreparation()
    }
}

// MARK: - Session Message Listener Tests

@Suite("OppiDictationSession message listener")
@MainActor
struct OppiDictationSessionMessageListenerTests {

    @Test func dictationResultYieldsReplaceFinalTranscript() async {
        let transport = TestDictationTransport()
        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        let collectTask = Task {
            await collectEvents(from: session.events, count: 1)
        }

        session._startMessageListenerForTesting()
        messageCont.yield(.dictationResult(text: "Hello world", snap: false))
        // Send final to cleanly end the stream
        messageCont.yield(.dictationFinal(text: "Hello world"))

        let events = await collectTask.value
        #expect(events.count >= 1)
        #expect(events[0] == .replaceFinalTranscript("Hello world"))
    }

    @Test func dictationResultWithSnapYieldsSnapEvent() async {
        let transport = TestDictationTransport()
        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        let collectTask = Task {
            await collectEvents(from: session.events, count: 1)
        }

        session._startMessageListenerForTesting()
        messageCont.yield(.dictationResult(text: "Snapped text", snap: true))
        messageCont.yield(.dictationFinal(text: "Snapped text"))

        let events = await collectTask.value
        #expect(events.count >= 1)
        #expect(events[0] == .replaceFinalTranscript("Snapped text", snap: true))
    }

    @Test func identicalDictationFinalStillYieldsSettledTranscriptEvent() async {
        let transport = TestDictationTransport()
        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        let collectTask = Task {
            await collectAllEvents(from: session.events)
        }

        session._startMessageListenerForTesting()
        messageCont.yield(.dictationResult(text: "Hello world", snap: false))
        messageCont.yield(.dictationFinal(text: "Hello world"))

        let (events, error) = await collectTask.value
        #expect(error == nil)
        let transcriptEvents = events.filter {
            if case .replaceFinalTranscript = $0 { return true }
            return false
        }
        #expect(transcriptEvents.count == 2)
        #expect(transcriptEvents[0] == .replaceFinalTranscript("Hello world"))
        #expect(transcriptEvents[1] == .replaceFinalTranscript("Hello world", snap: true))
    }

    @Test func dictationFinalYieldsSettledTranscriptAndFinishes() async {
        let transport = TestDictationTransport()
        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        let collectTask = Task {
            await collectAllEvents(from: session.events)
        }

        session._startMessageListenerForTesting()
        messageCont.yield(.dictationFinal(text: "Final transcript"))

        let (events, error) = await collectTask.value
        // Should have received the settled final transcript
        #expect(events.contains(.replaceFinalTranscript("Final transcript", snap: true)))
        // Stream should finish cleanly (no error)
        #expect(error == nil)
    }

    @Test func incompleteDictationFinalKeepsTextThenMarksItIncomplete() async {
        let transport = TestDictationTransport()
        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        let collectTask = Task {
            await collectAllEvents(from: session.events)
        }

        session._startMessageListenerForTesting()
        messageCont.yield(.dictationFinal(text: "Hello wor", incomplete: true))

        let (events, error) = await collectTask.value
        #expect(events.suffix(2) == [
            .replaceFinalTranscript("Hello wor", snap: true),
            .transcriptIncomplete,
        ])
        #expect(error == nil)
    }

    @Test func emptyDictationFinalDoesNotYieldEvent() async {
        let transport = TestDictationTransport()
        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        let collectTask = Task {
            await collectAllEvents(from: session.events)
        }

        session._startMessageListenerForTesting()
        messageCont.yield(.dictationFinal(text: ""))

        let (events, error) = await collectTask.value
        // Empty final text should not produce a transcript event
        #expect(events.isEmpty)
        #expect(error == nil)
    }

    @Test func fatalDictationErrorFinishesWithError() async {
        let transport = TestDictationTransport()
        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        let collectTask = Task {
            await collectAllEvents(from: session.events)
        }

        session._startMessageListenerForTesting()
        messageCont.yield(.dictationError(error: "STT crashed", fatal: true))

        let (_, error) = await collectTask.value
        #expect(error != nil)
        #expect(error?.localizedDescription.contains("STT crashed") == true)
    }

    @Test func nonFatalDictationErrorContinuesStream() async {
        let transport = TestDictationTransport()
        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        let collectTask = Task {
            await collectAllEvents(from: session.events)
        }

        session._startMessageListenerForTesting()
        // Non-fatal error should not end the stream
        messageCont.yield(.dictationError(error: "transient hiccup", fatal: false))
        // Stream should still accept more messages
        messageCont.yield(.dictationResult(text: "After error", snap: false))
        messageCont.yield(.dictationFinal(text: "After error"))

        let (events, error) = await collectTask.value
        #expect(error == nil)
        #expect(events.contains(.replaceFinalTranscript("After error")))
    }

    @Test func dictationReadyDoesNotYieldEvent() async {
        let transport = TestDictationTransport()
        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        let collectTask = Task {
            await collectAllEvents(from: session.events)
        }

        session._startMessageListenerForTesting()
        messageCont.yield(.dictationReady(provider: DictationProviderInfo(sttProvider: "test", sttModel: "test")))
        messageCont.yield(.dictationFinal(text: "Done"))

        let (events, _) = await collectTask.value
        // dictationReady should not produce any VoiceSessionEvent transcript
        let transcriptEvents = events.filter {
            if case .replaceFinalTranscript("Done", _, _, _) = $0 { return false }
            if case .sttResolved = $0 { return false }
            return true
        }
        #expect(transcriptEvents.isEmpty)
    }

    @Test func multipleResultsBeforeFinal() async {
        let transport = TestDictationTransport()
        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        let collectTask = Task {
            await collectAllEvents(from: session.events)
        }

        session._startMessageListenerForTesting()
        messageCont.yield(.dictationResult(text: "Hello", snap: false))
        messageCont.yield(.dictationResult(text: "Hello world", snap: false))
        messageCont.yield(.dictationResult(text: "Hello world how", snap: false))
        messageCont.yield(.dictationFinal(text: "Hello world how are you"))

        let (events, error) = await collectTask.value
        #expect(error == nil)
        // Should have 4 replaceFinalTranscript events (3 results + 1 final)
        let transcriptEvents = events.filter {
            if case .replaceFinalTranscript = $0 { return true }
            return false
        }
        #expect(transcriptEvents.count == 4)
    }

    // MARK: - Helpers

    private func collectEvents(
        from events: AsyncThrowingStream<VoiceSessionEvent, Error>,
        count: Int
    ) async -> [VoiceSessionEvent] {
        var collected: [VoiceSessionEvent] = []
        do {
            for try await event in events {
                collected.append(event)
                if collected.count >= count { break }
            }
        } catch {}
        return collected
    }

    private func collectAllEvents(
        from events: AsyncThrowingStream<VoiceSessionEvent, Error>
    ) async -> ([VoiceSessionEvent], Error?) {
        var collected: [VoiceSessionEvent] = []
        do {
            for try await event in events {
                collected.append(event)
            }
            return (collected, nil)
        } catch {
            return (collected, error)
        }
    }
}

// MARK: - Session Audio Drain Tests

@Suite("Dictation first-audio startup")
@MainActor
struct DictationCaptureStartupTests {
    @Test(arguments: TestOrdinaryConversionFailure.allCases, [false, true])
    func ordinaryConversionFailureCannotRecoverOrBecomeSuccessfulStop(
        failureKind: TestOrdinaryConversionFailure, feedAfterFailure: Bool
    ) async throws {
        let transport = TestDictationTransport()
        let incoming = AsyncStream<ServerMessage>.makeStream()
        // Healthy Stop would settle normally. Failed capture must win over this final.
        transport.onSendDictation = { message in
            if case .dictationStop = message { incoming.continuation.yield(.dictationFinal(text: "incomplete")) }
        }
        let session = OppiDictationSession(
            transport: transport, readinessTask: Task { nil }, messages: incoming.stream
        )
        session._installPCMInputForTesting()
        session._startMessageListenerForTesting()
        session._startAudioDrainTaskForTesting()
        let source = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let target = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let converter = try #require(TestOrdinaryConverter(from: source, to: target))
        converter.failure = failureKind
        var failAllocation = failureKind == .allocation
        func feed(_ buffer: AVAudioPCMBuffer) -> Bool {
            session._feedCaptureBufferForTesting(buffer, converter: converter) { format, capacity in
                failAllocation ? nil : AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
            }
        }
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 128))
        buffer.frameLength = 128
        #expect(!feed(buffer))
        converter.failure = nil
        failAllocation = false
        if feedAfterFailure { #expect(!feed(buffer)) }
        await session.stop()
        var failure: Error?
        do { for try await _ in session.events {} } catch { failure = error }
        #expect(failure != nil, "A final response must not hide ordinary capture loss")
        if failureKind == .nsError {
            #expect((failure as NSError?)?.domain == "TestOrdinaryConverter")
        }
        #expect(transport.sentAudio.isEmpty)
        #expect(transport.closeCount == 1)
    }

    @Test func bufferedConversionWithoutOutputCanDeliverTheNextBuffer() async throws {
        let audio = AsyncStream<DictationAudioInput>.makeStream()
        let events = AsyncThrowingStream<VoiceSessionEvent, Error>.makeStream()
        let source = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let target = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let converter = try #require(TestOrdinaryConverter(from: source, to: target))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 128))
        buffer.frameLength = 128
        converter.buffered = true
        #expect(DictationAudioEngineHelper.feedCaptureBuffer(
            buffer, converter: converter, inputFormat: source, targetFormat: target,
            into: audio.continuation, events: events.continuation
        ) == nil)
        converter.buffered = false
        #expect(DictationAudioEngineHelper.feedCaptureBuffer(
            buffer, converter: converter, inputFormat: source, targetFormat: target,
            into: audio.continuation, events: events.continuation
        ) != nil)
        audio.continuation.finish()
        events.continuation.finish()
        do { for try await _ in events.stream {} } catch { Issue.record("Buffered/no-output is not a converter failure: \(error)") }
        var delivered = 0
        for await _ in audio.stream { delivered += 1 }
        #expect(delivered == 1)
    }

    /// The server reads every byte as 16 kHz mono Int16 little-endian, whatever the
    /// microphone rate (a Bluetooth HFP headset reports 24 kHz). A mislabelled rate
    /// would shift pitch and duration; this feeds a tone through the real converter
    /// in tap-sized buffers and checks duration, pitch, and level of the bytes sent.
    @Test(arguments: [16_000.0, 24_000.0, 44_100.0, 48_000.0])
    func capturedPCMIs16kMonoInt16AtAnyInputRate(inputRate: Double) async throws {
        let audio = AsyncStream<DictationAudioInput>.makeStream(bufferingPolicy: .unbounded)
        let events = AsyncThrowingStream<VoiceSessionEvent, Error>.makeStream()
        let source = try #require(AVAudioFormat(standardFormatWithSampleRate: inputRate, channels: 1))
        let target = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false
        ))
        let converter = source == target ? nil : AVAudioConverter(from: source, to: target)

        let tone = 440.0
        let amplitude: Float = 0.5
        let tapFrames = AVAudioFrameCount(inputRate / 10) // ~100 ms, as the HFP tap delivers
        let buffers = 20
        var phase = 0.0
        for _ in 0..<buffers {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: tapFrames))
            buffer.frameLength = tapFrames
            let samples = try #require(buffer.floatChannelData?[0])
            for i in 0..<Int(tapFrames) {
                samples[i] = amplitude * Float(sin(phase))
                phase += 2 * .pi * tone / inputRate
            }
            _ = DictationAudioEngineHelper.feedCaptureBuffer(
                buffer, converter: converter, inputFormat: source, targetFormat: target,
                into: audio.continuation, events: events.continuation
            )
        }
        audio.continuation.finish()
        events.continuation.finish()
        do { for try await _ in events.stream {} } catch { Issue.record("Conversion failed: \(error)") }

        var pcm = Data()
        for await input in audio.stream {
            if case .pcm(let chunk) = input { pcm.append(chunk) }
        }
        #expect(pcm.count % 2 == 0)
        let samples: [Int16] = pcm.withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).map { Int16(littleEndian: $0) }
        }
        let seconds = Double(buffers) * Double(tapFrames) / inputRate
        // Duration: 16 kHz output within the converter's few-ms priming latency.
        #expect(abs(Double(samples.count) - seconds * 16_000) < 16_000 * 0.02)

        // Pitch and level over the settled middle of the take.
        let settled = samples.dropFirst(1_600).dropLast(1_600).map { Double($0) / Double(Int16.max) }
        var crossings = 0
        for (a, b) in zip(settled, settled.dropFirst()) where (a < 0) != (b < 0) { crossings += 1 }
        let measuredHz = Double(crossings) / 2 / (Double(settled.count) / 16_000)
        #expect(abs(measuredHz - tone) < 5, "\(inputRate) Hz input played back at \(measuredHz) Hz")
        let rms = sqrt(settled.map { $0 * $0 }.reduce(0, +) / Double(settled.count))
        #expect(abs(rms - Double(amplitude) / sqrt(2)) < 0.02, "RMS \(rms)")
    }

    @Test func stoppedEngineIsRebuiltBeforeSuccess() async throws {
        var starts = 0
        var stops = 0
        try await DictationAudioEngineHelper.startWithFirstAudio(
            start: { starts += 1 }, hasAudio: { starts == 2 },
            isRunning: { starts == 2 }, stop: { stops += 1 },
            isCancelled: { false }, sleep: { _ in }
        )
        #expect(starts == 2)
        #expect(stops == 1)
    }

    @Test func runningWithoutAudioIsNotSuccess() async {
        var starts = 0
        var stops = 0
        await #expect(throws: (any Error).self) {
            try await DictationAudioEngineHelper.startWithFirstAudio(
                start: { starts += 1 }, hasAudio: { false }, isRunning: { true },
                stop: { stops += 1 }, isCancelled: { false }, sleep: { _ in }
            )
        }
        #expect(starts == 2)
        #expect(stops == 2)
    }

    @Test func firstAudioCompletesWithoutRetry() async throws {
        var starts = 0
        var waits = 0
        try await DictationAudioEngineHelper.startWithFirstAudio(
            start: { starts += 1 }, hasAudio: { waits > 0 }, isRunning: { true },
            stop: { Issue.record("Healthy capture must not stop") },
            isCancelled: { false }, sleep: { _ in waits += 1 }
        )
        #expect(starts == 1)
        #expect(waits > 0)
    }

    @Test func alreadyLatchedPCMDoesNotPoll() async throws {
        try await DictationAudioEngineHelper.startWithFirstAudio(
            start: {}, hasAudio: { true }, isRunning: { true },
            stop: { Issue.record("Healthy capture must not stop") },
            isCancelled: { false },
            sleep: { _ in Issue.record("Latched first PCM must not wait") }
        )
    }

    @Test func firstAudioPollStaysShortEnoughForWarmEnablement() async throws {
        var intervals: [Duration] = []
        try await DictationAudioEngineHelper.startWithFirstAudio(
            start: {}, hasAudio: { !intervals.isEmpty }, isRunning: { true },
            stop: { Issue.record("Healthy capture must not stop") },
            isCancelled: { false }, sleep: { intervals.append($0) }
        )
        #expect(intervals == [.milliseconds(10)])
    }

    @Test func cancellationDuringReadinessStopsWithoutRetry() async {
        var cancelled = false
        var starts = 0
        var stops = 0
        await #expect(throws: CancellationError.self) {
            try await DictationAudioEngineHelper.startWithFirstAudio(
                start: { starts += 1 }, hasAudio: { false }, isRunning: { true },
                stop: { stops += 1 }, isCancelled: { cancelled },
                sleep: { _ in cancelled = true }
            )
        }
        #expect(starts == 1)
        #expect(stops == 1)
    }

    @Test func failedStartsAreBoundedAndCleanedUp() async {
        var starts = 0
        var stops = 0
        await #expect(throws: TestVoiceError.self) {
            try await DictationAudioEngineHelper.startWithFirstAudio(
                start: { starts += 1; throw TestVoiceError("hardware changed") },
                hasAudio: { false }, isRunning: { false }, stop: { stops += 1 },
                isCancelled: { false }, sleep: { _ in }
            )
        }
        #expect(starts == 2)
        #expect(stops == 2)
    }

    @Test func cancellationBeforeStartDoesNotAcquireMicrophone() async {
        await #expect(throws: CancellationError.self) {
            try await DictationAudioEngineHelper.startWithFirstAudio(
                start: { Issue.record("Cancelled capture must not start") },
                hasAudio: { false }, isRunning: { false }, stop: {},
                isCancelled: { true }, sleep: { _ in }
            )
        }
    }

    // MARK: Preferred Bluetooth route settling

    @Test func firstStartNeverWaitsForAPendingHeadset() async throws {
        // iOS switches AirPods to HFP only once capture runs: holding the engine
        // back for the route only added its full bound to every take.
        for route in [DictationAudioEngineHelper.PreferredHFPRoute.pending, .notPreferred, .active] {
            var log: [String] = []
            try await DictationAudioEngineHelper.startWithFirstAudio(
                start: { log.append("start") },
                hasAudio: { true }, isRunning: { true },
                stop: { Issue.record("Healthy capture must not stop") },
                isCancelled: { false },
                waitForPreferredRoute: true,
                hfpRoute: { route },
                sleep: { _ in log.append("wait") }
            )
            #expect(log == ["start"], "\(route)")
        }
    }

    @Test func headsetArrivingUnderTheFirstStartKeepsTheRetryForTheHeadset() async throws {
        // Device timeline: the engine starts on the built-in mic, HFP lands and
        // stops it, the first HFP engine stays silent until iOS renegotiates the
        // route, and only then does HFP deliver audio.
        var route = DictationAudioEngineHelper.PreferredHFPRoute.pending
        var running = false
        var starts = 0
        var polls = 0
        var log: [String] = []
        try await DictationAudioEngineHelper.startWithFirstAudio(
            start: { starts += 1; polls = 0; running = true; log.append("start\(starts)") },
            hasAudio: { starts == 3 }, isRunning: { running },
            stop: { running = false; log.append("stop") },
            isCancelled: { false },
            waitForPreferredRoute: true,
            hfpRoute: { route },
            sleep: { interval in
                if interval == .milliseconds(250) {
                    log.append("backoff")
                    route = .active
                    return
                }
                polls += 1
                if starts == 1, polls == 3 { route = .active; running = false }
                if starts == 2, polls == 3 { route = .notPreferred }
            }
        )
        // The arrived headset restarts at once; the silent HFP attempt then spends the retry's backoff.
        #expect(log == ["start1", "stop", "start2", "stop", "backoff", "start3"])
    }

    @Test func headsetThatArrivesButStaysSilentStillFallsBackAfterOneRetry() async {
        var route = DictationAudioEngineHelper.PreferredHFPRoute.pending
        var running = false
        var starts = 0
        var polls = 0
        await #expect(throws: VoiceInputError.self) {
            try await DictationAudioEngineHelper.startWithFirstAudio(
                start: { starts += 1; polls = 0; running = true },
                hasAudio: { false }, isRunning: { running },
                stop: { running = false },
                isCancelled: { false },
                waitForPreferredRoute: true,
                hfpRoute: { route },
                sleep: { interval in
                    guard interval != .milliseconds(250) else { return }
                    polls += 1
                    if starts == 1, polls == 3 { route = .active; running = false }
                }
            )
        }
        #expect(starts == 3)
    }

    @Test func midTakeRebuildSpendsItsRetryWhenTheHeadsetArrives() async {
        var route = DictationAudioEngineHelper.PreferredHFPRoute.pending
        var running = false
        var starts = 0
        var polls = 0
        await #expect(throws: VoiceInputError.self) {
            try await DictationAudioEngineHelper.startWithFirstAudio(
                start: { starts += 1; polls = 0; running = true },
                hasAudio: { false }, isRunning: { running },
                stop: { running = false },
                isCancelled: { false },
                hfpRoute: { route },
                sleep: { interval in
                    guard interval != .milliseconds(250) else { return }
                    polls += 1
                    if starts == 1, polls == 3 { route = .active; running = false }
                }
            )
        }
        #expect(starts == 2)
    }

    @Test func countedNonHeadsetRouteChangeEarnsNoFreeRestart() async {
        // Attempt 1 fails to start; meanwhile a non-headset route change is
        // counted, so the headset that lands under attempt 2 is not awaited.
        var raw = DictationAudioEngineHelper.PreferredHFPRoute.pending
        var routeChanged = false
        var running = false
        var starts = 0
        var polls = 0
        await #expect(throws: VoiceInputError.self) {
            try await DictationAudioEngineHelper.startWithFirstAudio(
                start: {
                    starts += 1
                    polls = 0
                    if starts == 1 {
                        routeChanged = true
                        throw VoiceInputError.audioCaptureUnavailable
                    }
                    running = true
                },
                hasAudio: { false }, isRunning: { running },
                stop: { running = false },
                isCancelled: { false },
                waitForPreferredRoute: true,
                hfpRoute: {
                    DictationAudioEngineHelper.settlingRoute(raw, routeChangedSinceWaitBegan: routeChanged)
                },
                sleep: { interval in
                    guard interval != .milliseconds(250) else { return }
                    polls += 1
                    if starts == 2, polls == 3 { raw = .active; running = false }
                }
            )
        }
        #expect(starts == 2)
    }

    @Test func headsetArrivingUnderTheRetryRestartsOnIt() async throws {
        var route = DictationAudioEngineHelper.PreferredHFPRoute.pending
        var running = false
        var starts = 0
        var polls = 0
        try await DictationAudioEngineHelper.startWithFirstAudio(
            start: {
                starts += 1
                polls = 0
                if starts == 1 { throw VoiceInputError.audioCaptureUnavailable }
                running = true
            },
            hasAudio: { starts == 3 }, isRunning: { running },
            stop: { running = false },
            isCancelled: { false },
            waitForPreferredRoute: true,
            hfpRoute: { route },
            sleep: { interval in
                guard interval != .milliseconds(250) else { return }
                polls += 1
                if starts == 2, polls == 3 { route = .active; running = false }
            }
        )
        #expect(starts == 3)
    }

    @Test func headsetThatNeverArrivesFallsBackWithoutASecondBackoff() async {
        var starts = 0
        var backoffs = 0
        await #expect(throws: VoiceInputError.self) {
            try await DictationAudioEngineHelper.startWithFirstAudio(
                start: { starts += 1; throw VoiceInputError.audioCaptureUnavailable },
                hasAudio: { false }, isRunning: { false },
                stop: {},
                isCancelled: { false },
                waitForPreferredRoute: true,
                hfpRoute: { .pending },
                sleep: { interval in
                    if interval == .milliseconds(250) { backoffs += 1 }
                }
            )
        }
        #expect(starts == 2)
        #expect(backoffs == 1)
    }

    @Test func routeChangeEndsOnlyAPendingWait() {
        typealias Helper = DictationAudioEngineHelper
        #expect(Helper.settlingRoute(.pending, routeChangedSinceWaitBegan: false) == .pending)
        #expect(Helper.settlingRoute(.pending, routeChangedSinceWaitBegan: true) == .notPreferred)
        #expect(Helper.settlingRoute(.active, routeChangedSinceWaitBegan: true) == .active)
        #expect(Helper.settlingRoute(.notPreferred, routeChangedSinceWaitBegan: true) == .notPreferred)
    }

    // MARK: Startup timing attribution (0.4)

    @Test func startWithFirstAudioCountsTheHeadsetSwitchAsRouteSettle() async throws {
        var clock = ContinuousClock.now
        var route = DictationAudioEngineHelper.PreferredHFPRoute.pending
        var running = false
        var starts = 0
        var polls = 0

        let timings = try await DictationAudioEngineHelper.startWithFirstAudio(
            start: {
                starts += 1
                polls = 0
                running = true
                clock = clock.advanced(by: starts == 1 ? .milliseconds(15) : .milliseconds(20))
            },
            hasAudio: { starts == 2 && polls >= 10 },
            isRunning: { running },
            stop: { running = false },
            isCancelled: { false },
            waitForPreferredRoute: true,
            hfpRoute: { route },
            sleep: { duration in
                clock = clock.advanced(by: duration)
                guard duration == DictationAudioEngineHelper.firstAudioPollInterval else { return }
                polls += 1
                if starts == 1, polls == 4 { route = .active; running = false }
            },
            now: { clock }
        )

        // Built-in start 15 + 40 until HFP lands, no backoff once it has landed; then HFP.
        #expect(timings.routeSettleMs == 55)
        #expect(timings.retryMs == 0)
        #expect(timings.engineStartMs == 20)
        #expect(timings.firstAudioWaitMs == 100)
        #expect(timings.audioStartMs == 175)
    }

    @Test func startWithFirstAudioSplitsRetryOutOfEngineStartAndKeepsAttempt0Timing() async throws {
        var clock = ContinuousClock.now
        var starts = 0
        var audioPollsOnAttempt1 = 0

        let timings = try await DictationAudioEngineHelper.startWithFirstAudio(
            start: {
                starts += 1
                clock = clock.advanced(by: starts == 1 ? .milliseconds(150) : .milliseconds(120))
            },
            hasAudio: { starts == 2 && audioPollsOnAttempt1 >= 10 },
            isRunning: { true },
            stop: {},
            isCancelled: { false },
            sleep: { duration in
                clock = clock.advanced(by: duration)
                if starts == 2 {
                    audioPollsOnAttempt1 += 1
                }
            },
            now: { clock }
        )

        #expect(starts == 2)
        #expect(timings.routeSettleMs == 0)
        // Attempt 0's engine start (150ms) is preserved rather than overwritten by attempt 1
        // or inflated by attempt 0's 1000ms first-audio timeout + 250ms backoff.
        #expect(timings.engineStartMs == 150)
        #expect(timings.retryMs == 1_370)
        #expect(timings.firstAudioWaitMs == 100)
        #expect(timings.audioStartMs == 1_620)
        #expect(
            timings.routeSettleMs + timings.retryMs + timings.engineStartMs + timings.firstAudioWaitMs
                == timings.audioStartMs
        )
    }

    @Test func startWithFirstAudioAttributesThrowingAttempt0ToRetryAndUsesAttempt1EngineStart() async throws {
        var clock = ContinuousClock.now
        var starts = 0
        var audioPolls = 0

        let timings = try await DictationAudioEngineHelper.startWithFirstAudio(
            start: {
                starts += 1
                if starts == 1 {
                    clock = clock.advanced(by: .milliseconds(40))
                    throw VoiceInputError.audioCaptureUnavailable
                }
                clock = clock.advanced(by: .milliseconds(120))
            },
            hasAudio: { starts == 2 && audioPolls >= 10 },
            isRunning: { true },
            stop: {},
            isCancelled: { false },
            sleep: { duration in
                clock = clock.advanced(by: duration)
                if starts == 2 { audioPolls += 1 }
            },
            now: { clock }
        )

        #expect(starts == 2)
        #expect(timings.routeSettleMs == 0)
        #expect(timings.retryMs == 290)
        #expect(timings.engineStartMs == 120)
        #expect(timings.firstAudioWaitMs == 100)
        #expect(timings.audioStartMs == 510)
    }

    #if os(iOS)
    @Test func categoryChangeNotificationDoesNotEndHeadsetRouteSettleWait() async {
        typealias Helper = DictationAudioEngineHelper
        #expect(!Helper.shouldCountRouteSettleChange(reason: .categoryChange))
        #expect(Helper.shouldCountRouteSettleChange(reason: .routeConfigurationChange))
        #expect(Helper.shouldCountRouteSettleChange(reason: .newDeviceAvailable))
        #expect(Helper.shouldCountRouteSettleChange(reason: .oldDeviceUnavailable))
        #expect(Helper.shouldCountRouteSettleChange(reason: .override))
        #expect(Helper.shouldCountRouteSettleChange(reason: nil))

        let center = NotificationCenter()
        let transport = TestDictationTransport()
        let (messages, _) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messages
        )
        session._startCountingRouteChangesForTesting(center: center)
        defer { session._stopCountingRouteChangesForTesting() }

        // iOS emits .categoryChange (~12 ms after setCategory) before HFP connects; ignore it.
        center.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.categoryChange.rawValue,
            ]
        )
        // A real route change posted afterwards is processed in FIFO order on OperationQueue.main.
        center.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.routeConfigurationChange.rawValue,
            ]
        )

        #expect(await waitForMainActorCondition { session._routeChangeCountForTesting >= 1 })
        #expect(session._routeChangeCountForTesting == 1)
    }
    #endif

    @Test func leavingTheHeadsetEndsTheAttemptInsteadOfPollingOutTheWindow() async throws {
        var log: [String] = []
        var route = DictationAudioEngineHelper.PreferredHFPRoute.active
        var polls = 0
        var starts = 0
        await #expect(throws: (any Error).self) {
            try await DictationAudioEngineHelper.startWithFirstAudio(
                start: { starts += 1; log.append("start\(starts)") },
                hasAudio: { false }, isRunning: { true },
                stop: { log.append("stop") },
                isCancelled: { false },
                hfpRoute: { route },
                sleep: { interval in
                    if interval == .milliseconds(250) {
                        log.append("backoff")
                    } else {
                        polls += 1
                        log.append("poll")
                        if polls == 3 { route = .notPreferred }
                    }
                }
            )
        }
        // Attempt 1 starts on the headset and is cut short at the third poll.
        // Attempt 2 starts off the headset, so it keeps the unchanged full window.
        let firstAttempt = ["start1", "poll", "poll", "poll", "stop", "backoff", "start2"]
        #expect(Array(log.prefix(firstAttempt.count)) == firstAttempt)
        #expect(polls == 3 + DictationAudioEngineHelper.firstAudioPollAttempts)
    }

    @Test func attemptThatLosesTheHeadsetAfterAudioHasStartedStillSucceeds() async throws {
        var route = DictationAudioEngineHelper.PreferredHFPRoute.active
        var polls = 0
        try await DictationAudioEngineHelper.startWithFirstAudio(
            start: {},
            hasAudio: { polls == 2 }, isRunning: { true },
            stop: { Issue.record("Audio arrived; nothing to abort") },
            isCancelled: { false },
            hfpRoute: { route },
            sleep: { _ in
                polls += 1
                if polls == 2 { route = .notPreferred }
            }
        )
    }
}

@Suite("OppiDictationSession audio drain")
@MainActor
struct OppiDictationSessionAudioDrainTests {

    @Test func delayedReadinessPreservesBeginningAndEveryPCMChunk() async {
        let transport = TestDictationTransport()
        var sent: [Data] = []
        transport.onSendAudio = { sent.append($0) }
        let (ready, readyContinuation) = AsyncStream<Void>.makeStream()
        let (messages, _) = AsyncStream<ServerMessage>.makeStream()
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task {
                for await _ in ready { break }
                return nil
            },
            messages: messages
        )
        session._installPCMInputForTesting()
        session._startAudioDrainTaskForTesting()
        // Roughly nine seconds at a 48kHz / 1024-frame tap: inside the 10s
        // readiness budget, but far beyond the old 32-chunk queue.
        let chunks = (0..<420).map { Data(repeating: UInt8($0 % 251), count: 682) }
        for chunk in chunks {
            #expect(session._enqueuePCMForTesting(chunk))
            await Task.yield()
        }
        #expect(sent.isEmpty)
        readyContinuation.yield(())
        readyContinuation.finish()
        await session._waitForAudioDrainForTesting()
        #expect(sent == chunks)
        await session.cancel()
    }

    @Test func transientPCMOverflowCannotResumeAndReportSuccessfulTake() async {
        let transport = TestDictationTransport()
        let (messages, _) = AsyncStream<ServerMessage>.makeStream()
        let session = OppiDictationSession(
            transport: transport, readinessTask: Task { nil }, messages: messages
        )
        session._installPCMInputForTesting()
        for _ in 0..<DictationAudioEngineHelper.pcmBufferLimit {
            #expect(session._enqueuePCMForTesting(Data([1])))
        }
        #expect(!session._enqueuePCMForTesting(Data([2])))
        session._startAudioDrainTaskForTesting()
        await session._waitForAudioDrainForTesting()
        #expect(!session._enqueuePCMForTesting(Data([3])))
        await session.cancel()
        let error = await consumeStreamError(from: session.events)
        #expect(error?.localizedDescription == "Dictation couldn’t continue. Please try again.")
    }

    @Test func preReadyByteBudgetOverflowFailsWithoutSendingTruncatedAudio() async {
        let transport = TestDictationTransport()
        var sent: [Data] = []
        transport.onSendAudio = { sent.append($0) }
        let (ready, readyContinuation) = AsyncStream<Void>.makeStream()
        let (messages, _) = AsyncStream<ServerMessage>.makeStream()
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task {
                for await _ in ready { break }
                return nil
            }, messages: messages
        )
        session._installPCMInputForTesting()
        session._startAudioDrainTaskForTesting()
        // Only two queue slots; fail the separate lossless pre-ready byte budget.
        #expect(session._enqueuePCMForTesting(Data(repeating: 1, count: OppiDictationSession.preReadyPCMByteLimit)))
        #expect(session._enqueuePCMForTesting(Data([2])))
        let error = await consumeStreamError(from: session.events)
        #expect(error?.localizedDescription == "Dictation couldn’t continue. Please try again.")
        #expect(!session._enqueuePCMForTesting(Data([3])))
        readyContinuation.yield(())
        readyContinuation.finish()
        await session._waitForAudioDrainForTesting()
        #expect(sent.isEmpty)
        await session.cancel()
    }

    @Test func stopBeforeReadinessFlushesAllAudioBeforeDictationStop() async {
        let transport = TestDictationTransport()
        var sent: [Data] = []
        var stopSent = false
        let (ready, readyContinuation) = AsyncStream<Void>.makeStream()
        let (messages, messageContinuation) = AsyncStream<ServerMessage>.makeStream()
        transport.onSendAudio = { sent.append($0) }
        transport.onSendDictation = { message in
            if case .dictationStop = message {
                stopSent = true
                #expect(sent == [Data([1]), Data([2])])
                messageContinuation.yield(.dictationFinal(text: "done"))
            }
        }
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task {
                for await _ in ready { break }
                return nil
            }, messages: messages
        )
        session._installPCMInputForTesting()
        session._startAudioDrainTaskForTesting()
        session._startMessageListenerForTesting()
        #expect(session._enqueuePCMForTesting(Data([1])))
        #expect(session._enqueuePCMForTesting(Data([2])))
        let stopTask = Task { await session.stop() }
        await Task.yield()
        #expect(sent.isEmpty)
        #expect(!stopSent)
        readyContinuation.yield(())
        readyContinuation.finish()
        await stopTask.value
        #expect(stopSent)
    }

    @Test func readinessFailureSurfacesErrorToEventStream() async {
        let transport = TestDictationTransport()
        let (messageStream, _) = AsyncStream.makeStream(of: ServerMessage.self)
        let (audioStream, audioCont) = AsyncStream.makeStream(of: Data.self)

        let readinessError = VoiceInputError.remoteRequestTimedOut
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task<DictationProviderInfo?, Error> { throw readinessError },
            messages: messageStream
        )

        let errorTask = Task {
            await consumeStreamError(from: session.events)
        }

        session._setPendingAudioStreamForTesting(audioStream)
        session._startAudioDrainTaskForTesting()
        audioCont.finish()

        let error = await errorTask.value
        #expect(error != nil)
    }

    @Test func resolvedBackendEmittedWhenInfoAvailable() async {
        let transport = TestDictationTransport()
        transport.onSendAudio = { _ in }

        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let (audioStream, audioCont) = AsyncStream.makeStream(of: Data.self)

        let info = DictationProviderInfo(sttProvider: "mlx-server", sttModel: "Qwen3-ASR")
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task<DictationProviderInfo?, Error> { info },
            messages: messageStream
        )

        let collectTask = Task { () -> [VoiceSessionEvent] in
            var events: [VoiceSessionEvent] = []
            do {
                for try await event in session.events {
                    events.append(event)
                    // Collect the metric tag event then stop
                    if case .sttResolved = event { break }
                }
            } catch {}
            return events
        }

        session._setPendingAudioStreamForTesting(audioStream)
        session._startAudioDrainTaskForTesting()

        // Give drain task time to process readiness
        try? await Task.sleep(for: .milliseconds(50))
        audioCont.finish()
        messageCont.finish()

        let events = await collectTask.value
        let metricEvents = events.filter {
            if case .sttResolved = $0 { return true }
            return false
        }
        #expect(metricEvents.count == 1)
        if case .sttResolved(let backend, let model) = metricEvents.first {
            #expect(backend == "mlx-server")
            #expect(model == "Qwen3-ASR")
        }
    }

    @Test func noMetricTagsWhenInfoIsNil() async {
        let transport = TestDictationTransport()
        transport.onSendAudio = { _ in }

        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let (audioStream, audioCont) = AsyncStream.makeStream(of: Data.self)

        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task<DictationProviderInfo?, Error> { nil },
            messages: messageStream
        )

        session._setPendingAudioStreamForTesting(audioStream)
        session._startAudioDrainTaskForTesting()

        // Give drain task time to process readiness, then close everything
        try? await Task.sleep(for: .milliseconds(50))
        audioCont.finish()

        // End the message stream to finish the session
        session._startMessageListenerForTesting()
        messageCont.yield(.dictationFinal(text: "done"))

        var metricTagCount = 0
        do {
            for try await event in session.events {
                if case .sttResolved = event {
                    metricTagCount += 1
                }
            }
        } catch {}
        #expect(metricTagCount == 0)
    }

    @Test func audioChunksForwardedToConnection() async {
        var sentChunks: [Data] = []
        let transport = TestDictationTransport()
        transport.onSendAudio = { data in
            sentChunks.append(data)
        }

        let (messageStream, _) = AsyncStream.makeStream(of: ServerMessage.self)
        let (audioStream, audioCont) = AsyncStream.makeStream(of: Data.self)

        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task<DictationProviderInfo?, Error> { nil },
            messages: messageStream
        )

        session._setPendingAudioStreamForTesting(audioStream)
        session._startAudioDrainTaskForTesting()

        // Yield some audio chunks
        audioCont.yield(Data([0x01, 0x02, 0x03]))
        audioCont.yield(Data([0x04, 0x05]))
        audioCont.finish()

        // Give the drain task time to forward chunks
        try? await Task.sleep(for: .milliseconds(100))

        #expect(sentChunks.count == 2)
        #expect(sentChunks[0] == Data([0x01, 0x02, 0x03]))
        #expect(sentChunks[1] == Data([0x04, 0x05]))
    }

    @Test func audioContinuesAfterCommittedResultUntilStop() async {
        var sentChunks: [Data] = []
        let transport = TestDictationTransport()
        transport.onSendAudio = { data in
            sentChunks.append(data)
        }
        transport.onSendDictation = { _ in }

        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let (audioStream, audioCont) = AsyncStream.makeStream(of: Data.self)

        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task<DictationProviderInfo?, Error> { nil },
            messages: messageStream
        )
        session._setPendingAudioStreamForTesting(audioStream)
        session._startAudioDrainTaskForTesting()
        session._startMessageListenerForTesting()

        let eventsTask = Task { () -> [VoiceSessionEvent] in
            var events: [VoiceSessionEvent] = []
            do {
                for try await event in session.events {
                    events.append(event)
                }
            } catch {}
            return events
        }

        audioCont.yield(Data([0x01]))
        messageCont.yield(.dictationResult(text: "one", snap: false))
        try? await Task.sleep(for: .milliseconds(30))
        audioCont.yield(Data([0x02]))
        audioCont.yield(Data([0x03]))
        try? await Task.sleep(for: .milliseconds(30))

        #expect(sentChunks == [Data([0x01]), Data([0x02]), Data([0x03])])

        audioCont.finish()
        messageCont.yield(.dictationFinal(text: "one two three"))
        let events = await eventsTask.value
        let transcriptEvents = events.compactMap { event -> String? in
            if case .replaceFinalTranscript(let text, _, _, _) = event {
                return text
            }
            return nil
        }

        #expect(transcriptEvents == ["one", "one two three"])
    }

    private func consumeStreamError(
        from events: AsyncThrowingStream<VoiceSessionEvent, Error>
    ) async -> Error? {
        do {
            for try await _ in events {}
            return nil
        } catch {
            return error
        }
    }
}

// MARK: - Session Cancel / Stop Tests

@Suite("OppiDictationSession cancel and stop")
@MainActor
struct OppiDictationSessionCancelStopTests {

    @Test func cancelSendsDictationCancel() async {
        var sentMessages: [ClientMessage] = []
        let transport = TestDictationTransport()
        transport.onSendDictation = { msg in
            sentMessages.append(msg)
        }

        let (messageStream, _) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        await session.cancel()

        let hasCancelMessage = sentMessages.contains { msg in
            if case .dictationCancel = msg { return true }
            return false
        }
        #expect(hasCancelMessage)
    }

    @Test func cancelIsIdempotent() async {
        var cancelCount = 0
        let transport = TestDictationTransport()
        transport.onSendDictation = { msg in
            if case .dictationCancel = msg { cancelCount += 1 }
        }

        let (messageStream, _) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        await session.cancel()
        await session.cancel()

        // Should only send cancel once (second call is a no-op due to stopped guard)
        #expect(cancelCount == 1)
    }

    @Test func stopSendsDictationStop() async {
        var sentMessages: [ClientMessage] = []
        let transport = TestDictationTransport()
        transport.onSendDictation = { msg in
            sentMessages.append(msg)
        }

        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        // Start message listener so stop() can await it
        session._startMessageListenerForTesting()

        // Stop will send dictation_stop and wait for message listener to finish
        let stopTask = Task {
            await session.stop()
        }

        // Give stop a moment to send the message, then end the stream
        try? await Task.sleep(for: .milliseconds(50))
        messageCont.yield(.dictationFinal(text: "final"))

        await stopTask.value

        let hasStopMessage = sentMessages.contains { msg in
            if case .dictationStop = msg { return true }
            return false
        }
        #expect(hasStopMessage)
    }

    @Test func stopIsIdempotent() async {
        var stopCount = 0
        let transport = TestDictationTransport()
        transport.onSendDictation = { msg in
            if case .dictationStop = msg { stopCount += 1 }
        }

        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        session._startMessageListenerForTesting()

        let stopTask = Task {
            await session.stop()
        }
        try? await Task.sleep(for: .milliseconds(50))
        messageCont.yield(.dictationFinal(text: ""))
        await stopTask.value

        await session.stop()
        #expect(stopCount == 1)
    }
}

// MARK: - Error Surface Tests

@Suite("Dictation error surfacing")
@MainActor
struct DictationErrorSurfacingTests {

    @Test func webSocketNotConnectedMapsToDictationConnectionLost() async {
        let transport = TestDictationTransport()
        transport.onSendAudio = { _ in
            throw WebSocketError.notConnected
        }

        let (messageStream, _) = AsyncStream.makeStream(of: ServerMessage.self)
        let (audioStream, audioCont) = AsyncStream.makeStream(of: Data.self)

        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        let errorTask = Task {
            await consumeStreamError(from: session.events)
        }

        session._setPendingAudioStreamForTesting(audioStream)
        session._startAudioDrainTaskForTesting()
        audioCont.yield(Data([0x01]))
        audioCont.finish()

        let error = await errorTask.value
        #expect(error?.localizedDescription == "Dictation connection lost")
    }

    @Test func webSocketSendTimeoutPreservesOriginalError() async {
        let transport = TestDictationTransport()
        transport.onSendAudio = { _ in
            throw WebSocketError.sendTimeout
        }

        let (messageStream, _) = AsyncStream.makeStream(of: ServerMessage.self)
        let (audioStream, audioCont) = AsyncStream.makeStream(of: Data.self)

        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        let errorTask = Task {
            await consumeStreamError(from: session.events)
        }

        session._setPendingAudioStreamForTesting(audioStream)
        session._startAudioDrainTaskForTesting()
        audioCont.yield(Data([0x01]))
        audioCont.finish()

        let error = await errorTask.value
        // sendTimeout is NOT notConnected, so it should NOT be mapped to "Dictation connection lost"
        #expect(error != nil)
        #expect(error?.localizedDescription != "Dictation connection lost")
    }

    @Test func cancelledReadinessDoesNotSurfaceError() async {
        let transport = TestDictationTransport()
        let (messageStream, _) = AsyncStream.makeStream(of: ServerMessage.self)
        let (audioStream, _) = AsyncStream.makeStream(of: Data.self)

        let readinessTask = Task<DictationProviderInfo?, Error> {
            // Simulate an in-flight readiness probe that is cancelled by the test.
            while true {
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        let session = OppiDictationSession(
            transport: transport,
            readinessTask: readinessTask,
            messages: messageStream
        )

        session._setPendingAudioStreamForTesting(audioStream)
        session._startAudioDrainTaskForTesting()

        // Cancel the readiness task
        readinessTask.cancel()

        // Give it time to process cancellation
        try? await Task.sleep(for: .milliseconds(100))

        // The event stream should NOT have thrown an error for cancellation
        // (CancellationError is handled as a clean exit)
        // We verify by checking that we can still iterate without getting a thrown error
        var gotError = false
        let checkTask = Task {
            do {
                for try await _ in session.events {
                    break
                }
            } catch {
                gotError = true
            }
        }

        // Give it a moment then cancel the check
        try? await Task.sleep(for: .milliseconds(50))
        checkTask.cancel()
        #expect(!gotError)
    }

    @Test func stopFlushesResamplerTailBeforeSendingDictationStop() async throws {
        let inputFormat = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false
        ))
        let targetFormat = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false
        ))
        let converter = try #require(AVAudioConverter(from: inputFormat, to: targetFormat))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: 4_800))
        buffer.frameLength = 4_800
        if let samples = buffer.floatChannelData?[0] {
            for i in 0..<4_800 {
                samples[i] = sin(Float(i) * 0.05) * 0.5
            }
        }

        let transport = TestDictationTransport()
        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        var bytesWhenStopSent = 0
        transport.onSendDictation = { message in
            if case .dictationStop = message {
                bytesWhenStopSent = transport.sentAudio.reduce(0) { $0 + $1.count }
                messageCont.yield(.dictationFinal(text: "flushed", split: nil, incomplete: false))
                messageCont.finish()
            }
        }

        session._installPCMInputForTesting()
        session._installConverterForTesting(converter, targetFormat: targetFormat)
        session._startMessageListenerForTesting()
        session._startAudioDrainTaskForTesting()

        let fed = session._feedCaptureBufferForTesting(buffer, converter: converter) { format, capacity in
            AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
        }
        #expect(fed)
        #expect(await waitForMainActorCondition { !transport.sentAudio.isEmpty })

        let bytesBeforeStop = transport.sentAudio.reduce(0) { $0 + $1.count }
        // 4,800 frames @ 48 kHz = 1,600 frames @ 16 kHz = 3,200 Int16 PCM bytes;
        // AVAudioConverter holds back filter delay frames until endOfStream flush.
        #expect(bytesBeforeStop > 0)
        #expect(bytesBeforeStop < 3_200)

        await session.stop()

        #expect(bytesWhenStopSent > bytesBeforeStop, "stop() must flush resampler tail before dictation_stop")
        #expect(transport.sentMessages.contains { if case .dictationStop = $0 { return true }; return false })
    }

    @Test func cancelDoesNotFlushResamplerTail() async throws {
        let inputFormat = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false
        ))
        let targetFormat = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false
        ))
        let converter = try #require(AVAudioConverter(from: inputFormat, to: targetFormat))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: 4_800))
        buffer.frameLength = 4_800
        if let samples = buffer.floatChannelData?[0] {
            for i in 0..<4_800 {
                samples[i] = sin(Float(i) * 0.05) * 0.5
            }
        }

        let transport = TestDictationTransport()
        let (messageStream, _) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        session._installPCMInputForTesting()
        session._installConverterForTesting(converter, targetFormat: targetFormat)
        session._startMessageListenerForTesting()
        session._startAudioDrainTaskForTesting()

        let fed = session._feedCaptureBufferForTesting(buffer, converter: converter) { format, capacity in
            AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
        }
        #expect(fed)
        #expect(await waitForMainActorCondition { !transport.sentAudio.isEmpty })

        let bytesBeforeCancel = transport.sentAudio.reduce(0) { $0 + $1.count }
        await session.cancel()

        let bytesAfterCancel = transport.sentAudio.reduce(0) { $0 + $1.count }
        #expect(bytesAfterCancel == bytesBeforeCancel)
        #expect(transport.sentMessages.contains { if case .dictationCancel = $0 { return true }; return false })
    }

    @Test func stopLogsConverterFlushFailureAndStillSendsDictationStop() async throws {
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false
        ))
        let converter = try #require(TestFailingFlushConverter(from: format, to: format))
        converter.reportsNSError = false

        let transport = TestDictationTransport()
        let (messageStream, messageCont) = AsyncStream.makeStream(of: ServerMessage.self)
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messageStream
        )

        transport.onSendDictation = { message in
            if case .dictationStop = message {
                messageCont.yield(.dictationFinal(text: "kept server final", split: nil, incomplete: false))
                messageCont.finish()
            }
        }

        let eventsTask = Task { () -> (events: [VoiceSessionEvent], error: Error?) in
            var collected: [VoiceSessionEvent] = []
            do {
                for try await event in session.events {
                    collected.append(event)
                }
                return (collected, nil)
            } catch {
                return (collected, error)
            }
        }

        session._installPCMInputForTesting()
        session._installConverterForTesting(converter, targetFormat: format)
        session._startMessageListenerForTesting()
        session._startAudioDrainTaskForTesting()

        await session.stop()

        let result = await eventsTask.value
        #expect(result.error == nil, "Tail flush failure must not fail the take")
        #expect(transport.sentMessages.contains { if case .dictationStop = $0 { return true }; return false })
        #expect(result.events == [
            .replaceFinalTranscript("kept server final", snap: true, committedText: nil, activeText: nil),
        ])
    }

    @Test func sessionDisconnectAndFatalServerErrorClassifyToNonOtherKinds() async throws {
        // 1. Stream EOF without dictation_final -> .notConnected
        do {
            let transport = TestDictationTransport()
            let (messages, cont) = AsyncStream.makeStream(of: ServerMessage.self)
            let session = OppiDictationSession(
                transport: transport, readinessTask: Task { nil }, messages: messages
            )
            let errorTask = Task { await consumeStreamError(from: session.events) }
            session._startMessageListenerForTesting()
            cont.finish()
            let error = try #require(await errorTask.value)
            #expect(TelemetryErrorKind.classify(error) == .notConnected)
        }

        // 2. Fatal dictation_error -> .remoteError
        do {
            let transport = TestDictationTransport()
            let (messages, cont) = AsyncStream.makeStream(of: ServerMessage.self)
            let session = OppiDictationSession(
                transport: transport, readinessTask: Task { nil }, messages: messages
            )
            let errorTask = Task { await consumeStreamError(from: session.events) }
            session._startMessageListenerForTesting()
            cont.yield(.dictationError(error: "STT unavailable", fatal: true))
            let error = try #require(await errorTask.value)
            #expect(TelemetryErrorKind.classify(error) == .remoteError)
        }
    }

    private func consumeStreamError(
        from events: AsyncThrowingStream<VoiceSessionEvent, Error>
    ) async -> Error? {
        do {
            for try await _ in events {}
            return nil
        } catch {
            return error
        }
    }
}

// MARK: - VoiceSessionEvent Equatable (test support)

extension VoiceSessionEvent: @retroactive Equatable {
    public static func == (lhs: VoiceSessionEvent, rhs: VoiceSessionEvent) -> Bool {
        switch (lhs, rhs) {
        case (.partialTranscript(let a), .partialTranscript(let b)):
            return a == b
        case (.appendFinalTranscript(let a), .appendFinalTranscript(let b)):
            return a == b
        case (
            .replaceFinalTranscript(let a, let snapA, let committedA, let activeA),
            .replaceFinalTranscript(let b, let snapB, let committedB, let activeB)
        ):
            return a == b
                && snapA == snapB
                && committedA == committedB
                && activeA == activeB
        case (.sttResolved(let backendA, let modelA), .sttResolved(let backendB, let modelB)):
            return backendA == backendB && modelA == modelB
        case (.transcriptIncomplete, .transcriptIncomplete):
            return true
        default:
            return false
        }
    }
}
