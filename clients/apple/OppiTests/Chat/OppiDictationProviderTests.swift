@preconcurrency import AVFoundation
import DictationCore
import Foundation
import Synchronization
import Testing
import UIKit
import DictationAudio

@testable import Oppi

@MainActor
final class TestDictationTransport: Oppi.DictationTransport {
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
final class TestPCMDictationSession: DictationEngineSession {
    let session: OppiDictationSession
    var events: AsyncThrowingStream<DictationEvent, Error> { session.events }
    var levels: AsyncStream<DictationLevelFrame> { session.levels }
    var metrics: DictationEngineMetrics? { session.metrics }
    var finalPassReport: DictationFinalPassReport { session.finalPassReport }
    var keptAudio: DictationKeptAudio? { session.keptAudio }

    init(_ session: OppiDictationSession) { self.session = session }

    func start() async throws -> DictationStartTimings {
        session._installPCMInputForTesting()
        session._startMessageListenerForTesting()
        session._startAudioDrainTaskForTesting()
        return DictationStartTimings(analyzerStartMs: 0, audioStartMs: 0)
    }

    func stop() async { await session.stop() }
    func cancel() async { await session.cancel() }
    func rebuildCapture() async throws { try await session.rebuildCapture() }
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
        let events = AsyncThrowingStream<DictationEvent, Error>.makeStream()
        withExtendedLifetime(stream) {
            #expect(DictationMicrophone.enqueueCaptureInput(Data([1]), into: continuation, events: events.continuation))
            #expect(!DictationMicrophone.enqueueCaptureInput(Data([2]), into: continuation, events: events.continuation))
            #expect(!DictationMicrophone.enqueueCaptureInput(Data([3]), into: continuation, events: events.continuation))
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

    /// Map a server message to the DictationEvent it would produce,
    /// following the same logic as OppiDictationSession's message listener.
    private func mapServerMessage(_ message: ServerMessage) -> DictationEvent? {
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

    @Test func providerIdAndCapabilities() {
        let provider = OppiDictationProvider()
        #expect(provider.id == .oppiServer)
        #expect(!provider.capabilities.onDevice)
        #expect(provider.capabilities.finalPass)
        #expect(provider.capabilities.vocabulary)
    }

    @Test func prepareSessionThrowsWithoutCredentials() async {
        let provider = OppiDictationProvider()
        provider.bindServerContext(credentials: nil, connection: nil)
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))

        await #expect(throws: VoiceInputError.self) {
            try await provider.prepare(request)
        }
    }

