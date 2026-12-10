import Accelerate
@preconcurrency import AVFoundation
import Foundation
import os
import OSLog
import Speech
import Synchronization
import UIKit

private let cohereVoiceLogger = Logger(
    subsystem: AppIdentifiers.subsystem,
    category: "CohereVoice"
)

/// Thread-safe 16 kHz mono Float32 take buffer shared between the real-time audio
/// tap (nonisolated) and `CohereSession.stop()` on MainActor.
final class CohereTakeSampleBuffer: Sendable {
    /// Safety cap: 30 minutes at 16 kHz mono Float32 (~115 MB).
    static let maxSampleCount = 16_000 * 60 * 30

    private let samples = Mutex<[Float]>([])

    var count: Int {
        samples.withLock { $0.count }
    }

    /// Appends samples from a Float32 buffer pointer. Returns false if the safety cap was exceeded.
    @discardableResult
    func append(_ buffer: UnsafeBufferPointer<Float>) -> Bool {
        guard !buffer.isEmpty else { return true }
        return samples.withLock { storage in
            let remaining = Self.maxSampleCount - storage.count
            guard remaining > 0 else { return false }
            let countToCopy = min(remaining, buffer.count)
            storage.append(contentsOf: buffer.prefix(countToCopy))
            return countToCopy == buffer.count
        }
    }

    @discardableResult
    func append(_ newSamples: [Float]) -> Bool {
        newSamples.withUnsafeBufferPointer { append($0) }
    }

    func snapshot() -> [Float] {
        samples.withLock { $0 }
    }

    func removeAll() {
        samples.withLock { $0.removeAll(keepingCapacity: false) }
    }
}

/// Audio capture handle owned by `CohereSession` (live AVAudioEngine in production, fake in tests).
protocol CohereAudioCapturing: AnyObject {
    var audioLevels: AsyncStream<VoiceSpectrumFrame> { get }
    var isRunning: Bool { get }
    func stop(flush: Bool)
}

/// Offline Apple Speech fallback closure: receives kept 16 kHz mono Float32 PCM samples.
typealias CohereAppleOfflineFallback = @Sendable (
    _ samples: [Float],
    _ locale: Locale,
    _ contextualStrings: [String]
) async throws -> String

/// On-device Cohere dictation provider with model residency management.
///
/// Loads weights at `prewarm` (or on demand at `prepareSession`), enforces the
/// 1.5x peak memory headroom gate, and unloads weights on memory warning,
/// app background, model deletion, or 2 minutes of idle time.
@MainActor
final class CohereVoiceProvider: VoiceTranscriptionProvider {
    nonisolated let id: VoiceProviderID = .cohere
    nonisolated let engine: VoiceInputManager.TranscriptionEngine = .cohere

    static let defaultIdleUnloadTimeout: Duration = .seconds(120)

    static let shared = CohereVoiceProvider()

    private let modelStore: CohereModelStore
    private let factory: CohereEngineFactory
    private let availableMemoryBytes: @Sendable () -> Int
    private let thermalState: @Sendable () -> ProcessInfo.ThermalState
    private let isAppActive: @MainActor () -> Bool
    private let waitUntilAppActive: @MainActor () async -> Void
    private let appleOfflineFallback: CohereAppleOfflineFallback
    private let idleUnloadTimeout: Duration
    private let captureFactory: (CohereTakeSampleBuffer, AsyncThrowingStream<VoiceSessionEvent, Error>.Continuation) throws -> any CohereAudioCapturing

    private var loadedEngine: (any CohereTranscribing)?
    private var loadedModelDirectory: URL?
    private var loadTask: Task<any CohereTranscribing, Error>?
    private var loadGeneration = 0
    private var idleUnloadTask: Task<Void, Never>?
    private var activeSessionCount = 0

