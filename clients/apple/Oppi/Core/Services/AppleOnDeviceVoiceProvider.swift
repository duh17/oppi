@preconcurrency import AVFoundation
import DictationCore
import Foundation
import OSLog
import Speech
@_spi(Testing) import DictationAudio

private let appleVoiceProviderLogger = Logger(
    subsystem: AppIdentifiers.subsystem,
    category: "VoiceInput"
)

@MainActor
final class AppleOnDeviceVoiceProvider: DictationEngine, VoiceEnginePreparationControl {
    nonisolated let id: DictationEngineID
    nonisolated let capabilities = DictationEngineCapabilities(
        onDevice: true,
        pausePass: false,
        finalPass: false,
        wordTiming: false,
        vocabulary: true,
        lateVocabulary: false
    )
    nonisolated let engine: VoiceInputManager.TranscriptionEngine
    private(set) var lastPreparedModelPath: TelemetryTag.ModelPath = .cold

    private var cachedModelKey: String?
    private var modelReady = false
    private var cachedFormat: AVAudioFormat?
    private struct ReadyModel {
        let format: AVAudioFormat?
        let locale: Locale
    }
    private var cachedLocale: Locale?
    private var prewarmTask: Task<ReadyModel, Error>?
    private var prewarmModelKey: String?
    private var preparationGeneration = 0
    private let resolveLocale: (VoiceInputManager.TranscriptionEngine, Locale) async throws -> Locale
    private let prepareModel: (VoiceInputManager.TranscriptionEngine, Locale) async throws -> AVAudioFormat?

    init(
        engine: VoiceInputManager.TranscriptionEngine,
        resolveLocale: @escaping (VoiceInputManager.TranscriptionEngine, Locale) async throws -> Locale = {
            try await AppleOnDeviceVoiceProvider.resolvedLocale(for: $0, requestedLocale: $1)
        },
        prepareModel: @escaping (VoiceInputManager.TranscriptionEngine, Locale) async throws -> AVAudioFormat? = {
            try await AppleOnDeviceVoiceProvider.warmModel(engine: $0, locale: $1)
        }
    ) {
        self.engine = engine
        self.resolveLocale = resolveLocale
        self.prepareModel = prepareModel
        switch engine {
        case .modernSpeech:
            id = .appleModernSpeech
        case .classicDictation:
            id = .appleClassicDictation
        case .serverDictation, .customServer, .cohere:
            preconditionFailure("AppleOnDeviceVoiceProvider cannot wrap \(engine.rawValue)")
        }
    }

    func invalidateCache() {
        modelReady = false
        cachedFormat = nil
        cachedModelKey = nil
        cachedLocale = nil
        cancelPreparation()
    }

    func cancelPreparation() {
        preparationGeneration += 1
        prewarmTask?.cancel()
        prewarmTask = nil
        prewarmModelKey = nil
    }

    func unload() async {
        invalidateCache()
    }

    func prewarm(_ request: DictationTakeRequest) async throws {
        DictationMicWatch.shared.begin(.prewarm)
        defer { DictationMicWatch.shared.end(.prewarm) }
        _ = try await prepare(request)
    }

    func prepare(_ request: DictationTakeRequest) async throws -> DictationPreparation {
        // Lookup by requested locale before any Speech/XPC call. Successful
        // preparation includes the resolved locale as well as model/format.
        let key = Self.modelKey(engine: engine, localeID: request.locale.identifier(.bcp47))
        if modelReady, cachedModelKey == nil || cachedModelKey == key {
            let locale = cachedLocale ?? request.locale
            lastPreparedModelPath = .warmCache
            return DictationPreparation(
                transcriptionLocale: locale,
                info: Self.engineInfo(for: engine)
            )
        }
        if prewarmTask != nil, prewarmModelKey != key { cancelPreparation() }
        let path: TelemetryTag.ModelPath = prewarmTask == nil ? .cold : .joinPrewarm
        if prewarmTask == nil {
            preparationGeneration += 1
            prewarmModelKey = key
            prewarmTask = Task {
                let locale = try await resolveLocale(engine, request.locale)
                try Task.checkCancellation()
                return ReadyModel(format: try await prepareModel(engine, locale), locale: locale)
            }
        }
        guard let task = prewarmTask else { throw CancellationError() }
        let generation = preparationGeneration
        do {
            let ready = try await task.value
            try Task.checkCancellation()
            // A same-locale retry may have replaced this task while an older
            // Speech operation ignored cancellation. Key equality is not identity.
            guard preparationGeneration == generation else { throw CancellationError() }
            cachedFormat = ready.format
            cachedLocale = ready.locale
            cachedModelKey = key
            modelReady = true
            prewarmTask = nil
            prewarmModelKey = nil
            lastPreparedModelPath = path
            return DictationPreparation(
                transcriptionLocale: ready.locale,
                info: Self.engineInfo(for: engine)
            )
        } catch {
            if preparationGeneration == generation {
                prewarmTask = nil
                prewarmModelKey = nil
            }
            throw error
        }
    }

