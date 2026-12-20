@preconcurrency import AVFoundation
import CohereKit
import DictationCore
import Foundation
import os
import OSLog
import Speech
import Synchronization
import UIKit
import DictationAudio

private let cohereVoiceLogger = Logger(
    subsystem: AppIdentifiers.subsystem,
    category: "CohereVoice"
)

/// Loaded once for the app, on first use off the main actor (`startLivePipeline`); each take
/// gets its own stream. A missing or unreadable model keeps live decoding through pauses
/// instead of failing.
private let cohereSileroModel: CohereSileroVAD? = {
    do {
        return try CohereSileroVAD()
    } catch {
        cohereVoiceLogger.error(
            "Silero VAD unavailable; live pauses keep decoding: \(error.localizedDescription, privacy: .public)"
        )
        return nil
    }
}()

/// Thread-safe 16 kHz mono Float32 take buffer shared between the real-time audio
/// tap (nonisolated), the live decode loop, and `CohereSession.stop()` on MainActor.
final class CohereTakeSampleBuffer: Sendable {
    /// Safety cap: 30 minutes at 16 kHz mono Float32 (~115 MB).
    static let maxSampleCount = 16_000 * 60 * 30

    private struct Storage {
        var samples: [Float] = []
        var onAppend: (@Sendable ([Float]) -> Void)?
        var reportedFull = false
    }

    private let storage = Mutex<Storage>(Storage())

    var count: Int {
        storage.withLock { $0.samples.count }
    }

    func setOnAppend(_ handler: (@Sendable ([Float]) -> Void)?) {
        storage.withLock { $0.onAppend = handler }
    }

    /// Installs `handler` for later appends and returns the samples kept so far, under one
    /// lock: each sample lands in the returned backlog or in a handler call, never both.
    func setOnAppendTakingBacklog(_ handler: @escaping @Sendable ([Float]) -> Void) -> [Float] {
        storage.withLock { state in
            state.onAppend = handler
            return state.samples
        }
    }

    /// Appends samples from a Float32 buffer pointer. Returns false if the safety cap was exceeded.
    @discardableResult
    func append(_ buffer: UnsafeBufferPointer<Float>) -> Bool {
        guard !buffer.isEmpty else { return true }
        let (acceptedAll, appendedSlice, callback) = storage.withLock { state -> (Bool, [Float]?, (@Sendable ([Float]) -> Void)?) in
            let remaining = Self.maxSampleCount - state.samples.count
            guard remaining > 0 else { return (false, nil, nil) }
            let countToCopy = min(remaining, buffer.count)
            let prefix = buffer.prefix(countToCopy)
            state.samples.append(contentsOf: prefix)
            let copy = state.onAppend != nil ? Array(prefix) : nil
            return (countToCopy == buffer.count, copy, state.onAppend)
        }
        if let callback, let appendedSlice, !appendedSlice.isEmpty {
            callback(appendedSlice)
        }
        return acceptedAll
    }

    /// True once, on the first call after the cap was reached, so a full take is reported once.
    func claimFullReport() -> Bool {
        storage.withLock { state in
            guard !state.reportedFull, state.samples.count >= Self.maxSampleCount else { return false }
            state.reportedFull = true
            return true
        }
    }

    @discardableResult
    func append(_ newSamples: [Float]) -> Bool {
        newSamples.withUnsafeBufferPointer { append($0) }
    }

    func snapshot() -> [Float] {
        storage.withLock { $0.samples }
    }

    /// Copies one sample range for a pause pass, clamped to what the take holds.
    func samples(in range: Range<Int>) -> [Float]? {
        storage.withLock { state in
            let lower = max(0, range.lowerBound)
            let upper = min(state.samples.count, range.upperBound)
            guard upper > lower else { return nil }
            return Array(state.samples[lower ..< upper])
        }
    }

    func removeAll() {
        storage.withLock { state in
            state.samples.removeAll(keepingCapacity: false)
            state.onAppend = nil
        }
    }
}

/// Keeps converted 16 kHz audio in the take buffer. Lost audio (the 30-minute cap, a converter
/// failure) ends the take like Stop over what was kept, and nothing after it is kept; a tail
/// the buffer cannot keep at Stop is dropped without failing the take.
final class CohereTakeSink: DictationPCMSink {
    private let sampleBuffer: CohereTakeSampleBuffer
    private let events: AsyncThrowingStream<DictationEvent, Error>.Continuation
    private let lost = Atomic<Bool>(false)

    init(sampleBuffer: CohereTakeSampleBuffer, events: AsyncThrowingStream<DictationEvent, Error>.Continuation) {
        self.sampleBuffer = sampleBuffer
        self.events = events
    }

    func receive(_ buffer: AVAudioPCMBuffer) throws -> Bool {
        guard !lost.load(ordering: .acquiring), let samples = buffer.floatChannelData?[0] else { return false }
        guard sampleBuffer.append(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))) else {
            // Full: the audio so far stays, and the take ends as Stop would end it.
            if sampleBuffer.claimFullReport() { events.yield(.captureLimitReached) }
            return false
        }
        return true
    }

    func conversionFailed(_ error: Error) {
        // A gap in the take buffer would garble the batch pass: keep only what came before it.
        guard !lost.exchange(true, ordering: .acquiringAndReleasing) else { return }
        events.yield(.engineLost(error))
    }

    func flushFailed(_: Error) {}
}

/// Oppi refinement of `DictationOfflineFallback` that also forwards per-take vocabulary
/// phrases to Apple's offline `SpeechAnalyzer` until YuwpKit adds a `vocabulary` parameter
/// to `DictationOfflineFallback.transcribe`. Any plain `DictationOfflineFallback` still works.
protocol DictationVocabularyOfflineFallback: DictationOfflineFallback {
    func transcribe(
        _ kept: DictationKeptAudio,
        locale: Locale,
        vocabulary: DictationVocabulary
    ) async throws -> String
}

extension DictationOfflineFallback {
    func transcribeWithVocabulary(
        _ kept: DictationKeptAudio,
        locale: Locale,
        vocabulary: DictationVocabulary
    ) async throws -> String {
        if let vocabFallback = self as? any DictationVocabularyOfflineFallback {
            return try await vocabFallback.transcribe(kept, locale: locale, vocabulary: vocabulary)
        }
        return try await transcribe(kept, locale: locale)
    }
}