    init(
        modelStore: CohereModelStore = .shared,
        factory: CohereEngineFactory = .live,
        availableMemoryBytes: @escaping @Sendable () -> Int = { Int(clamping: os_proc_available_memory()) },
        thermalState: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
        isAppActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active },
        waitUntilAppActive: @escaping @MainActor () async -> Void = { await CohereAppActivityWaiter.waitUntilActive() },
        appleOfflineFallback: @escaping CohereAppleOfflineFallback = { samples, locale, hints in
            try await AppleOfflineSpeechTranscriber.transcribe(
                samples: samples,
                locale: locale,
                contextualStrings: hints
            )
        },
        idleUnloadTimeout: Duration = CohereVoiceProvider.defaultIdleUnloadTimeout,
        captureFactory: @escaping (CohereTakeSampleBuffer, AsyncThrowingStream<VoiceSessionEvent, Error>.Continuation) throws -> any CohereAudioCapturing = { buffer, events in
            try CohereAudioEngineHelper.startEngine(sampleBuffer: buffer, events: events)
        }
    ) {
        self.modelStore = modelStore
        self.factory = factory
        self.availableMemoryBytes = availableMemoryBytes
        self.thermalState = thermalState
        self.isAppActive = isAppActive
        self.waitUntilAppActive = waitUntilAppActive
        self.appleOfflineFallback = appleOfflineFallback
        self.idleUnloadTimeout = idleUnloadTimeout
        self.captureFactory = captureFactory

        modelStore.onWillDeleteModel = { [weak self] in
            self?.unloadEngine(reason: "model_deleted")
        }
    }

    var isEngineLoaded: Bool {
        loadedEngine != nil
    }

    // MARK: - VoiceTranscriptionProvider

    func invalidateCache() {
        unloadEngine(reason: "cache_invalidated")
    }

    func cancelPreparation() {
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
    }

    func prewarm(context: VoiceProviderContext) async throws {
        _ = try await prepareSession(context: context)
    }

    func prepareSession(context: VoiceProviderContext) async throws -> VoiceProviderPreparation {
        guard let modelDir = modelStore.readyModelDirectory else {
            throw CohereEngineError.modelNotReady
        }
        guard CohereModelCatalog.supports(locale: context.locale) else {
            throw VoiceInputError.localeNotSupported(context.locale.identifier(.bcp47))
        }

        let audioFormat = Self.targetAudioFormat
        let telemetry = Self.providerTelemetry(spec: modelStore.spec)

        if loadedEngine != nil, loadedModelDirectory == modelDir {
            scheduleIdleUnloadIfInactive()
            return VoiceProviderPreparation(
                audioFormat: audioFormat,
                transcriptionLocale: context.locale,
                modelPath: .warmCache,
                provider: telemetry
            )
        }

        let path: TelemetryTag.ModelPath = loadTask != nil ? .joinPrewarm : .cold
        _ = try await ensureEngineLoaded(from: modelDir)
        scheduleIdleUnloadIfInactive()

        return VoiceProviderPreparation(
            audioFormat: audioFormat,
            transcriptionLocale: context.locale,
            modelPath: path,
            provider: telemetry
        )
    }

    func makeSession(
        context: VoiceProviderContext,
        preparation: VoiceProviderPreparation
    ) throws -> any VoiceTranscriptionSession {
        activeSessionCount += 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil

        let locale = preparation.transcriptionLocale ?? context.locale
        let language = CohereModelCatalog.cohereLanguageCode(for: locale)

        return CohereSession(
            locale: locale,
            languageCode: language,
            contextualStrings: context.contextualStrings,
            engineProvider: { [weak self] in
                guard let self else { throw CohereEngineError.modelNotReady }
                return try await self.resolveEngineForTranscription()
            },
            thermalState: thermalState,
            isAppActive: isAppActive,
            waitUntilAppActive: waitUntilAppActive,
            appleOfflineFallback: appleOfflineFallback,
            captureFactory: captureFactory,
            onSessionEnded: { [weak self] in
                self?.sessionDidEnd()
            }
        )
    }

    // MARK: - Residency Management

    func handleMemoryWarning() {
        unloadEngine(reason: "memory_warning")
    }

    func handleDidEnterBackground() {
        unloadEngine(reason: "background")
    }

    func unloadEngine(reason: String) {
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        idleUnloadTask?.cancel()
        idleUnloadTask = nil

        guard let engine = loadedEngine else { return }
        loadedEngine = nil
        loadedModelDirectory = nil
        cohereVoiceLogger.info("Unloaded Cohere engine (reason: \(reason, privacy: .public))")

        let modelID = modelStore.spec.id
        Task {
            let bytes = await engine.residentBytes
            Telemetry.record(
                AppCohereModel(
                    modelBytes: bytes > 0 ? bytes : nil,
                    sttModel: modelID,
                    phase: .unload,
                    status: .ok
                )
            )
        }
    }

    private func resolveEngineForTranscription() async throws -> any CohereTranscribing {
        if let loadedEngine {
            return loadedEngine
        }
        guard let modelDir = modelStore.readyModelDirectory else {
            throw CohereEngineError.modelNotReady
        }
        return try await ensureEngineLoaded(from: modelDir)
    }

    private func ensureEngineLoaded(from modelDirectory: URL) async throws -> any CohereTranscribing {
        if let loadedEngine, loadedModelDirectory == modelDirectory {
            return loadedEngine
        }

        if let existing = loadTask {
            return try await existing.value
        }

        let required = CohereModelCatalog.requiredAvailableMemoryBytes(for: modelStore.spec)
        let available = availableMemoryBytes()
        guard available >= required else {
            Telemetry.record(
                AppCohereModel(
                    sttModel: modelStore.spec.id,
                    phase: .load,
                    status: .error,
                    errorKind: .insufficientMemory
                )
            )
            throw CohereEngineError.insufficientMemory(
                availableBytes: available,
                requiredBytes: required
            )
        }

        loadGeneration &+= 1
        let generation = loadGeneration
        let loadClosure = factory.load
        let loadStart = ContinuousClock.now
        let modelID = modelStore.spec.id

        let task = Task<any CohereTranscribing, Error> {
            try await loadClosure(modelDirectory)
        }
        loadTask = task

        do {
            let loaded = try await task.value
            try Task.checkCancellation()
            guard loadGeneration == generation else {
                throw CancellationError()
            }
            loadedEngine = loaded
            loadedModelDirectory = modelDirectory
            loadTask = nil
            let resident = await loaded.residentBytes
            Telemetry.record(
                AppCohereModel(
                    durationMs: Double(max(0, loadStart.elapsedMs())),
                    modelBytes: resident > 0 ? resident : nil,
                    sttModel: modelID,
                    phase: .load,
                    status: .ok
                )
            )
            return loaded
        } catch is CancellationError {
            if loadGeneration == generation {
                loadTask = nil
            }
            Telemetry.record(
                AppCohereModel(
                    durationMs: Double(max(0, loadStart.elapsedMs())),
                    sttModel: modelID,
                    phase: .load,
                    status: .cancelled
                )
            )
            throw CancellationError()
        } catch {
            if loadGeneration == generation {
                loadTask = nil
            }
            Telemetry.record(
                AppCohereModel(
                    durationMs: Double(max(0, loadStart.elapsedMs())),
                    sttModel: modelID,
                    phase: .load,
                    status: .error,
                    errorKind: TelemetryErrorKind.classify(error)
                )
            )
            throw error
        }
    }

    private func sessionDidEnd() {
        activeSessionCount = max(0, activeSessionCount - 1)
        scheduleIdleUnloadIfInactive()
    }

    private func scheduleIdleUnloadIfInactive() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        guard activeSessionCount == 0, loadedEngine != nil else { return }
        let timeout = idleUnloadTimeout
        idleUnloadTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            guard let self, self.activeSessionCount == 0 else { return }
            self.unloadEngine(reason: "idle_timeout")
        }
    }

    private static var targetAudioFormat: AVAudioFormat? {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )
    }

    private static func providerTelemetry(spec: CohereModelSpec) -> VoiceProviderTelemetry {
        VoiceProviderTelemetry(
            sttProvider: "cohere_on_device",
            sttProviderKind: .onDevice,
            sttBackend: "cohere_metal",
            sttModel: spec.id
        )
    }
}