    nonisolated func makeSession(
        _ request: DictationTakeRequest,
        preparation: DictationPreparation,
        clock _: any DictationClock
    ) throws -> any DictationEngineSession {
        MainActor.assumeIsolated { () -> AppleOnDeviceVoiceSession in
            let key = Self.modelKey(engine: engine, localeID: request.locale.identifier(.bcp47))
            let preferredFormat = (cachedModelKey == nil || cachedModelKey == key) ? cachedFormat : nil
            return AppleOnDeviceVoiceSession(
                transcriber: Self.makeTranscriber(
                    engine: engine,
                    locale: preparation.transcriptionLocale ?? request.locale
                ),
                preferredAudioFormat: preferredFormat,
                contextualStrings: request.vocabulary.phrases,
                audioSourceFactory: OppiDictationAudioSession.sourceFactory(voiceEngine: engine.telemetryEngine)
            )
        }
    }

    static func isAvailable(
        for engine: VoiceInputManager.TranscriptionEngine,
        locale: Locale
    ) async -> Bool {
        switch engine {
        case .modernSpeech:
            guard SpeechTranscriber.isAvailable else { return false }
            return await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil
        case .classicDictation:
            return await DictationTranscriber.supportedLocale(equivalentTo: locale) != nil
        case .serverDictation, .customServer, .cohere:
            return true
        }
    }

    private static func modelKey(
        engine: VoiceInputManager.TranscriptionEngine,
        localeID: String
    ) -> String {
        "\(engine.rawValue)::\(localeID)"
    }

    private static func engineInfo(
        for engine: VoiceInputManager.TranscriptionEngine
    ) -> DictationEngineInfo? {
        switch engine {
        case .modernSpeech:
            DictationEngineInfo(backend: "apple_speech", model: "SpeechTranscriber")
        case .classicDictation:
            DictationEngineInfo(backend: "apple_dictation", model: "DictationTranscriber")
        case .serverDictation, .customServer, .cohere:
            nil
        }
    }

    private static func resolvedLocale(
        for engine: VoiceInputManager.TranscriptionEngine,
        requestedLocale: Locale
    ) async throws -> Locale {
        let supportedLocale: Locale?
        switch engine {
        case .modernSpeech:
            guard SpeechTranscriber.isAvailable else {
                throw VoiceInputError.localeNotSupported(requestedLocale.identifier(.bcp47))
            }
            supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale)
        case .classicDictation:
            supportedLocale = await DictationTranscriber.supportedLocale(equivalentTo: requestedLocale)
        case .serverDictation, .customServer, .cohere:
            return requestedLocale
        }