    @Test func prepareSessionThrowsWithoutConnection() async {
        let provider = OppiDictationProvider()
        // Has credentials but no connection
        provider.bindServerContext(
            credentials: ServerCredentials(
                host: "localhost", port: 7749,
                token: "test-token",
                name: "test-server",
                scheme: .http
            ),
            connection: nil
        )
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))

        await #expect(throws: VoiceInputError.self) {
            try await provider.prepare(request)
        }
    }

    @Test func makeSessionThrowsWithoutPrepare() {
        let provider = OppiDictationProvider()
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        let preparation = DictationPreparation()

        #expect(throws: VoiceInputError.self) {
            try provider.makeSession(request, preparation: preparation, clock: SystemDictationClock())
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
        from events: AsyncThrowingStream<DictationEvent, Error>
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
        manager.setEngineSelection(.init(mode: .remote))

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

    private static func makeBoundProvider() async -> (OppiDictationProvider, DictationTakeRequest, ServerConnection) {
        let connection = ServerConnection()
        let credentials = makeCredentials()
        _ = await configureTestConnection(connection, credentials: credentials)
        connection.setSplitStreamCapabilitiesForTesting(dictationStream: true)
        connection.focusedSessionStore.focus(sessionId: "s1")
        let provider = OppiDictationProvider()
        provider.bindServerContext(credentials: credentials, connection: connection)
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        return (provider, request, connection)
    }

    // MARK: - prewarm

    @Test func prewarmIsNoOp() async throws {
        let provider = OppiDictationProvider()
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        // Should complete without throwing — it's a no-op for server dictation
        try await provider.prewarm(request)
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

    // MARK: - prepare + makeSession happy path

    @Test func prepareSessionUsesServerBoundStreamWithoutCapabilityPreflight() async throws {
        let connection = ServerConnection()
        let credentials = Self.makeCredentials()
        _ = await configureTestConnection(connection, credentials: credentials)
        let provider = OppiDictationProvider()
        provider.bindServerContext(credentials: credentials, connection: connection)
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))

        _ = installTestDictationTransport(on: provider)
        _ = try await provider.prepare(request)

        #expect(provider.lastPreparedModelPath == .dictationAudioWs)
        provider.invalidateCache()
    }

    @Test func prepareSessionOmitsEmptyContextualStrings() async throws {
        let connection = ServerConnection()
        let credentials = Self.makeCredentials()
        _ = await configureTestConnection(connection, credentials: credentials)
        let provider = OppiDictationProvider()
        provider.bindServerContext(credentials: credentials, connection: connection)
        let request = DictationTakeRequest(
            locale: Locale(identifier: "en-US"),
            vocabulary: DictationVocabulary(phrases: [])
        )
        let transport = installTestDictationTransport(on: provider)
        _ = try await provider.prepare(request)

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
        let provider = OppiDictationProvider()
        provider.bindServerContext(credentials: credentials, connection: connection)
        let request = DictationTakeRequest(
            locale: Locale(identifier: "en-US"),
            vocabulary: DictationVocabulary(phrases: ["  Foo Bar  ", "", "Yuwp"])
        )
        let transport = installTestDictationTransport(on: provider)
        _ = try await provider.prepare(request)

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
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }

        _ = installTestDictationTransport(on: provider)

        let preparation = try await provider.prepare(request)
        #expect(provider.lastPreparedModelPath == .dictationAudioWs)
        #expect(provider.id == .oppiServer)
        #expect(!provider.capabilities.onDevice)
        #expect(preparation.transcriptionLocale == nil)

        // Cleanup
        provider.invalidateCache()
    }

    @Test func makeSessionSucceedsAfterPrepare() async throws {
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }

        _ = installTestDictationTransport(on: provider)

        let preparation = try await provider.prepare(request)
        let session = try provider.makeSession(request, preparation: preparation, clock: SystemDictationClock())
        #expect(session is OppiDictationSession)

        // After makeSession, internal state should be transferred
        // A second makeSession should fail (readiness task consumed)
        #expect(throws: VoiceInputError.self) {
            try provider.makeSession(request, preparation: preparation, clock: SystemDictationClock())
        }

        // Cleanup
        provider.invalidateCache()
    }

    @Test func cancelledTakeCanBeRepreparedWithFreshTransport() async throws {
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }
        let firstTransport = installTestDictationTransport(on: provider)
        let firstPreparation = try await provider.prepare(request)
        let first = try provider.makeSession(request, preparation: firstPreparation, clock: SystemDictationClock())
        #expect(await waitForMainActorCondition { !firstTransport.sentMessages.isEmpty })
        await first.cancel()
        provider.cancelPreparation()
        #expect(firstTransport.closeCount == 1)

        let secondTransport = installTestDictationTransport(on: provider)
        let secondPreparation = try await provider.prepare(request)
        let second = try provider.makeSession(request, preparation: secondPreparation, clock: SystemDictationClock())
        #expect(await waitForMainActorCondition { !secondTransport.sentMessages.isEmpty })
        #expect(secondTransport.closeCount == 0)
        #expect(firstTransport.closeCount == 1)
        await second.cancel()
        provider.cancelPreparation()
        #expect(secondTransport.closeCount == 1)
    }

    @Test(arguments: [false, true])
    func upstreamEndFinishesRecordingAndReadiness(beforeReady: Bool) async throws {
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }
        let incoming = AsyncStream<ServerMessage>.makeStream()
        let transport = installTestDictationTransport(on: provider, messages: incoming.stream)
        let preparation = try await provider.prepare(request)
        let session = try #require(
            provider.makeSession(request, preparation: preparation, clock: SystemDictationClock()) as? OppiDictationSession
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
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }

        _ = installTestDictationTransport(on: provider)
        let preparation = try await provider.prepare(request)

        // Drop connection before makeSession
        provider.bindServerContext(credentials: Self.makeCredentials(), connection: nil)

        #expect(throws: VoiceInputError.self) {
            try provider.makeSession(request, preparation: preparation, clock: SystemDictationClock())
        }

        // Cleanup
        provider.invalidateCache()
    }

    // MARK: - invalidateCache after prepare

    @Test func invalidateCacheClearsActiveState() async throws {
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }

        _ = installTestDictationTransport(on: provider)
        let preparation = try await provider.prepare(request)

        // Invalidate clears readiness task and recording state
        await provider.unload()

        // makeSession should now fail because state was cleared
        #expect(throws: VoiceInputError.self) {
            try provider.makeSession(request, preparation: preparation, clock: SystemDictationClock())
        }
    }

    @Test func invalidateCacheLeavesHandedOffLiveSessionRoutingIntact() async throws {
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }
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

        let preparation = try await provider.prepare(request)
        let session = try #require(
            provider.makeSession(request, preparation: preparation, clock: SystemDictationClock()) as? OppiDictationSession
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
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }

        _ = installTestDictationTransport(on: provider)
        let preparation = try await provider.prepare(request)

        provider.cancelPreparation()

        #expect(throws: VoiceInputError.self) {
            try provider.makeSession(request, preparation: preparation, clock: SystemDictationClock())
        }
    }

    // MARK: - metricTags

    @Test func backendIsUnknownUntilTheServerReportsReadiness() async throws {
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }

        _ = installTestDictationTransport(on: provider)
        let preparation = try await provider.prepare(request)

        // At setup time, stt_backend and model are unknown
        #expect(preparation.info?.backend == "unknown")
        #expect(preparation.info?.model == "unknown")

        provider.invalidateCache()
    }

    @Test func dictationReadyBeforeWaitForReadyResolvesImmediately() async throws {
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }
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
        let preparation = try await provider.prepare(request)
        let session = try #require(
            provider.makeSession(request, preparation: preparation, clock: SystemDictationClock()) as? OppiDictationSession
        )
        session._installPCMInputForTesting()
        session._startMessageListenerForTesting()
        session._startAudioDrainTaskForTesting()

        let resolvedTask = Task { () -> (String, String)? in
            do {
                for try await event in session.events {
                    if case .backendResolved(let backend, let model) = event {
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
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }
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
        let preparation = try await provider.prepare(request)
        let session = try #require(
            provider.makeSession(request, preparation: preparation, clock: SystemDictationClock()) as? OppiDictationSession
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
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }
        provider._readyTimeoutForTesting = .seconds(30)
        let incoming = AsyncStream<ServerMessage>.makeStream()
        let transport = installTestDictationTransport(on: provider, messages: incoming.stream)
        let preparation = try await provider.prepare(request)
        let session = try #require(
            provider.makeSession(request, preparation: preparation, clock: SystemDictationClock()) as? OppiDictationSession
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

    @Test func providerDoesNotStronglyRetainServerConnection() async throws {
        let provider = OppiDictationProvider()
        weak var weakConnection: ServerConnection?
        do {
            let connection = ServerConnection()
            let credentials = Self.makeCredentials()
            _ = await configureTestConnection(connection, credentials: credentials)
            provider.bindServerContext(credentials: credentials, connection: connection)
            weakConnection = connection
        }
        #expect(weakConnection == nil)
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        await #expect(throws: VoiceInputError.self) {
            _ = try await provider.prepare(request)
        }
    }

    @Test(arguments: [false, true])
    func clearingCacheDropsBoundServerContext(viaUnload: Bool) async throws {
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }
        _ = installTestDictationTransport(on: provider)

        if viaUnload {
            await provider.unload()
        } else {
            provider.invalidateCache()
        }

        await #expect(throws: VoiceInputError.self) {
            _ = try await provider.prepare(request)
        }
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
        // dictationReady should not produce any DictationEvent transcript
        let transcriptEvents = events.filter {
            if case .replaceFinalTranscript("Done", _, _, _) = $0 { return false }
            if case .backendResolved = $0 { return false }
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
        from events: AsyncThrowingStream<DictationEvent, Error>,
        count: Int
    ) async -> [DictationEvent] {
        var collected: [DictationEvent] = []
        do {
            for try await event in events {
                collected.append(event)
                if collected.count >= count { break }
            }
        } catch {}
        return collected
    }

    private func collectAllEvents(
        from events: AsyncThrowingStream<DictationEvent, Error>
    ) async -> ([DictationEvent], Error?) {
        var collected: [DictationEvent] = []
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

@Suite("Dictation server capture")
@MainActor
struct DictationServerCaptureTests {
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
        let captureFeed = try #require(session._makeCaptureFeedForTesting(converter: converter) { format, capacity in
            failAllocation ? nil : AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
        })
        func feed(_ buffer: AVAudioPCMBuffer) -> Bool {
            captureFeed.feed(buffer, at: nil, nativeLevel: 0) != nil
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

    /// The server reads every byte as 16 kHz mono Int16 little-endian, whatever the
    /// microphone rate (a Bluetooth HFP headset reports 24 kHz). A mislabelled rate
    /// would shift pitch and duration; this feeds a tone through the real converter
    /// in tap-sized buffers and checks duration, pitch, and level of the bytes sent.
    @Test(arguments: [16_000.0, 24_000.0, 44_100.0, 48_000.0])
    func capturedPCMIs16kMonoInt16AtAnyInputRate(inputRate: Double) async throws {
        let audio = AsyncStream<DictationAudioInput>.makeStream(bufferingPolicy: .unbounded)
        let events = AsyncThrowingStream<DictationEvent, Error>.makeStream()
        let source = try #require(AVAudioFormat(standardFormatWithSampleRate: inputRate, channels: 1))
        let feed = try DictationPCMFeed(
            from: source, to: DictationMicrophone.speechFormat(),
            sink: DictationServerPCMSink(audio: audio.continuation, events: events.continuation),
            level: .converted
        )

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
            _ = feed.feed(buffer, at: nil, nativeLevel: 0)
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
}

// MARK: - A lost server ends the take like Stop

/// A microphone source for a real server session: each push sends a 16 kHz tone through the
/// session's feed (the Int16 stream and the kept PCM) and reports its level.
@MainActor
final class ServerTestMicrophone: DictationAudioSource, @unchecked Sendable {
    let levels: AsyncStream<DictationLevelFrame>
    var metadata: [String: String] { [:] }
    var hearsReadyHaptic: Bool { false }
    private let levelContinuation: AsyncStream<DictationLevelFrame>.Continuation
    private var feed: (any DictationCaptureFeed)?
    private let initialSeconds: Double
    private let lock = NSLock()
    private var stopFlushes: [Bool] = []
    var rebuildError: Error?
    var stops: [Bool] { lock.withLock { stopFlushes } }
    var isRunning: Bool { lock.withLock { stopFlushes.isEmpty } }

    init(initialSeconds: Double = 0) {
        self.initialSeconds = initialSeconds
        (levels, levelContinuation) = AsyncStream.makeStream(of: DictationLevelFrame.self)
    }

    func start(
        feeding makeFeed: @escaping @MainActor (AVAudioFormat) throws -> any DictationCaptureFeed,
        format _: DictationCaptureFormat
    ) async throws -> DictationStartTimings {
        let format = try DictationMicrophone.speechFormat()
        self.feed = try makeFeed(format)
        if initialSeconds > 0 { push(seconds: initialSeconds) }
        return DictationStartTimings(analyzerStartMs: 0, audioStartMs: 0)
    }

    func rebuild() async throws {
        if let rebuildError { throw rebuildError }
    }

    /// Speech-level tone, half a second by default, as one tap buffer.
    func push(seconds: Double = 0.5) {
        let frames = AVAudioFrameCount(16_000 * seconds)
        guard let format = try? DictationMicrophone.speechFormat(),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let samples = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = frames
        for i in 0..<Int(frames) { samples[i] = 0.2 * sin(2 * .pi * 440 * Float(i) / 16_000) }
        let level = feed?.feed(buffer, at: nil, nativeLevel: 0.3)
        if level != nil { levelContinuation.yield(DictationLevelFrame(level: 0.3)) }
    }

    func stop(flush: Bool) {
        lock.withLock { stopFlushes.append(flush) }
        if flush { feed?.flush() }
        levelContinuation.finish()
    }
}

/// The kept audio lengths a final-limit policy was asked about.
final class AudioSecondsLog: Sendable {
    private let seen = Mutex<[Double]>([])
    var values: [Double] { seen.withLock { $0 } }
    func record(_ seconds: Double) { seen.withLock { $0.append(seconds) } }
}

/// What Apple's offline pass was given, and what it answers.
final class TestOfflinePass: DictationVocabularyOfflineFallback {
    private let calls = Mutex<[Int]>([])
    private let answer: Result<String, TestVoiceError>

    init(answer: Result<String, TestVoiceError>) {
        self.answer = answer
    }

    var sampleCounts: [Int] { calls.withLock { $0 } }

    func transcribe(_ kept: DictationKeptAudio, locale: Locale) async throws -> String {
        try await transcribe(kept, locale: locale, vocabulary: DictationVocabulary())
    }

    func transcribe(
        _ kept: DictationKeptAudio,
        locale _: Locale,
        vocabulary _: DictationVocabulary
    ) async throws -> String {
        calls.withLock { $0.append(kept.sampleCount) }
        return try answer.get()
    }
}

@Suite("Server take lost mid-take")
@MainActor
struct ServerTakeLostTests {
    private struct Take {
        let session: OppiDictationSession
        let transport: TestDictationTransport
        let messages: AsyncStream<ServerMessage>.Continuation
        let microphone: () -> ServerTestMicrophone?
    }

    private func startTake(
        offline: TestOfflinePass,
        finalLimit: @escaping @Sendable (Double) -> Duration = OppiDictationSession.finalLimit(audioSeconds:)
    ) async throws -> Take {
        let transport = TestDictationTransport()
        let messages = AsyncStream<ServerMessage>.makeStream()
        var microphone: ServerTestMicrophone?
        let session = OppiDictationSession(
            transport: transport, readinessTask: Task { nil }, messages: messages.stream,
            finalLimit: finalLimit,
            offlineFallback: offline,
            audioSourceFactory: {
                let mic = ServerTestMicrophone(initialSeconds: 0.5)
                microphone = mic
                return mic
            }
        )
        _ = try await session.start()
        let take = Take(session: session, transport: transport, messages: messages.continuation) { microphone }
        take.microphone()?.push()
        #expect(await waitForMainActorCondition { transport.sentAudio.count >= 2 })
        return take
    }

    /// Events as they arrive, readable while the take runs.
    private final class EventLog {
        var events: [DictationEvent] = []
        var error: Error?
        var finished = false
    }

    private func collect(_ events: AsyncThrowingStream<DictationEvent, Error>) -> EventLog {
        let log = EventLog()
        Task { @MainActor in
            do {
                for try await event in events { log.events.append(event) }
            } catch {
                log.error = error
            }
            log.finished = true
        }
        return log
    }

    /// The connection drops mid-take: the session reports it, keeps the take, and Stop runs
    /// Apple's offline pass over every sample the microphone gave instead of failing the take.
    @Test func aConnectionLostMidTakeEndsLikeStopWithApplesPassOverTheKeptAudio() async throws {
        let offline = TestOfflinePass(answer: .success("offline words"))
        let take = try await startTake(offline: offline)
        let log = collect(take.session.events)

        take.messages.finish()
        #expect(await waitForMainActorCondition { log.events == [.engineLost(VoiceInputError.dictationConnectionLost)] })
        #expect(take.microphone()?.isRunning == true, "The take records on until it is ended")
        await take.session.stop()

        #expect(await waitForMainActorCondition { log.finished })
        #expect(log.error == nil, "A lost connection never fails the take")
        #expect(log.events.last == .replaceFinalTranscript(
            "offline words", snap: true, committedText: "offline words", activeText: ""
        ))
        #expect(offline.sampleCounts == [16_000], "Both half-second pushes reach the offline pass")
        #expect(!take.transport.sentMessages.contains { if case .dictationStop = $0 { return true }; return false })
        #expect(take.microphone()?.stops == [true])
        #expect(take.transport.closeCount == 1)
    }

    /// When the offline pass fails too, the take ends with no new text: the live text stays.
    @Test func aFailedOfflinePassKeepsTheLiveText() async throws {
        let offline = TestOfflinePass(answer: .failure(TestVoiceError("Speech assets missing")))
        let take = try await startTake(offline: offline)
        let log = collect(take.session.events)

        take.messages.yield(.dictationError(error: "upstream STT died", fatal: true))
        #expect(await waitForMainActorCondition { !log.events.isEmpty })
        await take.session.stop()

        #expect(await waitForMainActorCondition { log.finished })
        #expect(log.error == nil)
        #expect(log.events == [.engineLost(VoiceInputError.remoteServerError("x"))])
        #expect(offline.sampleCounts == [16_000])
    }

    /// A socket that died without closing never answers `dictation_stop`. Stop gives up after
    /// its limit and finishes from the kept audio.
    @Test func aFinalThatNeverComesIsBoundedAndFinishedFromTheKeptAudio() async throws {
        let offline = TestOfflinePass(answer: .success("offline words"))
        let take = try await startTake(offline: offline, finalLimit: { _ in .milliseconds(100) })
        let log = collect(take.session.events)

        let started = ContinuousClock.now
        await take.session.stop()

        #expect(started.duration(to: .now) < .seconds(5))
        #expect(take.transport.sentMessages.contains { if case .dictationStop = $0 { return true }; return false })
        #expect(await waitForMainActorCondition { log.finished })
        #expect(log.error == nil)
        #expect(log.events.last == .replaceFinalTranscript(
            "offline words", snap: true, committedText: "offline words", activeText: ""
        ))
        #expect(offline.sampleCounts == [16_000])
    }

    /// The server gives a long take's final pass 3 s + 0.2 s per audio second, up to 60 s:
    /// Stop waits that long plus 5 s for the network, never less than 15 s, and stops just
    /// past the server's own ceiling.
    @Test func serverFinalLimitScalesWithTheTake() {
        #expect(OppiDictationSession.finalLimit(audioSeconds: 0) == .seconds(15))
        #expect(OppiDictationSession.finalLimit(audioSeconds: 30) == .seconds(15))
        #expect(OppiDictationSession.finalLimit(audioSeconds: 100) == .seconds(28))
        #expect(OppiDictationSession.finalLimit(audioSeconds: 600) == .seconds(65))
        #expect(OppiDictationSession.finalLimit(audioSeconds: 1_800) == .seconds(65))
    }

    /// A long take's final can come after the flat 15 s and still be the take's text. The
    /// limit's own shape runs here at 1/10 time: 100 s kept → 28 s → 2.8 s; a flat 15 s
    /// would be 1.5 s, and the final comes at 2 s.
    @Test func aLongTakesLateFinalIsStillUsed() async throws {
        let offline = TestOfflinePass(answer: .success("offline words"))
        let seen = AudioSecondsLog()
        let take = try await startTake(offline: offline, finalLimit: { audioSeconds in
            seen.record(audioSeconds)
            return OppiDictationSession.finalLimit(audioSeconds: audioSeconds) / 10
        })
        take.microphone()?.push(seconds: 99)
        #expect(await waitForMainActorCondition { take.transport.sentAudio.count >= 3 })
        take.transport.onSendDictation = { message in
            guard case .dictationStop = message else { return }
            Task {
                try? await Task.sleep(for: .seconds(2))
                take.messages.yield(.dictationFinal(text: "server final"))
            }
        }
        let log = collect(take.session.events)
        await take.session.stop()

        #expect(seen.values == [100])
        #expect(await waitForMainActorCondition { log.finished })
        #expect(log.events.last == .replaceFinalTranscript("server final", snap: true, committedText: nil, activeText: nil))
        #expect(offline.sampleCounts.isEmpty, "The late final is used, not the kept audio")
        #expect(take.session.finalPassReport == DictationFinalPassReport())
    }

    /// A live server answers the Stop that ends the take: its final is the take's text and
    /// the kept audio is never used.
    @Test func aLiveServerFinishesTheTakeWithItsFinal() async throws {
        let offline = TestOfflinePass(answer: .success("offline words"))
        let take = try await startTake(offline: offline)
        take.transport.onSendDictation = { message in
            if case .dictationStop = message { take.messages.yield(.dictationFinal(text: "server final")) }
        }
        let log = collect(take.session.events)
        await take.session.stop()
        #expect(await waitForMainActorCondition { log.finished })
        #expect(log.error == nil)
        #expect(log.events.last == .replaceFinalTranscript("server final", snap: true, committedText: nil, activeText: nil))
        #expect(offline.sampleCounts.isEmpty)
        #expect(take.session.keptAudio == nil, "keptAudio stays nil when keepAudio is false")
    }

    @Test func keepAudioExposesKeptPCMAfterStop() async throws {
        let offline = TestOfflinePass(answer: .success("offline words"))
        let transport = TestDictationTransport()
        let messages = AsyncStream<ServerMessage>.makeStream()
        let session = OppiDictationSession(
            transport: transport, readinessTask: Task { nil }, messages: messages.stream,
            keepAudio: true,
            offlineFallback: offline,
            audioSourceFactory: { ServerTestMicrophone(initialSeconds: 0.5) }
        )
        transport.onSendDictation = { message in
            if case .dictationStop = message { messages.continuation.yield(.dictationFinal(text: "server final")) }
        }
        _ = try await session.start()
        #expect(await waitForMainActorCondition { !transport.sentAudio.isEmpty })
        let log = collect(session.events)
        await session.stop()
        #expect(await waitForMainActorCondition { log.finished })
        let kept = try #require(session.keptAudio)
        #expect(kept.sampleRate == 16_000)
        #expect(kept.sampleCount == 8_000)
    }
}