// MARK: - CohereSession

/// Batch-at-stop recording session for Cohere on-device dictation (v1).
///
/// Captures microphone audio converted to 16 kHz mono Float32 into a take buffer,
/// streams live spectrum levels (no partial text), and transcribes on `stop()`
/// with `mode: "clean"`. Any failure, thermal throttling (`.serious`+), or engine
/// unavailability falls back to Apple's offline `SpeechAnalyzer` over the kept PCM
/// so the take is never lost. If the app is backgrounded at stop, waits for
/// `didBecomeActive` before running GPU work.
@MainActor
final class CohereSession: VoiceTranscriptionSession {
    let events: AsyncThrowingStream<VoiceSessionEvent, Error>
    let audioLevels: AsyncStream<VoiceSpectrumFrame>

    private let locale: Locale
    private let languageCode: String?
    private let contextualStrings: [String]
    private let engineProvider: @MainActor () async throws -> any CohereTranscribing
    private let thermalState: @Sendable () -> ProcessInfo.ThermalState
    private let isAppActive: @MainActor () -> Bool
    private let waitUntilAppActive: @MainActor () async -> Void
    private let appleOfflineFallback: CohereAppleOfflineFallback
    private let captureFactory: (CohereTakeSampleBuffer, AsyncThrowingStream<VoiceSessionEvent, Error>.Continuation) throws -> any CohereAudioCapturing
    private let onSessionEnded: @MainActor () -> Void