        guard let supportedLocale else {
            throw VoiceInputError.localeNotSupported(requestedLocale.identifier(.bcp47))
        }
        return supportedLocale
    }

    nonisolated private static func warmModel(
        engine: VoiceInputManager.TranscriptionEngine,
        locale: Locale
    ) async throws -> AVAudioFormat? {
        if engine.isRemote || engine == .cohere {
            return nil
        }

        let probe = makeTranscriber(engine: engine, locale: locale)
        let localeID = locale.identifier(.bcp47)

        let isInstalled: Bool
        switch engine {
        case .modernSpeech:
            let installed = await SpeechTranscriber.installedLocales
            isInstalled = installed.contains(where: { $0.identifier(.bcp47) == localeID })
        case .classicDictation:
            let installed = await DictationTranscriber.installedLocales
            isInstalled = installed.contains(where: { $0.identifier(.bcp47) == localeID })
        case .serverDictation, .customServer, .cohere:
            return nil
        }

        if !isInstalled {
            appleVoiceProviderLogger.info("Downloading \(engine.logName) model for \(locale.identifier)")
            if let request = try await AssetInventory.assetInstallationRequest(
                supporting: [probe.speechModule]
            ) {
                try await request.downloadAndInstall()
                appleVoiceProviderLogger.info("Model download complete")
            }
        } else {
            appleVoiceProviderLogger.info("\(engine.logName) model already installed for \(locale.identifier)")
        }

        let format = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [probe.speechModule]
        )
        appleVoiceProviderLogger.info("Analyzer format (\(engine.logName)): \(String(describing: format))")
        return format
    }

    nonisolated private static func makeTranscriber(
        engine: VoiceInputManager.TranscriptionEngine,
        locale: Locale
    ) -> TranscriberModule {
        switch engine {
        case .modernSpeech:
            return .speech(
                SpeechTranscriber(
                    locale: locale,
                    preset: AppleOnDeviceSpeechSettings.speechPreset
                )
            )
        case .classicDictation:
            return .dictation(
                DictationTranscriber(
                    locale: locale,
                    preset: AppleOnDeviceSpeechSettings.dictationPreset
                )
            )
        case .serverDictation, .customServer, .cohere:
            fatalError("makeTranscriber called for \(engine.rawValue)")
        }
    }
}

#if DEBUG
extension AppleOnDeviceVoiceProvider {
    var _testModelReady: Bool {
        modelReady
    }

    var _testCachedFormat: AVAudioFormat? {
        cachedFormat
    }

    func _testSetModelReady() {
        modelReady = true
        cachedModelKey = nil
        cachedFormat = nil
    }
}
#endif

/// On-device SpeechAnalyzer knobs. iOS 27 uses `AnalyzerInputConverter` in
/// `SpeechConverterFeed`; remaining capture APIs are listed in
/// `.internal/reports/ios27-on-device-dictation-improvements-2026-09-06.md`.
enum OnDeviceDictationAnalysisContext {
    static func make(phrases: [String]) -> AnalysisContext {
        let context = AnalysisContext()
        let capped = DictationContextualStrings.prepared(phrases)
        if !capped.isEmpty {
            context.contextualStrings = [.general: capped]
        }
        return context
    }
}

enum AppleOnDeviceSpeechSettings {
    /// Live composer preview without Apple's smaller-context `fastResults` bias.
    static let speechPreset = SpeechTranscriber.Preset(
        transcriptionOptions: [],
        reportingOptions: [.volatileResults],
        attributeOptions: []
    )
    static let dictationPreset = DictationTranscriber.Preset.progressiveLongDictation
    /// One live analysis session at a time (`VoiceInputManager.shared`).
    /// Models stay loaded for the process so consecutive takes do not reload.
    /// The `SpeechAnalyzer` actor still cannot be reused after finish.
    static let analyzerOptions = SpeechAnalyzer.Options(
        priority: .userInitiated,
        modelRetention: .processLifetime
    )
}

enum TranscriberModule {
    case speech(SpeechTranscriber)
    case dictation(DictationTranscriber)

    var speechModule: any SpeechModule {
        switch self {
        case .speech(let transcriber):
            transcriber
        case .dictation(let transcriber):
            transcriber
        }
    }

}

@MainActor
final class AppleOnDeviceVoiceSession: DictationEngineSession {
    let events: AsyncThrowingStream<DictationEvent, Error>
    let levels: AsyncStream<DictationLevelFrame>
    var metrics: DictationEngineMetrics? { nil }
    var keptAudio: DictationKeptAudio? { nil }
    /// The analyzer runs without `audioTimeRange` attributes, so its results carry no word times.
    var finalWords: [DictationWord]? { nil }