extension DictationKeptAudio {
    var sampleCount: Int { pcm16.count / 2 }

    /// Encodes mono Float32 samples in [-1, 1] into signed 16-bit little-endian PCM.
    static func fromFloat32(_ samples: [Float], sampleRate: Int = 16_000) -> Self {
        guard !samples.isEmpty else { return Self(pcm16: Data(), sampleRate: sampleRate) }
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { raw in
            guard let dst = raw.bindMemory(to: Int16.self).baseAddress else { return }
            for i in samples.indices {
                let clamped = max(-1.0, min(1.0, samples[i]))
                dst[i] = Int16(clamped * Float(Int16.max)).littleEndian
            }
        }
        return Self(pcm16: data, sampleRate: sampleRate)
    }

    /// Decodes signed 16-bit little-endian PCM into mono Float32 samples in [-1, 1].
    func float32Samples() -> [Float] {
        let count = sampleCount
        guard count > 0 else { return [] }
        var samples = [Float](repeating: 0, count: count)
        pcm16.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            let scale = 1.0 / Float(Int16.max)
            for i in 0 ..< count {
                samples[i] = Float(Int16(littleEndian: src[i])) * scale
            }
        }
        return samples
    }
}

/// On-device Cohere dictation provider with model residency management.
///
/// Loads weights at `prewarm`, or on demand while a take records (the take's mic does
/// not wait for the load), enforces the 1.5x peak memory headroom gate, and unloads
/// weights on memory warning, app background, model deletion, or 2 minutes of idle time.
@MainActor
final class CohereVoiceProvider: DictationEngine, VoiceEnginePreparationControl {
    nonisolated let id: DictationEngineID = .cohere
    nonisolated let capabilities = DictationEngineCapabilities(
        onDevice: true,
        pausePass: true,
        finalPass: true,
        wordTiming: true,
        vocabulary: true,
        lateVocabulary: true
    )
    private(set) var lastPreparedModelPath: TelemetryTag.ModelPath = .cold

    static let defaultIdleUnloadTimeout: Duration = .seconds(120)

    static let shared = CohereVoiceProvider(voiceActivityFactory: { cohereSileroModel?.makeStream() })

    private let modelStore: CohereModelStore
    private let factory: CohereEngineFactory
    private let liveConfig: CohereLiveConfig
    private let availableMemoryBytes: @Sendable () -> Int
    private let thermalState: @Sendable () -> ProcessInfo.ThermalState
    private let isAppActive: @MainActor () -> Bool
    private let waitUntilAppActive: @MainActor () async -> Void
    private let offlineFallback: any DictationOfflineFallback
    private let stopLimits: CohereSession.StopLimits
    private let idleUnloadTimeout: Duration
    private let audioSourceFactory: DictationAudioSourceFactory
    /// Optional override for the device's preferred languages (tests). When nil, each take uses
    /// `DictationTakeRequest.preferredLanguages` (falling back to `Locale.preferredLanguages`).
    private let preferredLanguagesOverride: (@Sendable () -> [String])?
    /// A new pause-scoring stream for each take; nil keeps decoding through pauses (tests, an
    /// unavailable model). The app's shared provider streams the bundled Silero VAD.
    private let voiceActivityFactory: @Sendable () -> (any CohereLiveVoiceActivity)?

    private var loadedEngine: (any CohereTranscribing)?
    private var loadedModelDirectory: URL?
    private var loadTask: Task<any CohereTranscribing, Error>?
    private var loadGeneration = 0
    private var idleUnloadTask: Task<Void, Never>?
    private var activeSessionCount = 0
    /// Takes that may hold the engine through their live session; told to let go on unload.
    private let liveTakes = NSHashTable<CohereSession>.weakObjects()