    private let sampleBuffer = CohereTakeSampleBuffer()
    private let eventContinuation: AsyncThrowingStream<VoiceSessionEvent, Error>.Continuation
    private let audioLevelContinuation: AsyncStream<VoiceSpectrumFrame>.Continuation

    private var audioCapture: (any CohereAudioCapturing)?
    private var audioLevelTask: Task<Void, Never>?
    private var hasCapturedAudio = false
    private var stopped = false
    private var endedNotified = false

    #if os(iOS)
    private var routeChangeObserver: NSObjectProtocol?
    private var routeChangeObserverCenter: NotificationCenter?
    private var routeChangeCount = 0
    #endif

    init(
        locale: Locale,
        languageCode: String?,
        contextualStrings: [String],
        engineProvider: @escaping @MainActor () async throws -> any CohereTranscribing,
        thermalState: @escaping @Sendable () -> ProcessInfo.ThermalState,
        isAppActive: @escaping @MainActor () -> Bool,
        waitUntilAppActive: @escaping @MainActor () async -> Void,
        appleOfflineFallback: @escaping CohereAppleOfflineFallback,
        captureFactory: @escaping (CohereTakeSampleBuffer, AsyncThrowingStream<VoiceSessionEvent, Error>.Continuation) throws -> any CohereAudioCapturing,
        onSessionEnded: @escaping @MainActor () -> Void
    ) {
        self.locale = locale
        self.languageCode = languageCode
        self.contextualStrings = contextualStrings
        self.engineProvider = engineProvider
        self.thermalState = thermalState
        self.isAppActive = isAppActive
        self.waitUntilAppActive = waitUntilAppActive
        self.appleOfflineFallback = appleOfflineFallback
        self.captureFactory = captureFactory
        self.onSessionEnded = onSessionEnded

        let (events, eventContinuation) = AsyncThrowingStream.makeStream(of: VoiceSessionEvent.self)
        self.events = events
        self.eventContinuation = eventContinuation

        let (audioLevels, audioLevelContinuation) = AsyncStream.makeStream(of: VoiceSpectrumFrame.self)
        self.audioLevels = audioLevels
        self.audioLevelContinuation = audioLevelContinuation
    }