    private let transcriber: TranscriberModule
    private let preferredAudioFormat: AVAudioFormat?
    private let contextualStrings: [String]
    private let eventContinuation: AsyncThrowingStream<DictationEvent, Error>.Continuation
    private let audioSource: any DictationAudioSource

    private var analyzer: SpeechAnalyzer?
    private var inputBuilder: AnalyzerInputBuffer?
    private var resultsTask: Task<Void, Never>?
    private var stopped = false
    private var isFinalizing = false
    private var analyzerInputFailed = false
    private var analyzerCancellation: Task<Void, Never>?
    /// How long Stop waits for the analyzer to finalize and hand over its last results.
    private let analyzerFinishLimit: Duration
    private(set) var finalPassReport = DictationFinalPassReport()

    init(
        transcriber: TranscriberModule,
        preferredAudioFormat: AVAudioFormat?,
        contextualStrings: [String],
        analyzerFinishLimit: Duration = .seconds(15),
        audioSourceFactory: @escaping DictationAudioSourceFactory =
            OppiDictationAudioSession.sourceFactory(voiceEngine: .speech)
    ) {
        self.transcriber = transcriber
        self.preferredAudioFormat = preferredAudioFormat
        self.contextualStrings = contextualStrings
        self.analyzerFinishLimit = analyzerFinishLimit

        let eventPair: (
            AsyncThrowingStream<DictationEvent, Error>,
            AsyncThrowingStream<DictationEvent, Error>.Continuation
        ) = {
            var capturedContinuation: AsyncThrowingStream<DictationEvent, Error>.Continuation?
            let stream = AsyncThrowingStream<DictationEvent, Error> {
                capturedContinuation = $0
            }
            guard let continuation = capturedContinuation else {
                preconditionFailure("Failed to create voice events stream")
            }
            return (stream, continuation)
        }()
        events = eventPair.0
        eventContinuation = eventPair.1

        let audioSource = audioSourceFactory()
        self.audioSource = audioSource
        self.levels = audioSource.levels
    }

    func start() async throws -> DictationStartTimings {
        let analyzerStart = ContinuousClock.now
        let newAnalyzer = SpeechAnalyzer(
            modules: [transcriber.speechModule],
            options: AppleOnDeviceSpeechSettings.analyzerOptions
        )
        analyzer = newAnalyzer
        if !contextualStrings.isEmpty {
            do {
                try await newAnalyzer.setContext(
                    OnDeviceDictationAnalysisContext.make(phrases: contextualStrings)
                )
            } catch {
                appleVoiceProviderLogger.error(
                    "Failed to set dictation hint context: \(error.localizedDescription, privacy: .public)"
                )
            }
        }

        let inputs = makeAnalyzerInputBuffer()
        inputBuilder = inputs
        try await newAnalyzer.prepareToAnalyze(in: preferredAudioFormat)
        try await newAnalyzer.start(inputSequence: inputs)
        startResultsBridge()
        let analyzerStartMs = analyzerStart.elapsedMs()

        let audioStart = ContinuousClock.now
        guard let inputBuilder else {
            throw VoiceInputError.internalError("Input builder not initialized")
        }
        do {
            _ = try await audioSource.start(
                feeding: { inputFormat in
                    try inputBuilder.makeCaptureFeed(
                        inputFormat: inputFormat,
                        targetFormat: self.preferredAudioFormat
                    )
                },
                format: DictationCaptureFormat(format: preferredAudioFormat, waitForPreferredRoute: false)
            )
        } catch {
            throw VoiceInputError.surfacing(error)
        }
        let audioStartMs = audioStart.elapsedMs()

        return DictationStartTimings(
            analyzerStartMs: analyzerStartMs,
            audioStartMs: audioStartMs
        )
    }

    func rebuildCapture() async throws {
        guard !stopped, analyzer != nil, inputBuilder != nil else {
            throw VoiceInputError.audioCaptureUnavailable
        }
        // Keep the analyzer sequence open: the rebuild feeds the same input, after the old
        // engine's converter tail.
        do {
            try await audioSource.rebuild()
        } catch {
            throw VoiceInputError.surfacing(error)
        }
    }