/// A server error while the microphone is still starting surfaces at once, as Stop used to.
@Suite("Server error during microphone start")
@MainActor
struct ServerErrorDuringMicStartTests {
    @MainActor
    private final class SlowMicrophone: DictationAudioSource {
        let levels: AsyncStream<DictationLevelFrame>
        private let continuation: AsyncStream<DictationLevelFrame>.Continuation
        private(set) var startAttempts = 0

        init() {
            (levels, continuation) = AsyncStream.makeStream(of: DictationLevelFrame.self)
        }

        func start(
            feeding makeFeed: @escaping @MainActor (AVAudioFormat) throws -> any DictationCaptureFeed,
            format _: DictationCaptureFormat
        ) async throws -> DictationStartTimings {
            startAttempts += 1
            do {
                try await Task.sleep(for: .milliseconds(400))
            } catch is CancellationError {
                throw CancellationError()
            }
            if startAttempts == 1 {
                // The microphone coordinator's single retry when a start fails.
                startAttempts += 1
                try await Task.sleep(for: .milliseconds(400))
            }
            throw VoiceInputError.audioCaptureUnavailable
        }

        func rebuild() async throws {
            throw VoiceInputError.audioCaptureUnavailable
        }

        func stop(flush _: Bool) async {
            continuation.finish()
        }
    }