    func start() async throws -> VoiceSessionStartTimings {
        let captureTimings = try await startAudioCapture(waitForPreferredRoute: true)
        return VoiceSessionStartTimings(
            analyzerStartMs: 0,
            audioStartMs: captureTimings.audioStartMs,
            routeSettleMs: captureTimings.routeSettleMs,
            retryMs: captureTimings.retryMs,
            engineStartMs: captureTimings.engineStartMs,
            firstAudioWaitMs: captureTimings.firstAudioWaitMs
        )
    }

    func rebuildAudioCapture() async throws {
        guard !stopped else {
            throw VoiceInputError.audioCaptureUnavailable
        }
        stopCapture(flush: false)
        _ = try await startAudioCapture(waitForPreferredRoute: false)
    }

    func stop() async {
        guard !stopped else { return }
        stopped = true
        defer { finishAndNotifyEnded() }

        stopCapture(flush: true)

        let samples = sampleBuffer.snapshot()
        sampleBuffer.removeAll()

        guard !samples.isEmpty else {
            eventContinuation.finish()
            return
        }

        // Thermal serious/critical at stop -> Apple offline fallback (no GPU burst).
        let currentThermal = thermalState()
        if currentThermal == .serious || currentThermal == .critical {
            cohereVoiceLogger.warning("Cohere thermal gate triggered at stop; falling back to Apple offline")
            await transcribeWithAppleFallback(samples: samples)
            return
        }

        // GPU work is not allowed in background; wait until the app becomes active.
        if !isAppActive() {
            cohereVoiceLogger.info("App inactive at Cohere stop; waiting for didBecomeActive")
            await waitUntilAppActive()
            if Task.isCancelled {
                eventContinuation.finish()
                return
            }
        }

        do {
            let engine = try await engineProvider()
            let transcript = try await engine.transcribe(
                samples: samples,
                language: languageCode,
                mode: "clean"
            )
            let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                eventContinuation.yield(.replaceFinalTranscript(trimmed, snap: true))
            }
            eventContinuation.finish()
        } catch {
            cohereVoiceLogger.error(
                "Cohere transcription failed; falling back to Apple offline: \(error.localizedDescription, privacy: .public)"
            )
            await transcribeWithAppleFallback(samples: samples)
        }
    }

    func cancel() async {
        guard !stopped else { return }
        stopped = true
        stopCapture(flush: false)
        sampleBuffer.removeAll()
        eventContinuation.finish()
        finishAndNotifyEnded()
    }

    private func transcribeWithAppleFallback(samples: [Float]) async {
        do {
            let fallbackText = try await appleOfflineFallback(samples, locale, contextualStrings)
            let trimmed = fallbackText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                eventContinuation.yield(.replaceFinalTranscript(trimmed, snap: true))
            }
            eventContinuation.finish()
        } catch {
            cohereVoiceLogger.error(
                "Apple offline fallback also failed: \(error.localizedDescription, privacy: .public)"
            )
            eventContinuation.finish(throwing: error)
        }
    }

    @discardableResult
    private func startAudioCapture(
        waitForPreferredRoute: Bool
    ) async throws -> DictationAudioEngineHelper.CaptureStartTimings {
        #if os(iOS)
        if waitForPreferredRoute { startCountingRouteChanges() }
        defer { stopCountingRouteChanges() }
        let routeChangesAtStart = routeChangeCount
        let hfpRoute = { [self] in
            DictationAudioEngineHelper.settlingRoute(
                DictationAudioEngineHelper.preferredHFPRoute(),
                routeChangedSinceWaitBegan: routeChangeCount != routeChangesAtStart
            )
        }
        #else
        let hfpRoute = { DictationAudioEngineHelper.PreferredHFPRoute.notPreferred }
        #endif

        return try await DictationAudioEngineHelper.startWithFirstAudio(
            start: {
                self.hasCapturedAudio = false
                let capture = try self.captureFactory(self.sampleBuffer, self.eventContinuation)
                self.audioCapture = capture
                self.audioLevelTask?.cancel()
                self.audioLevelTask = Task { [weak self] in
                    for await level in capture.audioLevels {
                        guard !Task.isCancelled else { return }
                        self?.hasCapturedAudio = true
                        self?.audioLevelContinuation.yield(level)
                    }
                }
            },
            hasAudio: { self.hasCapturedAudio },
            isRunning: { self.audioCapture?.isRunning == true },
            stop: {
                self.stopCapture(flush: false)
            },
            isCancelled: { self.stopped },
            waitForPreferredRoute: waitForPreferredRoute,
            hfpRoute: hfpRoute
        )
    }

    private func stopCapture(flush: Bool) {
        audioLevelTask?.cancel()
        audioLevelTask = nil
        audioCapture?.stop(flush: flush)
        audioCapture = nil
    }

    private func finishAndNotifyEnded() {
        audioLevelTask?.cancel()
        audioLevelTask = nil
        audioLevelContinuation.finish()
        if !endedNotified {
            endedNotified = true
            onSessionEnded()
        }
    }

    #if os(iOS)
    private func startCountingRouteChanges(center: NotificationCenter = .default) {
        guard routeChangeObserver == nil else { return }
        routeChangeObserverCenter = center
        routeChangeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            guard DictationAudioEngineHelper.shouldCountRouteSettleChange(reason: reason) else { return }
            MainActor.assumeIsolated { self?.routeChangeCount += 1 }
        }
    }

    private func stopCountingRouteChanges() {
        guard let observer = routeChangeObserver else { return }
        (routeChangeObserverCenter ?? .default).removeObserver(observer)
        routeChangeObserver = nil
        routeChangeObserverCenter = nil
    }
    #endif
}