    /// A failed attempt stops its engine but keeps the analyzer input open for the retry.
    func startAudioCapture(
        makeCapture: () throws -> any DictationCaptureEngine,
        sleep: ((Duration) async throws -> Void)? = nil
    ) async throws {
        guard let microphone = audioSource as? DictationMicrophone else {
            throw VoiceInputError.audioCaptureUnavailable
        }
        _ = try await microphone._startForTesting(
            waitForPreferredRoute: false,
            isCancelled: { stopped },
            makeEngine: makeCapture,
            sleep: sleep
        )
    }

    func stop() async {
        guard !stopped else { return }
        stopped = true
        isFinalizing = true
        defer { isFinalizing = false }
        await audioSource.stop(flush: true)
        finishAnalyzerInput()

        // A stalled or dead analyzer cannot hold Stop: past the limit the take keeps the
        // text the analyzer already gave.
        let finished = await DictationBoundedWait.finishes(within: analyzerFinishLimit) { @MainActor [weak self] in
            await self?.finishAnalyzer()
        }
        if finished {
            // A failure callback that published cancellation during the hand-back is joined
            // here; a nil task cannot suspend before cleanup and isFinalizing's defer.
            await analyzerCancellation?.value
        } else {
            appleVoiceProviderLogger.error("SpeechAnalyzer did not finish in time; keeping the text it gave")
            finalPassReport = DictationFinalPassReport(result: .timedOut, fallback: .liveText)
            // Release the stalled analyzer without waiting on it: Stop is already late.
            let stalled = analyzer
            Task { await stalled?.cancelAndFinishNow() }
            resultsTask?.cancel()
            eventContinuation.finish()
        }
        cleanupAfterStop()
    }

    /// Finalizes the analyzer (or cancels one whose input failed) and drains its results.
    private func finishAnalyzer() async {
        do {
            // The one-shot failure callback may have completed while recording,
            // before the manager consumes its error. Stop now owns the drain and
            // must not await ordinary finalization of that already-failed input.
            if analyzerInputFailed {
                finalPassReport = DictationFinalPassReport(result: .failed, fallback: .liveText)
                await cancelAnalyzer()
            } else {
                try await finalizeAnalyzer()
            }
        } catch {
            // A deadline that already won cancelled this work; its timed-out report stands.
            guard !Task.isCancelled else { return }
            appleVoiceProviderLogger.error("Error finalizing on-device session: \(error.localizedDescription)")
            finalPassReport = DictationFinalPassReport(result: .failed, fallback: .liveText)
        }

        // A failure during finalization may have started cancellation. Keep
        // capture ownership until it finishes, even if finalization returns first.
        await analyzerCancellation?.value
#if DEBUG
        _testStopPhase = .waitingForResults
#endif
        await resultsTask?.value
#if DEBUG
        _testStopPhase = .finishedResults
#endif
        // The callback can publish cancellation while results suspend above.
        // A non-nil task is shared for this session and never replaced.
        await analyzerCancellation?.value
    }

    func cancel() async {
        guard !stopped else { return }
        stopped = true
        await audioSource.stop(flush: false)
        inputBuilder?.finish(discard: true)
        inputBuilder = nil

        resultsTask?.cancel()
        resultsTask = nil
        await cancelAnalyzer()

        analyzer = nil
        eventContinuation.finish()
    }