    init(
        modelStore: CohereModelStore = .shared,
        factory: CohereEngineFactory = .live,
        liveConfig: CohereLiveConfig = CohereLiveConfig(),
        availableMemoryBytes: @escaping @Sendable () -> Int = { Int(clamping: os_proc_available_memory()) },
        thermalState: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
        isAppActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active },
        waitUntilAppActive: @escaping @MainActor () async -> Void = { await CohereAppActivityWaiter.waitUntilActive() },
        offlineFallback: any DictationOfflineFallback = AppleOfflineSpeechTranscriber.live,
        stopLimits: CohereSession.StopLimits = CohereSession.StopLimits(),
        idleUnloadTimeout: Duration = CohereVoiceProvider.defaultIdleUnloadTimeout,
        audioSourceFactory: @escaping DictationAudioSourceFactory = OppiDictationAudioSession.sourceFactory(
            voiceEngine: .cohere,
            openerFallback: .readyAtMic
        ),
        preferredLanguages: (@Sendable () -> [String])? = nil,
        voiceActivityFactory: @escaping @Sendable () -> (any CohereLiveVoiceActivity)? = { nil }
    ) {
        self.modelStore = modelStore
        self.factory = factory
        self.liveConfig = liveConfig
        self.availableMemoryBytes = availableMemoryBytes
        self.thermalState = thermalState
        self.isAppActive = isAppActive
        self.waitUntilAppActive = waitUntilAppActive
        self.offlineFallback = offlineFallback
        self.stopLimits = stopLimits
        self.idleUnloadTimeout = idleUnloadTimeout
        self.audioSourceFactory = audioSourceFactory
        self.preferredLanguagesOverride = preferredLanguages
        self.voiceActivityFactory = voiceActivityFactory

        modelStore.onWillDeleteModel = { [weak self] in
            self?.unloadEngine(reason: "model_deleted")
        }
    }

    var isEngineLoaded: Bool {
        loadedEngine != nil
    }

    // MARK: - DictationEngine

    func invalidateCache() {
        unloadEngine(reason: "cache_invalidated")
    }

    func cancelPreparation() {
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
    }

    func unload() async {
        unloadEngine(reason: "cache_invalidated")
    }

    func prewarm(_: DictationTakeRequest) async throws {
        DictationMicWatch.shared.begin(.prewarm)
        defer { DictationMicWatch.shared.end(.prewarm) }
        let modelDir = try readyModelDirectory()
        _ = try await ensureEngineLoaded(from: modelDir)
        scheduleIdleUnloadIfInactive()
    }

    /// Returns without loading: the take starts its mic at once, and its live pipeline loads
    /// (or joins the load of) the model while the take buffer keeps the audio.
    func prepare(_: DictationTakeRequest) async throws -> DictationPreparation {
        let modelDir = try readyModelDirectory()
        let path: TelemetryTag.ModelPath = if loadedEngine != nil, loadedModelDirectory == modelDir {
            .warmCache
        } else if loadTask != nil {
            .joinPrewarm
        } else {
            .cold
        }
        lastPreparedModelPath = path
        return DictationPreparation(
            transcriptionLocale: nil,
            info: DictationEngineInfo(backend: "cohere_metal", model: modelStore.spec.id)
        )
    }

    private func readyModelDirectory() throws -> URL {
        guard let modelDir = modelStore.readyModelDirectory else {
            throw CohereEngineError.modelNotReady
        }
        return modelDir
    }

    nonisolated func makeSession(
        _ request: DictationTakeRequest,
        preparation _: DictationPreparation,
        clock _: any DictationClock
    ) throws -> any DictationEngineSession {
        MainActor.assumeIsolated { () -> CohereSession in
            activeSessionCount += 1
            idleUnloadTask?.cancel()
            idleUnloadTask = nil
            // The weights drop from GPU memory after a few idle seconds: bring them back while the
            // mic starts, so the first live step does not wait for them.
            loadedEngine?.refreshResidency()

            let preferred: [String] = if let preferredLanguagesOverride {
                preferredLanguagesOverride()
            } else if !request.preferredLanguages.isEmpty {
                request.preferredLanguages.map(\.minimalIdentifier)
            } else {
                Locale.preferredLanguages
            }

            // Cohere auto-detects the spoken language (`language: nil`), ignoring keyboard
            // and device locale; `request.locale` is kept only for the Apple offline fallback.
            let session = CohereSession(
                locale: request.locale,
                languageSplit: CohereLanguageSplit(preferredLanguages: preferred),
                vocabulary: request.vocabulary,
                lateVocabulary: request.lateVocabulary,
                keepAudio: request.keepAudio,
                liveConfig: liveConfig,
                engineProvider: { [weak self] in
                    guard let self else { throw CohereEngineError.modelNotReady }
                    return try await self.resolveEngineForTranscription()
                },
                thermalState: thermalState,
                isAppActive: isAppActive,
                waitUntilAppActive: waitUntilAppActive,
                offlineFallback: offlineFallback,
                stopLimits: stopLimits,
                audioSourceFactory: audioSourceFactory,
                voiceActivityFactory: voiceActivityFactory,
                onSessionEnded: { [weak self] in
                    self?.sessionDidEnd()
                }
            )
            liveTakes.add(session)
            return session
        }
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

        for take in liveTakes.allObjects {
            take.releaseEngine()
        }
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

        let task = try loadTask ?? startLoad(from: modelDirectory)
        let generation = loadGeneration
        let loaded = try await task.value
        // An unload (memory warning, background, model deletion) or a cancelled preparation
        // while this waited: the provider let go of that engine, so the caller must not keep it.
        guard loadGeneration == generation else {
            throw CancellationError()
        }
        return loaded
    }

    /// Starts a load under the memory gate. The load task itself adopts the engine, so no
    /// caller can keep one the provider dropped: the loader does not stop when cancelled, and
    /// an unload that came meanwhile discards its result.
    private func startLoad(from modelDirectory: URL) throws -> Task<any CohereTranscribing, Error> {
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

        DictationMicWatch.shared.begin(.modelLoad)
        let task = Task<any CohereTranscribing, Error> { @MainActor [weak self] in
            defer { DictationMicWatch.shared.end(.modelLoad) }
            do {
                let loaded = try await loadClosure(modelDirectory)
                guard let self, self.loadGeneration == generation else {
                    throw CancellationError()
                }
                self.loadedEngine = loaded
                self.loadedModelDirectory = modelDirectory
                self.loadTask = nil
                // A take cancelled during the load ended without an idle timer to arm.
                self.scheduleIdleUnloadIfInactive()
                let durationMs = Double(max(0, loadStart.elapsedMs()))
                Task {
                    let resident = await loaded.residentBytes
                    Telemetry.record(
                        AppCohereModel(
                            durationMs: durationMs,
                            modelBytes: resident > 0 ? resident : nil,
                            sttModel: modelID,
                            phase: .load,
                            status: .ok
                        )
                    )
                }
                return loaded
            } catch {
                if let self, self.loadGeneration == generation {
                    self.loadTask = nil
                }
                let cancelled = error is CancellationError
                Telemetry.record(
                    AppCohereModel(
                        durationMs: Double(max(0, loadStart.elapsedMs())),
                        sttModel: modelID,
                        phase: .load,
                        status: cancelled ? .cancelled : .error,
                        errorKind: cancelled ? nil : TelemetryErrorKind.classify(error)
                    )
                )
                throw error
            }
        }
        loadTask = task
        return task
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
}

// MARK: - CohereSession

/// The highest thermal state and process memory footprint one take reached: sampled at
/// start, per live step and at stop, plus the process's lifetime footprint peak at start
/// and stop, which catches a peak between samples (the batch pass, a step's GPU work).
final class CohereTakeHealth: Sendable {
    private struct Peaks {
        var thermal = 0
        var sampledMB: Int?
        var lifetimePeakAtStartMB: Int?
        var lifetimePeakAtStopMB: Int?
    }

    private let peaks = Mutex(Peaks())
    private let readFootprint: @Sendable () -> AppDiagnosticsService.Footprint?

    init(readFootprint: @escaping @Sendable () -> AppDiagnosticsService.Footprint? = AppDiagnosticsService.footprint) {
        self.readFootprint = readFootprint
    }

    /// Starts the take: a sample plus the lifetime peak so far.
    func start(thermal: ProcessInfo.ThermalState) {
        let footprint = record(thermal: thermal)
        peaks.withLock { $0.lifetimePeakAtStartMB = footprint?.lifetimePeakMB }
    }

    /// Records `thermal` and the current phys_footprint (one `task_info` call).
    func sample(thermal: ProcessInfo.ThermalState) {
        record(thermal: thermal)
    }

    /// Ends the take: a sample plus the lifetime peak now.
    func finish(thermal: ProcessInfo.ThermalState) {
        let footprint = record(thermal: thermal)
        peaks.withLock { $0.lifetimePeakAtStopMB = footprint?.lifetimePeakMB }
    }

