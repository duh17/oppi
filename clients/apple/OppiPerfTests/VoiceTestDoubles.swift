import DictationCore
import Foundation
@testable import Oppi

@MainActor
final class MockVoiceInputSystemAccess: VoiceInputSystemAccessing {
    var hasMicPermission = true
    var requestMicPermissionResult = true
    var requestMicPermissionCallCount = 0
    var activateAudioSessionCallCount = 0
    var deactivateAudioSessionCallCount = 0
    var activateAudioSessionError: Error?

    func requestMicPermission() async -> Bool {
        requestMicPermissionCallCount += 1
        return requestMicPermissionResult
    }

    func activateAudioSession(inAppPlaybackActive _: Bool) throws {
        activateAudioSessionCallCount += 1
        if let activateAudioSessionError {
            throw activateAudioSessionError
        }
    }

    func activateBuiltInAudioSession(inAppPlaybackActive: Bool) throws {
        try activateAudioSession(inAppPlaybackActive: inAppPlaybackActive)
    }

    func deactivateAudioSession() {
        deactivateAudioSessionCallCount += 1
    }

    func allowSystemAlertInterruptions() {}

    func allowServerDictation(to _: AISharingConsent.Recipient, serverId _: String?) async -> Bool { true }
}

@MainActor
final class MockVoiceProvider: DictationEngine, VoiceEnginePreparationControl {
    nonisolated let id: DictationEngineID
    nonisolated let capabilities: DictationEngineCapabilities
    let engine: VoiceInputManager.TranscriptionEngine

    var lastPreparedModelPath: TelemetryTag.ModelPath = .cold
    var invalidateCacheCallCount = 0
    var cancelPreparationCallCount = 0
    var prewarmCallCount = 0
    var prepareSessionCallCount = 0
    var makeSessionCallCount = 0
    var lastRequest: DictationTakeRequest?
    var lastPreparation: DictationPreparation?

    var prewarmHandler: (@MainActor (DictationTakeRequest) async throws -> Void)?
    var prepareSessionHandler: (@MainActor (DictationTakeRequest) async throws -> DictationPreparation)?
    var makeSessionHandler: (@MainActor (DictationTakeRequest, DictationPreparation) throws -> any DictationEngineSession)?

    init(
        id: DictationEngineID,
        engine: VoiceInputManager.TranscriptionEngine
    ) {
        self.id = id
        self.engine = engine
        self.capabilities = DictationEngineCapabilities(onDevice: engine != .serverDictation)
    }

    func invalidateCache() {
        invalidateCacheCallCount += 1
    }

    func cancelPreparation() {
        cancelPreparationCallCount += 1
    }

    func unload() async {
        invalidateCache()
    }

    func prewarm(_ request: DictationTakeRequest) async throws {
        prewarmCallCount += 1
        lastRequest = request
        if let prewarmHandler {
            try await prewarmHandler(request)
        }
    }

    func prepare(_ request: DictationTakeRequest) async throws -> DictationPreparation {
        prepareSessionCallCount += 1
        lastRequest = request
        if let prepareSessionHandler {
            let preparation = try await prepareSessionHandler(request)
            lastPreparation = preparation
            return preparation
        }

        let preparation = DictationPreparation()
        lastPreparation = preparation
        return preparation
    }

    nonisolated func makeSession(
        _ request: DictationTakeRequest,
        preparation: DictationPreparation,
        clock _: any DictationClock
    ) throws -> any DictationEngineSession {
        struct SessionBox: @unchecked Sendable { let session: any DictationEngineSession }
        return try MainActor.assumeIsolated {
            makeSessionCallCount += 1
            lastRequest = request
            lastPreparation = preparation
            if let makeSessionHandler {
                return SessionBox(session: try makeSessionHandler(request, preparation))
            }
            return SessionBox(session: MockVoiceSession())
        }.session
    }
}

@MainActor
final class MockVoiceSession: DictationEngineSession {
    let events: AsyncThrowingStream<DictationEvent, Error>
    let levels: AsyncStream<DictationLevelFrame>
    var metrics: DictationEngineMetrics?
    var finalPassReport = DictationFinalPassReport()
    var keptAudio: DictationKeptAudio?
    var finalWords: [DictationWord]?

    private let eventContinuation: AsyncThrowingStream<DictationEvent, Error>.Continuation
    private let audioLevelContinuation: AsyncStream<DictationLevelFrame>.Continuation

    var startTimings = DictationStartTimings(analyzerStartMs: 11, audioStartMs: 22)
    var startError: Error?
    var startCallCount = 0
    var stopCallCount = 0
    var cancelCallCount = 0
    var rebuildAudioCaptureCallCount = 0
    var rebuildAudioCaptureError: Error? = VoiceInputError.audioCaptureUnavailable

    init() {
        let eventPair = AsyncThrowingStream.makeStream(of: DictationEvent.self, throwing: Error.self)
        events = eventPair.stream
        eventContinuation = eventPair.continuation

        let audioPair = AsyncStream.makeStream(of: DictationLevelFrame.self)
        levels = audioPair.stream
        audioLevelContinuation = audioPair.continuation
    }

    func start() async throws -> DictationStartTimings {
        startCallCount += 1
        if let startError {
            throw startError
        }
        return startTimings
    }

    func rebuildCapture() async throws {
        rebuildAudioCaptureCallCount += 1
        if let rebuildAudioCaptureError {
            throw rebuildAudioCaptureError
        }
    }

    func stop() async {
        stopCallCount += 1
        eventContinuation.finish()
        audioLevelContinuation.finish()
    }

    func cancel() async {
        cancelCallCount += 1
        eventContinuation.finish()
        audioLevelContinuation.finish()
    }

    func yieldEvent(_ event: DictationEvent) {
        eventContinuation.yield(event)
    }

    func finishEvents(throwing error: Error? = nil) {
        if let error {
            eventContinuation.finish(throwing: error)
        } else {
            eventContinuation.finish()
        }
    }

    func yieldAudioLevel(_ level: Float) {
        audioLevelContinuation.yield(DictationLevelFrame(level: level))
    }
}

actor AsyncGate {
    private var isOpen = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = continuations
        continuations.removeAll(keepingCapacity: false)
        for continuation in pending {
            continuation.resume()
        }
    }
}

struct TestVoiceError: Error, LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}