    private func makeAnalyzerInputBuffer(
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) -> AnalyzerInputBuffer {
        AnalyzerInputBuffer(events: eventContinuation, onFailure: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
#if DEBUG
                await self._testBeforeInputFailure?()
#endif
                await self.handleAnalyzerInputFailure()
#if DEBUG
                self._testInputFailureHandled = true
#endif
            }
        }, now: now)
    }

    private func handleAnalyzerInputFailure() async {
        // Latch on MainActor even while recording: event delivery and Stop can
        // cross after this callback. Recording still leaves cancellation to the
        // manager; once Stop owns the drain, either it or this callback cancels.
        analyzerInputFailed = true
        guard isFinalizing else { return }
        await cancelAnalyzer()
    }

    private func finalizeAnalyzer() async throws {
#if DEBUG
        if let _testFinalizeAnalyzer { try await _testFinalizeAnalyzer(); return }
#endif
        try await analyzer?.finalizeAndFinishThroughEndOfInput()
    }

    private func cancelAnalyzer() async {
        if let analyzerCancellation {
            await analyzerCancellation.value
            return
        }
#if DEBUG
        let testCancel = _testCancelAnalyzer
#endif
        let cancellation = Task { [analyzer] in
#if DEBUG
            if let testCancel { await testCancel(); return }
#endif
            await analyzer?.cancelAndFinishNow()
            return
        }
        // Publish before suspending so callback/Stop callers share one drain.
        analyzerCancellation = cancellation
        await cancellation.value
    }

    private func finishAnalyzerInput() {
        inputBuilder?.finish()
        inputBuilder = nil
    }

    // periphery:ignore - test seam for stop-during-rebuild input lifetime
    func _testInstallAnalyzerInputStream(
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) -> AnalyzerInputBuffer {
        let inputs = makeAnalyzerInputBuffer(now: now)
        inputBuilder = inputs
        return inputs
    }

    // periphery:ignore - exercises the same enqueue boundary as the microphone feed
    func _testEnqueueAnalyzerInput(_ input: AnalyzerInput) -> Bool {
        guard let inputBuilder else { return false }
        return inputBuilder.enqueue(input)
    }

#if DEBUG
    var _testPreferredAudioFormat: AVAudioFormat? { preferredAudioFormat }
    // Replace only Speech's terminal operations; tests retain the real queue,
    // failure callback, Stop/cancel ownership and manager event consumer.
    var _testFinalizeAnalyzer: (@MainActor () async throws -> Void)?
    var _testCancelAnalyzer: (@MainActor () async -> Void)?
    private(set) var _testInputFailureHandled = false
    // Gate callback delivery and the results task independently, without replacing
    // the queue's failure publication or Stop's ownership/join ordering.
    var _testBeforeInputFailure: (@MainActor () async -> Void)?
    enum TestStopPhase { case waitingForResults, finishedResults, cleanedUp }
    private(set) var _testStopPhase: TestStopPhase?

    func _testInstallResultsTask(_ task: Task<Void, Never>) { resultsTask = task }

    // periphery:ignore - a successful analyzer completion must not mask capture failure
    func _testFinishAnalyzerResults() { eventContinuation.finish() }

    // periphery:ignore - inject the converter/allocator, retaining the real session terminal publisher
    func _testMakeLegacyFeed(
        converter: AVAudioConverter,
        allocateBuffer: @escaping (AVAudioFormat, AVAudioFrameCount) -> AVAudioPCMBuffer?
    ) throws -> DictationPCMFeed {
        guard let inputBuilder else { throw VoiceInputError.audioCaptureUnavailable }
        return DictationPCMFeed(
            converter: DictationAudioConverter(converter: converter, allocateBuffer: allocateBuffer),
            sink: AnalyzerInputSink(inputBuilder: inputBuilder),
            level: .native
        )
    }
#endif

    private func startResultsBridge() {
        resultsTask?.cancel()
        resultsTask = Task {
            do {
                switch transcriber {
                case .dictation(let module):
                    for try await result in module.results {
                        guard !Task.isCancelled else { break }
                        eventContinuation.yield(
                            result.isFinal
                                ? .appendFinalTranscript(String(result.text.characters))
                                : .partialTranscript(String(result.text.characters))
                        )
                    }
                case .speech(let module):
                    for try await result in module.results {
                        guard !Task.isCancelled else { break }
                        eventContinuation.yield(
                            result.isFinal
                                ? .appendFinalTranscript(String(result.text.characters))
                                : .partialTranscript(String(result.text.characters))
                        )
                    }
                }

                eventContinuation.finish()
            } catch {
                if Task.isCancelled {
                    eventContinuation.finish()
                } else {
                    eventContinuation.finish(throwing: error)
                }
            }
        }
    }

    private func cleanupAfterStop() {
#if DEBUG
        _testStopPhase = .cleanedUp
#endif
        analyzer = nil
        inputBuilder = nil
        resultsTask = nil
    }
}