    var thermalMax: Int { peaks.withLock(\.thermal) }

    /// The process's lifetime peak at stop when it rose during the take (the take set it),
    /// otherwise the highest sampled footprint.
    var memoryPeakMB: Int? {
        peaks.withLock { peaks in
            if let start = peaks.lifetimePeakAtStartMB, let stop = peaks.lifetimePeakAtStopMB, stop > start {
                return max(stop, peaks.sampledMB ?? 0)
            }
            return peaks.sampledMB
        }
    }

    @discardableResult
    private func record(thermal: ProcessInfo.ThermalState) -> AppDiagnosticsService.Footprint? {
        let thermalValue = DeviceResourceSampler.thermalStateValue(thermal)
        let footprint = readFootprint()
        peaks.withLock { peaks in
            peaks.thermal = max(peaks.thermal, thermalValue)
            if let current = footprint?.currentMB {
                peaks.sampledMB = max(peaks.sampledMB ?? 0, current)
            }
        }
        return footprint
    }
}

/// Live + batch-at-stop recording session for Cohere on-device dictation.
///
/// Captures microphone audio converted to 16 kHz mono Float32 into a take buffer,
/// feeds chunks to `CohereLiveSession` on the engine's serial executor (160 ms
/// steps) publishing committed + active splits via `.replaceFinalTranscript`, and
/// runs the full-take batch pass on `stop()` using the exact same transcript mode
/// (`"clean"`) so the composer's final-pass diff animates any word revisions.
///
/// The mic starts without waiting for the model: the take buffer keeps every sample while
/// the engine loads, and live text catches up from that backlog once it is ready.
///
/// Live text runs only with the model's word timer. Every step reads the thermal state:
/// at `.serious` or `.critical`, live decoding stops for the rest of the take (the text
/// shown stays) and the batch pass makes the text at stop. When the provider unloads the
/// model mid-take, live ends and stop reloads it under the memory gate. A take that is
/// still `.critical` at stop, or whose engine failed or missed the memory gate, keeps its
/// live text and sends the kept PCM to Apple's offline `SpeechAnalyzer`, so a take is
/// never lost. A batch pass that fails while the app is inactive runs again once the app is
/// active, before Apple's pass.
@MainActor
final class CohereSession: DictationEngineSession {
    /// Shared transcript mode for both live steps and the stop-time final pass.
    static let transcriptMode = "clean"

    let events: AsyncThrowingStream<DictationEvent, Error>
    let levels: AsyncStream<DictationLevelFrame>
    private(set) var metrics: DictationEngineMetrics?
    private(set) var cohereMetrics: CohereTakeMetrics?
    private(set) var keptAudio: DictationKeptAudio?
    /// The final pass returns text only, and live word times describe the live text it rewrites.
    var finalWords: [DictationWord]? { nil }

    private let locale: Locale
    private let languageSplit: CohereLanguageSplit
    /// Dictionary phrases for the final pass's bias and Apple's offline pass: `request.vocabulary`,
    /// replaced if `request.lateVocabulary` delivers a fresher selection before stop.
    private var currentVocabulary: DictationVocabulary
    private var lateVocabularyTask: Task<Void, Never>?
    private let keepAudio: Bool
    private let liveConfig: CohereLiveConfig
    private let engineProvider: @MainActor () async throws -> any CohereTranscribing
    private let thermalState: @Sendable () -> ProcessInfo.ThermalState
    private let isAppActive: @MainActor () -> Bool
    private let waitUntilAppActive: @MainActor () async -> Void
    private let offlineFallback: any DictationOfflineFallback
    private let voiceActivityFactory: @Sendable () -> (any CohereLiveVoiceActivity)?
    private let onSessionEnded: @MainActor () -> Void

    private let sampleBuffer = CohereTakeSampleBuffer()
    private let eventContinuation: AsyncThrowingStream<DictationEvent, Error>.Continuation
    private let audioSource: any DictationAudioSource

    private var liveSession: CohereLiveSession?
    private var liveLoopTask: Task<Void, Never>?
    private var liveWakeupContinuation: AsyncStream<Void>.Continuation?
    /// Loads the engine and starts live text once capture is ready.
    private var livePipelineStartTask: Task<Void, Never>?
    private var recordingStartedAt: ContinuousClock.Instant?
    /// Take sample where capture went ready and the app's ready haptic plays.
    private var readySample: Int?
    /// Audio recorded before live text started (the model was loading), in ms.
    private var liveCatchupMs: Double?
    /// Snapshot captured when `liveLoopTask` exits, so `stop()` keeps live telemetry
    /// even if `releaseEngine()` dropped `liveSession` mid-take.
    private var lastLiveMetrics: CohereLiveMetrics?
    /// Why live text ended before stop, if it did.
    private enum LiveEnd {
        /// Heat reached `.serious` or `.critical`; the batch pass makes the text.
        case thermal
        /// The engine failed or could not load; Apple makes the text.
        case engineError
        /// The engine missed the memory gate; Apple makes the text.
        case memory
        /// The provider unloaded the model, or a step failed after the app went inactive;
        /// the batch pass makes the text.
        case paused
    }

    private var liveEnd: LiveEnd?
    private let takeHealth = CohereTakeHealth()
    private var hasEmittedLiveTranscript = false
    private var lastEmittedLiveText = ""
    private var lastEmittedCommittedText = ""
    private var lastEmittedActiveText = ""
    /// The text the live session would settle at stop. It leaves out a tail kept only on
    /// screen (a preview a silent window dropped), so a final pass that hears nothing does
    /// not make that preview the take's text.
    private var lastSettledLiveText = ""
    /// The text the take ended with, once stop delivered it.
    private var finalText: String?
    private var stopped = false
    private var endedNotified = false

    private(set) var finalPassReport = DictationFinalPassReport()

    /// How long Stop waits on what a dead engine or a suspended app could hold forever.
    struct StopLimits {
        /// For the app to become active before the GPU batch pass; then Apple's pass runs.
        var appActive: Duration = .seconds(30)
        /// Least time a batch or offline pass gets; a long take gets its own length.
        var minimumPass: Duration = AppleOfflineSpeechTranscriber.minimumPassLimit
    }

    private let stopLimits: StopLimits

