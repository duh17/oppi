@preconcurrency import AVFoundation
import DictationCore
import Foundation
import Synchronization
import Testing
import UIKit
import DictationAudio
import DictationTesting

@testable import Oppi

@MainActor
@discardableResult
private func installTestDictationSocket(
    on provider: OppiDictationProvider,
    socket: TestDictationSocket = TestDictationSocket(),
    messages: AsyncStream<ServerMessage> = AsyncStream<ServerMessage> { _ in }
) -> TestDictationSocket {
    provider._makeDictationSocketForTesting = { (socket, messages) }
    return socket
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

        let pcmData = LiveVoiceCaptureEngineHelper.convertToInt16PCM(buffer: buffer)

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

        let pcmData = LiveVoiceCaptureEngineHelper.convertToInt16PCM(buffer: buffer)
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

        let pcmData = LiveVoiceCaptureEngineHelper.convertToInt16PCM(buffer: buffer)

        pcmData.withUnsafeBytes { raw in
            let int16Ptr = raw.bindMemory(to: Int16.self)
            #expect(int16Ptr[0] == Int16.max)    // clamped to max
            #expect(int16Ptr[1] == -Int16.max)   // clamped to min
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
        let provider = OppiDictationProvider(
            audioSourceFactory: { ServerTestMicrophone(initialSeconds: 0.5) },
            offlineFallback: TestOfflinePass(answer: .success(""))
        )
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

        _ = installTestDictationSocket(on: provider)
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
        let transport = installTestDictationSocket(on: provider)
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
        let transport = installTestDictationSocket(on: provider)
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

        _ = installTestDictationSocket(on: provider)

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

        _ = installTestDictationSocket(on: provider)

        let preparation = try await provider.prepare(request)
        let session = try provider.makeSession(request, preparation: preparation, clock: SystemDictationClock())

        // The session owns the prepared stream: a second makeSession has none to take.
        #expect(throws: VoiceInputError.self) {
            try provider.makeSession(request, preparation: preparation, clock: SystemDictationClock())
        }

        await session.cancel()
        provider.invalidateCache()
    }

    @Test func cancelledTakeCanBeRepreparedWithFreshTransport() async throws {
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }
        let firstTransport = installTestDictationSocket(on: provider)
        let firstPreparation = try await provider.prepare(request)
        let first = try provider.makeSession(request, preparation: firstPreparation, clock: SystemDictationClock())
        _ = try await first.start()
        #expect(await waitForMainActorCondition { !firstTransport.sentMessages.isEmpty })
        await first.cancel()
        provider.cancelPreparation()
        #expect(await waitForMainActorCondition { firstTransport.closeCount == 1 })

        let secondTransport = installTestDictationSocket(on: provider)
        let secondPreparation = try await provider.prepare(request)
        let second = try provider.makeSession(request, preparation: secondPreparation, clock: SystemDictationClock())
        _ = try await second.start()
        #expect(await waitForMainActorCondition { !secondTransport.sentMessages.isEmpty })
        #expect(secondTransport.closeCount == 0)
        #expect(firstTransport.closeCount == 1)
        await second.cancel()
        provider.cancelPreparation()
        #expect(await waitForMainActorCondition { secondTransport.closeCount == 1 })
    }

    /// The stream ending, before or after `dictation_ready`, ends a recording take as lost:
    /// it never leaves readiness or the final waiting.
    @Test(arguments: [false, true])
    func upstreamEndLosesTheTakeBeforeOrAfterReady(beforeReady: Bool) async throws {
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }
        let incoming = AsyncStream<ServerMessage>.makeStream()
        let transport = installTestDictationSocket(on: provider, messages: incoming.stream)
        let preparation = try await provider.prepare(request)
        let session = try provider.makeSession(request, preparation: preparation, clock: SystemDictationClock())
        let log = ServerTakeEventLog(session.events)
        _ = try await session.start()
        if !beforeReady {
            incoming.continuation.yield(.dictationReady(provider: nil))
            #expect(await waitForMainActorCondition { !transport.sentAudio.isEmpty })
        }
        incoming.continuation.finish()
        #expect(await waitForMainActorCondition {
            log.events == [.engineLost(VoiceInputError.dictationConnectionLost)]
        })
        await session.cancel()
    }

    @Test func makeSessionThrowsWhenConnectionMissing() async throws {
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }

        _ = installTestDictationSocket(on: provider)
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

        _ = installTestDictationSocket(on: provider)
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
        let transport = TestDictationSocket()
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
        _ = installTestDictationSocket(on: provider, socket: transport, messages: incoming.stream)

        let preparation = try await provider.prepare(request)
        let session = try provider.makeSession(request, preparation: preparation, clock: SystemDictationClock())
        _ = try await session.start()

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

        #expect(await waitForMainActorCondition(timeout: .seconds(1)) {
            transport.sentAudioBytes == 16_000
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

        _ = installTestDictationSocket(on: provider)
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

        _ = installTestDictationSocket(on: provider)
        let preparation = try await provider.prepare(request)

        // At setup time, stt_backend and model are unknown
        #expect(preparation.info?.backend == "unknown")
        #expect(preparation.info?.model == "unknown")

        provider.invalidateCache()
    }

    @Test func dictationReadyBeforeWaitForReadyResolvesImmediately() async throws {
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }
        let incoming = AsyncStream<ServerMessage>.makeStream()
        let transport = TestDictationSocket()
        let expectedInfo = DictationProviderInfo(sttProvider: "streaming", sttModel: "fast-model")
        transport.onSendDictation = { message in
            if case .dictationStart = message {
                // Deliver dictation_ready BEFORE sendDictation returns (so before waitForReady installs readyContinuation).
                incoming.continuation.yield(.dictationReady(provider: expectedInfo))
                await Task.yield()
                await Task.yield()
            }
        }
        _ = installTestDictationSocket(on: provider, socket: transport, messages: incoming.stream)
        let preparation = try await provider.prepare(request)
        let session = try provider.makeSession(request, preparation: preparation, clock: SystemDictationClock())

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

        _ = try await session.start()
        let sentPCM = await waitForMainActorCondition(timeout: .seconds(1)) {
            transport.sentAudioBytes == 16_000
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
        let incoming = AsyncStream<ServerMessage>.makeStream()
        let transport = TestDictationSocket()
        transport.onSendDictation = { message in
            if case .dictationStart = message {
                // Deliver fatal error BEFORE waitForReady runs.
                incoming.continuation.yield(.dictationError(error: "Backend down", fatal: true))
                await Task.yield()
                await Task.yield()
            }
        }
        _ = installTestDictationSocket(on: provider, socket: transport, messages: incoming.stream)
        let preparation = try await provider.prepare(request)
        let session = try provider.makeSession(request, preparation: preparation, clock: SystemDictationClock())
        let log = ServerTakeEventLog(session.events)

        // The error fails the start, or, once the microphone runs, loses the take.
        var error: Error?
        do { _ = try await session.start() } catch let startError { error = startError }
        if error == nil {
            #expect(await waitForMainActorCondition { !log.events.isEmpty })
            if case .engineLost(let lost) = log.events.first { error = lost }
        }
        #expect(error?.localizedDescription.contains("Backend down") == true)
        await session.cancel()
        provider.cancelPreparation()
    }

    @Test func cancellingReadinessTaskUnblocksWaitForReadyWithoutTimeout() async throws {
        let (provider, request, connection) = await Self.makeBoundProvider()
        defer { _ = connection }
        let incoming = AsyncStream<ServerMessage>.makeStream()
        let transport = installTestDictationSocket(on: provider, messages: incoming.stream)
        let preparation = try await provider.prepare(request)
        let session = try provider.makeSession(request, preparation: preparation, clock: SystemDictationClock())
        _ = try await session.start()

        // dictation_start is out and the take waits for dictation_ready.
        #expect(await waitForMainActorCondition { !transport.sentMessages.isEmpty })
        await Task.yield()

        // Cancelling the take ends that wait at once, without the 10 s ready timeout.
        let started = ContinuousClock.now
        await session.cancel()
        #expect(started.elapsedMs() < 1_000)
        #expect(await waitForMainActorCondition { transport.sentCancel && transport.closeCount == 1 })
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
        _ = installTestDictationSocket(on: provider)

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
        let take = try ServerTake(offline: offline) {
            // The headset is gone and no microphone comes back.
            let mic = ServerTestMicrophone(initialSeconds: 0.5)
            mic.rebuildError = VoiceInputError.audioCaptureUnavailable
            return mic
        }
        take.answerStop(with: .dictationFinal(text: "server final words"))
        let messages = take.messages
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in take.session }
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
        let clock = ManualDictationClock()
        let take = try ServerTake(offline: offline, clock: clock)
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in take.session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        let capture = TelemetryCapture()
        let final = try await capture.run {
            try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
            let stop = Task { await manager.stopRecording() }
            #expect(await waitForMainActorCondition { take.socket.sentStop })
            // Stop waits 15 s for a short take's final.
            clock.advance(by: .seconds(15))
            return await stop.value
        }
        #expect(final == "offline final words")
        let pass = try #require(capture.events(named: AppDictationFinalPass.name).first)
        #expect(pass.tags?["result"] == "timed_out")
        #expect(pass.tags?["fallback"] == "apple_offline")
        #expect(pass.tags?["stop_path"] == "stop")
    }

    @Test func connectionDroppedMidTakeEndsLikeStopWithApplesPass() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .apple))
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        let offline = TestOfflinePass(answer: .success("offline final words"))
        let take = try ServerTake(offline: offline)
        let messages = take.messages
        let session = take.session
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