// MARK: - App Active Waiter

@MainActor
enum CohereAppActivityWaiter {
    static func waitUntilActive(center: NotificationCenter = .default) async {
        guard UIApplication.shared.applicationState != .active else { return }
        final class TokenBox: @unchecked Sendable {
            var token: NSObjectProtocol?
            var continuation: CheckedContinuation<Void, Never>?
            var resumed = false
        }
        let box = TokenBox()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if UIApplication.shared.applicationState == .active || Task.isCancelled {
                    continuation.resume()
                    return
                }
                box.continuation = continuation
                box.token = center.addObserver(
                    forName: UIApplication.didBecomeActiveNotification,
                    object: nil,
                    queue: .main
                ) { _ in
                    MainActor.assumeIsolated {
                        guard !box.resumed else { return }
                        box.resumed = true
                        if let token = box.token {
                            center.removeObserver(token)
                            box.token = nil
                        }
                        box.continuation?.resume()
                        box.continuation = nil
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in
                guard !box.resumed else { return }
                box.resumed = true
                if let token = box.token {
                    center.removeObserver(token)
                    box.token = nil
                }
                box.continuation?.resume()
                box.continuation = nil
            }
        }
    }
}

// MARK: - Non-actor Audio Engine Capture Helper

/// Starts `AVAudioEngine` and converts microphone tap audio to 16 kHz mono Float32
/// outside any actor context so the real-time audio callback never asserts MainActor.
enum CohereAudioEngineHelper {
    final class RunningCapture: CohereAudioCapturing {
        let engine: AVAudioEngine
        let audioLevels: AsyncStream<VoiceSpectrumFrame>
        private let converter: AVAudioConverter?
        private let targetFormat: AVAudioFormat
        private let sampleBuffer: CohereTakeSampleBuffer
        private let levelContinuation: AsyncStream<VoiceSpectrumFrame>.Continuation
        private var didStop = false

        var isRunning: Bool { engine.isRunning }