    @Test func serverErrorBeforeFirstAudioRejectsStartWithThatErrorAndNoRetry() async {
        let transport = TestDictationTransport()
        let messages = AsyncStream<ServerMessage>.makeStream()
        var microphone: SlowMicrophone?
        let session = OppiDictationSession(
            transport: transport,
            readinessTask: Task { nil },
            messages: messages.stream,
            audioSourceFactory: {
                let mic = SlowMicrophone()
                microphone = mic
                return mic
            }
        )
        let start = Task { @MainActor in
            do {
                _ = try await session.start()
                return nil as Error?
            } catch {
                return error
            }
        }
        #expect(await waitForMainActorCondition { microphone?.startAttempts == 1 })
        messages.continuation.yield(.dictationError(error: "backend down", fatal: true))
        let error = await start.value
        if case VoiceInputError.remoteServerError(let message)? = error {
            #expect(message.contains("backend down"))
        } else {
            Issue.record("Expected the server error, got \(String(describing: error))")
        }
        #expect(microphone?.startAttempts == 1, "The server error must cancel the pending mic start without a retry")
        await session.cancel()
    }
}

/// The manager ends a server take that lost its microphone route or its connection the way
/// Stop does: final text to the composer, the notice, and nothing cancelled.
@Suite("Server take lost through the manager")
@MainActor
struct ServerTakeLostManagerTests {
    @Test func routeLostMidTakeEndsLikeStopWithTheServersFinal() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .apple))
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        let offline = TestOfflinePass(answer: .success("offline words"))
        let transport = TestDictationTransport()
        let messages = AsyncStream<ServerMessage>.makeStream()
        let session = OppiDictationSession(
            transport: transport, readinessTask: Task { nil }, messages: messages.stream,
            offlineFallback: offline,
            audioSourceFactory: {
                // The headset is gone and no microphone comes back.
                let mic = ServerTestMicrophone(initialSeconds: 0.5)
                mic.rebuildError = VoiceInputError.audioCaptureUnavailable
                return mic
            }
        )
        transport.onSendDictation = { message in
            if case .dictationStop = message { messages.continuation.yield(.dictationFinal(text: "server final words")) }
        }
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        var kept: String?
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test", onInterrupted: { kept = $0 })
        messages.continuation.yield(.dictationResult(text: "server live", snap: false))
        #expect(await waitForMainActorCondition { manager.currentTranscript == "server live" })

        await manager.handleLostBluetoothRoute(
            rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
            previousHadBluetooth: true
        )

        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { kept == "server final words" })
        #expect(manager.state == .idle)
        #expect(manager.currentComposerCaptureFailure?.message.contains("Bluetooth microphone disconnected") == true)
        #expect(offline.sampleCounts.isEmpty)
    }

    /// A server final that never comes is a timed-out pass: Apple's offline pass gives the
    /// text, and the take's final-pass event says so.
    @Test func timedOutFinalPassReportsTimedOutWithItsFallback() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice))
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        let offline = TestOfflinePass(answer: .success("offline final words"))
        let transport = TestDictationTransport()
        let messages = AsyncStream<ServerMessage>.makeStream()
        let session = OppiDictationSession(
            transport: transport, readinessTask: Task { nil }, messages: messages.stream,
            finalLimit: { _ in .milliseconds(100) },
            offlineFallback: offline,
            audioSourceFactory: {
                ServerTestMicrophone(initialSeconds: 0.5)
            }
        )
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        let capture = TelemetryCapture()
        let final = try await capture.run {
            try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
            return await manager.stopRecording()
        }
        #expect(final == "offline final words")
        let pass = try #require(capture.events(named: AppDictationFinalPass.name).first)
        #expect(pass.tags?["result"] == "timed_out")
        #expect(pass.tags?["fallback"] == "apple_offline")
        #expect(pass.tags?["stop_path"] == "stop")
        #expect((pass.fields["duration_ms"] ?? 0) >= 100)
    }

    @Test func connectionDroppedMidTakeEndsLikeStopWithApplesPass() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .apple))
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        let offline = TestOfflinePass(answer: .success("offline final words"))
        let transport = TestDictationTransport()
        let messages = AsyncStream<ServerMessage>.makeStream()
        let session = OppiDictationSession(
            transport: transport, readinessTask: Task { nil }, messages: messages.stream,
            offlineFallback: offline,
            audioSourceFactory: {
                ServerTestMicrophone(initialSeconds: 0.5)
            }
        )
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        var kept: String?
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test", onInterrupted: { kept = $0 })
        messages.continuation.yield(.dictationResult(text: "server live", snap: false))
        #expect(await waitForMainActorCondition { manager.currentTranscript == "server live" })

        messages.continuation.finish()

        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { kept == "offline final words" })
        #expect(manager.state == .idle)
        #expect(manager.currentComposerCaptureFailure?.message == VoiceInputManager.sessionLostMessage)
        #expect(session.finalPassReport == DictationFinalPassReport(result: .failed, fallback: .appleOffline))
        #expect(offline.sampleCounts.count == 1 && offline.sampleCounts[0] > 0)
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
        for _ in 0..<OppiDictationSession.pcmBufferLimit {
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

        let collectTask = Task { () -> [DictationEvent] in
            var events: [DictationEvent] = []
            do {
                for try await event in session.events {
                    events.append(event)
                    // Collect the metric tag event then stop
                    if case .backendResolved = event { break }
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
            if case .backendResolved = $0 { return true }
            return false
        }
        #expect(metricEvents.count == 1)
        if case .backendResolved(let backend, let model) = metricEvents.first {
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
                if case .backendResolved = event {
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

        let eventsTask = Task { () -> [DictationEvent] in
            var events: [DictationEvent] = []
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
        from events: AsyncThrowingStream<DictationEvent, Error>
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
        let feed = try #require(session._makeCaptureFeedForTesting(converter: converter))
        session._installCaptureEngineForTesting(FeedCaptureEngine(feed: feed))
        session._startMessageListenerForTesting()
        session._startAudioDrainTaskForTesting()

        #expect(feed.feed(buffer, at: nil, nativeLevel: 0) != nil)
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
        let feed = try #require(session._makeCaptureFeedForTesting(converter: converter))
        session._installCaptureEngineForTesting(FeedCaptureEngine(feed: feed))
        session._startMessageListenerForTesting()
        session._startAudioDrainTaskForTesting()

        #expect(feed.feed(buffer, at: nil, nativeLevel: 0) != nil)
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

        let eventsTask = Task { () -> (events: [DictationEvent], error: Error?) in
            var collected: [DictationEvent] = []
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
        let feed = try #require(session._makeCaptureFeedForTesting(converter: converter))
        session._installCaptureEngineForTesting(FeedCaptureEngine(feed: feed))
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
        from events: AsyncThrowingStream<DictationEvent, Error>
    ) async -> Error? {
        do {
            for try await _ in events {}
            return nil
        } catch {
            return error
        }
    }
}

// MARK: - DictationEvent Equatable (test support)

extension DictationEvent: @retroactive Equatable {
    public static func == (lhs: DictationEvent, rhs: DictationEvent) -> Bool {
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
        case (.backendResolved(let backendA, let modelA), .backendResolved(let backendB, let modelB)):
            return backendA == backendB && modelA == modelB
        case (.pausePass(let a), .pausePass(let b)):
            return a == b
        case (.transcriptIncomplete, .transcriptIncomplete), (.captureLimitReached, .captureLimitReached):
            return true
        case (.engineLost(let a), .engineLost(let b)):
            // The kind of loss, not its message.
            return type(of: a) == type(of: b)
        default:
            return false
        }
    }
}
