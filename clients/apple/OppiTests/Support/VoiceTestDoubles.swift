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
    var lastCaptureMode: AppPreferenceStore.DictationCapture.Mode?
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

    func activateAudioSession(
        inAppPlaybackActive: Bool,
        captureMode: AppPreferenceStore.DictationCapture.Mode
    ) throws {
        activateAudioSessionCallCount += 1
        lastInAppPlaybackActive = inAppPlaybackActive
        lastCaptureMode = captureMode
        prefersNoSystemAlertInterruptions = true
        onActivateAudioSession?()
        if let activateAudioSessionError {
            throw activateAudioSessionError
        }
    }

    func activateBuiltInAudioSession(
        inAppPlaybackActive: Bool,
        captureMode: AppPreferenceStore.DictationCapture.Mode
    ) throws {
        activateBuiltInAudioSessionCallCount += 1
        try activateAudioSession(inAppPlaybackActive: inAppPlaybackActive, captureMode: captureMode)
    }

    func deactivateAudioSession() {
        deactivateAudioSessionCallCount += 1
    }

    func allowSystemAlertInterruptions() {
        prefersNoSystemAlertInterruptions = false
    }

    var allowServerDictationResult = true
    var allowServerDictationRequests: [(recipient: AISharingConsent.Recipient, serverId: String?)] = []

    func allowServerDictation(to recipient: AISharingConsent.Recipient, serverId: String?) async -> Bool {
        allowServerDictationRequests.append((recipient, serverId))
        return allowServerDictationResult
    }
}

@MainActor
final class MockVoiceProvider: VoiceTranscriptionProvider {
    let id: VoiceProviderID
    let engine: VoiceInputManager.TranscriptionEngine

    var invalidateCacheCallCount = 0
    var cancelPreparationCallCount = 0
    var prewarmCallCount = 0
    var prepareSessionCallCount = 0
    var makeSessionCallCount = 0
    var lastContext: VoiceProviderContext?
    var lastPreparation: VoiceProviderPreparation?

    var prewarmHandler: (@MainActor (VoiceProviderContext) async throws -> Void)?
    var prepareSessionHandler: (@MainActor (VoiceProviderContext) async throws -> VoiceProviderPreparation)?
    var makeSessionHandler: (@MainActor (VoiceProviderContext, VoiceProviderPreparation) throws -> any VoiceTranscriptionSession)?

    init(
        id: VoiceProviderID,
        engine: VoiceInputManager.TranscriptionEngine
    ) {
        self.id = id
        self.engine = engine
    }

    func invalidateCache() {
        invalidateCacheCallCount += 1
    }

    func cancelPreparation() {
        cancelPreparationCallCount += 1
    }

    func prewarm(context: VoiceProviderContext) async throws {
        prewarmCallCount += 1
        lastContext = context
        if let prewarmHandler {
            try await prewarmHandler(context)
        }
    }

    func prepareSession(context: VoiceProviderContext) async throws -> VoiceProviderPreparation {
        prepareSessionCallCount += 1
        lastContext = context
        if let prepareSessionHandler {
            let preparation = try await prepareSessionHandler(context)
            lastPreparation = preparation
            return preparation
        }

        let preparation = VoiceProviderPreparation(
            audioFormat: nil,
            modelPath: .cold
        )
        lastPreparation = preparation
        return preparation
    }

    func makeSession(
        context: VoiceProviderContext,
        preparation: VoiceProviderPreparation
    ) throws -> any VoiceTranscriptionSession {
        makeSessionCallCount += 1
        lastContext = context
        lastPreparation = preparation
        if let makeSessionHandler {
            return try makeSessionHandler(context, preparation)
        }
        return MockVoiceSession()
    }
}

@MainActor
final class MockVoiceSession: VoiceTranscriptionSession {
    let events: AsyncThrowingStream<VoiceSessionEvent, Error>
    let audioLevels: AsyncStream<VoiceSpectrumFrame>

    private let eventContinuation: AsyncThrowingStream<VoiceSessionEvent, Error>.Continuation
    private let audioLevelContinuation: AsyncStream<VoiceSpectrumFrame>.Continuation

    var startTimings = VoiceSessionStartTimings(analyzerStartMs: 11, audioStartMs: 22)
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
        let eventPair = AsyncThrowingStream.makeStream(of: VoiceSessionEvent.self, throwing: Error.self)
        events = eventPair.stream
        eventContinuation = eventPair.continuation

        let audioPair = AsyncStream.makeStream(of: VoiceSpectrumFrame.self)
        audioLevels = audioPair.stream
        audioLevelContinuation = audioPair.continuation
    }

    func start() async throws -> VoiceSessionStartTimings {
        startCallCount += 1
        await startHandler?()
        if let startError {
            throw startError
        }
        return startTimings
    }

    func rebuildAudioCapture() async throws {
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

    func yieldEvent(_ event: VoiceSessionEvent) {
        eventContinuation.yield(event)
    }

    func finishEvents(throwing error: Error? = nil) {
        if let error {
            eventContinuation.finish(throwing: error)
        } else {
            eventContinuation.finish()
        }
    }

    func yieldSpectrum(_ frame: VoiceSpectrumFrame) {
        audioLevelContinuation.yield(frame)
    }

    func yieldAudioLevel(_ level: Float) {
        audioLevelContinuation.yield(VoiceSpectrumFrame(level: level))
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

struct TestVoiceError: Error, LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}
