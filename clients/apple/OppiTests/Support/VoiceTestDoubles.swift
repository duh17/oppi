import DictationCore
import Foundation
@testable import Oppi

@MainActor
final class MockVoiceInputSystemAccess: VoiceInputSystemAccessing {
    var hasMicPermission = true
    var requestMicPermissionResult = true
    var requestMicPermissionCallCount = 0
    var requestMicPermissionHandler: (@MainActor () async -> Bool)?
    var activateAudioSessionCallCount = 0
    var activateBuiltInAudioSessionCallCount = 0
    var deactivateAudioSessionCallCount = 0
    var activateAudioSessionError: Error?
    var lastInAppPlaybackActive = false
    var onActivateAudioSession: (() -> Void)?
    /// The session's preference for no system-alert interruptions, as activation sets it.
    private(set) var prefersNoSystemAlertInterruptions = false

    func requestMicPermission() async -> Bool {
        requestMicPermissionCallCount += 1
        if let requestMicPermissionHandler {
            return await requestMicPermissionHandler()
        }
        return requestMicPermissionResult
    }

    func activateAudioSession(inAppPlaybackActive: Bool) throws {
        activateAudioSessionCallCount += 1
        lastInAppPlaybackActive = inAppPlaybackActive
        prefersNoSystemAlertInterruptions = true
        onActivateAudioSession?()
        if let activateAudioSessionError {
            throw activateAudioSessionError
        }
    }

    func activateBuiltInAudioSession(inAppPlaybackActive: Bool) throws {
        activateBuiltInAudioSessionCallCount += 1
        try activateAudioSession(inAppPlaybackActive: inAppPlaybackActive)
    }

    func deactivateAudioSession() {
        deactivateAudioSessionCallCount += 1
    }

    func allowSystemAlertInterruptions() {
        prefersNoSystemAlertInterruptions = false
    }

    var allowServerDictationResult = true
    /// Runs while the person has the sheet in front of them.
    var onAllowServerDictation: (@MainActor () -> Void)?
    var allowServerDictationRequests: [(recipient: AISharingConsent.Recipient, serverId: String?)] = []

    func allowServerDictation(to recipient: AISharingConsent.Recipient, serverId: String?) async -> Bool {
        allowServerDictationRequests.append((recipient, serverId))
        onAllowServerDictation?()
        return allowServerDictationResult
    }
}

@MainActor
final class MockVoiceProvider: DictationEngine, VoiceEnginePreparationControl, VoiceEngineServerContextBinding {
    nonisolated let id: DictationEngineID
    nonisolated let capabilities: DictationEngineCapabilities
    let engine: VoiceInputManager.TranscriptionEngine

    var lastPreparedModelPath: TelemetryTag.ModelPath = .cold
    var invalidateCacheCallCount = 0
    var cancelPreparationCallCount = 0
    var unloadCallCount = 0
    var prewarmCallCount = 0
    var prepareSessionCallCount = 0
    var makeSessionCallCount = 0
    var lastRequest: DictationTakeRequest?
    var lastPreparation: DictationPreparation?
    var lastServerCredentials: ServerCredentials?
    var lastServerConnection: ServerConnection?

    var prewarmHandler: (@MainActor (DictationTakeRequest) async throws -> Void)?
    var prepareSessionHandler: (@MainActor (DictationTakeRequest) async throws -> DictationPreparation)?
    var makeSessionHandler: (@MainActor (DictationTakeRequest, DictationPreparation) throws -> any DictationEngineSession)?

    init(
        id: DictationEngineID,
        engine: VoiceInputManager.TranscriptionEngine,
        capabilities: DictationEngineCapabilities? = nil
    ) {
        self.id = id
        self.engine = engine
        self.capabilities = capabilities ?? DictationEngineCapabilities(
            onDevice: !engine.isRemote,
            pausePass: engine == .cohere,
            finalPass: engine == .cohere || engine == .serverDictation,
            wordTiming: engine == .cohere,
            vocabulary: true,
            lateVocabulary: engine == .cohere
        )
    }

    func bindServerContext(credentials: ServerCredentials?, connection: ServerConnection?) {
        lastServerCredentials = credentials
        lastServerConnection = connection
    }

    func invalidateCache() {
        invalidateCacheCallCount += 1
    }

    func cancelPreparation() {
        cancelPreparationCallCount += 1
    }

    func unload() async {
        unloadCallCount += 1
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
    /// Default fails so existing Bluetooth-loss tests still abandon the take.
    var rebuildAudioCaptureError: Error? = VoiceInputError.audioCaptureUnavailable
    var rebuildAudioCaptureHandler: (@MainActor () async -> Void)?
    /// Custom stop handler. When set, called instead of default immediate finish.
    var startHandler: (@MainActor () async -> Void)?
    var stopHandler: (@MainActor () async -> Void)?
    /// Custom cancel handler. When set, awaited after the first cancel claims the session.
    var cancelHandler: (@MainActor () async -> Void)?
    private var didCancel = false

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
        await startHandler?()
        if let startError {
            throw startError
        }
        return startTimings
    }

    func rebuildCapture() async throws {
        rebuildAudioCaptureCallCount += 1
        await rebuildAudioCaptureHandler?()
        if let rebuildAudioCaptureError {
            throw rebuildAudioCaptureError
        }
    }

    func stop() async {
        stopCallCount += 1
        if let stopHandler {
            await stopHandler()
        } else {
            eventContinuation.finish()
            audioLevelContinuation.finish()
        }
    }

    func cancel() async {
        // Match production sessions: a second cancel is a no-op once stopped,
        // including while the first cancel is still suspended.
        guard !didCancel else { return }
        didCancel = true
        cancelCallCount += 1
        if let cancelHandler {
            await cancelHandler()
        }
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

    func yieldSpectrum(_ frame: DictationLevelFrame) {
        audioLevelContinuation.yield(frame)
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

@MainActor
final class MockVoicePlaybackInterrupter: VoicePlaybackCaptureCoordinating {
    var hasActivePlayback = false
    var isPlaybackActiveForCapture = false
    var stopCallCount = 0
    var beginCaptureInterruptionCallCount = 0
    var endCaptureInterruptionCallCount = 0
    var onStop: (() -> Void)?

    func beginCaptureInterruption() {
        beginCaptureInterruptionCallCount += 1
    }

    func endCaptureInterruption() {
        endCaptureInterruptionCallCount += 1
    }

    func stop() {
        stopCallCount += 1
        hasActivePlayback = false
        onStop?()
    }
}

struct ClosureOfflineFallback: DictationVocabularyOfflineFallback {
    private let handler: @Sendable (DictationKeptAudio, Locale, DictationVocabulary) async throws -> String

    init(
        _ handler: @escaping @Sendable (DictationKeptAudio, Locale, DictationVocabulary) async throws -> String
    ) {
        self.handler = handler
    }

    func transcribe(_ kept: DictationKeptAudio, locale: Locale) async throws -> String {
        try await handler(kept, locale, DictationVocabulary())
    }

    func transcribe(
        _ kept: DictationKeptAudio,
        locale: Locale,
        vocabulary: DictationVocabulary
    ) async throws -> String {
        try await handler(kept, locale, vocabulary)
    }
}

struct TestVoiceError: Error, LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}