        fileprivate init(
            engine: AVAudioEngine,
            audioLevels: AsyncStream<VoiceSpectrumFrame>,
            levelContinuation: AsyncStream<VoiceSpectrumFrame>.Continuation,
            converter: AVAudioConverter?,
            targetFormat: AVAudioFormat,
            sampleBuffer: CohereTakeSampleBuffer
        ) {
            self.engine = engine
            self.audioLevels = audioLevels
            self.levelContinuation = levelContinuation
            self.converter = converter
            self.targetFormat = targetFormat
            self.sampleBuffer = sampleBuffer
        }

        func stop(flush: Bool) {
            guard !didStop else { return }
            didStop = true
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            if flush, let converter {
                CohereAudioEngineHelper.flushConverter(
                    converter,
                    targetFormat: targetFormat,
                    into: sampleBuffer
                )
            }
            levelContinuation.finish()
        }

        deinit {
            if !didStop {
                engine.inputNode.removeTap(onBus: 0)
                engine.stop()
            }
            levelContinuation.finish()
        }
    }

    static func startEngine(
        sampleBuffer: CohereTakeSampleBuffer,
        events: AsyncThrowingStream<VoiceSessionEvent, Error>.Continuation
    ) throws -> RunningCapture {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        try AudioEngineHelper.validateInputFormat(inputFormat)

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) else {
            throw VoiceInputError.internalError("Cannot create 16kHz mono format")
        }

        let converter: AVAudioConverter?
        if inputFormat != targetFormat {
            guard let audioConverter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                throw VoiceInputError.internalError("Cannot create dictation audio converter")
            }
            converter = audioConverter
        } else {
            converter = nil
        }

        let (levelStream, levelContinuation) = AsyncStream.makeStream(of: VoiceSpectrumFrame.self)
        let spectrum = try VoiceSpectrumAnalyzer()

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
            guard buffer.frameLength > 0 else { return }
            let frame = spectrum.analyze(buffer)
            do {
                let outputBuffer: AVAudioPCMBuffer
                if let converter {
                    guard let converted = try AudioEngineHelper.convertCaptureBuffer(
                        buffer,
                        converter: converter,
                        inputFormat: inputFormat,
                        targetFormat: targetFormat,
                        allocateBuffer: { AVAudioPCMBuffer(pcmFormat: $0, frameCapacity: $1) }
                    ) else {
                        return
                    }
                    outputBuffer = converted
                } else {
                    outputBuffer = buffer
                }

                guard outputBuffer.frameLength > 0,
                      let floatData = outputBuffer.floatChannelData?[0] else {
                    return
                }
                let frameLength = Int(outputBuffer.frameLength)
                let slice = UnsafeBufferPointer(start: floatData, count: frameLength)
                guard sampleBuffer.append(slice) else {
                    events.finish(throwing: AudioEngineHelper.captureOverflowError)
                    return
                }

                var rms: Float = 0
                vDSP_rmsqv(floatData, 1, &rms, UInt(frameLength))
                var delivered = frame
                delivered.level = min(1.0, rms * 25.0)
                levelContinuation.yield(delivered)
            } catch {
                events.finish(throwing: error)
            }
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            engine.stop()
            levelContinuation.finish()
            throw error
        }

        return RunningCapture(
            engine: engine,
            audioLevels: levelStream,
            levelContinuation: levelContinuation,
            converter: converter,
            targetFormat: targetFormat,
            sampleBuffer: sampleBuffer
        )
    }

    static func flushConverter(
        _ converter: AVAudioConverter,
        targetFormat: AVAudioFormat,
        into sampleBuffer: CohereTakeSampleBuffer
    ) {
        for _ in 0..<8 {
            guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 4_096) else {
                return
            }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if error != nil || status == .error { return }
            if output.frameLength > 0, let floatData = output.floatChannelData?[0] {
                let slice = UnsafeBufferPointer(start: floatData, count: Int(output.frameLength))
                _ = sampleBuffer.append(slice)
            }
            if status != .haveData { return }
        }
    }
}

// MARK: - Apple Offline SpeechAnalyzer Fallback