    init(
        locale: Locale,
        languageSplit: CohereLanguageSplit,
        vocabulary: DictationVocabulary = DictationVocabulary(),
        lateVocabulary: AsyncStream<DictationVocabulary>? = nil,
        keepAudio: Bool = false,
        liveConfig: CohereLiveConfig = CohereLiveConfig(),
        engineProvider: @escaping @MainActor () async throws -> any CohereTranscribing,
        thermalState: @escaping @Sendable () -> ProcessInfo.ThermalState,
        isAppActive: @escaping @MainActor () -> Bool,
        waitUntilAppActive: @escaping @MainActor () async -> Void,
        offlineFallback: any DictationOfflineFallback,
        stopLimits: StopLimits,
        audioSourceFactory: @escaping DictationAudioSourceFactory,
        voiceActivityFactory: @escaping @Sendable () -> (any CohereLiveVoiceActivity)? = { nil },
        onSessionEnded: @escaping @MainActor () -> Void
    ) {
        self.locale = locale
        self.languageSplit = languageSplit
        self.currentVocabulary = vocabulary
        self.keepAudio = keepAudio
        self.liveConfig = liveConfig
        self.engineProvider = engineProvider
        self.thermalState = thermalState
        self.isAppActive = isAppActive
        self.waitUntilAppActive = waitUntilAppActive
        self.offlineFallback = offlineFallback
        self.stopLimits = stopLimits
        self.voiceActivityFactory = voiceActivityFactory
        self.onSessionEnded = onSessionEnded

        let (events, eventContinuation) = AsyncThrowingStream.makeStream(of: DictationEvent.self)
        self.events = events
        self.eventContinuation = eventContinuation

        let audioSource = audioSourceFactory()
        self.audioSource = audioSource
        self.levels = audioSource.levels

        if let lateVocabulary {
            lateVocabularyTask = Task { @MainActor [weak self] in
                for await updated in lateVocabulary {
                    guard let self else { break }
                    self.currentVocabulary = updated
                }
            }
        }
    }

    func start() async throws -> DictationStartTimings {
        takeHealth.start(thermal: thermalState())
        let captureTimings = try await startAudioCapture(waitForPreferredRoute: true)
        recordingStartedAt = ContinuousClock.now
        // The app plays its ready haptic as this returns.
        readySample = audioSource.hearsReadyHaptic ? sampleBuffer.count : nil
        // Live text starts only now, so its setup never holds the main actor while capture
        // waits for first audio. The take buffer already keeps every sample: the live session
        // takes what came before it as backlog, with the ready mark, as after a cold load.
        livePipelineStartTask = Task { [weak self] in
            await self?.startLivePipeline()
        }
        return DictationStartTimings(
            analyzerStartMs: 0,
            audioStartMs: captureTimings.audioStartMs,
            routeSettleMs: captureTimings.routeSettleMs,
            retryMs: captureTimings.retryMs,
            engineStartMs: captureTimings.engineStartMs,
            firstAudioWaitMs: captureTimings.firstAudioWaitMs
        )
    }

    func rebuildCapture() async throws {
        guard !stopped else {
            throw VoiceInputError.audioCaptureUnavailable
        }
        // The old engine's converter tail is audio the take heard: keep it ahead of the new engine's.
        do {
            try await audioSource.rebuild()
        } catch {
            throw VoiceInputError.surfacing(error)
        }
    }