/// Runs Apple's on-device `SpeechAnalyzer` offline over kept 16 kHz mono Float32 PCM
/// samples so a Cohere error or thermal fallback never loses the user's take.
enum AppleOfflineSpeechTranscriber {
    private static let chunkSamples = 16_000 // 1 second chunks

    static func transcribe(
        samples: [Float],
        locale: Locale,
        contextualStrings: [String]
    ) async throws -> String {
        guard !samples.isEmpty else { return "" }
        guard let sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) else {
            throw VoiceInputError.internalError("Cannot create 16kHz PCM format for Apple fallback")
        }

        let module = try await makeTranscriberModule(for: locale)
        let analyzer = SpeechAnalyzer(
            modules: [module.speechModule],
            options: AppleOnDeviceSpeechSettings.analyzerOptions
        )
        if !contextualStrings.isEmpty {
            try? await analyzer.setContext(
                OnDeviceDictationAnalysisContext.make(phrases: contextualStrings)
            )
        }

        let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [module.speechModule]
        ) ?? sourceFormat
        let converter: AVAudioConverter? = targetFormat != sourceFormat
            ? AVAudioConverter(from: sourceFormat, to: targetFormat)
            : nil

        let (inputStream, inputContinuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        try await analyzer.prepareToAnalyze(in: targetFormat)
        try await analyzer.start(inputSequence: inputStream)

        let resultsTask = Task<String, Error> {
            var segments: [String] = []
            switch module {
            case .dictation(let transcriber):
                for try await result in transcriber.results where result.isFinal {
                    let piece = String(result.text.characters)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !piece.isEmpty { segments.append(piece) }
                }
            case .speech(let transcriber):
                for try await result in transcriber.results where result.isFinal {
                    let piece = String(result.text.characters)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !piece.isEmpty { segments.append(piece) }
                }
            }
            return segments.joined(separator: " ")
        }

        var offset = 0
        while offset < samples.count {
            let count = min(chunkSamples, samples.count - offset)
            guard let pcm = AVAudioPCMBuffer(
                pcmFormat: sourceFormat,
                frameCapacity: AVAudioFrameCount(count)
            ),
                  let channel = pcm.floatChannelData?[0] else {
                break
            }
            pcm.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return }
                channel.update(from: base.advanced(by: offset), count: count)
            }
            offset += count

            if let converter {
                if let converted = try AudioEngineHelper.convertCaptureBuffer(
                    pcm,
                    converter: converter,
                    inputFormat: sourceFormat,
                    targetFormat: targetFormat,
                    allocateBuffer: { AVAudioPCMBuffer(pcmFormat: $0, frameCapacity: $1) }
                ) {
                    inputContinuation.yield(AnalyzerInput(buffer: converted))
                }
            } else {
                inputContinuation.yield(AnalyzerInput(buffer: pcm))
            }
        }

        if let converter {
            for _ in 0..<8 {
                guard let flushed = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 4_096) else {
                    break
                }
                var error: NSError?
                let status = converter.convert(to: flushed, error: &error) { _, outStatus in
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if error != nil || status == .error { break }
                if flushed.frameLength > 0 {
                    inputContinuation.yield(AnalyzerInput(buffer: flushed))
                }
                if status != .haveData { break }
            }
        }

        inputContinuation.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await resultsTask.value
    }

    private static func makeTranscriberModule(for locale: Locale) async throws -> TranscriberModule {
        if let dictationLocale = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
            return .dictation(
                DictationTranscriber(
                    locale: dictationLocale,
                    preset: AppleOnDeviceSpeechSettings.dictationPreset
                )
            )
        }
        if SpeechTranscriber.isAvailable,
           let speechLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            return .speech(
                SpeechTranscriber(
                    locale: speechLocale,
                    preset: AppleOnDeviceSpeechSettings.speechPreset
                )
            )
        }
        throw VoiceInputError.localeNotSupported(locale.identifier(.bcp47))
    }
}