    func stop() async {
        guard !stopped else { return }
        stopped = true
        defer { finishAndNotifyEnded() }

        await audioSource.stop(flush: true)
        await stopLiveLoop()

        let currentThermal = thermalState()
        takeHealth.sample(thermal: currentThermal)
        let liveSnapshot: CohereLiveMetrics? = if let liveSession {
            await liveSession.metricsSnapshot()
        } else {
            lastLiveMetrics
        }
        // Release the live session (and its hold on the engine) before the batch pass.
        liveSession = nil

        let samples = sampleBuffer.snapshot()
        sampleBuffer.removeAll()
        if keepAudio, !samples.isEmpty {
            keptAudio = DictationKeptAudio.fromFloat32(samples, sampleRate: CohereAudioFrontEnd.sampleRate)
        }

        var finalPass: TelemetryTag.LiveFinalPass?
        var batchRetried: Bool?
        defer {
            takeHealth.finish(thermal: thermalState())
            let liveRetention: DictationLiveRetention? = if hasEmittedLiveTranscript, let finalText {
                DictationFinalPassDiff.liveRetention(committed: lastEmittedCommittedText, final: finalText)
            } else {
                nil
            }
            metrics = DictationEngineMetrics(
                stepP50Ms: liveSnapshot?.stepP50Ms,
                stepP95Ms: liveSnapshot?.stepP95Ms,
                stepP99Ms: liveSnapshot?.stepP99Ms,
                stepMaxMs: liveSnapshot?.stepMaxMs,
                firstCommittedMs: liveSnapshot?.firstCommittedWallMs,
                decodeCount: liveSnapshot?.decodeCount,
                memoryPeakMb: takeHealth.memoryPeakMB.map(Double.init),
                thermalStateMax: takeHealth.thermalMax,
                pausePassCount: liveSnapshot?.pausePassCount ?? 0,
                pausePassFailures: liveSnapshot?.pausePassFailures ?? 0,
                pausePassP50Ms: liveSnapshot?.pausePassP50Ms,
                pausePassP95Ms: liveSnapshot?.pausePassP95Ms,
                pausePassMaxMs: liveSnapshot?.pausePassMaxMs,
                liveRetention: liveRetention
            )
            cohereMetrics = CohereTakeMetrics(
                stepsCoalesced: liveSnapshot?.stepsCoalesced,
                thermalState: DeviceResourceSampler.thermalStateValue(currentThermal),
                thermalFallback: liveEnd == .thermal || currentThermal == .critical,
                liveCatchupMs: liveCatchupMs,
                finalPass: finalPass,
                batchRetried: batchRetried,
                liveRetractedWords: liveSnapshot?.retractedWords,
                speechRatio: liveSnapshot?.speechRatio,
                liveVetoedSteps: liveSnapshot?.vetoedSteps,
                finalSplit: languageSplit.result,
                hasLiveSnapshot: liveSnapshot != nil
            )
            if let liveSnapshot {
                let times = liveSnapshot.pausePassDurationsMs
                    .map { String(Int($0.rounded())) }
                    .joined(separator: ",")
                cohereVoiceLogger.info(
                    "Cohere pause passes: ran=\(liveSnapshot.pausePassCount, privacy: .public) failed=\(liveSnapshot.pausePassFailures, privacy: .public) times_ms=\(times, privacy: .public)"
                )
            }
        }

        guard !samples.isEmpty else {
            eventContinuation.finish()
            return
        }

        // An engine that failed, never loaded or missed the memory gate, or heat still critical
        // at stop: the kept PCM goes to Apple's offline pass and the live text stays if it
        // returns nothing.
        let applePass: TelemetryTag.LiveFinalPass? = switch liveEnd {
        case .engineError: .engineError
        case .memory: .memory
        default: currentThermal == .critical ? .thermalCritical : nil
        }
        if let applePass {
            finalPass = applePass
            // Critical heat sends the take to Apple by design; a lost engine is a failed pass.
            finalPassReport.result = applePass == .thermalCritical ? .finished : .failed
            cohereVoiceLogger.warning(
                "Cohere final pass goes to Apple offline over kept PCM (\(applePass.rawValue, privacy: .public))"
            )
            await transcribeWithAppleFallback(samples: samples)
            return
        }
        finalPass = liveEnd == .thermal ? .thermal : .stop

        // GPU work is not allowed in background; wait until the app becomes active. An app
        // that stays inactive past the limit gets Apple's offline pass instead.
        if !isAppActive() {
            cohereVoiceLogger.info("App inactive at Cohere stop; waiting for didBecomeActive")
            guard await waitForActiveApp() else {
                finalPass = nil
                finalPassReport.result = .timedOut
                await transcribeWithAppleFallback(samples: samples)
                return
            }
            if Task.isCancelled {
                eventContinuation.finish()
                return
            }
        }

        batchRetried = false
        do {
            try await transcribeWithCohere(samples: samples)
        } catch {
            var failure = error
            // The system refuses GPU work while the app is inactive (an interruption or the
            // app switcher can make it so mid-pass): retry Cohere once the app is active.
            if !Self.missedMemoryGate(error), !isAppActive() {
                cohereVoiceLogger.info("Cohere batch pass failed while inactive; retrying once the app is active")
                guard await waitForActiveApp() else {
                    finalPass = .batchError
                    finalPassReport.result = .timedOut
                    await transcribeWithAppleFallback(samples: samples)
                    return
                }
                if Task.isCancelled {
                    eventContinuation.finish()
                    return
                }
                batchRetried = true
                do {
                    try await transcribeWithCohere(samples: samples)
                    return
                } catch {
                    failure = error
                }
            }
            cohereVoiceLogger.error(
                "Cohere transcription failed; falling back to Apple offline: \(failure.localizedDescription, privacy: .public)"
            )
            finalPass = Self.missedMemoryGate(failure) ? .memory : .batchError
            if case .transcriptionTimedOut = failure as? CohereEngineError {
                finalPassReport.result = .timedOut
            } else {
                finalPassReport.result = .failed
            }
            await transcribeWithAppleFallback(samples: samples)
        }
    }

    /// False when the app did not become active within the limit.
    private func waitForActiveApp() async -> Bool {
        await DictationBoundedWait.finishes(within: stopLimits.appActive) { @MainActor [weak self] in
            await self?.waitUntilAppActive()
        }
    }

    /// The Cohere final pass: per language stretch when the take changed language, else one pass.
    /// A dead engine that never answers counts as a failed pass once the take's limit passes.
    private func transcribeWithCohere(samples: [Float]) async throws {
        let limit = AppleOfflineSpeechTranscriber.timeLimit(sampleCount: samples.count, minimum: stopLimits.minimumPass)
        let liveHeardTake = liveEnd == nil && (liveCatchupMs ?? 0) <= liveConfig.windowSec * 1_000
        // The take's phrases (Apple's contextual strings) steer the final pass at the kit's default
        // weight and budget; live windows stay unbiased, and no phrases decodes as before.
        let phrases = currentVocabulary.phrases
        let bias = phrases.isEmpty ? nil : CohereBias(phrases: phrases)
        let transcript = try await DictationBoundedWait.waitAtMost(limit) { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            let engine = try await engineProvider()
            return try await languageSplit.transcribe(
                samples: samples,
                liveHeardTake: liveHeardTake,
                engine: engine,
                mode: Self.transcriptMode,
                bias: bias
            )
        }
        guard let transcript else {
            throw CohereEngineError.transcriptionTimedOut
        }
        if transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalPassReport.fallback = .liveText
        }
        finishWithFinalText(transcript)
    }

    /// Yields the final pass's text, or what live text settled when the pass heard nothing,
    /// and ends the take's events. Settling drops a tail shown only on screen, even to empty.
    private func finishWithFinalText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let delivered = trimmed.isEmpty ? lastSettledLiveText : trimmed
        if !delivered.isEmpty || hasEmittedLiveTranscript {
            eventContinuation.yield(
                .replaceFinalTranscript(
                    delivered,
                    snap: true,
                    committedText: delivered,
                    activeText: ""
                )
            )
        }
        finalText = delivered
        eventContinuation.finish()
    }

    func cancel() async {
        guard !stopped else { return }
        stopped = true
        lateVocabularyTask?.cancel()
        lateVocabularyTask = nil
        keptAudio = nil
        await audioSource.stop(flush: false)
        // A cancel returns at once even while the model loads: the pipeline checks `stopped`
        // once the engine is ready and starts nothing.
        await stopLiveLoop(waitingForPipelineStart: false)
        sampleBuffer.removeAll()
        eventContinuation.finish()
        finishAndNotifyEnded()
    }

    // MARK: - Live Pipeline

    private func startLivePipeline() async {
        guard liveSession == nil, liveEnd == nil, !stopped else { return }
        let engine: any CohereTranscribing
        do {
            engine = try await engineProvider()
        } catch is CancellationError {
            // The provider unloaded the model while it loaded (memory warning, background):
            // as after a mid-take unload, stop reloads it under the memory gate.
            if liveEnd == nil { liveEnd = .paused }
            return
        } catch {
            cohereVoiceLogger.error(
                "Cohere live setup failed; recording PCM for Apple offline fallback: \(error.localizedDescription, privacy: .public)"
            )
            liveEnd = Self.missedMemoryGate(error) ? .memory : .engineError
            return
        }
        guard liveEnd == nil, !stopped else { return }
        // Without the word timer, live commits could not be placed and would repeat or drop
        // words at the window cap: the take runs batch-only.
        guard let wordTimer = engine.liveWordTimer else {
            cohereVoiceLogger.info("Cohere model has no word timer; this take runs the batch pass only")
            return
        }

        // The first take loads the voice-activity model: off the main actor.
        let voiceActivityFactory = voiceActivityFactory
        let voiceActivity = await Task.detached(priority: .userInitiated) { voiceActivityFactory() }.value
        guard liveEnd == nil, !stopped else { return }

        let buffer = sampleBuffer
        let live = CohereLiveSession(
            engine: engine,
            config: liveConfig,
            language: nil,
            mode: Self.transcriptMode,
            suppressedScripts: CohereSuppressedScripts(allowing: languageSplit.candidates),
            wordTimer: wordTimer,
            voiceActivity: voiceActivity,
            pauseAudio: { @Sendable start, end in buffer.samples(in: start ..< end) }
        )
        let (wakeupStream, wakeupContinuation) = AsyncStream.makeStream(
            of: Void.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        liveSession = live
        liveWakeupContinuation = wakeupContinuation

        // The audio recorded while the engine loaded reaches live text first, then each new chunk.
        let backlog = sampleBuffer.setOnAppendTakingBacklog { chunk in
            live.enqueueAudio(chunk)
            wakeupContinuation.yield(())
        }
        liveCatchupMs = Double(backlog.count) * 1_000 / Double(CohereAudioFrontEnd.sampleRate)
        // Before the backlog: it may already hold the ready haptic.
        if let recordingStartedAt {
            await live.markRecordingStarted(at: recordingStartedAt, readySample: readySample)
        }
        await live.ingestBacklog(backlog)
        // Stop, cancel or an unload (`releaseEngine`) may have come during those awaits.
        guard liveSession === live, !stopped else { return }
        if !backlog.isEmpty {
            wakeupContinuation.yield(())
        }

        let thermalProvider = thermalState
        let activeCheck = isAppActive
        let health = takeHealth
        liveLoopTask = Task.detached(priority: .userInitiated) { [weak self] in
            for await _ in wakeupStream {
                guard !Task.isCancelled else { break }
                guard await live.hasEnoughPendingForStep() else { continue }
                let thermal = thermalProvider()
                health.sample(thermal: thermal)
                if thermal == .serious || thermal == .critical {
                    cohereVoiceLogger.warning("Cohere thermal state rose mid-take; stopping live decode until the final pass")
                    await MainActor.run { self?.endLiveDecoding(.thermal) }
                    break
                }
                let appActive = await MainActor.run { activeCheck() }
                if !appActive {
                    // No GPU work in the background: take in the audio without stepping, and
                    // without counting it as coalesced steps.
                    await MainActor.run { self?.languageSplit.recordSkippedAudio() }
                    await live.skipBacklog()
                    continue
                }
                do {
                    guard let step = try await live.stepIfReady() else { continue }
                    guard !Task.isCancelled else { break }
                    await MainActor.run {
                        self?.publishLiveStep(step)
                    }
                } catch is CancellationError {
                    break
                } catch {
                    // A step the system stopped because the app went inactive ends live text only;
                    // any other failure means the engine failed.
                    let stillActive = await MainActor.run { activeCheck() }
                    cohereVoiceLogger.error(
                        "Cohere live step failed (app active: \(stillActive, privacy: .public)); keeping live text: \(error.localizedDescription, privacy: .public)"
                    )
                    await MainActor.run {
                        self?.endLiveDecoding(stillActive ? .engineError : .paused)
                        // A dead engine ends the take like Stop: Apple's pass finishes the kept PCM.
                        if stillActive { self?.eventContinuation.yield(.engineLost(error)) }
                    }
                    break
                }
            }
            let snapshot = await live.metricsSnapshot()
            await MainActor.run {
                self?.lastLiveMetrics = snapshot
            }
        }
    }

    /// Stops feeding and decoding live for the rest of the take; the text shown stays and the
    /// take buffer keeps recording for the final pass.
    private func endLiveDecoding(_ reason: LiveEnd) {
        sampleBuffer.setOnAppend(nil)
        if liveEnd == nil {
            liveEnd = reason
        }
    }

    /// The provider is unloading the model (memory warning, background, idle): live text ends
    /// and this take lets go of the engine, so the unload frees it. The take keeps recording,
    /// and stop reloads the model under the memory gate or finishes through Apple.
    func releaseEngine() {
        // Before live text started (capture still starting, or the pipeline awaiting its setup),
        // the pipeline must not reload or keep the model the provider just let go of: stop
        // reloads it under the memory gate.
        guard liveSession != nil else {
            if !stopped { endLiveDecoding(.paused) }
            return
        }
        endLiveDecoding(.paused)
        liveWakeupContinuation?.finish()
        liveWakeupContinuation = nil
        liveLoopTask?.cancel()
        liveSession = nil
    }

    private static func missedMemoryGate(_ error: Error) -> Bool {
        if case .insufficientMemory = error as? CohereEngineError { return true }
        return false
    }

    private func stopLiveLoop(waitingForPipelineStart: Bool = true) async {
        // Stop waits for a load in flight, so the live pipeline cannot start after this and
        // the batch pass finds the engine ready.
        if waitingForPipelineStart {
            await livePipelineStartTask?.value
            livePipelineStartTask = nil
        }
        sampleBuffer.setOnAppend(nil)
        liveWakeupContinuation?.finish()
        liveWakeupContinuation = nil
        let task = liveLoopTask
        liveLoopTask = nil
        task?.cancel()
        await task?.value
    }

    private func publishLiveStep(_ step: CohereLiveStepResult) {
        guard !stopped else { return }
        languageSplit.record(step)
        let clean = DictationTextRules.withoutUnfinishedEllipses
        lastSettledLiveText = clean(step.settledText)
        let committed = clean(step.committedText)
        let active = clean(step.activeText)
        let separator = step.fullText.count > step.committedText.count + step.activeText.count ? " " : ""
        let text = committed.isEmpty || active.isEmpty ? committed + active : committed + separator + active
        if !hasEmittedLiveTranscript && text.isEmpty && step.pausePass == nil {
            return
        }
        let textChanged = !hasEmittedLiveTranscript
            || text != lastEmittedLiveText
            || committed != lastEmittedCommittedText
            || active != lastEmittedActiveText
        if textChanged {
            hasEmittedLiveTranscript = true
            lastEmittedLiveText = text
            lastEmittedCommittedText = committed
            lastEmittedActiveText = active
            eventContinuation.yield(
                .replaceFinalTranscript(
                    text,
                    snap: false,
                    committedText: committed,
                    activeText: active
                )
            )
        }
        if let pass = step.pausePass {
            // Strip the unfinished ellipses first, as the live text always does, so the
            // offsets and the animation's before-text describe what the person saw. The
            // same step can carry later live words, so measure the pass's own text.
            let settled = clean(pass.settledText)
            let revised = clean(pass.revisedText)
            cohereVoiceLogger.info(
                "Cohere pause pass: segment_ms=\(pass.segmentEndSample - pass.segmentStartSample, privacy: .public) pass_ms=\(Int(pass.durationMs.rounded()), privacy: .public) chars=\(pass.revisedText.count, privacy: .public)"
            )
            eventContinuation.yield(.pausePass(DictationRevision(
                liveText: clean(pass.liveText),
                revisedText: revised,
                characterStart: max(0, settled.count - revised.count),
                characterSettledPrefix: settled.count,
                in: settled,
                durationMs: pass.durationMs
            )))
        }
    }

    /// Apple's offline pass over the kept PCM; the live text stays when it hears nothing or
    /// does not finish within the take's limit.
    private func transcribeWithAppleFallback(samples: [Float]) async {
        // Drain any already-buffered/finished late vocabulary updates without waiting on an
        // in-flight fetch. AsyncStream yields buffered elements before ending on cancellation.
        if let task = lateVocabularyTask {
            lateVocabularyTask = nil
            task.cancel()
            await task.value
        }
        let fallback = offlineFallback
        let locale = locale
        let vocabulary = currentVocabulary
        let kept = DictationKeptAudio.fromFloat32(samples, sampleRate: CohereAudioFrontEnd.sampleRate)
        let limit = AppleOfflineSpeechTranscriber.timeLimit(for: kept, minimum: stopLimits.minimumPass)
        do {
            let text = try await DictationBoundedWait.waitAtMost(limit) {
                try await fallback.transcribeWithVocabulary(kept, locale: locale, vocabulary: vocabulary)
            }
            if text == nil {
                cohereVoiceLogger.error("Apple offline fallback did not finish in time; keeping the live text")
            }
            let heard = !(text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            finalPassReport.fallback = heard ? .appleOffline : .liveText
            finishWithFinalText(text ?? "")
        } catch {
            cohereVoiceLogger.error(
                "Apple offline fallback also failed: \(error.localizedDescription, privacy: .public)"
            )
            finalPassReport.fallback = .liveText
            eventContinuation.finish(throwing: error)
        }
    }

    @discardableResult
    private func startAudioCapture(
        waitForPreferredRoute: Bool
    ) async throws -> DictationStartTimings {
        let sink = CohereTakeSink(sampleBuffer: sampleBuffer, events: eventContinuation)
        do {
            let format = try DictationMicrophone.speechFormat()
            return try await audioSource.start(
                feeding: { inputFormat in
                    try DictationPCMFeed(from: inputFormat, to: format, sink: sink, level: .converted)
                },
                format: DictationCaptureFormat(format: format, waitForPreferredRoute: waitForPreferredRoute)
            )
        } catch {
            throw VoiceInputError.surfacing(error)
        }
    }

    private func finishAndNotifyEnded() {
        lateVocabularyTask?.cancel()
        lateVocabularyTask = nil
        if !endedNotified {
            endedNotified = true
            onSessionEnded()
        }
    }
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

// MARK: - Apple Offline SpeechAnalyzer Fallback

/// Runs Apple's on-device `SpeechAnalyzer` offline over a take's `DictationKeptAudio`
/// so a Cohere or server error / thermal fallback never loses the user's take.
struct AppleOfflineSpeechTranscriber: DictationVocabularyOfflineFallback {
    private static let chunkSamples = 16_000 // 1 second chunks

    static let live = Self()

    /// The least time an offline or batch pass gets before Stop keeps the live text.
    static let minimumPassLimit: Duration = .seconds(30)

    /// A pass over a take gets the take's own length, and at least `minimum`: both engines
    /// run well faster than real time, so a pass that takes longer has stalled.
    static func timeLimit(sampleCount: Int, minimum: Duration = minimumPassLimit) -> Duration {
        max(minimum, .milliseconds(sampleCount / 16))
    }

    static func timeLimit(for kept: DictationKeptAudio, minimum: Duration = minimumPassLimit) -> Duration {
        max(minimum, kept.duration)
    }

    func transcribe(_ kept: DictationKeptAudio, locale: Locale) async throws -> String {
        try await transcribe(kept, locale: locale, vocabulary: DictationVocabulary())
    }

    func transcribe(
        _ kept: DictationKeptAudio,
        locale: Locale,
        vocabulary: DictationVocabulary
    ) async throws -> String {
        let samples = kept.float32Samples()
        guard !samples.isEmpty else { return "" }
        guard let sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(kept.sampleRate),
            channels: 1,
            interleaved: false
        ) else {
            throw VoiceInputError.internalError("Cannot create PCM format for Apple fallback")
        }

        let module = try await Self.makeTranscriberModule(for: locale)
        let analyzer = SpeechAnalyzer(
            modules: [module.speechModule],
            options: AppleOnDeviceSpeechSettings.analyzerOptions
        )
        if !vocabulary.phrases.isEmpty {
            try? await analyzer.setContext(
                OnDeviceDictationAnalysisContext.make(phrases: vocabulary.phrases)
            )
        }

        let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [module.speechModule]
        ) ?? sourceFormat
        let converter = try DictationAudioConverter(from: sourceFormat, to: targetFormat)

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
            let count = min(Self.chunkSamples, samples.count - offset)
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

            if let converted = try converter.convert(pcm) {
                inputContinuation.yield(AnalyzerInput(buffer: converted))
            }
        }

        // The tail is best effort: what the analyzer already has still transcribes.
        try? converter.flush { flushed in
            inputContinuation.yield(AnalyzerInput(buffer: flushed))
            return true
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
