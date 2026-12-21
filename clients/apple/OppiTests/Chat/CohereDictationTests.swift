import AVFoundation
import CohereKit
import CryptoKit
import DictationCore
import DictationAudio
import Foundation
import Synchronization
import Testing
import UIKit
@testable import Oppi

// MARK: - Test Doubles

/// A word timer that never times anything: fake windows carry no activations, so the live
/// session only needs a timer to exist (live text runs only with one).
private struct NoopWordTimer: CohereLiveWordTiming {
    func targets(_ text: String, language: String?, endingAt count: (String) -> Int) -> (targets: CohereWordTargets, ends: [Int]) {
        ([], [])
    }

    func time(_ targets: CohereWordTargets, window: CohereWindowActivations) -> CohereWordTimingResult {
        CohereWordTimingResult(words: [], ctcWords: [], error: nil)
    }
}

/// Times a window's words evenly across the window's audio.
private struct SpreadWordTimer: CohereLiveWordTiming {
    func targets(_ text: String, language: String?, endingAt count: (String) -> Int) -> (targets: CohereWordTargets, ends: [Int]) {
        var targets: CohereWordTargets = []
        var ends: [Int] = []
        for (index, word) in text.split(whereSeparator: \.isWhitespace).enumerated() {
            targets.append((word: String(word), labels: count(String(word)) > 0 ? [index + 1] : []))
            ends.append((ends.last ?? 0) + count(String(word)))
        }
        return (targets, ends)
    }

    func time(_ targets: CohereWordTargets, window: CohereWindowActivations) -> CohereWordTimingResult {
        let labeled = targets.filter { !$0.labels.isEmpty }
        let step = Double(window.validFrames) / 100 / Double(max(1, labeled.count))
        let words = labeled.enumerated().map { index, target in
            CohereTimedWord(text: target.word, start: Double(index) * step, end: Double(index + 1) * step)
        }
        return CohereWordTimingResult(words: words, ctcWords: words, error: nil)
    }
}

/// Returns fixed timed words for each live step, so a short take can carry multi-stretch timings.
private struct FixedWordTimer: CohereLiveWordTiming {
    let words: [CohereTimedWord]

    func targets(_ text: String, language: String?, endingAt count: (String) -> Int) -> (targets: CohereWordTargets, ends: [Int]) {
        SpreadWordTimer().targets(text, language: language, endingAt: count)
    }

    func time(_ targets: CohereWordTargets, window: CohereWindowActivations) -> CohereWordTimingResult {
        CohereWordTimingResult(words: words, ctcWords: words, error: nil)
    }
}

private actor FakeCohereEngine: CohereTranscribing {
    struct WindowCall {
        let sampleCount: Int
        let language: String?
        let mode: String
        let captureActivations: Bool
        let suppressing: CohereSuppressedScripts
        let bias: CohereBias?
    }

    let residentBytes: Int
    nonisolated let liveWordTimer: (any CohereLiveWordTiming)?
    private let residencyRefreshLock = Mutex(0)
    nonisolated var residencyRefreshCount: Int { residencyRefreshLock.withLock { $0 } }
    nonisolated func refreshResidency() {
        residencyRefreshLock.withLock { $0 += 1 }
    }
    var recordedCalls: [(samples: [Float], language: String?, mode: String)] = []
    /// The bias each batch or scored call in `recordedCalls` decoded with.
    var recordedBiases: [CohereBias?] = []
    var recordedWindowCalls: [WindowCall] = []
    private(set) var windowFailures = 0
    var result: Result<String, Error>
    var windowHandler: (@Sendable (Int, [Float]) throws -> CohereWindowResult)?
    /// Answers batch call N (0-based) instead of `result` when set.
    var batchHandler: (@Sendable (Int) throws -> String)?
    /// Answers scored call `(index, language)` instead of `transcribe` with score 0 when set.
    var scoredHandler: (@Sendable (Int, String?) throws -> CohereScoredTranscript)?

    init(
        residentBytes: Int = 540 * 1024 * 1024,
        result: Result<String, Error> = .success("hello from cohere"),
        liveWordTimer: (any CohereLiveWordTiming)? = NoopWordTimer(),
        windowHandler: (@Sendable (Int, [Float]) throws -> CohereWindowResult)? = nil,
        batchHandler: (@Sendable (Int) throws -> String)? = nil,
        scoredHandler: (@Sendable (Int, String?) throws -> CohereScoredTranscript)? = nil
    ) {
        self.residentBytes = residentBytes
        self.liveWordTimer = liveWordTimer
        self.result = result
        self.batchHandler = batchHandler
        self.scoredHandler = scoredHandler
        self.windowHandler = windowHandler
    }

    func transcribe(
        samples: [Float],
        language: String?,
        mode: String,
        suppressing: CohereSuppressedScripts,
        bias: CohereBias?
    ) async throws -> String {
        let index = recordedCalls.count
        recordedCalls.append((samples, language, mode))
        recordedBiases.append(bias)
        if let batchHandler { return try batchHandler(index) }
        return try result.get()
    }

    func transcribeScored(
        samples: [Float],
        language: String?,
        mode: String,
        bias: CohereBias?
    ) async throws -> CohereScoredTranscript {
        if let scoredHandler {
            let index = recordedCalls.count
            recordedCalls.append((samples, language, mode))
            recordedBiases.append(bias)
            return try scoredHandler(index, language)
        }
        let text = try await transcribe(samples: samples, language: language, mode: mode, suppressing: [], bias: bias)
        return CohereScoredTranscript(text: text, meanLogProb: 0)
    }

    func decodeWindow(
        samples: [Float],
        language: String?,
        mode: String,
        maxNewTokens: Int?,
        stopOnRepetition: Bool,
        captureActivations: Bool,
        scoring: Bool,
        suppressing: CohereSuppressedScripts,
        bias: CohereBias?
    ) async throws -> CohereWindowResult {
        let index = recordedWindowCalls.count
        recordedWindowCalls.append(
            WindowCall(
                sampleCount: samples.count,
                language: language,
                mode: mode,
                captureActivations: captureActivations,
                suppressing: suppressing,
                bias: bias
            )
        )
        if let windowHandler {
            do {
                return try windowHandler(index, samples)
            } catch {
                windowFailures += 1
                throw error
            }
        }
        return CohereWindowResult(text: try result.get(), tokens: [1])
    }
}

@MainActor
private final class FakeCohereCapture: DictationAudioSource {
    let levels: AsyncStream<DictationLevelFrame>
    var metadata: [String: String] { [:] }
    private let levelContinuation: AsyncStream<DictationLevelFrame>.Continuation
    private let samplesToDeliver: [Float]
    private(set) var isRunning = true
    /// Records through the phone's own mic with haptics on, so the ready haptic reaches it.
    var hearsReadyHaptic = false
    private(set) var stopFlushValues: [Bool] = []
    /// What the converter still holds back: a flushing stop delivers it, as the real resampler does.
    private var pendingTail: [Float]
    private let rebuildSamples: [Float]
    /// True once the microphone is gone: each start or rebuild then fails, as a real one would.
    private let microphoneLost: @MainActor () -> Bool
    private var feed: (any DictationCaptureFeed)?
    /// Holds `start` until released, as a headset route settling or a slow engine start does.
    var holdStart: HeldCohereLoad?

    init(
        samplesToDeliver: [Float],
        tail: [Float] = [],
        rebuildSamples: [Float] = [],
        microphoneLost: @escaping @MainActor () -> Bool = { false }
    ) {
        self.samplesToDeliver = samplesToDeliver
        self.pendingTail = tail
        self.rebuildSamples = rebuildSamples
        self.microphoneLost = microphoneLost
        let (stream, continuation) = AsyncStream.makeStream(of: DictationLevelFrame.self)
        self.levels = stream
        self.levelContinuation = continuation
    }

    func start(
        feeding makeFeed: @escaping @MainActor (AVAudioFormat) throws -> any DictationCaptureFeed,
        format _: DictationCaptureFormat
    ) async throws -> DictationStartTimings {
        await holdStart?.wait()
        guard !microphoneLost() else { throw VoiceInputError.audioCaptureUnavailable }
        self.feed = try makeFeed(try DictationMicrophone.speechFormat())
        levelContinuation.yield(DictationLevelFrame(level: 0.4, bands: .zero))
        feedSamples(samplesToDeliver)
        return DictationStartTimings(analyzerStartMs: 0, audioStartMs: 0)
    }

    func rebuild() async throws {
        flushTail()
        guard !microphoneLost() else { throw VoiceInputError.audioCaptureUnavailable }
        feedSamples(rebuildSamples)
    }

    private func flushTail() {
        guard !pendingTail.isEmpty else { return }
        let tail = pendingTail
        pendingTail = []
        feedSamples(tail)
    }

    private func feedSamples(_ samples: [Float]) {
        guard !samples.isEmpty,
              let format = try? DictationMicrophone.speechFormat(),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        channel.update(from: samples, count: samples.count)
        _ = feed?.feed(buffer, at: nil, nativeLevel: 0.5)
    }

    func pushSamples(_ samples: [Float]) {
        feedSamples(samples)
        levelContinuation.yield(DictationLevelFrame(level: 0.5, bands: .zero))
    }

    func stop(flush: Bool) {
        isRunning = false
        stopFlushValues.append(flush)
        if flush {
            flushTail()
            feed?.flush()
        }
        levelContinuation.finish()
    }
}

/// The pause-pass revisions in a take's event stream.
private func pausePassRevisions(in events: [DictationEvent]) -> [DictationRevision] {
    events.compactMap { event in
        if case .pausePass(let revision) = event { revision } else { nil }
    }
}

/// A voice-activity scorer for provider tests: a frame carrying any audible sample is speech.
private final class AudibleFrameVoiceActivity: CohereLiveVoiceActivity, @unchecked Sendable {
    func reset() {}

    func probability(for frame: [Float]) throws -> Float {
        frame.contains { abs($0) > 0.01 } ? 1 : 0
    }
}

/// A model load that holds until the test releases it. Like `CohereEngine.init`, it does
/// not stop when its task is cancelled.
private final class HeldCohereLoad: Sendable {
    private let state = Mutex<(started: Bool, released: Bool, finished: Bool)>((false, false, false))

    var started: Bool { state.withLock { $0.started } }
    var finished: Bool { state.withLock { $0.finished } }

    func release() {
        state.withLock { $0.released = true }
    }

    func load(_ engine: FakeCohereEngine) async -> FakeCohereEngine {
        await wait()
        return engine
    }

    func wait() async {
        state.withLock { $0.started = true }
        while !state.withLock({ $0.released }) {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(5)) {
                    continuation.resume()
                }
            }
        }
        state.withLock { $0.finished = true }
    }
}

private final class FakeCohereDownloader: CohereModelDownloading, @unchecked Sendable {
    struct Request: Sendable {
        let url: URL
        let resumeData: Data?
        let taskKey: String
    }

    private let lock = Mutex<State>(State())
    private let handler: @Sendable (Request, URL, @escaping @Sendable (CohereDownloadProgress) -> Void) async throws -> URL

    private struct State {
        var requests: [Request] = []
        var cancelledKeys: [String] = []
    }

    init(
        handler: @escaping @Sendable (Request, URL, @escaping @Sendable (CohereDownloadProgress) -> Void) async throws -> URL
    ) {
        self.handler = handler
    }

    var requests: [Request] { lock.withLock { $0.requests } }
    var cancelledKeys: [String] { lock.withLock { $0.cancelledKeys } }

    func download(
        from url: URL,
        resumeData: Data?,
        taskKey: String,
        destinationURL: URL,
        onProgress: @escaping @Sendable (CohereDownloadProgress) -> Void
    ) async throws -> URL {
        let req = Request(url: url, resumeData: resumeData, taskKey: taskKey)
        lock.withLock { $0.requests.append(req) }
        return try await handler(req, destinationURL, onProgress)
    }

    func cancel(taskKey: String) {
        lock.withLock { $0.cancelledKeys.append(taskKey) }
    }

    func finishEventsWhenDelivered(_ completion: @escaping @Sendable () -> Void) {
        completion()
    }
}

// MARK: - Helpers

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func gitBlobSHA1Hex(_ data: Data) -> String {
    var hasher = Insecure.SHA1()
    hasher.update(data: Data("blob \(data.count)\0".utf8))
    hasher.update(data: data)
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

private func makeTempDir(prefix: String = "cohere-test") throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeTinySpec(configData: Data, weightsData: Data) -> CohereModelSpec {
    CohereModelSpec(
        id: "cohere-transcribe-2.0-nano",
        displayName: "Cohere Transcribe 2 Nano",
        familyName: "Cohere Nano",
        repository: "CohereLabs/cohere-transcribe-2.0-nano",
        repositorySlug: "cohere-transcribe-2.0-nano",
        revision: "5c711e69110b7a9759876fe2e1ad4d831ab7bdc8",
        modelCardURL: CohereModelCatalog.nano.modelCardURL,
        measuredPeakBytes: CohereModelCatalog.nanoMeasuredPeakBytes,
        minimumPhysicalMemoryBytes: 5_500_000_000,
        requiredFreeSpaceBytes: 1_900_000_000,
        expectedConvertedBytes: CohereModelCatalog.nano.expectedConvertedBytes,
        files: [
            CohereModelFile(
                name: "config.json",
                expectedBytes: Int64(configData.count),
                checksum: .gitBlobSHA1(gitBlobSHA1Hex(configData)),
                isWeightsFile: false
            ),
            CohereModelFile(
                name: "model.safetensors",
                expectedBytes: Int64(weightsData.count),
                checksum: .sha256(sha256Hex(weightsData)),
                isWeightsFile: true
            ),
        ]
    )
}

// MARK: - 1. Routing & Fallback Rules

@Suite("Cohere routing and fallback rules")
@MainActor
struct CohereRoutingTests {
    private func makeGates(
        platformEnabled: Bool = true,
        deviceSupported: Bool = true,
        modelReady: Bool = true,
        modelLoaded: Bool = false,
        availableMemoryBytes: Int = 2 * 1024 * 1024 * 1024,
        thermalState: ProcessInfo.ThermalState = .nominal
    ) -> CohereRoutingGates {
        CohereRoutingGates(
            isPlatformEnabled: { platformEnabled },
            isDeviceSupported: { deviceSupported },
            isModelReady: { modelReady },
            isModelLoaded: { modelLoaded },
            availableMemoryBytes: { availableMemoryBytes },
            thermalState: { thermalState }
        )
    }

    @Test("All 14 supported locales route to Cohere when all gates pass")
    func supportedLocalesRouteToCohere() async {
        let resolver = VoiceInputRouteResolver(cohereGates: makeGates()) { _, _ in true }
        let supported = [
            "ar-SA", "de-DE", "el-GR", "en-US", "es-ES", "fr-FR", "it-IT",
            "ja-JP", "ko-KR", "nl-NL", "pl-PL", "pt-BR", "vi-VN",
            "zh", "zh-Hans", "zh-CN", "zh-SG",
        ]
        for id in supported {
            let route = await resolver.resolveRoute(
                selection: .init(mode: .onDevice, onDeviceModel: .cohereNano),
                serverDictationAvailable: true,
                locale: Locale(identifier: id),
                fallback: .classicDictation
            )
            #expect(route.engine == .cohere, "Expected .cohere for \(id)")
            #expect(route.cohereFallbackReason == nil)
        }
    }

    @Test("Traditional Chinese, Cantonese, and unsupported keyboard languages fall back to Apple (never server)")
    func unsupportedLocalesFallBackToApple() async {
        let resolver = VoiceInputRouteResolver(cohereGates: makeGates()) { engine, _ in
            engine == .classicDictation
        }
        let excluded = ["zh-Hant", "zh-Hant-TW", "zh-TW", "zh-HK", "zh-MO", "yue", "yue-HK", "th-TH", "ru-RU", "hi-IN", "sv-SE"]
        for id in excluded {
            let route = await resolver.resolveRoute(
                selection: .init(mode: .onDevice, onDeviceModel: .cohereNano),
                serverDictationAvailable: true,
                locale: Locale(identifier: id),
                fallback: .classicDictation
            )
            #expect(route.engine == .classicDictation, "Expected Apple fallback for \(id), never server")
            #expect(route.cohereFallbackReason == .localeUnsupported)
        }
    }

    @Test("Unsupported device falls back to Apple (never server)")
    func unsupportedDeviceFallsBackToApple() async {
        let resolver = VoiceInputRouteResolver(cohereGates: makeGates(deviceSupported: false)) { engine, _ in
            engine == .modernSpeech
        }
        let route = await resolver.resolveRoute(
            selection: .init(mode: .onDevice, onDeviceModel: .cohereNano),
            serverDictationAvailable: true,
            locale: Locale(identifier: "en-US"),
            fallback: .classicDictation
        )
        #expect(route.engine == .modernSpeech)
        #expect(route.cohereFallbackReason == .deviceUnsupported)
    }

    @Test("Mac Catalyst (platform disabled) falls back to Apple (never server)")
    func disabledPlatformFallsBackToApple() async {
        let resolver = VoiceInputRouteResolver(cohereGates: makeGates(platformEnabled: false)) { engine, _ in
            engine == .classicDictation
        }
        let route = await resolver.resolveRoute(
            selection: .init(mode: .onDevice, onDeviceModel: .cohereNano),
            serverDictationAvailable: true,
            locale: Locale(identifier: "en-US"),
            fallback: .classicDictation
        )
        #expect(route.engine == .classicDictation)
        #expect(route.cohereFallbackReason == .platformDisabled)
    }

    @Test("Model not ready falls back to Apple (never server)")
    func modelNotReadyFallsBackToApple() async {
        let resolver = VoiceInputRouteResolver(cohereGates: makeGates(modelReady: false)) { engine, _ in
            engine == .classicDictation
        }
        let route = await resolver.resolveRoute(
            selection: .init(mode: .onDevice, onDeviceModel: .cohereNano),
            serverDictationAvailable: true,
            locale: Locale(identifier: "en-US"),
            fallback: .classicDictation
        )
        #expect(route.engine == .classicDictation)
        #expect(route.cohereFallbackReason == .modelNotReady)
    }

    @Test("Memory gate enforces 1.5x measuredPeakBytes threshold when not loaded, and skips check when loaded")
    func memoryGateEnforcesHeadroom() async {
        let threshold = CohereModelCatalog.requiredAvailableMemoryBytes(for: .nano)
        #expect(CohereModelCatalog.nano.measuredPeakBytes == CohereModelCatalog.nanoMeasuredPeakBytes)
        #expect(threshold == CohereModelCatalog.nanoMeasuredPeakBytes * 3 / 2)

        // Not loaded + low memory -> fallback with .insufficientMemory reason.
        let below = VoiceInputRouteResolver(
            cohereGates: makeGates(modelLoaded: false, availableMemoryBytes: threshold - 1)
        ) { engine, _ in engine == .classicDictation }
        let belowRoute = await below.resolveRoute(
            selection: .init(mode: .onDevice, onDeviceModel: .cohereNano),
            serverDictationAvailable: true,
            locale: Locale(identifier: "en-US"),
            fallback: .classicDictation
        )
        #expect(belowRoute.engine == .classicDictation)
        #expect(belowRoute.cohereFallbackReason == .insufficientMemory)

        // Loaded model + low free memory -> still Cohere (never counts loaded weights against itself).
        let loadedLowMem = VoiceInputRouteResolver(
            cohereGates: makeGates(modelLoaded: true, availableMemoryBytes: 400_000_000)
        ) { engine, _ in engine == .classicDictation }
        let loadedRoute = await loadedLowMem.resolveRoute(
            selection: .init(mode: .onDevice, onDeviceModel: .cohereNano),
            serverDictationAvailable: true,
            locale: Locale(identifier: "en-US"),
            fallback: .classicDictation
        )
        #expect(loadedRoute.engine == .cohere)
        #expect(loadedRoute.cohereFallbackReason == nil)

        // Not loaded + at threshold -> Cohere.
        let atThreshold = VoiceInputRouteResolver(
            cohereGates: makeGates(modelLoaded: false, availableMemoryBytes: threshold)
        ) { engine, _ in engine == .classicDictation }
        let atThresholdRoute = await atThreshold.resolveRoute(
            selection: .init(mode: .onDevice, onDeviceModel: .cohereNano),
            serverDictationAvailable: true,
            locale: Locale(identifier: "en-US"),
            fallback: .classicDictation
        )
        #expect(atThresholdRoute.engine == .cohere)
        #expect(atThresholdRoute.cohereFallbackReason == nil)
    }

    @Test("VoiceInputManager records fallback_reason in telemetry when Cohere falls back on low memory, and routes to Cohere when already loaded")
    func managerRecordsFallbackReasonInTelemetry() async {
        let threshold = CohereModelCatalog.requiredAvailableMemoryBytes(for: .nano)
        let appleProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        let cohereProvider = MockVoiceProvider(id: .cohere, engine: .cohere)
        let registry = VoiceProviderRegistry(providers: [appleProvider, cohereProvider])

        // 1. Not loaded + low memory -> Apple fallback with fallback_reason = insufficient_memory.
        let fallbackResolver = VoiceInputRouteResolver(
            cohereGates: makeGates(modelLoaded: false, availableMemoryBytes: threshold - 1),
            isAvailable: { engine, _ in engine == .classicDictation }
        )
        let fallbackManager = VoiceInputManager(
            providerRegistry: registry,
            routeResolver: fallbackResolver,
            systemAccess: MockVoiceInputSystemAccess()
        )
        fallbackManager.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))

        let fallbackEvents = Mutex<[TelemetryEventPayload]>([])
        await Telemetry.$_observerForTesting.withValue({ payload in
            fallbackEvents.withLock { $0.append(payload) }
        }) {
            await fallbackManager.prewarm(keyboardLanguage: "en-US", source: "test")
        }

        let fallbackPrewarm = fallbackEvents.withLock { $0 }.first { $0.name == "app.dictation_prewarm" }
        #expect(fallbackPrewarm?.tags?["voice_engine"] == "dictation")
        #expect(fallbackPrewarm?.tags?["fallback_reason"] == "insufficient_memory")

        // 2. Loaded model + low memory -> stays on Cohere with no fallback_reason.
        let loadedResolver = VoiceInputRouteResolver(
            cohereGates: makeGates(modelLoaded: true, availableMemoryBytes: 300_000_000),
            isAvailable: { engine, _ in engine == .classicDictation }
        )
        let loadedManager = VoiceInputManager(
            providerRegistry: registry,
            routeResolver: loadedResolver,
            systemAccess: MockVoiceInputSystemAccess()
        )
        loadedManager.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))

        let loadedEvents = Mutex<[TelemetryEventPayload]>([])
        await Telemetry.$_observerForTesting.withValue({ payload in
            loadedEvents.withLock { $0.append(payload) }
        }) {
            await loadedManager.prewarm(keyboardLanguage: "en-US", source: "test")
        }

        let loadedPrewarm = loadedEvents.withLock { $0 }.first { $0.name == "app.dictation_prewarm" }
        #expect(loadedPrewarm?.tags?["voice_engine"] == "cohere")
        #expect(loadedPrewarm?.tags?["fallback_reason"] == nil)
    }

    @Test("Thermal serious and critical fall back to Apple; nominal and fair allow Cohere")
    func thermalGateRules() async {
        for (state, expected): (ProcessInfo.ThermalState, VoiceInputManager.TranscriptionEngine) in [
            (.nominal, .cohere),
            (.fair, .cohere),
            (.serious, .classicDictation),
            (.critical, .classicDictation),
        ] {
            let resolver = VoiceInputRouteResolver(cohereGates: makeGates(thermalState: state)) { engine, _ in
                engine == .classicDictation
            }
            let route = await resolver.resolveRoute(
                selection: .init(mode: .onDevice, onDeviceModel: .cohereNano),
                serverDictationAvailable: true,
                locale: Locale(identifier: "en-US"),
                fallback: .classicDictation
            )
            #expect(route.engine == expected, "Thermal \(state.rawValue)")
            if expected == .cohere {
                #expect(route.cohereFallbackReason == nil)
            } else {
                #expect(route.cohereFallbackReason == .thermal)
            }
        }
    }

    @Test("Router awaits in-flight device support probe instead of falling back with device_unsupported")
    func routerAwaitsInFlightDeviceProbe() async throws {
        // 1. Supported device: probe blocked at launch must NOT fall back to Apple with .deviceUnsupported.
        let supportedDir = try makeTempDir(prefix: "cohere-probe-route-ok")
        defer { try? FileManager.default.removeItem(at: supportedDir) }
        try Data("ready\n".utf8).write(to: supportedDir.appendingPathComponent(CohereConverter.readyMarkerFileName))

        let supportedGate = DispatchSemaphore(value: 0)
        var supportedSignaled = false
        defer { if !supportedSignaled { supportedGate.signal() } }

        let supportedStore = CohereModelStore(
            factory: CohereEngineFactory(
                support: {
                    supportedGate.wait()
                    return (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024)
                },
                load: { _ in FakeCohereEngine() },
                convert: { _, _, _ in }
            ),
            storageDirectory: supportedDir,
            isPlatformEnabled: true
        )
        #expect(supportedStore.deviceSupport == .unknown)
        #expect(supportedStore.isNanoReady)

        let supportedResolver = VoiceInputRouteResolver(
            cohereGates: .live(modelStore: supportedStore, isModelLoaded: { true })
        ) { engine, _ in engine == .classicDictation }

        let supportedRouteTask = Task {
            await supportedResolver.resolveRoute(
                selection: .init(mode: .onDevice, onDeviceModel: .cohereNano),
                serverDictationAvailable: true,
                locale: Locale(identifier: "en-US"),
                fallback: .classicDictation
            )
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(supportedStore.deviceSupport == .unknown)

        supportedSignaled = true
        supportedGate.signal()
        let supportedRoute = await supportedRouteTask.value
        #expect(supportedRoute.engine == .cohere)
        #expect(supportedRoute.cohereFallbackReason == nil)
        #expect(supportedStore.deviceSupport == .supported)

        // 2. Unsupported device: probe resolves false -> Apple fallback with .deviceUnsupported.
        let unsupportedDir = try makeTempDir(prefix: "cohere-probe-route-no")
        defer { try? FileManager.default.removeItem(at: unsupportedDir) }
        try Data("ready\n".utf8).write(to: unsupportedDir.appendingPathComponent(CohereConverter.readyMarkerFileName))

        let unsupportedGate = DispatchSemaphore(value: 0)
        var unsupportedSignaled = false
        defer { if !unsupportedSignaled { unsupportedGate.signal() } }

        let unsupportedStore = CohereModelStore(
            factory: CohereEngineFactory(
                support: {
                    unsupportedGate.wait()
                    return (metal4: false, physicalMemory: 4 * 1024 * 1024 * 1024)
                },
                load: { _ in FakeCohereEngine() },
                convert: { _, _, _ in }
            ),
            storageDirectory: unsupportedDir,
            isPlatformEnabled: true
        )
        #expect(unsupportedStore.deviceSupport == .unknown)

        let unsupportedResolver = VoiceInputRouteResolver(
            cohereGates: .live(modelStore: unsupportedStore, isModelLoaded: { true })
        ) { engine, _ in engine == .classicDictation }

        let unsupportedRouteTask = Task {
            await unsupportedResolver.resolveRoute(
                selection: .init(mode: .onDevice, onDeviceModel: .cohereNano),
                serverDictationAvailable: true,
                locale: Locale(identifier: "en-US"),
                fallback: .classicDictation
            )
        }
        unsupportedSignaled = true
        unsupportedGate.signal()
        let unsupportedRoute = await unsupportedRouteTask.value
        #expect(unsupportedRoute.engine == .classicDictation)
        #expect(unsupportedRoute.cohereFallbackReason == .deviceUnsupported)
        #expect(unsupportedStore.deviceSupport == .unsupported)
    }

    @Test("Device support requires Metal 4 and >= 6 GB class memory")
    func deviceSupportFence() {
        #expect(CohereModelCatalog.isDeviceSupported(support: (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024)))
        #expect(CohereModelCatalog.isDeviceSupported(support: (metal4: true, physicalMemory: 6 * 1024 * 1024 * 1024)))
        #expect(!CohereModelCatalog.isDeviceSupported(support: (metal4: true, physicalMemory: 4 * 1024 * 1024 * 1024)))
        #expect(!CohereModelCatalog.isDeviceSupported(support: (metal4: false, physicalMemory: 8 * 1024 * 1024 * 1024)))
    }
}

// MARK: - 2. Settings On-Device Model List

@Suite("Cohere Settings Voice page", .serialized)
@MainActor
struct CohereSettingsVoiceTests {
    private typealias Selection = AppPreferences.Voice.DictationEngineSelection
    private static let cohere = Selection(mode: .onDevice, onDeviceModel: .cohereNano)
    private static let readyState = CohereModelStore.State.ready(bytes: CohereModelCatalog.nano.expectedConvertedBytes)
    /// The catalog's one Cohere model: Settings names and sizes it from here.
    private static let spec = CohereModelCatalog.nano
    private static let downloadSize = CohereModelStore.formattedSize(spec.totalDownloadBytes)
    private static let onDiskSize = CohereModelStore.formattedSize(spec.expectedConvertedBytes)
    /// The download and the size kept on the device are named apart: they differ.
    private static let sizes = "\(downloadSize) download · \(onDiskSize) on \(UIDevice.current.model)"

    private func makePage(
        modelStore: CohereModelStore,
        selection: Selection = cohere,
        showsCohere: Bool = true,
        serverDictation: Bool = true
    ) throws -> (page: SettingsVoiceViewController, window: UIWindow, cleanup: () -> Void) {
        let savedEngine = AppPreferences.Voice.engineSelection
        let savedReply = AppPreferences.Voice.replyMode
        AppPreferences.Voice.setEngineSelection(selection)
        let serverStore = ServerStore()
        let credentials = ServerCredentials(
            host: "mac-studio.test", port: 7749, token: "sk_test", name: "mac-studio", serverFingerprint: "sha256:cohere-settings"
        )
        let server = try #require(PairedServer(from: credentials, sortOrder: 0))
        serverStore.replaceServersForPreview([server])
        let coordinator = ConnectionCoordinator(serverStore: serverStore)
        #expect(coordinator.restoreActiveServer(server.id))
        coordinator.connection(for: server.id)?.setSplitStreamCapabilitiesForTesting(
            dictationStream: serverDictation, pluginSidebar: []
        )
        let root = makeTestAppRoot(coordinator: coordinator)
        let page = SettingsVoiceViewController(root: root, modelStore: modelStore, showsCohere: showsCohere)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 1000)
        window.rootViewController = page
        window.makeKeyAndVisible()
        return (page, window, {
            AppPreferences.Voice.setEngineSelection(savedEngine)
            AppPreferences.Voice.setReplyMode(savedReply)
            window.isHidden = true
            window.rootViewController = nil
        })
    }

    private func makePage(
        state: CohereModelStore.State,
        selection: Selection = cohere,
        showsCohere: Bool = true,
        serverDictation: Bool = true
    ) throws -> (page: SettingsVoiceViewController, window: UIWindow, cleanup: () -> Void) {
        try makePage(
            modelStore: CohereModelStore.preview(state: state),
            selection: selection,
            showsCohere: showsCohere,
            serverDictation: serverDictation
        )
    }

    /// A model row's own button: its identifier, label, value and traits are what VoiceOver reads.
    private func row(
        _ model: AppPreferences.Voice.OnDeviceModel,
        in page: SettingsVoiceViewController
    ) async -> UIButton? {
        let id = model == .apple ? "settings.voice.models.apple" : "settings.voice.models.nano"
        _ = await waitForMainActorCondition { accessibilityView(id: id, in: cell(for: .model(model), in: page)) != nil }
        return accessibilityView(id: id, in: cell(for: .model(model), in: page)) as? UIButton
    }

    private func action(in page: SettingsVoiceViewController) -> UIButton? {
        accessibilityView(id: "settings.voice.models.nano.action", in: cell(for: .model(.cohereNano), in: page)) as? UIButton
    }

    private func engineButton(in page: SettingsVoiceViewController) -> UIButton? {
        accessibilityView(id: "settings.voice.engine", in: cell(for: .engine, in: page)) as? UIButton
    }

    /// Calls a UIAlertAction's handler, as a tap on its button would.
    private func press(_ title: String, in alert: UIAlertController) throws {
        let action = try #require(alert.actions.first { $0.title == title }, "no \(title) button")
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let block = try #require(action.value(forKey: "handler") as AnyObject?)
        unsafeBitCast(block, to: Handler.self)(action)
    }

    private static func labels(in view: UIView) -> [UILabel] {
        view.subviews.flatMap { ($0 as? UILabel).map { [$0] } ?? labels(in: $0) }
    }

    private func footers(in page: SettingsVoiceViewController) -> [String] {
        page.view.layoutIfNeeded()
        page.collectionView.layoutIfNeeded()
        let kind = UICollectionView.elementKindSectionFooter
        return page.collectionView.indexPathsForVisibleSupplementaryElements(ofKind: kind)
            .sorted { $0.section < $1.section }
            .compactMap { indexPath in
                if let linkFooter = page.collectionView.supplementaryView(forElementKind: kind, at: indexPath) as? ListLinkFooterCell {
                    return linkFooter.footerText
                }
                return (page.collectionView.supplementaryView(forElementKind: kind, at: indexPath) as? UICollectionViewListCell)
                    .flatMap { ($0.contentConfiguration as? UIListContentConfiguration)?.text }
            }
    }

    private func cell(
        for item: SettingsVoiceViewController.Item,
        in page: SettingsVoiceViewController
    ) -> UICollectionViewCell? {
        page.view.layoutIfNeeded()
        page.collectionView.layoutIfNeeded()
        return page.indexPath(for: item).flatMap { page.collectionView.cellForItem(at: $0) }
    }

    private func accessibilityView(
        id: String,
        in cell: UICollectionViewCell?
    ) -> UIView? {
        guard let elements = cell?.accessibilityElements as? [UIView] else { return nil }
        return elements.first { $0.accessibilityIdentifier == id }
    }

    @Test("The Cohere row's status line and action say what each store state means while Cohere is chosen")
    func nanoRowAllStates() async throws {
        let cases: [(CohereModelStore.State, String, String?)] = [
            (.notDownloaded, "\(Self.sizes)\nNot downloaded · Apple dictates until ready", "Download \(Self.spec.spokenName), \(Self.downloadSize)"),
            (
                .downloading(progress: 0.34, downloadedBytes: 312_000_000, totalBytes: CohereModelCatalog.nano.totalDownloadBytes),
                "Downloading · 312 of \(Self.downloadSize) · Apple until ready", "Cancel download"
            ),
            (.converting(progress: 0.64), "Preparing · 64% · Apple until ready", "Cancel preparation"),
            (Self.readyState, "Ready · \(Self.onDiskSize) on this \(UIDevice.current.model)", "More actions, \(Self.spec.spokenName)"),
            (
                .failed(reason: "Download stopped. Check your connection.", resumable: true, keptBytes: 312_000_000),
                "Download stopped. Check your connection. Apple dictates until ready.", "Resume \(Self.spec.spokenName) download"
            ),
            (
                .failed(reason: "Download couldn’t be verified. Try again.", resumable: false, keptBytes: 0),
                "Download couldn’t be verified. Try again. Apple dictates until ready.", "Retry \(Self.spec.spokenName) download"
            ),
        ]

        for (state, expectedStatus, expectedActionLabel) in cases {
            let h = try makePage(state: state)
            defer { h.cleanup() }
            let nano = try #require(await row(.cohereNano, in: h.page), "\(state)")
            #expect(nano.accessibilityLabel == Self.spec.spokenName)
            #expect(nano.accessibilityValue == "More accurate. 14 languages., \(expectedStatus)", "\(state)")
            #expect(nano.accessibilityTraits.contains(.selected))
            #expect(!nano.accessibilityTraits.contains(.notEnabled))
            let titles = Self.labels(in: try #require(cell(for: .model(.cohereNano), in: h.page))).compactMap(\.text)
            #expect(titles.contains(Self.spec.displayName))

            let button = try #require(action(in: h.page), "Expected action button for state \(state)")
            #expect(button.accessibilityLabel == expectedActionLabel)
            #expect(button.bounds.width >= 44, "Action button width < 44pt for \(state): \(button.bounds.width)")
            #expect(button.bounds.height >= 44, "Action button height < 44pt for \(state): \(button.bounds.height)")
            if case .ready = state {
                let menuTitles = button.menu?.children.compactMap { ($0 as? UIAction)?.title } ?? []
                #expect(menuTitles == ["Delete Model"])
            }
            // While downloading or preparing, VoiceOver reads the bar with its percentage.
            let progress = cell(for: .model(.cohereNano), in: h.page)?.accessibilityElements?
                .compactMap { $0 as? UIProgressView }.first
            switch state {
            case .downloading:
                #expect(try #require(progress).accessibilityLabel == "Download progress")
                #expect(try #require(progress).accessibilityValue?.isEmpty == false)
            case .converting:
                #expect(try #require(progress).accessibilityLabel == "Preparation progress")
                #expect(try #require(progress).accessibilityValue?.isEmpty == false)
            default:
                #expect(progress == nil, "\(state)")
            }
        }
    }

    @Test("With Apple chosen, the Cohere row says only its own state: Apple is not standing in for it")
    func nanoRowWhenAppleIsChosen() async throws {
        let apple = Selection(mode: .onDevice, onDeviceModel: .apple)
        for (state, expectedStatus) in [
            (CohereModelStore.State.notDownloaded, Self.sizes),
            (.downloading(progress: 0.34, downloadedBytes: 312_000_000, totalBytes: CohereModelCatalog.nano.totalDownloadBytes), "Downloading · 312 of \(Self.downloadSize)"),
        ] {
            let h = try makePage(state: state, selection: apple)
            defer { h.cleanup() }
            let nano = try #require(await row(.cohereNano, in: h.page))
            #expect(nano.accessibilityValue == "More accurate. 14 languages., \(expectedStatus)")
            #expect(!nano.accessibilityTraits.contains(.selected))
            let appleRow = try #require(await row(.apple, in: h.page))
            #expect(appleRow.accessibilityTraits.contains(.selected))
            #expect(appleRow.accessibilityValue == "Built in. Starts fastest. Less accurate, more languages.")
        }
        #expect(SettingsVoiceViewController.downloadedText(312_000_000, of: 916_000_000) == "312 of 916 MB")
    }

    @Test("The checkmark follows the selection, and tapping a ready model chooses it")
    func checkmarkFollowsTheSelection() async throws {
        let h = try makePage(state: Self.readyState, selection: .init(mode: .onDevice, onDeviceModel: .apple))
        defer { h.cleanup() }
        #expect(try #require(await row(.apple, in: h.page)).accessibilityTraits.contains(.selected))
        #expect(try #require(await row(.cohereNano, in: h.page)).accessibilityTraits.contains(.selected) == false)

        try #require(await row(.cohereNano, in: h.page)).sendActions(for: .touchUpInside)
        #expect(AppPreferences.Voice.engineSelection == Self.cohere)
        #expect(await waitForMainActorCondition {
            accessibilityView(id: "settings.voice.models.nano", in: cell(for: .model(.cohereNano), in: h.page))?
                .accessibilityTraits.contains(.selected) == true
        })
        #expect(try #require(await row(.apple, in: h.page)).accessibilityTraits.contains(.selected) == false)

        try #require(await row(.apple, in: h.page)).sendActions(for: .touchUpInside)
        #expect(AppPreferences.Voice.engineSelection == Selection(mode: .onDevice, onDeviceModel: .apple))
    }

    @Test("Download chooses the model, from the pill and from the row body alike")
    func downloadChoosesTheModel() async throws {
        let apple = Selection(mode: .onDevice, onDeviceModel: .apple)
        for tapsRow in [false, true] {
            let h = try makePage(state: .notDownloaded, selection: apple)
            defer { h.cleanup() }
            let target = tapsRow ? await row(.cohereNano, in: h.page) : action(in: h.page)
            try #require(target).sendActions(for: .touchUpInside)
            #expect(
                await waitForMainActorCondition(timeout: .seconds(3)) { AppPreferences.Voice.engineSelection == Self.cohere },
                "tapsRow=\(tapsRow)"
            )
            #expect(await waitForMainActorCondition {
                accessibilityView(id: "settings.voice.models.nano", in: cell(for: .model(.cohereNano), in: h.page))?
                    .accessibilityValue?.hasSuffix("Not downloaded · Apple dictates until ready") == true
            })
        }
    }

    @Test("Deleting the chosen model moves the checkmark to Apple")
    func deleteMovesTheCheckmarkToApple() async throws {
        let h = try makePage(state: Self.readyState)
        defer { h.cleanup() }
        let menuButton = try #require(action(in: h.page))
        let deleteAction = try #require(menuButton.menu?.children.compactMap { $0 as? UIAction }.first { $0.title == "Delete Model" })
        deleteAction.performWithSender(menuButton, target: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { h.page.presentedViewController is UIAlertController })
        let sheet = try #require(h.page.presentedViewController as? UIAlertController)
        #expect(sheet.title == "Delete \(Self.spec.displayName)? It frees \(Self.onDiskSize). You can download it again.")
        try press("Delete Model", in: sheet)
        sheet.dismiss(animated: false)
        #expect(AppPreferences.Voice.engineSelection == Selection(mode: .onDevice, onDeviceModel: .apple))
        #expect(await waitForMainActorCondition {
            accessibilityView(id: "settings.voice.models.apple", in: cell(for: .model(.apple), in: h.page))?
                .accessibilityTraits.contains(.selected) == true
        })
    }

    @Test("Server keeps the model list; its footer says when the model is used, and the Cohere fallback sentence stays off")
    func serverKeepsTheModelSection() async throws {
        let h = try makePage(state: Self.readyState, selection: .init(mode: .remote, onDeviceModel: .cohereNano))
        defer { h.cleanup() }
        #expect(try #require(await row(.cohereNano, in: h.page)).accessibilityTraits.contains(.selected))
        #expect(engineButton(in: h.page)?.accessibilityValue == "Server")
        #expect(await waitForMainActorCondition {
            footers(in: h.page).contains {
                $0.contains("The model below is used when Engine is On-device or the server has no dictation.")
            }
        })
        #expect(!footers(in: h.page).contains { $0.contains("A take also uses Apple") })
        #expect(footers(in: h.page).contains { $0 == "\(Self.spec.familyName) comes from Cohere Labs on Hugging Face (Apache 2.0)." })
    }

    @Test("Server on a server without dictation shows On-device and the chosen model, which is what dictates")
    func serverWithoutDictationShowsTheChosenModel() async throws {
        let h = try makePage(
            state: Self.readyState,
            selection: .init(mode: .remote, onDeviceModel: .cohereNano),
            serverDictation: false
        )
        defer { h.cleanup() }
        #expect(try #require(await row(.cohereNano, in: h.page)).accessibilityTraits.contains(.selected))
        let engine = try #require(engineButton(in: h.page))
        #expect(engine.accessibilityValue == "On-device")
        #expect(KitMenuRow.actions(of: engine).map(\.title) == ["On-device"])
        #expect(await waitForMainActorCondition {
            footers(in: h.page).contains { $0.hasPrefix("This server has no dictation, so the model below dictates on this") }
                && footers(in: h.page).contains { $0.contains("short on memory, too hot, or your keyboard is in a language \(Self.spec.familyName) doesn't know.") }
        })
        #expect(AppPreferences.Voice.engineSelection.mode == .remote, "the stored Server choice is kept")
    }

    @Test("The Cohere fallback sentence shows only while Cohere dictates here")
    func fallbackSentenceOnlyWhileCohereIsChosen() {
        let name = Self.spec.familyName
        #expect(name == "Cohere Nano")
        #expect(SettingsVoiceViewController.modelsFooter(spec: Self.spec, cohereDictates: true, deviceName: "iPhone") ==
            "A take also uses Apple when the iPhone is short on memory, too hot, or your keyboard is in a language \(name) doesn't know. \(name) comes from Cohere Labs on Hugging Face (Apache 2.0).")
        #expect(SettingsVoiceViewController.modelsFooter(spec: Self.spec, cohereDictates: false, deviceName: "iPhone") ==
            "\(name) comes from Cohere Labs on Hugging Face (Apache 2.0).")
    }

    @Test("At accessibility text sizes the action drops below the text")
    func actionDropsBelowTextAtAccessibilitySizes() async throws {
        let h = try makePage(state: .notDownloaded)
        defer { h.cleanup() }
        h.window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            if let indexPath = h.page.indexPath(for: .model(.cohereNano)) {
                h.page.collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
            }
            guard let nanoCell = cell(for: .model(.cohereNano), in: h.page) else { return false }
            nanoCell.layoutIfNeeded()
            guard let button = action(in: h.page),
                  let status = Self.labels(in: nanoCell).first(where: { $0.text?.hasPrefix(Self.sizes) == true }) else { return false }
            return button.convert(button.bounds, to: nanoCell).minY >= status.convert(status.bounds, to: nanoCell).maxY
        })
    }

    @Test("Delete confirmation popover anchors to the ellipsis action button rather than the full cell")
    func deleteConfirmationAnchorsToEllipsisButton() async throws {
        let h = try makePage(state: Self.readyState)
        defer { h.cleanup() }
        _ = await row(.cohereNano, in: h.page)
        let menuButton = try #require(action(in: h.page))
        let deleteAction = try #require(menuButton.menu?.children.compactMap { $0 as? UIAction }.first { $0.title == "Delete Model" })

        deleteAction.performWithSender(menuButton, target: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            h.page.presentedViewController is UIAlertController
        })
        let alert = try #require(h.page.presentedViewController as? UIAlertController)
        #expect(alert.popoverPresentationController?.sourceView === menuButton)
        alert.dismiss(animated: false)
    }

    @Test("A device that cannot run Cohere dims its row with the reason once and checks Apple; Catalyst hides the list")
    func unsupportedAndCatalystHiding() async throws {
        // A stored Cohere choice on a device that cannot run it: Apple is checked, as it dictates.
        let unsupported = try makePage(state: .unsupported(reason: CohereModelStore.unsupportedReasonText))
        defer { unsupported.cleanup() }
        let nano = try #require(await row(.cohereNano, in: unsupported.page))
        #expect(nano.accessibilityTraits.contains(.notEnabled))
        #expect(!nano.accessibilityTraits.contains(.selected))
        #expect(nano.accessibilityValue == "More accurate. 14 languages., Needs a newer \(UIDevice.current.model) with more memory")
        #expect(try #require(await row(.apple, in: unsupported.page)).accessibilityTraits.contains(.selected))
        #expect(action(in: unsupported.page) == nil)
        // The reason stays readable; only the title and description dim.
        let labels = Self.labels(in: try #require(cell(for: .model(.cohereNano), in: unsupported.page)))
        #expect(labels.first { $0.text?.hasPrefix("Needs a newer") == true }?.alpha == 1)
        #expect(labels.first { $0.text == Self.spec.displayName }.map { $0.alpha < 1 } == true)
        #expect(!footers(in: unsupported.page).contains { $0.contains("Cohere") }, "the row says the reason once")

        // Catalyst (`showsCohere: false`): no model list; the engine menu keeps On-device and Server.
        let catalyst = try makePage(state: .notDownloaded, showsCohere: false)
        defer { catalyst.cleanup() }
        #expect(await waitForMainActorCondition { engineButton(in: catalyst.page) != nil })
        let macBtn = try #require(engineButton(in: catalyst.page))
        #expect(KitMenuRow.actions(of: macBtn).map(\.title) == ["Server", "On-device"])
        #expect(macBtn.accessibilityValue == "On-device")
        #expect(catalyst.page.indexPath(for: .model(.apple)) == nil)
        #expect(catalyst.page.indexPath(for: .model(.cohereNano)) == nil)
    }

    @Test("Settings never flashes unsupported copy while the background device probe is still running")
    func settingsDoesNotFlashUnsupportedWhileProbeInFlight() async throws {
        let dir = try makeTempDir(prefix: "cohere-settings-probe")
        defer { try? FileManager.default.removeItem(at: dir) }

        let gate = DispatchSemaphore(value: 0)
        var signaled = false
        defer { if !signaled { gate.signal() } }

        let store = CohereModelStore(
            factory: CohereEngineFactory(
                support: {
                    gate.wait()
                    return (metal4: false, physicalMemory: 4 * 1024 * 1024 * 1024)
                },
                load: { _ in FakeCohereEngine() },
                convert: { _, _, _ in }
            ),
            storageDirectory: dir,
            isPlatformEnabled: true
        )
        #expect(store.deviceSupport == .unknown)

        let h = try makePage(modelStore: store)
        defer { h.cleanup() }

        let whileProbing = try #require(await row(.cohereNano, in: h.page))
        #expect(store.deviceSupport == .unknown)
        #expect(!whileProbing.accessibilityTraits.contains(.notEnabled))
        #expect(whileProbing.accessibilityTraits.contains(.selected))
        #expect(!(whileProbing.accessibilityValue?.contains("Needs a newer") ?? false))

        // Once the probe confirms the device is unsupported, the row dims and gives the reason.
        signaled = true
        gate.signal()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            store.deviceSupport == .unsupported && store.state.isUnsupported
        })
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            guard let nano = accessibilityView(id: "settings.voice.models.nano", in: cell(for: .model(.cohereNano), in: h.page)) else {
                return false
            }
            return nano.accessibilityTraits.contains(.notEnabled)
                && nano.accessibilityValue?.contains("Needs a newer") == true
        })
    }
}

// MARK: - 3. CohereModelStore State Machine

@Suite("CohereModelStore state machine")
@MainActor
struct CohereModelStoreTests {
    @Test("Happy path downloads, verifies SHA-256 & git blob SHA-1, converts, deletes bf16, excludes backup")
    func fullDownloadVerifyConvertLifecycle() async throws {
        let dir = try makeTempDir(prefix: "cohere-happy")
        defer { try? FileManager.default.removeItem(at: dir) }

        let configData = Data(#"{"model_type":"cohere_asr"}"#.utf8)
        let weightsData = Data(repeating: 0xAB, count: 4096)
        let spec = makeTinySpec(configData: configData, weightsData: weightsData)

        let downloader = FakeCohereDownloader { req, dst, onProgress in
            let payload = req.url.lastPathComponent == "config.json" ? configData : weightsData
            try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try payload.write(to: dst)
            onProgress(CohereDownloadProgress(bytesWritten: Int64(payload.count), totalBytesExpected: Int64(payload.count)))
            return dst
        }

        let convertedOutputDirs = Mutex<[URL]>([])
        let factory = CohereEngineFactory(
            support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
            load: { _ in FakeCohereEngine() },
            convert: { _, outputDir, progress in
                convertedOutputDirs.withLock { $0.append(outputDir) }
                progress(0.5)
                try Data(repeating: 0xCD, count: 1024).write(to: outputDir.appendingPathComponent("weights.q8"))
                progress(1.0)
            }
        )

        let events = Mutex<[TelemetryEventPayload]>([])
        let store = CohereModelStore(
            spec: spec,
            factory: factory,
            downloader: downloader,
            storageDirectory: dir,
            availableDiskSpace: { 4_000_000_000 },
            isExpensiveNetwork: { false },
            isAppForeground: { true },
            isPlatformEnabled: true
        )
        #expect(store.state == .notDownloaded)

        try await Telemetry.$_observerForTesting.withValue({ payload in
            events.withLock { $0.append(payload) }
        }) {
            store.startDownload()
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) { store.state.isReady })
        }

        // Single staging layer: converter receives storageDirectory directly (no converted.partial).
        #expect(convertedOutputDirs.withLock { $0 } == [dir])
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("converted.partial").path))

        // Converted file present, bf16 model.safetensors deleted, excluded from backup
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("weights.q8").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("config.json").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("staging/model.safetensors").path))
        let excluded = try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        #expect(excluded == true)

        // Telemetry emitted for download and convert
        let recorded = events.withLock { $0 }.filter { $0.name == "app.cohere_model" }
        #expect(recorded.contains { $0.tags?["phase"] == "download" && $0.tags?["status"] == "ok" })
        #expect(recorded.contains { $0.tags?["phase"] == "convert" && $0.tags?["status"] == "ok" })

        // Delete removes directory and calls unload hook
        var deleteHookCalled = false
        store.onWillDeleteModel = { deleteHookCalled = true }
        store.deleteModel()
        #expect(deleteHookCalled)
        #expect(store.state == .notDownloaded)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test("Background download stops at .downloaded until foreground calls startConversionIfNeeded")
    func backgroundDownloadDefersConversionUntilForeground() async throws {
        let dir = try makeTempDir(prefix: "cohere-bg")
        defer { try? FileManager.default.removeItem(at: dir) }

        let configData = Data("{}".utf8)
        let weightsData = Data(repeating: 0x11, count: 512)
        let spec = makeTinySpec(configData: configData, weightsData: weightsData)

        let downloader = FakeCohereDownloader { req, dst, _ in
            let payload = req.url.lastPathComponent == "config.json" ? configData : weightsData
            try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try payload.write(to: dst)
            return dst
        }

        var foreground = false
        let factory = CohereEngineFactory(
            support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
            load: { _ in FakeCohereEngine() },
            convert: { _, outputDir, progress in
                try Data("q8".utf8).write(to: outputDir.appendingPathComponent("weights.q8"))
                progress(1.0)
            }
        )

        let store = CohereModelStore(
            spec: spec,
            factory: factory,
            downloader: downloader,
            storageDirectory: dir,
            availableDiskSpace: { 4_000_000_000 },
            isExpensiveNetwork: { false },
            isAppForeground: { foreground },
            isPlatformEnabled: true
        )

        store.startDownload()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { store.state == .downloaded })

        foreground = true
        store.startConversionIfNeeded()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { store.state.isReady })
    }

    @Test("Resume data is saved on failure, passed on resume, and falls back to /resolve/ if expired")
    func resumeAndExpiredRedirectFallback() async throws {
        let dir = try makeTempDir(prefix: "cohere-resume")
        defer { try? FileManager.default.removeItem(at: dir) }

        let configData = Data("{}".utf8)
        let weightsData = Data(repeating: 0x22, count: 1024)
        let spec = makeTinySpec(configData: configData, weightsData: weightsData)

        let attempt = Mutex(0)
        let savedToken = Data("resume-token".utf8)
        let downloader = FakeCohereDownloader { req, dst, _ in
            if req.url.lastPathComponent == "config.json" {
                try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                try configData.write(to: dst)
                return dst
            }
            let n = attempt.withLock { v -> Int in
                v += 1
                return v
            }
            if n == 1 {
                throw CohereDownloadFailure.network(
                    message: "the network connection was lost.",
                    resumeData: savedToken,
                    keptBytes: 512
                )
            }
            if n == 2 {
                // Simulate expired CDN redirect rejecting resumeData.
                #expect(req.resumeData == savedToken)
                throw CohereDownloadFailure.httpStatus(code: 403, resumeData: nil, keptBytes: 0)
            }
            // Third attempt restarts cleanly from canonical /resolve/ URL with nil resumeData.
            #expect(req.resumeData == nil)
            #expect(req.url.absoluteString.contains("/resolve/\(spec.revision)/model.safetensors"))
            try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try weightsData.write(to: dst)
            return dst
        }

        let factory = CohereEngineFactory(
            support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
            load: { _ in FakeCohereEngine() },
            convert: { _, outputDir, _ in
                try Data("q8".utf8).write(to: outputDir.appendingPathComponent("weights.q8"))
            }
        )

        let store = CohereModelStore(
            spec: spec,
            factory: factory,
            downloader: downloader,
            storageDirectory: dir,
            availableDiskSpace: { 4_000_000_000 },
            isExpensiveNetwork: { false },
            isAppForeground: { true },
            isPlatformEnabled: true
        )

        store.startDownload()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            if case .failed(_, let resumable, let kept) = store.state {
                return resumable && kept > 0
            }
            return false
        })

        store.startDownload()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { store.state.isReady })
        #expect(attempt.withLock { $0 } == 3)
    }

    @Test("Transient network error during resume preserves resume data and kept bytes without restarting")
    func transientNetworkErrorKeepsResumeData() async throws {
        let dir = try makeTempDir(prefix: "cohere-resume-transient")
        defer { try? FileManager.default.removeItem(at: dir) }

        let configData = Data("{}".utf8)
        let weightsData = Data(repeating: 0x24, count: 1024)
        let spec = makeTinySpec(configData: configData, weightsData: weightsData)

        let attempt = Mutex(0)
        let savedToken = Data("kept-resume-token".utf8)
        let downloader = FakeCohereDownloader { req, dst, _ in
            if req.url.lastPathComponent == "config.json" {
                try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                try configData.write(to: dst)
                return dst
            }
            let n = attempt.withLock { v -> Int in
                v += 1
                return v
            }
            if n == 1 {
                throw CohereDownloadFailure.network(
                    message: "The network connection was lost.",
                    urlErrorCode: NSURLErrorNetworkConnectionLost,
                    resumeData: savedToken,
                    keptBytes: 512
                )
            }
            if n == 2 {
                // Transient offline failure while resuming: must NOT discard savedToken or restart!
                #expect(req.resumeData == savedToken)
                throw CohereDownloadFailure.network(
                    message: "The Internet connection appears to be offline.",
                    urlErrorCode: NSURLErrorNotConnectedToInternet,
                    resumeData: nil,
                    keptBytes: 0
                )
            }
            // Third attempt must STILL pass the preserved savedToken (never discarded).
            #expect(req.resumeData == savedToken)
            try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try weightsData.write(to: dst)
            return dst
        }

        let factory = CohereEngineFactory(
            support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
            load: { _ in FakeCohereEngine() },
            convert: { _, outputDir, _ in
                try Data("q8".utf8).write(to: outputDir.appendingPathComponent("weights.q8"))
            }
        )

        let store = CohereModelStore(
            spec: spec,
            factory: factory,
            downloader: downloader,
            storageDirectory: dir,
            availableDiskSpace: { 4_000_000_000 },
            isExpensiveNetwork: { false },
            isAppForeground: { true },
            isPlatformEnabled: true
        )

        // Attempt 1 drops with savedToken and 512 kept bytes.
        store.startDownload()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            if case .failed(let reason, let resumable, let kept) = store.state {
                return resumable && kept >= 512 && reason.contains("Download stopped. Check your connection.")
            }
            return false
        })

        // Attempt 2 fails transiently offline: resume data & kept bytes stay intact, no automatic restart.
        store.startDownload()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            attempt.withLock { $0 } == 2 && {
                if case .failed(_, let resumable, let kept) = store.state {
                    return resumable && kept >= 512
                }
                return false
            }()
        })
        #expect(attempt.withLock { $0 } == 2, "Transient error must not auto-restart from scratch")

        // Attempt 3 resumes using the preserved savedToken and completes.
        store.startDownload()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { store.state.isReady })
        #expect(attempt.withLock { $0 } == 3)
    }

    @Test("HTTP 410 and non-resumable URL errors discard resume data and restart from /resolve/")
    func invalidResumeErrorsRestartFromScratch() async throws {
        let failures: [CohereDownloadFailure] = [
            .httpStatus(code: 410, resumeData: nil, keptBytes: 0),
            .network(
                message: "Cannot decode download",
                urlErrorCode: NSURLErrorDownloadDecodingFailedToComplete,
                resumeData: nil,
                keptBytes: 0
            ),
        ]

        for invalidResumeFailure in failures {
            let dir = try makeTempDir(prefix: "cohere-resume-410")
            defer { try? FileManager.default.removeItem(at: dir) }

            let configData = Data("{}".utf8)
            let weightsData = Data(repeating: 0x29, count: 512)
            let spec = makeTinySpec(configData: configData, weightsData: weightsData)
            let savedToken = Data("stale-token".utf8)
            let attempt = Mutex(0)

            let downloader = FakeCohereDownloader { req, dst, _ in
                if req.url.lastPathComponent == "config.json" {
                    try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try configData.write(to: dst)
                    return dst
                }
                let n = attempt.withLock { v -> Int in
                    v += 1
                    return v
                }
                if n == 1 {
                    throw CohereDownloadFailure.network(
                        message: "lost",
                        urlErrorCode: NSURLErrorNetworkConnectionLost,
                        resumeData: savedToken,
                        keptBytes: 256
                    )
                }
                if n == 2 {
                    #expect(req.resumeData == savedToken)
                    throw invalidResumeFailure
                }
                #expect(req.resumeData == nil)
                #expect(req.url.absoluteString.contains("/resolve/\(spec.revision)/model.safetensors"))
                try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                try weightsData.write(to: dst)
                return dst
            }

            let factory = CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in FakeCohereEngine() },
                convert: { _, outputDir, _ in
                    try Data("q8".utf8).write(to: outputDir.appendingPathComponent("weights.q8"))
                }
            )

            let store = CohereModelStore(
                spec: spec,
                factory: factory,
                downloader: downloader,
                storageDirectory: dir,
                availableDiskSpace: { 4_000_000_000 },
                isExpensiveNetwork: { false },
                isAppForeground: { true },
                isPlatformEnabled: true
            )

            store.startDownload()
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                if case .failed(_, true, _) = store.state { true } else { false }
            })
            store.startDownload()
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) { store.state.isReady })
            #expect(attempt.withLock { $0 } == 3)
        }
    }

    @Test("Hash mismatch deletes corrupt file and transitions to non-resumable failed state")
    func hashMismatchFailsAndDeletes() async throws {
        let dir = try makeTempDir(prefix: "cohere-hash")
        defer { try? FileManager.default.removeItem(at: dir) }

        let configData = Data("{}".utf8)
        let weightsData = Data(repeating: 0x33, count: 1024)
        let spec = makeTinySpec(configData: configData, weightsData: weightsData)

        let downloader = FakeCohereDownloader { req, dst, _ in
            try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            if req.url.lastPathComponent == "config.json" {
                try configData.write(to: dst)
            } else {
                // Corrupt payload!
                try Data(repeating: 0xFF, count: 1024).write(to: dst)
            }
            return dst
        }

        let factory = CohereEngineFactory(
            support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
            load: { _ in FakeCohereEngine() },
            convert: { _, _, _ in }
        )

        let store = CohereModelStore(
            spec: spec,
            factory: factory,
            downloader: downloader,
            storageDirectory: dir,
            availableDiskSpace: { 4_000_000_000 },
            isExpensiveNetwork: { false },
            isAppForeground: { true },
            isPlatformEnabled: true
        )

        store.startDownload()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            if case .failed(let reason, let resumable, _) = store.state {
                return !resumable && reason.contains("verified")
            }
            return false
        })
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("staging/model.safetensors.part").path))
    }

    @Test("Insufficient disk space blocks download before starting network request, and re-checks before converting")
    func insufficientDiskSpaceRefusesDownload() async throws {
        let dir = try makeTempDir(prefix: "cohere-space")
        defer { try? FileManager.default.removeItem(at: dir) }

        let downloader = FakeCohereDownloader { _, dst, _ in dst }
        let factory = CohereEngineFactory(
            support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
            load: { _ in FakeCohereEngine() },
            convert: { _, _, _ in }
        )
        let store = CohereModelStore(
            factory: factory,
            downloader: downloader,
            storageDirectory: dir,
            availableDiskSpace: { 1_500_000_000 }, // < 1.6 GB
            isExpensiveNetwork: { false },
            isAppForeground: { true },
            isPlatformEnabled: true
        )

        store.startDownload()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            if case .failed(let reason, let resumable, _) = store.state {
                return !resumable && reason.contains("storage")
            }
            return false
        })
        #expect(downloader.requests.isEmpty)

        // Also verify free space is re-checked right before conversion after background download.
        let convDir = try makeTempDir(prefix: "cohere-conv-space")
        defer { try? FileManager.default.removeItem(at: convDir) }
        let configData = Data("{}".utf8)
        let weightsData = Data(repeating: 0x44, count: 512)
        let tinySpec = makeTinySpec(configData: configData, weightsData: weightsData)
        let freeSpace = Mutex<Int64>(3_000_000_000)
        var foreground = false
        let convertCalled = Mutex(false)

        let convDownloader = FakeCohereDownloader { req, dst, _ in
            let payload = req.url.lastPathComponent == "config.json" ? configData : weightsData
            try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try payload.write(to: dst)
            return dst
        }
        let convStore = CohereModelStore(
            spec: tinySpec,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in FakeCohereEngine() },
                convert: { _, _, _ in convertCalled.withLock { $0 = true } }
            ),
            downloader: convDownloader,
            storageDirectory: convDir,
            availableDiskSpace: { freeSpace.withLock { $0 } },
            isExpensiveNetwork: { false },
            isAppForeground: { foreground },
            isPlatformEnabled: true
        )

        convStore.startDownload()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { convStore.state == .downloaded })

        // Free space drops below conversion threshold before returning to foreground.
        freeSpace.withLock { $0 = 400_000_000 }
        foreground = true
        let events = Mutex<[TelemetryEventPayload]>([])
        await Telemetry.$_observerForTesting.withValue({ payload in
            events.withLock { $0.append(payload) }
        }) {
            convStore.startConversionIfNeeded()
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                if case .failed(let reason, let resumable, _) = convStore.state {
                    return resumable && reason.contains("storage")
                }
                return false
            })
        }
        #expect(!convertCalled.withLock { $0 })
        #expect(events.withLock { $0 }.contains {
            $0.name == "app.cohere_model"
                && $0.tags?["phase"] == "convert"
                && $0.tags?["error_kind"] == "insufficient_space"
        })
    }

    @Test("Cancel mid-conversion stops child task and leaves no Ready marker or partial files")
    func cancelMidConversionCleansUpAllArtifacts() async throws {
        let dir = try makeTempDir(prefix: "cohere-cancel-conv")
        defer { try? FileManager.default.removeItem(at: dir) }
        let converterPartial = dir.deletingLastPathComponent()
            .appendingPathComponent(dir.lastPathComponent + ".partial", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: converterPartial) }

        let configData = Data("{}".utf8)
        let weightsData = Data(repeating: 0x55, count: 512)
        let spec = makeTinySpec(configData: configData, weightsData: weightsData)

        let downloader = FakeCohereDownloader { req, dst, _ in
            let payload = req.url.lastPathComponent == "config.json" ? configData : weightsData
            try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try payload.write(to: dst)
            return dst
        }

        let startedConversion = Mutex(false)
        let sawCancellation = Mutex(false)
        let factory = CohereEngineFactory(
            support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
            load: { _ in FakeCohereEngine() },
            convert: { _, outputDir, progress in
                let partial = outputDir.deletingLastPathComponent()
                    .appendingPathComponent(outputDir.lastPathComponent + ".partial", isDirectory: true)
                try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
                try Data("partial-weights".utf8).write(to: partial.appendingPathComponent("weights.bin"))
                progress(0.25)
                startedConversion.withLock { $0 = true }
                let deadline = ContinuousClock.now + .seconds(5)
                while ContinuousClock.now < deadline {
                    if Task.isCancelled {
                        sawCancellation.withLock { $0 = true }
                        try? FileManager.default.removeItem(at: partial)
                        throw CancellationError()
                    }
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
        )

        let store = CohereModelStore(
            spec: spec,
            factory: factory,
            downloader: downloader,
            storageDirectory: dir,
            availableDiskSpace: { 4_000_000_000 },
            isExpensiveNetwork: { false },
            isAppForeground: { true },
            isPlatformEnabled: true
        )

        store.startDownload()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { startedConversion.withLock { $0 } })
        store.cancel()

        #expect(store.state == .notDownloaded)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { sawCancellation.withLock { $0 } })
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(".cohere-ready").path))
        #expect(!FileManager.default.fileExists(atPath: converterPartial.path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("staging").path))
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test("Background task expiration handler signals cancel and ends background task itself")
    func backgroundTaskExpirationCancelsAndEndsTask() async throws {
        let dir = try makeTempDir(prefix: "cohere-bg-expire")
        defer { try? FileManager.default.removeItem(at: dir) }

        let configData = Data("{}".utf8)
        let weightsData = Data(repeating: 0x66, count: 512)
        let spec = makeTinySpec(configData: configData, weightsData: weightsData)

        let downloader = FakeCohereDownloader { req, dst, _ in
            let payload = req.url.lastPathComponent == "config.json" ? configData : weightsData
            try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try payload.write(to: dst)
            return dst
        }

        let expirationHandlerBox = Mutex<(@Sendable () -> Void)?>(nil)
        let endedTaskIDs = Mutex<[UIBackgroundTaskIdentifier]>([])
        let expectedTaskID = UIBackgroundTaskIdentifier(rawValue: 42)
        let conversionStarted = Mutex(false)
        let sawCancellation = Mutex(false)

        let factory = CohereEngineFactory(
            support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
            load: { _ in FakeCohereEngine() },
            convert: { _, _, _ in
                conversionStarted.withLock { $0 = true }
                let deadline = ContinuousClock.now + .seconds(5)
                while ContinuousClock.now < deadline {
                    if Task.isCancelled {
                        sawCancellation.withLock { $0 = true }
                        throw CancellationError()
                    }
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
        )

        let store = CohereModelStore(
            spec: spec,
            factory: factory,
            downloader: downloader,
            storageDirectory: dir,
            availableDiskSpace: { 4_000_000_000 },
            isExpensiveNetwork: { false },
            isAppForeground: { true },
            isPlatformEnabled: true,
            beginBackgroundTask: { _, onExpire in
                expirationHandlerBox.withLock { $0 = onExpire }
                return expectedTaskID
            },
            endBackgroundTask: { id in
                endedTaskIDs.withLock { $0.append(id) }
            }
        )

        store.startDownload()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            conversionStarted.withLock { $0 } && expirationHandlerBox.withLock { $0 != nil }
        })

        // Trigger expiration synchronously: it must end the background task immediately AND cancel conversion.
        let onExpire = try #require(expirationHandlerBox.withLock { $0 })
        onExpire()

        #expect(endedTaskIDs.withLock { $0 } == [expectedTaskID])
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            sawCancellation.withLock { $0 } && store.state == .downloaded
        })
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(".cohere-ready").path))
        // Defer must not double-end the already-ended background task.
        #expect(endedTaskIDs.withLock { $0 } == [expectedTaskID])
    }

    @Test("Swapped-in model folder restores Ready without post-swap marker write and ignores post-swap background expiration")
    func swappedInFolderRestoresReadyAndIgnoresPostSwapExpiration() async throws {
        let dir = try makeTempDir(prefix: "cohere-atomic-swap")
        defer { try? FileManager.default.removeItem(at: dir) }
        let converterPartial = dir.deletingLastPathComponent()
            .appendingPathComponent(dir.lastPathComponent + ".partial", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: converterPartial) }

        let configData = Data("{}".utf8)
        let weightsData = Data(repeating: 0x88, count: 512)
        let spec = makeTinySpec(configData: configData, weightsData: weightsData)

        let downloader = FakeCohereDownloader { req, dst, _ in
            let payload = req.url.lastPathComponent == "config.json" ? configData : weightsData
            try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try payload.write(to: dst)
            return dst
        }

        let expirationHandlerBox = Mutex<(@Sendable () -> Void)?>(nil)
        let factory = CohereEngineFactory(
            support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
            load: { _ in FakeCohereEngine() },
            convert: { _, outputDir, progress in
                let fm = FileManager.default
                let partial = outputDir.deletingLastPathComponent()
                    .appendingPathComponent(outputDir.lastPathComponent + ".partial", isDirectory: true)
                try fm.createDirectory(at: partial, withIntermediateDirectories: true)
                try Data("packed-weights".utf8).write(to: partial.appendingPathComponent("weights.bin"))
                try Data("ready\n".utf8).write(
                    to: partial.appendingPathComponent(CohereConverter.readyMarkerFileName),
                    options: .atomic
                )
                _ = try fm.replaceItemAt(outputDir, withItemAt: partial)
                // Simulate background grace expiring immediately after the atomic swap.
                expirationHandlerBox.withLock { $0 }?()
                progress(1.0)
            }
        )

        let store = CohereModelStore(
            spec: spec,
            factory: factory,
            downloader: downloader,
            storageDirectory: dir,
            availableDiskSpace: { 4_000_000_000 },
            isExpensiveNetwork: { false },
            isAppForeground: { true },
            isPlatformEnabled: true,
            beginBackgroundTask: { _, onExpire in
                expirationHandlerBox.withLock { $0 = onExpire }
                return UIBackgroundTaskIdentifier(rawValue: 99)
            },
            endBackgroundTask: { _ in }
        )

        store.startDownload()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { store.state.isReady })
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(CohereConverter.readyMarkerFileName).path))

        // Restoring a fresh store from the swapped-in folder is immediately Ready.
        let restored = CohereModelStore(
            spec: spec,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in FakeCohereEngine() },
                convert: { _, _, _ in }
            ),
            storageDirectory: dir,
            isPlatformEnabled: true
        )
        #expect(restored.state.isReady)
    }

    @Test("Catalyst never probes factory.support(), and iOS probes support off the main thread")
    func platformCheckBeforeSupportAndOffMainThreadProbe() async throws {
        let catDir = try makeTempDir(prefix: "cohere-cat")
        defer { try? FileManager.default.removeItem(at: catDir) }
        let catalystProbeCount = Mutex(0)
        let catalystStore = CohereModelStore(
            factory: CohereEngineFactory(
                support: {
                    catalystProbeCount.withLock { $0 += 1 }
                    return (metal4: true, physicalMemory: 16 * 1024 * 1024 * 1024)
                },
                load: { _ in FakeCohereEngine() },
                convert: { _, _, _ in }
            ),
            storageDirectory: catDir,
            isPlatformEnabled: false
        )
        #expect(catalystStore.state.isUnsupported)
        #expect(catalystStore.deviceSupport == .unsupported)
        #expect(catalystProbeCount.withLock { $0 } == 0)

        let iosDir = try makeTempDir(prefix: "cohere-ios-probe")
        defer { try? FileManager.default.removeItem(at: iosDir) }
        let probedOnMainThread = Mutex<Bool?>(nil)
        let iosStore = CohereModelStore(
            factory: CohereEngineFactory(
                support: {
                    probedOnMainThread.withLock { $0 = Thread.isMainThread }
                    return (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024)
                },
                load: { _ in FakeCohereEngine() },
                convert: { _, _, _ in }
            ),
            storageDirectory: iosDir,
            isPlatformEnabled: true
        )
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            probedOnMainThread.withLock { $0 != nil } && iosStore.deviceSupport == .supported
        })
        #expect(probedOnMainThread.withLock { $0 } == false)
    }

    @Test("formattedSize formats megabyte model sizes as whole megabytes")
    func formattedSizeUsesWholeMegabytes() {
        #expect(CohereModelStore.formattedSize(CohereModelCatalog.nano.totalDownloadBytes) == "916 MB")
        #expect(CohereModelStore.formattedSize(CohereModelCatalog.nano.expectedConvertedBytes) == "548 MB")
        #expect(CohereModelStore.formattedSize(CohereModelCatalog.nano.requiredFreeSpaceBytes) == "1.6 GB")
    }

    @Test("Download progress publishes only when the whole percent changes")
    func downloadProgressPublishesWholePercentOnly() async throws {
        let dir = try makeTempDir(prefix: "cohere-pct")
        defer { try? FileManager.default.removeItem(at: dir) }

        let weightsData = Data(repeating: 0x77, count: 1_000)
        let spec = CohereModelSpec(
            id: "cohere-transcribe-2.0-nano",
            displayName: "Cohere Transcribe 2 Nano",
            familyName: "Cohere Nano",
            repository: "CohereLabs/cohere-transcribe-2.0-nano",
            repositorySlug: "cohere-transcribe-2.0-nano",
            revision: "5c711e69110b7a9759876fe2e1ad4d831ab7bdc8",
            modelCardURL: CohereModelCatalog.nano.modelCardURL,
            measuredPeakBytes: CohereModelCatalog.nanoMeasuredPeakBytes,
            minimumPhysicalMemoryBytes: 5_500_000_000,
            requiredFreeSpaceBytes: 1_900_000_000,
            expectedConvertedBytes: CohereModelCatalog.nano.expectedConvertedBytes,
            files: [
                CohereModelFile(
                    name: "model.safetensors",
                    expectedBytes: 1_000,
                    checksum: .sha256(sha256Hex(weightsData)),
                    isWeightsFile: true
                ),
            ]
        )

        let gate = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let downloader = FakeCohereDownloader { _, dst, onProgress in
            // Emit 10.1%, 10.4%, 10.9% (all 10%) -> only 101 bytes should publish.
            onProgress(CohereDownloadProgress(bytesWritten: 101, totalBytesExpected: 1_000))
            onProgress(CohereDownloadProgress(bytesWritten: 104, totalBytesExpected: 1_000))
            onProgress(CohereDownloadProgress(bytesWritten: 109, totalBytesExpected: 1_000))
            await withCheckedContinuation { cont in
                gate.withLock { $0 = cont }
            }
            // Emit 11.2% -> must publish 112 bytes.
            onProgress(CohereDownloadProgress(bytesWritten: 112, totalBytesExpected: 1_000))
            try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try weightsData.write(to: dst)
            return dst
        }

        let store = CohereModelStore(
            spec: spec,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in FakeCohereEngine() },
                convert: { _, outputDir, _ in
                    try Data("q8".utf8).write(to: outputDir.appendingPathComponent("weights.q8"))
                }
            ),
            downloader: downloader,
            storageDirectory: dir,
            availableDiskSpace: { 4_000_000_000 },
            isExpensiveNetwork: { false },
            isAppForeground: { true },
            isPlatformEnabled: true
        )

        store.startDownload()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            gate.withLock { $0 != nil } && {
                if case .downloading(_, let bytes, _) = store.state {
                    return bytes > 0
                }
                return false
            }()
        })
        // Sub-percent updates 104 and 109 must have been suppressed; downloadedBytes stays at 101.
        if case .downloading(_, let bytes, _) = store.state {
            #expect(bytes == 101)
        } else {
            Issue.record("Expected .downloading state, got \(store.state)")
        }

        gate.withLock { cont in
            cont?.resume()
            cont = nil
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { store.state.isReady })
    }

    @Test("Download errors map to short sentence-case copy without raw system error text")
    func downloadErrorMappingUsesShortSentenceCaseCopy() {
        let lost = CohereModelStore.userFacingDownloadErrorMessage(
            for: .network(
                message: "The Internet connection appears to be offline.",
                urlErrorCode: NSURLErrorNotConnectedToInternet,
                resumeData: nil,
                keptBytes: 312_000_000
            ),
            keptBytes: 312_000_000
        )
        #expect(lost == "Download stopped. Check your connection. 312 MB kept.")

        let timeout = CohereModelStore.userFacingDownloadErrorMessage(
            for: .network(
                message: "The request timed out.",
                urlErrorCode: NSURLErrorTimedOut,
                resumeData: nil,
                keptBytes: 0
            ),
            keptBytes: 0
        )
        #expect(timeout == "Download timed out. Check your connection.")

        let busy = CohereModelStore.userFacingDownloadErrorMessage(
            for: .httpStatus(code: 503, resumeData: nil, keptBytes: 0),
            keptBytes: 0
        )
        #expect(busy == "Download server is busy. Try again later.")

        let clientErr = CohereModelStore.userFacingDownloadErrorMessage(
            for: .httpStatus(code: 404, resumeData: nil, keptBytes: 0),
            keptBytes: 0
        )
        #expect(clientErr == "Download couldn\u{2019}t be completed. Try again.")
    }

    @Test("Unsupported device initializes as .unsupported")
    func unsupportedDeviceState() async throws {
        let dir = try makeTempDir(prefix: "cohere-unsup")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CohereModelStore(
            factory: .live,
            storageDirectory: dir,
            isPlatformEnabled: true
        )
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { store.state.isUnsupported })
        #expect(store.deviceSupport == .unsupported)
    }

    /// v1 and v2 are older installs (v2 is the bf16-encoder model, whose 8-bit decoder cannot be
    /// re-quantized exactly), and a newer version is unknown: each is wiped so Download converts once.
    @Test(
        "Converted folder of another format version is wiped on restore and lands in .notDownloaded",
        arguments: [1, 2, CohereConverter.currentFormatVersion + 1]
    )
    func otherVersionInstallIsWipedOnRestore(version: Int) throws {
        let dir = try makeTempDir(prefix: "cohere-v\(version)-stale")
        defer { try? FileManager.default.removeItem(at: dir) }

        let staleManifest = #"{"version":\#(version),"format":"nano8","totalWeightBytes":8,"tensors":[]}"#
        try Data(staleManifest.utf8).write(to: dir.appendingPathComponent("cohere-packed.json"))
        try Data(repeating: 0x11, count: 64).write(to: dir.appendingPathComponent("weights.bin"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("config.json"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("tokenizer.json"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("processor_config.json"))
        try Data("ready\n".utf8).write(to: dir.appendingPathComponent(".cohere-ready"))

        let factory = CohereEngineFactory(
            support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
            load: { _ in FakeCohereEngine() },
            convert: { _, _, _ in }
        )
        let store = CohereModelStore(
            factory: factory,
            storageDirectory: dir,
            isPlatformEnabled: true
        )

        #expect(store.state == .notDownloaded)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test("Current-version converted folder on disk restores to .ready")
    func currentVersionInstallRestoresToReady() throws {
        let dir = try makeTempDir(prefix: "cohere-current-ready")
        defer { try? FileManager.default.removeItem(at: dir) }

        let manifest = #"{"version":\#(CohereConverter.currentFormatVersion),"format":"nano8","totalWeightBytes":8,"tensors":[]}"#
        try Data(manifest.utf8).write(to: dir.appendingPathComponent("cohere-packed.json"))
        let weights = Data(repeating: 0x22, count: 64)
        try weights.write(to: dir.appendingPathComponent("weights.bin"))
        try Data("ready\n".utf8).write(to: dir.appendingPathComponent(".cohere-ready"))

        let factory = CohereEngineFactory(
            support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
            load: { _ in FakeCohereEngine() },
            convert: { _, _, _ in }
        )
        let store = CohereModelStore(
            factory: factory,
            storageDirectory: dir,
            isPlatformEnabled: true
        )

        #expect(store.state.isReady)
        #expect(try Data(contentsOf: dir.appendingPathComponent("weights.bin")) == weights)
    }
}

// MARK: - 4. CohereVoiceProvider & CohereSession

@Suite("CohereVoiceProvider and CohereSession", .serialized)
@MainActor
struct CohereSessionTests {
    private func makeReadyStore(dir: URL) throws -> CohereModelStore {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("ready\n".utf8).write(to: dir.appendingPathComponent(".cohere-ready"))
        let factory = CohereEngineFactory(
            support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
            load: { _ in FakeCohereEngine() },
            convert: { _, _, _ in }
        )
        return CohereModelStore(
            factory: factory,
            storageDirectory: dir,
            isPlatformEnabled: true
        )
    }

    @Test("Stop path transcribes kept Float32 PCM with mode clean and yields replaceFinalTranscript")
    func sessionStopTranscribesAndYieldsFinal() async throws {
        let dir = try makeTempDir(prefix: "cohere-sess-ok")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let fakeEngine = FakeCohereEngine(result: .success("ship it tonight"))
        let expectedSamples: [Float] = [0.1, -0.2, 0.3, -0.4]

        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in fakeEngine },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal },
            isAppActive: { true },
            waitUntilAppActive: {},
            offlineFallback: ClosureOfflineFallback { _, _, _ in
                Issue.record("Apple fallback should not run on successful Cohere transcribe")
                return ""
            },
            audioSourceFactory: {
                FakeCohereCapture(samplesToDeliver: expectedSamples)
            }
        )

        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        try await provider.prewarm(request)
        #expect(provider.isEngineLoaded)

        let prep = try await provider.prepare(request)
        #expect(provider.lastPreparedModelPath == .warmCache)
        let session = try provider.makeSession(request, preparation: prep, clock: SystemDictationClock())
        _ = try await session.start()

        let collectTask = Task<[DictationEvent], Error> {
            var collected: [DictationEvent] = []
            for try await event in session.events {
                collected.append(event)
            }
            return collected
        }

        await session.stop()
        let events = try await collectTask.value
        #expect(events.count == 1)
        if case .replaceFinalTranscript(let text, let snap, _, _) = events.first {
            #expect(text == "ship it tonight")
            #expect(snap)
        } else {
            Issue.record("Expected replaceFinalTranscript event")
        }

        let calls = await fakeEngine.recordedCalls
        #expect(calls.count == 1)
        #expect(calls.first?.samples == expectedSamples)
        #expect(calls.first?.language == nil)
        #expect(calls.first?.mode == "clean")
        #expect(session.keptAudio == nil)

        let keepRequest = DictationTakeRequest(locale: Locale(identifier: "en-US"), keepAudio: true)
        let keepPrep = try await provider.prepare(keepRequest)
        let keepSession = try provider.makeSession(keepRequest, preparation: keepPrep, clock: SystemDictationClock())
        _ = try await keepSession.start()
        let keepDrain = Task { for try await _ in keepSession.events {} }
        await keepSession.stop()
        try await keepDrain.value
        let kept = try #require(keepSession.keptAudio)
        #expect(kept.sampleRate == 16_000)
        #expect(kept.pcm16 == DictationKeptAudio.fromFloat32(expectedSamples).pcm16)
    }

    @Test("A mid-take capture rebuild keeps the old engine's converter tail ahead of the new engine's audio")
    func rebuildKeepsTheConverterTail() async throws {
        let dir = try makeTempDir(prefix: "cohere-rebuild-tail")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let fakeEngine = FakeCohereEngine(result: .success("kept"))
        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in fakeEngine },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal },
            isAppActive: { true },
            waitUntilAppActive: {},
            offlineFallback: ClosureOfflineFallback { _, _, _ in
                Issue.record("Apple fallback should not run")
                return ""
            },
            audioSourceFactory: {
                FakeCohereCapture(samplesToDeliver: [0.1, 0.2], tail: [0.3], rebuildSamples: [0.4])
            }
        )
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        try await provider.prewarm(request)
        let session = try provider.makeSession(
            request, preparation: try await provider.prepare(request), clock: SystemDictationClock()
        )
        _ = try await session.start()
        // A route change mid-take: the ready haptic has played, so every sample heard since stays.
        try await session.rebuildCapture()
        let drain = Task { for try await _ in session.events {} }
        await session.stop()
        try await drain.value

        let calls = await fakeEngine.recordedCalls
        #expect(calls.first?.samples == [0.1, 0.2, 0.3, 0.4])
    }

    @Test("Choosing Cohere, loading its model and prewarming never open the mic or publish text")
    func enablingCohereOpensNoMic() async throws {
        let dir = try makeTempDir(prefix: "cohere-no-mic")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let engine = FakeCohereEngine(result: .success("words nobody said"))
        let captures = Mutex(0)
        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in engine },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal },
            isAppActive: { true },
            waitUntilAppActive: {},
            offlineFallback: ClosureOfflineFallback { _, _, _ in
                Issue.record("No take ran, so nothing may transcribe")
                return ""
            },
            audioSourceFactory: {
                captures.withLock { $0 += 1 }
                return FakeCohereCapture(samplesToDeliver: [])
            }
        )
        let system = MockVoiceInputSystemAccess()
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [
                provider,
                MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation),
            ]),
            routeResolver: VoiceInputRouteResolver(
                cohereGates: CohereRoutingGates(
                    isPlatformEnabled: { true },
                    isDeviceSupported: { true },
                    isModelReady: { true },
                    isModelLoaded: { false },
                    availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
                    thermalState: { .nominal }
                ),
                isAvailable: { _, _ in true }
            ),
            systemAccess: system
        )

        let events = Mutex<[String]>([])
        await Telemetry.$_observerForTesting.withValue({ payload in
            events.withLock { $0.append(payload.name) }
        }) {
            manager.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))
            await manager.prewarm(keyboardLanguage: "en-US", source: "test")
        }

        #expect(provider.isEngineLoaded, "the prewarm should have loaded the model")
        #expect(captures.withLock { $0 } == 0)
        #expect(system.activateAudioSessionCallCount == 0 && system.activateBuiltInAudioSessionCallCount == 0)
        #expect(manager.state == .idle)
        #expect(manager.currentTranscript.isEmpty)
        #expect(await engine.recordedWindowCalls.isEmpty)
        #expect(await engine.recordedCalls.isEmpty)
        let names = events.withLock { $0 }
        #expect(names.contains("app.dictation_prewarm"))
        for name in ["app.dictation_setup", "app.dictation_first_result", "app.dictation_mic_outside_take"] {
            #expect(!names.contains(name), "\(name) with no take")
        }
    }

    @Test("Cohere transcribe error falls back to Apple offline over kept PCM without losing take")
    func sessionErrorFallsBackToAppleOffline() async throws {
        let dir = try makeTempDir(prefix: "cohere-sess-err")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let fakeEngine = FakeCohereEngine(result: .failure(CohereError.metalCommandFailed("simulated GPU failure")))
        let expectedSamples: [Float] = [0.25, 0.5, -0.5]
        let fallbackAudio = Mutex<DictationKeptAudio?>(nil)
        let fallbackHints = Mutex<[String]>([])

        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in fakeEngine },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal },
            isAppActive: { true },
            waitUntilAppActive: {},
            offlineFallback: ClosureOfflineFallback { kept, _, vocabulary in
                fallbackAudio.withLock { $0 = kept }
                fallbackHints.withLock { $0 = vocabulary.phrases }
                return "saved by apple fallback"
            },
            audioSourceFactory: {
                FakeCohereCapture(samplesToDeliver: expectedSamples)
            }
        )

        // The take started without the dictionary; it arrived during the take.
        let (lateStream, lateContinuation) = AsyncStream.makeStream(of: DictationVocabulary.self)
        let request = DictationTakeRequest(
            locale: Locale(identifier: "en-US"), lateVocabulary: lateStream
        )
        let prep = try await provider.prepare(request)
        let session = try #require(
            provider.makeSession(request, preparation: prep, clock: SystemDictationClock()) as? CohereSession
        )
        _ = try await session.start()

        let collectTask = Task<[DictationEvent], Error> {
            var collected: [DictationEvent] = []
            for try await event in session.events { collected.append(event) }
            return collected
        }

        lateContinuation.yield(DictationVocabulary(phrases: ["Yuwp", "kypu"]))
        lateContinuation.finish()
        await session.stop()
        let events = try await collectTask.value
        #expect(fallbackAudio.withLock { $0 }?.pcm16 == DictationKeptAudio.fromFloat32(expectedSamples).pcm16)
        #expect(fallbackAudio.withLock { $0 }?.sampleRate == 16_000)
        #expect(fallbackHints.withLock { $0 } == ["Yuwp", "kypu"])
        if case .replaceFinalTranscript(let text, let snap, _, _) = events.first {
            #expect(text == "saved by apple fallback")
            #expect(snap)
        } else {
            Issue.record("Expected fallback replaceFinalTranscript")
        }
        // Failed while active: no retry, Apple's pass straight away.
        #expect(await fakeEngine.recordedCalls.count == 1)
        #expect(session.cohereMetrics?.finalPass == .batchError)
        #expect(session.cohereMetrics?.batchRetried == false)
    }

    @Test("Late vocabulary arriving during stop before Apple fallback still reaches SpeechAnalyzer")
    func lateVocabularyArrivingDuringStopReachesAppleOfflineFallback() async throws {
        let dir = try makeTempDir(prefix: "cohere-late-stop")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let (lateStream, lateContinuation) = AsyncStream.makeStream(of: DictationVocabulary.self)
        let fakeEngine = FakeCohereEngine(batchHandler: { _ in
            // Dictionary refresh lands while the Cohere batch pass is running, just before it fails.
            lateContinuation.yield(DictationVocabulary(phrases: ["Yuwp", "kypu"]))
            lateContinuation.finish()
            throw CohereError.metalCommandFailed("simulated GPU failure")
        })
        let fallbackHints = Mutex<[String]>([])

        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in fakeEngine },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal },
            isAppActive: { true },
            waitUntilAppActive: {},
            offlineFallback: ClosureOfflineFallback { _, _, vocabulary in
                fallbackHints.withLock { $0 = vocabulary.phrases }
                return "fallback with late hints"
            },
            audioSourceFactory: {
                FakeCohereCapture(samplesToDeliver: [0.25, 0.5, -0.5])
            }
        )

        let request = DictationTakeRequest(
            locale: Locale(identifier: "en-US"),
            vocabulary: DictationVocabulary(phrases: ["Stale"]),
            lateVocabulary: lateStream
        )
        let prep = try await provider.prepare(request)
        let session = try #require(
            provider.makeSession(request, preparation: prep, clock: SystemDictationClock()) as? CohereSession
        )
        _ = try await session.start()
        await session.stop()

        #expect(fallbackHints.withLock { $0 } == ["Yuwp", "kypu"])
    }

    /// A provider whose live engine says `"heat check"` every step, recording each window call.
    private func makeThermalProvider(
        store: CohereModelStore,
        engine: FakeCohereEngine,
        thermal: @escaping @Sendable () -> ProcessInfo.ThermalState,
        apple: @escaping @Sendable ([Float]) -> Void,
        capture: @escaping @MainActor @Sendable (FakeCohereCapture) -> Void
    ) -> CohereVoiceProvider {
        makeLiveProvider(store: store, load: { engine }, thermal: thermal, apple: apple, capture: capture)
    }

    /// A Cohere provider for live-take tests: `load` makes the engine, Apple's pass records its PCM.
    private func makeLiveProvider(
        store: CohereModelStore,
        load: @escaping @Sendable () -> FakeCohereEngine,
        thermal: @escaping @Sendable () -> ProcessInfo.ThermalState = { .nominal },
        isAppActive: @escaping @MainActor () -> Bool = { true },
        waitUntilAppActive: @escaping @MainActor () async -> Void = {},
        apple: @escaping @Sendable ([Float]) -> Void,
        stopLimits: CohereSession.StopLimits = CohereSession.StopLimits(),
        capture: @escaping @MainActor @Sendable (FakeCohereCapture) -> Void,
        preferredLanguages: [String] = [],
        voiceActivityFactory: @escaping @Sendable () -> (any CohereLiveVoiceActivity)? = { nil }
    ) -> CohereVoiceProvider {
        CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in load() },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: thermal,
            isAppActive: isAppActive,
            waitUntilAppActive: waitUntilAppActive,
            offlineFallback: ClosureOfflineFallback { kept, _, _ in
                apple(kept.float32Samples())
                return "apple final pass"
            },
            stopLimits: stopLimits,
            audioSourceFactory: {
                let cap = FakeCohereCapture(samplesToDeliver: [])
                capture(cap)
                return cap
            },
            preferredLanguages: { preferredLanguages },
            voiceActivityFactory: voiceActivityFactory
        )
    }

    private static let loudChunk: [Float] = (0 ..< 2_560).map { i in
        Float(0.25 * sin(2 * Float.pi * 440 * Float(i) / 16_000))
    }

    private static let silentChunk = [Float](repeating: 0, count: 2_560)

    @Test("Heat mid-take stops live decoding, keeps the shown text, and the Cohere batch pass makes the text at stop")
    func seriousHeatMidTakeStopsLiveAndUsesBatchPass() async throws {
        let dir = try makeTempDir(prefix: "cohere-heat-live")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let engine = FakeCohereEngine(result: .success("Heat check, done.")) { _, _ in
            CohereWindowResult(text: "heat check", tokens: [1, 2])
        }
        let thermal = Mutex<ProcessInfo.ThermalState>(.nominal)
        let appleSamples = Mutex<[Float]?>(nil)
        var activeCapture: FakeCohereCapture?
        let provider = makeThermalProvider(
            store: store,
            engine: engine,
            thermal: { thermal.withLock { $0 } },
            apple: { samples in appleSamples.withLock { $0 = samples } }
        ) { activeCapture = $0 }

        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        let prep = try await provider.prepare(request)
        let session = try #require(
            provider.makeSession(request, preparation: prep, clock: SystemDictationClock()) as? CohereSession
        )
        _ = try await session.start()
        let events = Mutex<[DictationEvent]>([])
        let collectTask = Task<Void, Error> {
            for try await event in session.events { events.withLock { $0.append(event) } }
        }

        let capture = try #require(activeCapture)
        try await push(capture, chunks: 4, stepping: engine)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            events.withLock { events in
                events.contains { event in
                    if case .replaceFinalTranscript(_, let snap, let committed, _) = event {
                        return !snap && committed == "heat"
                    }
                    return false
                }
            }
        })
        let decodesBeforeHeat = await engine.recordedWindowCalls.count

        // The device heats to .serious; the next step sees it and live decoding stops for good,
        // even after it cools to .fair while the person keeps talking.
        thermal.withLock { $0 = .serious }
        capture.pushSamples(Self.loudChunk)
        try await Task.sleep(for: .milliseconds(60))
        thermal.withLock { $0 = .fair }
        for _ in 0 ..< 3 {
            capture.pushSamples(Self.loudChunk)
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(await engine.recordedWindowCalls.count == decodesBeforeHeat)
        let liveEvents = events.withLock { $0 }
        if case .replaceFinalTranscript(let text, false, _, _) = liveEvents.last {
            #expect(text == "heat check")
        } else {
            Issue.record("Expected the live text to stay shown after the heat stop")
        }

        await session.stop()
        try await collectTask.value

        #expect(appleSamples.withLock { $0 } == nil)
        let batch = await engine.recordedCalls
        #expect(batch.count == 1)
        #expect(batch.first?.samples.count == 2_560 * 8)
        if case .replaceFinalTranscript(let text, true, _, _) = events.withLock({ $0.last }) {
            #expect(text == "Heat check, done.")
        } else {
            Issue.record("Expected the batch pass text at stop")
        }
        let metrics = try #require(session.metrics)
        let cohere = try #require(session.cohereMetrics)
        #expect(cohere.finalPass == TelemetryTag.LiveFinalPass.thermal)
        #expect(cohere.thermalFallback == true)
        #expect(metrics.thermalStateMax == 2)
        #expect(cohere.thermalState == 1)
    }

    @Test("Live text drops clean mode's unfinished-clause ellipsis, committed or not; the batch pass keeps its own")
    func liveTextDropsUnfinishedEllipsis() async throws {
        let dir = try makeTempDir(prefix: "cohere-live-ellipsis")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        // jfk's opening as clean mode decodes it, one 160 ms chunk at a time: the pause after
        // "so" lets agreement commit "And so..." before "my" arrives.
        let engine = FakeCohereEngine(result: .success("And so... my fellow Americans.")) { _, samples in
            let opening = ["...", "And...", "And so...", "And so... my"]
            return CohereWindowResult(text: opening[min(samples.count / 2_560, opening.count) - 1], tokens: [1])
        }
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(
            store: store,
            load: { engine },
            apple: { _ in Issue.record("Apple's pass should not run") },
            capture: { activeCapture = $0 }
        )
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        let session = try #require(
            provider.makeSession(
                request, preparation: try await provider.prepare(request), clock: SystemDictationClock()
            ) as? CohereSession
        )
        _ = try await session.start()
        let events = Mutex<[DictationEvent]>([])
        let collectTask = Task<Void, Error> {
            for try await event in session.events { events.withLock { $0.append(event) } }
        }

        try await push(activeCapture, chunks: 7, stepping: engine)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            events.withLock { events in
                events.contains { event in
                    if case .replaceFinalTranscript(let text, false, let committed, let active) = event {
                        return text == "And so my" && committed == "And so" && active == "my"
                    }
                    return false
                }
            }
        })
        await session.stop()
        try await collectTask.value

        let collected = events.withLock { $0 }
        for case let .replaceFinalTranscript(text, false, committed, active) in collected {
            for shown in [text, committed ?? "", active ?? ""] {
                #expect(!shown.contains("...") && !shown.contains("…"), "live text showed \(shown)")
            }
            #expect(!text.isEmpty)
        }
        if case .replaceFinalTranscript(let text, true, _, _) = collected.last {
            #expect(text == "And so... my fellow Americans.")
        } else {
            Issue.record("Expected the batch pass text at stop")
        }
    }

    @Test("A pause pass keeps clean mode's unfinished ellipses out of the live text, its offsets and its animation")
    func pausePassKeepsLiveEllipsesStripped() async throws {
        let dir = try makeTempDir(prefix: "cohere-pause-ellipsis")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let resumed = Mutex(false)
        let engine = FakeCohereEngine(
            result: .success("Then, later."),
            windowHandler: { _, _ in
                CohereWindowResult(
                    text: resumed.withLock { $0 } ? "And so... my fellow again..." : "And so... my fellow",
                    tokens: [1, 2, 3]
                )
            },
            batchHandler: { index in index == 0 ? "And so, my fellow…" : "Then, later." }
        )
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(
            store: store,
            load: { engine },
            apple: { _ in Issue.record("Apple's pass should not run") },
            capture: { activeCapture = $0 },
            voiceActivityFactory: { AudibleFrameVoiceActivity() }
        )
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        let session = try #require(
            provider.makeSession(
                request, preparation: try await provider.prepare(request), clock: SystemDictationClock()
            ) as? CohereSession
        )
        _ = try await session.start()
        let events = Mutex<[DictationEvent]>([])
        let collectTask = Task<Void, Error> {
            for try await event in session.events { events.withLock { $0.append(event) } }
        }

        try await push(activeCapture, chunks: 7, stepping: engine)
        try await pushSilence(activeCapture, chunks: 8)
        #expect(await waitForTestCondition(timeout: .seconds(3)) {
            events.withLock { $0 }.contains { if case .pausePass = $0 { true } else { false } }
        })
        let pass = try #require(pausePassRevisions(in: events.withLock { $0 }).first)
        #expect(pass.liveText == "And so my fellow",
                "the animation's before-text is the ellipsis-free text the person saw")
        #expect(!pass.liveText.contains("...") && !pass.liveText.contains("…"))
        #expect(pass.revisedText == "And so, my fellow", "the revised segment is live text too")
        #expect(pass.startUTF16 == 0)
        #expect(pass.settledPrefixUTF16 == "And so, my fellow".utf16.count)

        // The take keeps stripping after the pass, and the next revision starts where the
        // cleaned displayed text puts it, not where the raw text with "…" would.
        resumed.withLock { $0 = true }
        try await push(activeCapture, chunks: 5, stepping: engine)
        try await pushSilence(activeCapture, chunks: 8)
        #expect(await waitForTestCondition(timeout: .seconds(3)) {
            pausePassRevisions(in: events.withLock { $0 }).count >= 2
        })
        let passes = try #require(pausePassRevisions(in: events.withLock { $0 }))
        let second = try #require(passes.last)
        #expect(second.liveText == "again")
        #expect(second.revisedText == "Then, later.")
        #expect(second.startUTF16 == "And so, my fellow ".utf16.count)
        #expect(second.settledPrefixUTF16 == "And so, my fellow Then, later.".utf16.count)
        for case let .replaceFinalTranscript(text, false, committed, active) in events.withLock({ $0 }) {
            for shown in [text, committed ?? "", active ?? ""] {
                #expect(!shown.contains("...") && !shown.contains("…"), "live text showed \(shown)")
            }
        }

        await session.stop()
        try await collectTask.value
    }

    private func pushSilence(_ capture: FakeCohereCapture?, chunks: Int) async throws {
        let capture = try #require(capture)
        for _ in 0 ..< chunks {
            capture.pushSamples(Self.silentChunk)
        }
        await Task.yield()
    }

    @Test("A preview kept only on screen is not settled as the take's text when the final pass hears nothing")
    func emptyFinalPassDoesNotSettleAKeptPreview() async throws {
        let dir = try makeTempDir(prefix: "cohere-kept-preview")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        // A noise burst: short windows guess "Thank you.", and once the window holds enough
        // audio to commit, the decoder hears nothing. The guess stays on screen, but agreement
        // holds nothing to settle.
        let engine = FakeCohereEngine(result: .success("")) { _, samples in
            CohereWindowResult(text: samples.count >= 4 * 2_560 ? "" : "Thank you.", tokens: [1])
        }
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(
            store: store,
            load: { engine },
            apple: { _ in Issue.record("Apple's pass should not run") },
            capture: { activeCapture = $0 }
        )
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        let session = try #require(
            provider.makeSession(
                request, preparation: try await provider.prepare(request), clock: SystemDictationClock()
            ) as? CohereSession
        )
        _ = try await session.start()
        let events = Mutex<[DictationEvent]>([])
        let collectTask = Task<Void, Error> {
            for try await event in session.events { events.withLock { $0.append(event) } }
        }

        try await push(activeCapture, chunks: 6, stepping: engine)
        // The live loop runs one step at a time: a decode of five chunks means the
        // four-chunk step that heard nothing has finished.
        #expect(await waitForTestCondition(timeout: .seconds(3)) {
            await engine.recordedWindowCalls.contains { $0.sampleCount >= 5 * 2_560 }
        })
        let shown = events.withLock { $0 }.last
        if case .replaceFinalTranscript(let text, false, _, let active) = shown {
            #expect(text == "Thank you." && active == "Thank you.")
        } else {
            Issue.record("Expected the preview to stay shown")
        }

        await session.stop()
        try await collectTask.value
        if case .replaceFinalTranscript(let text, true, let committed, _) = events.withLock({ $0 }).last {
            #expect(text.isEmpty && committed?.isEmpty == true)
        } else {
            Issue.record("Expected stop to settle the take")
        }
    }

    @Test("A take still critical at stop sends its kept PCM to Apple instead of the Cohere batch pass")
    func criticalHeatAtStopUsesAppleFinalPass() async throws {
        let dir = try makeTempDir(prefix: "cohere-heat-crit")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let engine = FakeCohereEngine(result: .success("should not run")) { _, _ in
            CohereWindowResult(text: "heat check", tokens: [1, 2])
        }
        let thermal = Mutex<ProcessInfo.ThermalState>(.nominal)
        let appleSamples = Mutex<[Float]?>(nil)
        var activeCapture: FakeCohereCapture?
        let provider = makeThermalProvider(
            store: store,
            engine: engine,
            thermal: { thermal.withLock { $0 } },
            apple: { samples in appleSamples.withLock { $0 = samples } }
        ) { activeCapture = $0 }

        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        let prep = try await provider.prepare(request)
        let session = try #require(
            provider.makeSession(request, preparation: prep, clock: SystemDictationClock()) as? CohereSession
        )
        _ = try await session.start()
        let collectTask = Task<[DictationEvent], Error> {
            var collected: [DictationEvent] = []
            for try await event in session.events { collected.append(event) }
            return collected
        }
        let capture = try #require(activeCapture)
        try await push(capture, chunks: 3)

        thermal.withLock { $0 = .critical }
        await session.stop()
        let events = try await collectTask.value

        #expect(await engine.recordedCalls.isEmpty)
        #expect(appleSamples.withLock { $0?.count } == 2_560 * 3)
        if case .replaceFinalTranscript(let text, true, _, _) = events.last {
            #expect(text == "apple final pass")
        } else {
            Issue.record("Expected Apple's final pass at stop")
        }
        let metrics = try #require(session.metrics)
        let cohere = try #require(session.cohereMetrics)
        #expect(cohere.finalPass == TelemetryTag.LiveFinalPass.thermalCritical)
        #expect(cohere.thermalFallback == true)
        #expect(metrics.thermalStateMax == 3)
    }

    @Test("A live take whose engine cannot load under the memory gate still records and finishes through Apple")
    func liveTakeUnderMemoryGateFinishesThroughApple() async throws {
        let dir = try makeTempDir(prefix: "cohere-live-mem")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let engine = FakeCohereEngine(result: .success("should not run")) { _, _ in
            CohereWindowResult(text: "should not run", tokens: [1])
        }
        let threshold = CohereModelCatalog.requiredAvailableMemoryBytes(for: .nano)
        let available = Mutex(threshold)
        let appleSamples = Mutex<[Float]?>(nil)
        var activeCapture: FakeCohereCapture?
        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in engine },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { available.withLock { $0 } },
            thermalState: { .nominal },
            isAppActive: { true },
            waitUntilAppActive: {},
            offlineFallback: ClosureOfflineFallback { kept, _, _ in
                appleSamples.withLock { $0 = kept.float32Samples() }
                return "apple final pass"
            },
            audioSourceFactory: {
                let cap = FakeCohereCapture(samplesToDeliver: [])
                activeCapture = cap
                return cap
            }
        )

        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        let prep = try await provider.prepare(request)
        // Memory pressure unloads the model, and the reload at take start misses the 1.5x gate.
        provider.handleMemoryWarning()
        available.withLock { $0 = threshold - 1 }
        let session = try #require(
            provider.makeSession(request, preparation: prep, clock: SystemDictationClock()) as? CohereSession
        )
        _ = try await session.start()
        let collectTask = Task<[DictationEvent], Error> {
            var collected: [DictationEvent] = []
            for try await event in session.events { collected.append(event) }
            return collected
        }
        let capture = try #require(activeCapture)
        try await push(capture, chunks: 3)
        await session.stop()
        let events = try await collectTask.value

        #expect(!provider.isEngineLoaded)
        #expect(await engine.recordedWindowCalls.isEmpty)
        #expect(appleSamples.withLock { $0?.count } == 2_560 * 3)
        if case .replaceFinalTranscript(let text, true, _, _) = events.last {
            #expect(text == "apple final pass")
        } else {
            Issue.record("Expected Apple's final pass at stop")
        }
        #expect(session.cohereMetrics?.finalPass == .memory)
    }

    @Test("A model load cut short by memory pressure finishes the take through Apple with all its audio when the reload misses the gate")
    func memoryWarningDuringLoadFinishesThroughApple() async throws {
        let dir = try makeTempDir(prefix: "cohere-load-unload")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let engine = FakeCohereEngine(result: .success("should not run")) { _, _ in
            CohereWindowResult(text: "should not run", tokens: [1])
        }
        let held = HeldCohereLoad()
        let threshold = CohereModelCatalog.requiredAvailableMemoryBytes(for: .nano)
        let available = Mutex(threshold)
        let appleSamples = Mutex<[Float]?>(nil)
        var activeCapture: FakeCohereCapture?
        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in await held.load(engine) },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { available.withLock { $0 } },
            thermalState: { .nominal },
            isAppActive: { true },
            waitUntilAppActive: {},
            offlineFallback: ClosureOfflineFallback { kept, _, _ in
                appleSamples.withLock { $0 = kept.float32Samples() }
                return "apple final pass"
            },
            audioSourceFactory: {
                let cap = FakeCohereCapture(samplesToDeliver: [])
                activeCapture = cap
                return cap
            }
        )

        let (session, events) = try await startTake(provider)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { held.started })
        try await push(activeCapture, chunks: 2)
        // Memory pressure unloads the model while it loads, and the reload at stop misses the gate.
        provider.handleMemoryWarning()
        available.withLock { $0 = threshold - 1 }
        held.release()
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { held.finished })
        try await push(activeCapture, chunks: 1)
        await session.stop()
        let collected = try await events.value

        #expect(!provider.isEngineLoaded)
        #expect(await engine.recordedWindowCalls.isEmpty)
        #expect(appleSamples.withLock { $0?.count } == 2_560 * 3)
        if case .replaceFinalTranscript(let text, true, _, _) = collected.last {
            #expect(text == "apple final pass")
        } else {
            Issue.record("Expected Apple's final pass at stop")
        }
        #expect(session.cohereMetrics?.finalPass == .memory)
    }

    @Test("A take that joined a prewarm load does not keep the engine when memory pressure unloads it mid-load")
    func joinedPrewarmLoadIsDroppedOnUnload() async throws {
        let dir = try makeTempDir(prefix: "cohere-join-unload")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let dropped = FakeCohereEngine(result: .success("dropped engine")) { _, _ in
            CohereWindowResult(text: "dropped engine", tokens: [1])
        }
        let reloaded = FakeCohereEngine(result: .success("Reloaded batch text.")) { _, _ in
            CohereWindowResult(text: "live words", tokens: [1, 2])
        }
        let held = HeldCohereLoad()
        let loads = Mutex(0)
        var activeCapture: FakeCohereCapture?
        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in
                    let index = loads.withLock { count in
                        count += 1
                        return count
                    }
                    return index == 1 ? await held.load(dropped) : reloaded
                },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal },
            isAppActive: { true },
            waitUntilAppActive: {},
            offlineFallback: ClosureOfflineFallback { _, _, _ in
                Issue.record("Apple's pass should not run when the reload fits")
                return ""
            },
            audioSourceFactory: {
                let cap = FakeCohereCapture(samplesToDeliver: [])
                activeCapture = cap
                return cap
            }
        )
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        let prewarm = Task { try await provider.prewarm(request) }
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { held.started })

        let prep = try await provider.prepare(request)
        #expect(provider.lastPreparedModelPath == .joinPrewarm)
        let session = try #require(
            provider.makeSession(request, preparation: prep, clock: SystemDictationClock()) as? CohereSession
        )
        _ = try await session.start()
        let events = Task<[DictationEvent], Error> {
            var collected: [DictationEvent] = []
            for try await event in session.events { collected.append(event) }
            return collected
        }
        try await push(activeCapture, chunks: 2)

        provider.handleMemoryWarning()
        held.release()
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { held.finished })
        await #expect(throws: CancellationError.self) { try await prewarm.value }
        #expect(!provider.isEngineLoaded)
        try await push(activeCapture, chunks: 1)
        #expect(await dropped.recordedWindowCalls.isEmpty)

        await session.stop()
        let collected = try await events.value
        #expect(await dropped.recordedWindowCalls.isEmpty)
        #expect(await dropped.recordedCalls.isEmpty)
        #expect(await reloaded.recordedCalls.first?.samples.count == 2_560 * 3)
        if case .replaceFinalTranscript(let text, true, _, _) = collected.last {
            #expect(text == "Reloaded batch text.")
        } else {
            Issue.record("Expected the reloaded batch pass text at stop")
        }
        #expect(session.cohereMetrics?.finalPass == .stop)
    }

    @Test("Cancelling a take while the model loads returns at once, and no live pipeline starts after it")
    func cancelDuringColdLoadReturnsAtOnce() async throws {
        let dir = try makeTempDir(prefix: "cohere-cancel-load")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let engine = FakeCohereEngine(result: .success("should not run")) { _, _ in
            CohereWindowResult(text: "should not run", tokens: [1])
        }
        let held = HeldCohereLoad()
        var activeCapture: FakeCohereCapture?
        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in await held.load(engine) },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal },
            isAppActive: { true },
            waitUntilAppActive: {},
            offlineFallback: ClosureOfflineFallback { _, _, _ in
                Issue.record("A cancelled take has no final pass")
                return ""
            },
            audioSourceFactory: {
                let cap = FakeCohereCapture(samplesToDeliver: [])
                activeCapture = cap
                return cap
            }
        )

        let (session, events) = try await startTake(provider)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { held.started })
        try await push(activeCapture, chunks: 2)

        await session.cancel()
        #expect(!held.finished)
        #expect(try await events.value.isEmpty)

        held.release()
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { provider.isEngineLoaded })
        let capture = try #require(activeCapture)
        for _ in 0 ..< 2 {
            capture.pushSamples(Self.loudChunk)
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(await engine.recordedWindowCalls.isEmpty)
    }

    /// A take's opening before anyone speaks, 3 s at 16 kHz in 100 ms tap buffers: digital silence,
    /// or room noise with every sound that has put words in an empty take over it.
    private static func silentOpening(noisy: Bool) -> [[Float]] {
        var state: UInt64 = 0x2545_F491_4F6C_DD1D
        func noise() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(state >> 40) / Float(1 << 24) * 2 - 1
        }
        var audio = (0 ..< 48_000).map { _ in noisy ? noise() * 0.000_866 : 0 } // -66 dBFS
        if noisy {
            // The mic warming up: a 3 ms click 40 ms in, over the 0.003 gate in its buffer.
            for index in 0 ..< 48 { audio[640 + index] += index.isMultiple(of: 2) ? 0.06 : -0.06 }
            // The ready haptic on the built-in mic: two 50 ms Taptic pulses at 170 Hz as capture
            // goes live, one in each of the gate's first two slices.
            for start in [960, 3_200] {
                for index in 0 ..< 800 {
                    audio[start + index] += 0.05 * sin(2 * Float.pi * 170 * Float(index) / 16_000)
                }
            }
            // The headset route switching: an 80 ms burst across two tap buffers, inside one
            // of the gate's 160 ms slices (one straddling two slices is the known residual).
            for index in 0 ..< 1_280 { audio[5_600 + index] += noise() * 0.02 }
        }
        return stride(from: 0, to: audio.count, by: 1_600).map { Array(audio[$0 ..< $0 + 1_600]) }
    }

    /// The noisy opening plays every sound at once, none overlapping another. The gate judges each
    /// 160 ms slice by its own RMS and mutes the haptic's samples whatever they hold, so the mix
    /// passes every slice that any one sound passes alone: a gate that lets one of them open the
    /// take opens it here too.
    @Test(
        "A take that opens on silence, or on room noise with a warm-up click, the ready haptic and a route-switch burst, shows and commits no words",
        arguments: [false, true], [false, true]
    )
    func silentOpeningShowsNoWords(noisy: Bool, coldLoad: Bool) async throws {
        let dir = try makeTempDir(prefix: "cohere-silent-opening")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        // A decoder that hears words in any audio it is given, as Cohere does on near-silence.
        let engine = FakeCohereEngine(result: .success("")) { _, _ in
            CohereWindowResult(text: "Thank you.", tokens: [1, 2])
        }
        let held = HeldCohereLoad()
        if !coldLoad { held.release() }
        var activeCapture: FakeCohereCapture?
        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in await held.load(engine) },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal },
            isAppActive: { true },
            waitUntilAppActive: {},
            offlineFallback: ClosureOfflineFallback { _, _, _ in
                Issue.record("The Cohere final pass should run")
                return ""
            },
            audioSourceFactory: {
                let cap = FakeCohereCapture(samplesToDeliver: [])
                cap.hearsReadyHaptic = true // the built-in mic, where the haptic is loudest
                activeCapture = cap
                return cap
            }
        )
        if !coldLoad {
            try await provider.prewarm(DictationTakeRequest(locale: Locale(identifier: "en-US")))
        }

        let (session, events) = try await startTake(provider)
        let capture = try #require(activeCapture)
        for (index, buffer) in Self.silentOpening(noisy: noisy).enumerated() {
            if coldLoad, index == 8 {
                // The first 0.8 s was recorded while the model loaded: live text starts from
                // that backlog, then takes the rest as it comes.
                held.release()
                #expect(await waitForMainActorCondition(timeout: .seconds(3)) { provider.isEngineLoaded })
            }
            capture.pushSamples(buffer)
            if !coldLoad || index >= 8 { try await Task.sleep(for: .milliseconds(10)) }
        }
        try await Task.sleep(for: .milliseconds(300))
        await session.stop()

        #expect(try await events.value.isEmpty, "words appeared with nobody speaking")
        #expect(await engine.recordedWindowCalls.isEmpty, "live text decoded near-silence")
        #expect(await engine.recordedCalls.count == 1, "the final pass still hears the take")
    }

    /// Starts a provider take and collects its events until the session finishes.
    private func startTake(
        _ provider: CohereVoiceProvider
    ) async throws -> (session: CohereSession, events: Task<[DictationEvent], Error>) {
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        let prep = try await provider.prepare(request)
        let session = try #require(
            provider.makeSession(request, preparation: prep, clock: SystemDictationClock()) as? CohereSession
        )
        _ = try await session.start()
        let events = Task<[DictationEvent], Error> {
            var collected: [DictationEvent] = []
            for try await event in session.events { collected.append(event) }
            return collected
        }
        return (session, events)
    }

    private func push(
        _ capture: FakeCohereCapture?,
        chunks: Int,
        stepping engine: FakeCohereEngine? = nil
    ) async throws {
        let capture = try #require(capture)
        for _ in 0 ..< chunks {
            let stepsBefore = engine?.residencyRefreshCount ?? 0
            let failuresBefore = await engine?.windowFailures ?? 0
            capture.pushSamples(Self.loudChunk)
            guard let engine else {
                await Task.yield()
                continue
            }
            // Wait for the live loop to take this chunk as its own step, and stop
            // once the engine has failed.
            if failuresBefore == 0 {
                _ = await waitForMainActorCondition(timeout: .seconds(1), poll: .milliseconds(1)) {
                    engine.residencyRefreshCount > stepsBefore
                }
            }
        }
    }

    @Test("An unload while capture starts holds for the take: live text does not reload the model, stop does")
    func unloadWhileCaptureStartsIsNotUndoneByLiveText() async throws {
        let dir = try makeTempDir(prefix: "cohere-unload-capture-start")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let loads = Mutex(0)
        let captureStart = HeldCohereLoad()
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(
            store: store,
            load: {
                loads.withLock { $0 += 1 }
                return FakeCohereEngine(result: .success("Reloaded batch text.")) { _, _ in
                    CohereWindowResult(text: "live words", tokens: [1, 2])
                }
            },
            apple: { _ in Issue.record("Apple's pass should not run when the reload fits") }
        ) { capture in
            capture.holdStart = captureStart
            activeCapture = capture
        }
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        try await provider.prewarm(request)
        #expect(provider.isEngineLoaded)

        let prep = try await provider.prepare(request)
        let session = try #require(
            provider.makeSession(request, preparation: prep, clock: SystemDictationClock()) as? CohereSession
        )
        let starting = Task { try await session.start() }
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { captureStart.started })
        provider.handleDidEnterBackground()
        #expect(!provider.isEngineLoaded)
        captureStart.release()
        _ = try await starting.value
        let events = Task<[DictationEvent], Error> {
            var collected: [DictationEvent] = []
            for try await event in session.events { collected.append(event) }
            return collected
        }
        try await push(activeCapture, chunks: 3)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { !provider.isEngineLoaded })
        #expect(loads.withLock { $0 } == 1)

        await session.stop()
        let collected = try await events.value
        #expect(loads.withLock { $0 } == 2)
        if case .replaceFinalTranscript(let text, true, _, _) = collected.last {
            #expect(text == "Reloaded batch text.")
        } else {
            Issue.record("Expected the reloaded batch pass text at stop")
        }
        #expect(session.cohereMetrics?.finalPass == .stop)
    }

    @Test("A memory warning mid-take frees the engine the take was using, and stop loads the model once")
    func memoryWarningMidTakeReleasesEngine() async throws {
        let dir = try makeTempDir(prefix: "cohere-live-unload")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        final class Loads: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            weak var first: FakeCohereEngine?
        }
        let loads = Loads()
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(
            store: store,
            load: {
                let engine = FakeCohereEngine(result: .success("Reloaded batch text.")) { _, _ in
                    CohereWindowResult(text: "live words", tokens: [1, 2])
                }
                loads.lock.withLock {
                    loads.count += 1
                    if loads.count == 1 { loads.first = engine }
                }
                return engine
            },
            apple: { _ in Issue.record("Apple's pass should not run when the reload fits") }
        ) { activeCapture = $0 }

        let (session, events) = try await startTake(provider)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            loads.lock.withLock { loads.first } != nil
        })
        do {
            let engine = try #require(loads.lock.withLock { loads.first })
            try await push(activeCapture, chunks: 4, stepping: engine)
        }
        #expect(loads.lock.withLock { loads.first } != nil)

        provider.handleMemoryWarning()
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            loads.lock.withLock { loads.first == nil }
        })
        try await push(activeCapture, chunks: 2)
        await session.stop()
        let collected = try await events.value

        #expect(loads.lock.withLock { loads.count } == 2)
        if case .replaceFinalTranscript(let text, true, _, _) = collected.last {
            #expect(text == "Reloaded batch text.")
        } else {
            Issue.record("Expected the reloaded batch pass text at stop")
        }
        #expect(session.cohereMetrics?.finalPass == .stop)
    }

    @Test("A memory warning mid-take still reports step p50/p99 and decode_count in app.dictation_end")
    func memoryWarningMidTakeKeepsLiveTelemetry() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))

        let dir = try makeTempDir(prefix: "cohere-live-unload-telemetry")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)

        final class Loads: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            weak var first: FakeCohereEngine?
        }
        let loads = Loads()
        let firstEngine = Mutex<FakeCohereEngine?>(nil)
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(
            store: store,
            load: {
                let engine = loads.lock.withLock { () -> FakeCohereEngine in
                    loads.count += 1
                    if loads.count == 1 {
                        let engine = FakeCohereEngine(result: .success("Reloaded batch text.")) { _, _ in
                            CohereWindowResult(text: "ship it tonight", tokens: [1, 2, 3])
                        }
                        loads.first = engine
                        firstEngine.withLock { $0 = engine }
                        return engine
                    }
                    return FakeCohereEngine(result: .success("Reloaded batch text.")) { _, _ in
                        CohereWindowResult(text: "ship it tonight", tokens: [1, 2, 3])
                    }
                }
                return engine
            },
            apple: { _ in Issue.record("Apple's pass should not run when the reload fits") },
            capture: { activeCapture = $0 }
        )

        let gates = CohereRoutingGates(
            isPlatformEnabled: { true },
            isDeviceSupported: { true },
            isModelReady: { true },
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal }
        )
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            routeResolver: VoiceInputRouteResolver(cohereGates: gates) { _, _ in true },
            systemAccess: MockVoiceInputSystemAccess(),
            noticeEnvironment: .neverExpiring,
            showsFinalPassChanges: { true }
        )

        let telemetryEvents = Mutex<[TelemetryEventPayload]>([])
        try await Telemetry.$_observerForTesting.withValue(
            { payload in
                telemetryEvents.withLock { $0.append(payload) }
            },
            operation: {
                try await manager.startRecording(keyboardLanguage: "en-US", source: "composer_mic")
                #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
                    firstEngine.withLock { $0 } != nil
                })
                try await push(activeCapture, chunks: 4, stepping: firstEngine.withLock { $0 })
                #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
                    manager.currentTranscript == "ship it tonight"
                })
                #expect(loads.lock.withLock { loads.first } != nil)
                firstEngine.withLock { $0 = nil }

                provider.handleMemoryWarning()
                #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
                    loads.lock.withLock { loads.first == nil }
                })

                try await push(activeCapture, chunks: 2)
                let final = await manager.stopRecording()
                #expect(final == "Reloaded batch text.")
            }
        )

        #expect(loads.lock.withLock { loads.count } == 2)
        let endEvent = try #require(
            telemetryEvents.withLock { $0 }.last { $0.name == "app.dictation_end" }
        )
        #expect(endEvent.tags?["voice_engine"] == "cohere")
        #expect(endEvent.fields["step_p50_ms"] != nil)
        #expect(endEvent.fields["step_p99_ms"] != nil)
        // Four chunks decode three times: one slice of speech is too little to decode.
        #expect((endEvent.fields["decode_count"] ?? 0) >= 3)
        #expect(endEvent.fields["steps_coalesced"] != nil)
        #expect(endEvent.fields["first_committed_ms"] != nil)
        #expect(endEvent.tags?["live_final_pass"] == "stop")
    }

    @Test("A model without a word timer runs the take batch-only: no live text, the batch pass at stop")
    func modelWithoutWordTimerRunsBatchOnly() async throws {
        let dir = try makeTempDir(prefix: "cohere-no-timer")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let engine = FakeCohereEngine(result: .success("Batch only."), liveWordTimer: nil) { _, _ in
            CohereWindowResult(text: "would repeat words", tokens: [1])
        }
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(store: store, load: { engine }, apple: { _ in }) { activeCapture = $0 }

        let (session, events) = try await startTake(provider)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { provider.isEngineLoaded })
        let capture = try #require(activeCapture)
        for _ in 0 ..< 5 {
            capture.pushSamples(Self.loudChunk)
            try await Task.sleep(for: .milliseconds(30))
        }
        await session.stop()
        let collected = try await events.value

        #expect(await engine.recordedWindowCalls.isEmpty)
        #expect(await engine.recordedCalls.count == 1)
        #expect(collected.count == 1)
        if case .replaceFinalTranscript(let text, true, _, _) = collected.last {
            #expect(text == "Batch only.")
        } else {
            Issue.record("Expected only the batch pass text")
        }
    }

    @Test("Audio that arrives while the app is inactive is skipped, not counted as coalesced steps")
    func inactiveBacklogIsNotCoalesced() async throws {
        let dir = try makeTempDir(prefix: "cohere-inactive")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let windows = Mutex(0)
        let engine = FakeCohereEngine(result: .success("Done.")) { _, _ in
            windows.withLock { $0 += 1 }
            return CohereWindowResult(text: "words", tokens: [1])
        }
        var active = true
        var observedInactive = false
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(
            store: store,
            load: { engine },
            isAppActive: {
                if !active { observedInactive = true }
                return active
            },
            apple: { _ in }
        ) { activeCapture = $0 }

        let (session, events) = try await startTake(provider)
        active = false
        try await push(activeCapture, chunks: 10)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { observedInactive })
        #expect(await engine.recordedWindowCalls.isEmpty)
        active = true
        try await push(activeCapture, chunks: 2, stepping: engine)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            windows.withLock { $0 } >= 1
        })
        await session.stop()
        _ = try await events.value

        let metrics = try #require(session.metrics)
        let cohere = try #require(session.cohereMetrics)
        #expect(cohere.stepsCoalesced == 0)
        #expect((metrics.decodeCount ?? 0) >= 1)
        #expect(await engine.recordedWindowCalls.allSatisfy { $0.sampleCount <= 32_000 })
    }

    @Test("A live step that fails after the app went inactive ends live text; the Cohere batch pass still runs")
    func stepFailureWhileInactiveKeepsBatchPass() async throws {
        let dir = try makeTempDir(prefix: "cohere-inactive-err")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let active = Mutex(true)
        var observedInactive = false
        let engine = FakeCohereEngine(result: .success("Batch after the pause.")) { index, _ in
            if index == 3 {
                active.withLock { $0 = false }
                throw CohereError.metalCommandFailed("GPU work stopped in the background")
            }
            return CohereWindowResult(text: "words so far", tokens: [1])
        }
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(
            store: store,
            load: { engine },
            isAppActive: {
                let isActive = active.withLock { $0 }
                if !isActive { observedInactive = true }
                return isActive
            },
            apple: { _ in Issue.record("Apple's pass should not run for a pause") }
        ) { activeCapture = $0 }

        let (session, events) = try await startTake(provider)
        try await push(activeCapture, chunks: 5, stepping: engine)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { observedInactive })
        active.withLock { $0 = true }
        await session.stop()
        let collected = try await events.value

        #expect(await engine.recordedCalls.count == 1)
        if case .replaceFinalTranscript(let text, true, _, _) = collected.last {
            #expect(text == "Batch after the pause.")
        } else {
            Issue.record("Expected the batch pass text at stop")
        }
        #expect(session.cohereMetrics?.finalPass == .stop)
    }

    @Test("A batch pass refused while the app is inactive runs Cohere again once active, before Apple")
    func batchFailureWhileInactiveRetriesCohereOnceActive() async throws {
        let dir = try makeTempDir(prefix: "cohere-batch-retry")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let active = Mutex(true)
        let waits = Mutex(0)
        let engine = FakeCohereEngine(batchHandler: { index in
            guard index > 0 else {
                // An interruption made the app inactive mid-pass, and the GPU work was refused.
                active.withLock { $0 = false }
                throw CohereError.metalCommandFailed("GPU work refused in the background")
            }
            return "Batch after the app came back."
        })
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(
            store: store,
            load: { engine },
            isAppActive: { active.withLock { $0 } },
            waitUntilAppActive: {
                waits.withLock { $0 += 1 }
                active.withLock { $0 = true }
            },
            apple: { _ in Issue.record("Apple's pass should not run when the retry succeeds") }
        ) { activeCapture = $0 }

        let (session, events) = try await startTake(provider)
        try await push(activeCapture, chunks: 2)
        await session.stop()
        let collected = try await events.value

        #expect(waits.withLock { $0 } == 1)
        #expect(await engine.recordedCalls.count == 2)
        if case .replaceFinalTranscript(let text, true, _, _) = collected.last {
            #expect(text == "Batch after the app came back.")
        } else {
            Issue.record("Expected the retried batch pass text at stop")
        }
        #expect(session.cohereMetrics?.finalPass == .stop)
        #expect(session.cohereMetrics?.batchRetried == true)
    }

    @Test("A retried batch pass that fails again goes to Apple, once")
    func batchRetryFailureFallsBackToApple() async throws {
        let dir = try makeTempDir(prefix: "cohere-batch-retry-fail")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let active = Mutex(true)
        let engine = FakeCohereEngine(batchHandler: { _ in
            active.withLock { $0 = false }
            throw CohereError.metalCommandFailed("GPU work refused in the background")
        })
        let appleRuns = Mutex(0)
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(
            store: store,
            load: { engine },
            isAppActive: { active.withLock { $0 } },
            waitUntilAppActive: { active.withLock { $0 = true } },
            apple: { _ in appleRuns.withLock { $0 += 1 } }
        ) { activeCapture = $0 }

        let (session, events) = try await startTake(provider)
        try await push(activeCapture, chunks: 2)
        await session.stop()
        let collected = try await events.value

        #expect(await engine.recordedCalls.count == 2)
        #expect(appleRuns.withLock { $0 } == 1)
        if case .replaceFinalTranscript(let text, true, _, _) = collected.last {
            #expect(text == "apple final pass")
        } else {
            Issue.record("Expected Apple's final pass after the failed retry")
        }
        #expect(session.cohereMetrics?.finalPass == .batchError)
        #expect(session.cohereMetrics?.batchRetried == true)
    }

    @Test("A final pass that drops a run of committed live words reports the run's length, numbers only")
    func finalPassDroppingCommittedRunReportsIt() async throws {
        let dir = try makeTempDir(prefix: "cohere-missing-run")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let engine = FakeCohereEngine(result: .success("Alpha, echo.")) { _, _ in
            CohereWindowResult(text: "alpha bravo charlie delta echo", tokens: [1, 2, 3, 4, 5])
        }
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(store: store, load: { engine }, apple: { _ in }) { activeCapture = $0 }

        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        let prep = try await provider.prepare(request)
        let session = try #require(
            provider.makeSession(request, preparation: prep, clock: SystemDictationClock()) as? CohereSession
        )
        _ = try await session.start()
        let events = Mutex<[DictationEvent]>([])
        let collectTask = Task<Void, Error> {
            for try await event in session.events { events.withLock { $0.append(event) } }
        }
        try await push(activeCapture, chunks: 4, stepping: engine)
        // Agreement holds back the newest word: four of the five are committed.
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            events.withLock { events in
                events.contains { event in
                    if case .replaceFinalTranscript(_, false, let committed, _) = event {
                        return committed == "alpha bravo charlie delta"
                    }
                    return false
                }
            }
        })
        await session.stop()
        try await collectTask.value

        let retention = try #require(session.metrics?.liveRetention)
        #expect(retention.committedWords == 4)
        #expect(retention.missingRunMax == 3)
        #expect(session.cohereMetrics?.finalPass == .stop)
    }

    @Test(
        "A take that switches from English to Chinese gets its final pass per language stretch",
        arguments: [[String](), ["Tintoret", "Yuwp"]]
    )
    func mixedLanguageTakeSplitsItsFinalPass(phrases: [String]) async throws {
        let dir = try makeTempDir(prefix: "cohere-segmented")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        // Live windows hear English, then Chinese; the timer spreads each window's words over it.
        let engine = FakeCohereEngine(
            liveWordTimer: SpreadWordTimer(),
            windowHandler: { index, samples in
                CohereWindowResult(
                    text: index < 28 ? "we ship the fix today" : "很多人认为它们并非恐龙",
                    tokens: [1],
                    activations: CohereWindowActivations(
                        timingHidden: [], boundaryHidden: [], encoderFrames: 1, hiddenSize: 1,
                        features: [], melFrames: samples.count / 160, melBins: 1, validFrames: samples.count / 160
                    )
                )
            },
            batchHandler: { _ in "We ship the fix today." },
            scoredHandler: { _, language in
                // Give ja the higher score without kana so the test proves the no-kana rule keeps zh.
                language == "ja"
                    ? CohereScoredTranscript(text: "很多人认为它们并非恐龙。", meanLogProb: -0.1)
                    : CohereScoredTranscript(text: "很多人认为它们并非恐龙。", meanLogProb: -0.5)
            }
        )
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(
            store: store,
            load: { engine },
            apple: { _ in Issue.record("Apple's pass should not run") },
            capture: { activeCapture = $0 }
        )
        let request = DictationTakeRequest(
            locale: Locale(identifier: "en-US"),
            vocabulary: DictationVocabulary(phrases: phrases)
        )
        let session = try #require(
            provider.makeSession(
                request, preparation: try await provider.prepare(request), clock: SystemDictationClock()
            ) as? CohereSession
        )
        _ = try await session.start()
        let events = Mutex<[DictationEvent]>([])
        let collectTask = Task<Void, Error> {
            for try await event in session.events { events.withLock { $0.append(event) } }
        }
        try await push(activeCapture, chunks: 60, stepping: engine)
        #expect(await waitForTestCondition(timeout: .seconds(5)) {
            await engine.recordedWindowCalls.count >= 50
        })
        await session.stop()
        try await collectTask.value

        // The dictionary steers every stretch's decode, the scored language candidates too;
        // live windows never. No phrases: no bias at all.
        let bias: CohereBias? = phrases.isEmpty ? nil : CohereBias(phrases: phrases, weight: 2, budget: 2)
        #expect(await engine.recordedBiases == [bias, bias, bias])
        #expect(await engine.recordedWindowCalls.allSatisfy { $0.bias == nil })

        if case .replaceFinalTranscript(let text, true, _, _) = events.withLock({ $0 }).last {
            #expect(text == "We ship the fix today. 很多人认为它们并非恐龙。")
        } else {
            Issue.record("Expected stop to settle the take")
        }
        // Two stretches, no whole-take pass: Latin stretch decodes auto (nil), then Han scored between zh and ja.
        let calls = await engine.recordedCalls
        #expect(calls.map(\.language) == [nil, "zh", "ja"])
        #expect(calls[0].samples.count + calls[1].samples.count == 60 * 2_560)
        #expect(calls[1].samples.count == calls[2].samples.count)
        // No CJK preferred language: Han scores [zh, ja], and zh wins despite ja's higher score because ja wrote no kana.
        #expect(session.cohereMetrics?.finalSplit?.languages == ["auto", "zh"])
        #expect(session.cohereMetrics?.finalSplit?.scoredCount == 1)
    }

    @Test("A one-language take's final pass decodes with the take's newest dictionary phrases")
    func finalPassIsBiasedByTheTakesNewestPhrases() async throws {
        let dir = try makeTempDir(prefix: "cohere-bias")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let engine = FakeCohereEngine(result: .success("ship yuwp tonight"))
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(
            store: store,
            load: { engine },
            apple: { _ in Issue.record("Apple's pass should not run") },
            capture: { activeCapture = $0 }
        )
        let (late, lateContinuation) = AsyncStream.makeStream(of: DictationVocabulary.self)
        let request = DictationTakeRequest(
            locale: Locale(identifier: "en-US"),
            vocabulary: DictationVocabulary(phrases: ["Stale"]),
            lateVocabulary: late
        )
        let session = try #require(
            provider.makeSession(
                request, preparation: try await provider.prepare(request), clock: SystemDictationClock()
            ) as? CohereSession
        )
        // The fresh dictionary read lands after the take started.
        lateContinuation.yield(DictationVocabulary(phrases: ["Yuwp", "Herdr"]))
        lateContinuation.finish()
        _ = try await session.start()
        let drain = Task { for try await _ in session.events {} }
        try await push(activeCapture, chunks: 20, stepping: engine)
        #expect(await waitForTestCondition(timeout: .seconds(5)) {
            await !engine.recordedWindowCalls.isEmpty
        })
        await session.stop()
        try await drain.value

        #expect(await engine.recordedBiases == [CohereBias(phrases: ["Yuwp", "Herdr"])])
        #expect(await engine.recordedWindowCalls.allSatisfy { $0.bias == nil })
    }

    @Test("A mixed take whose segmented final pass times out still reports its planned stretches")
    func timedOutMixedLanguageTakeReportsPlannedSplit() async throws {
        let dir = try makeTempDir(prefix: "cohere-segmented-timeout")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let hang = DispatchSemaphore(value: 0)
        defer { hang.signal() }
        let timer = FixedWordTimer(words: [
            CohereTimedWord(text: "we", start: 0.2, end: 1.0),
            CohereTimedWord(text: "ship", start: 1.1, end: 2.0),
            CohereTimedWord(text: "the", start: 2.1, end: 3.0),
            CohereTimedWord(text: "fix", start: 3.1, end: 4.0),
            CohereTimedWord(text: "很多人认为它们并非恐龙", start: 4.5, end: 8.5),
        ])
        let engine = FakeCohereEngine(
            liveWordTimer: timer,
            windowHandler: { _, samples in
                CohereWindowResult(
                    text: "we ship the fix 很多人认为它们并非恐龙",
                    tokens: [1],
                    activations: CohereWindowActivations(
                        timingHidden: [], boundaryHidden: [], encoderFrames: 1, hiddenSize: 1,
                        features: [], melFrames: samples.count / 160, melBins: 1, validFrames: samples.count / 160
                    )
                )
            },
            batchHandler: { _ in
                _ = hang.wait(timeout: .now() + 30)
                return "too late"
            }
        )
        var activeCapture: FakeCohereCapture?
        let applePasses = ApplePassCount()
        let provider = makeLiveProvider(
            store: store,
            load: { engine },
            apple: { _ in applePasses.count() },
            stopLimits: CohereSession.StopLimits(minimumPass: .milliseconds(200)),
            capture: { activeCapture = $0 }
        )
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        let session = try #require(
            provider.makeSession(
                request, preparation: try await provider.prepare(request), clock: SystemDictationClock()
            ) as? CohereSession
        )
        _ = try await session.start()
        let events = Mutex<[DictationEvent]>([])
        let collectTask = Task<Void, Error> {
            for try await event in session.events { events.withLock { $0.append(event) } }
        }
        try await push(activeCapture, chunks: 4, stepping: engine)
        #expect(await waitForTestCondition(timeout: .seconds(5)) {
            events.withLock { collected in
                collected.contains {
                    if case .replaceFinalTranscript(_, false, let committed?, _) = $0 {
                        return !committed.isEmpty
                    }
                    return false
                }
            }
        })

        await session.stop()
        try await collectTask.value

        #expect(session.finalPassReport.result == .timedOut)
        #expect(session.finalPassReport.fallback == .appleOffline)
        #expect(applePasses.value == 1)
        if case .replaceFinalTranscript(let text, true, _, _) = events.withLock({ $0 }).last {
            #expect(text == "apple final pass")
        } else {
            Issue.record("Expected Apple fallback to settle the take")
        }
        #expect(session.cohereMetrics?.finalSplit == CohereTakeMetrics.FinalSplit(
            languages: ["auto", CohereLanguageSplit.pendingLanguage],
            scoredCount: 0
        ))
    }

    @Test("A mixed take that skipped audio while inactive falls back to one whole-take pass in the session language")
    func mixedLanguageTakeSkippingAudioFallsBackToWholeTakePass() async throws {
        let dir = try makeTempDir(prefix: "cohere-segmented-skipped")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let engine = FakeCohereEngine(
            result: .success("Whole take fallback."),
            liveWordTimer: SpreadWordTimer(),
            windowHandler: { index, samples in
                CohereWindowResult(
                    text: index < 26 ? "we ship the fix today" : "很多人认为它们并非恐龙",
                    tokens: [1],
                    activations: CohereWindowActivations(
                        timingHidden: [], boundaryHidden: [], encoderFrames: 1, hiddenSize: 1,
                        features: [], melFrames: samples.count / 160, melBins: 1, validFrames: samples.count / 160
                    )
                )
            }
        )
        var active = true
        var observedInactive = false
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(
            store: store,
            load: { engine },
            isAppActive: {
                if !active { observedInactive = true }
                return active
            },
            apple: { _ in Issue.record("Apple's pass should not run") },
            capture: { activeCapture = $0 }
        )
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        let session = try #require(
            provider.makeSession(
                request, preparation: try await provider.prepare(request), clock: SystemDictationClock()
            ) as? CohereSession
        )
        _ = try await session.start()
        let events = Mutex<[DictationEvent]>([])
        let collectTask = Task<Void, Error> {
            for try await event in session.events { events.withLock { $0.append(event) } }
        }
        try await push(activeCapture, chunks: 30, stepping: engine)
        #expect(await waitForTestCondition(timeout: .seconds(5)) {
            await engine.recordedWindowCalls.count >= 25
        })
        active = false
        try await push(activeCapture, chunks: 4)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { observedInactive })
        active = true
        try await push(activeCapture, chunks: 30, stepping: engine)
        #expect(await waitForTestCondition(timeout: .seconds(5)) {
            await engine.recordedWindowCalls.count >= 50
        })
        await session.stop()
        try await collectTask.value

        if case .replaceFinalTranscript(let text, true, _, _) = events.withLock({ $0 }).last {
            #expect(text == "Whole take fallback.")
        } else {
            Issue.record("Expected stop to settle the take")
        }
        let calls = await engine.recordedCalls
        #expect(calls.count == 1)
        #expect(calls.first?.language == nil)
        #expect(calls.first?.samples.count == 64 * 2_560)
        #expect(session.cohereMetrics?.finalSplit == nil)
    }

    @Test("A take's memory peak is the process's lifetime peak at stop when the take raised it")
    func takeHealthReportsLifetimePeakWhenItRose() {
        let readings = Mutex<[AppDiagnosticsService.Footprint]>([
            .init(currentMB: 900, lifetimePeakMB: 1_000),
            .init(currentMB: 1_100, lifetimePeakMB: 1_100),
            .init(currentMB: 950, lifetimePeakMB: 1_400),
        ])
        let rose = CohereTakeHealth { readings.withLock { $0.removeFirst() } }
        rose.start(thermal: .nominal)
        rose.sample(thermal: .fair)
        rose.finish(thermal: .nominal)
        #expect(rose.memoryPeakMB == 1_400)
        #expect(rose.thermalMax == 1)

        let flat = Mutex<[AppDiagnosticsService.Footprint]>([
            .init(currentMB: 900, lifetimePeakMB: 2_000),
            .init(currentMB: 1_100, lifetimePeakMB: 2_000),
            .init(currentMB: 950, lifetimePeakMB: 2_000),
        ])
        let earlierPeak = CohereTakeHealth { flat.withLock { $0.removeFirst() } }
        earlierPeak.start(thermal: .nominal)
        earlierPeak.sample(thermal: .nominal)
        earlierPeak.finish(thermal: .nominal)
        #expect(earlierPeak.memoryPeakMB == 1_100)
    }

    @Test("Background at stop waits for didBecomeActive before running GPU transcribe")
    func backgroundAtStopWaitsForActive() async throws {
        let dir = try makeTempDir(prefix: "cohere-sess-bg")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let fakeEngine = FakeCohereEngine(result: .success("transcribed after foreground"))

        var activeContinuation: CheckedContinuation<Void, Never>?
        var didStartWaiting = false

        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in fakeEngine },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal },
            isAppActive: { false },
            waitUntilAppActive: {
                didStartWaiting = true
                await withCheckedContinuation { activeContinuation = $0 }
            },
            offlineFallback: ClosureOfflineFallback { _, _, _ in "" },
            audioSourceFactory: {
                FakeCohereCapture(samplesToDeliver: [0.5, 0.5])
            }
        )

        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        let prep = try await provider.prepare(request)
        let session = try #require(
            provider.makeSession(request, preparation: prep, clock: SystemDictationClock()) as? CohereSession
        )
        _ = try await session.start()

        let collectTask = Task<[DictationEvent], Error> {
            var collected: [DictationEvent] = []
            for try await event in session.events { collected.append(event) }
            return collected
        }

        let stopTask = Task { await session.stop() }
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { didStartWaiting })
        #expect(await fakeEngine.recordedCalls.isEmpty, "Must not run GPU transcribe while inactive")

        activeContinuation?.resume()
        await stopTask.value
        let events = try await collectTask.value
        if case .replaceFinalTranscript(let text, _, _, _) = events.first {
            #expect(text == "transcribed after foreground")
        } else {
            Issue.record("Expected transcript after returning active")
        }
    }

    @Test("Provider unloads engine on memory warning, background, and idle timeout")
    func residencyUnloadTriggers() async throws {
        let dir = try makeTempDir(prefix: "cohere-residency")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)

        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in FakeCohereEngine() },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            idleUnloadTimeout: .milliseconds(80)
        )
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))

        try await provider.prewarm(request)
        #expect(provider.isEngineLoaded)
        provider.handleMemoryWarning()
        #expect(!provider.isEngineLoaded)

        try await provider.prewarm(request)
        #expect(provider.isEngineLoaded)
        provider.handleDidEnterBackground()
        #expect(!provider.isEngineLoaded)

        try await provider.prewarm(request)
        #expect(provider.isEngineLoaded)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { !provider.isEngineLoaded })
    }

    @Test("Load-time memory gate throws insufficientMemory and emits error_kind insufficient_memory")
    func loadTimeMemoryGateEmitsInsufficientMemoryTelemetry() async throws {
        let dir = try makeTempDir(prefix: "cohere-load-mem")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let threshold = CohereModelCatalog.requiredAvailableMemoryBytes(for: .nano)

        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in FakeCohereEngine() },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { threshold - 1 }
        )

        let events = Mutex<[TelemetryEventPayload]>([])
        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))

        await Telemetry.$_observerForTesting.withValue({ payload in
            events.withLock { $0.append(payload) }
        }) {
            do {
                try await provider.prewarm(request)
                Issue.record("Expected CohereEngineError.insufficientMemory")
            } catch let error as CohereEngineError {
                if case .insufficientMemory(let avail, let req) = error {
                    #expect(avail == threshold - 1)
                    #expect(req == threshold)
                } else {
                    Issue.record("Expected insufficientMemory, got \(error)")
                }
            } catch {
                Issue.record("Unexpected error \(error)")
            }
        }

        let loadFailure = events.withLock { $0 }.first {
            $0.name == "app.cohere_model" && $0.tags?["phase"] == "load" && $0.tags?["status"] == "error"
        }
        #expect(loadFailure?.tags?["error_kind"] == "insufficient_memory")
    }

    @Test("Live streaming emits committed/active splits in clean mode, hands off to final batch pass, and records telemetry")
    func liveStreamingAndStopHandOff() async throws {
        let dir = try makeTempDir(prefix: "cohere-live-handoff")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)

        let fakeEngine = FakeCohereEngine(
            result: .success("Ship it tonight, please.")
        ) { _, _ in
            CohereWindowResult(text: "ship it tonight", tokens: [1, 2, 3])
        }

        var activeCapture: FakeCohereCapture?
        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in fakeEngine },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal },
            isAppActive: { true },
            waitUntilAppActive: {},
            offlineFallback: ClosureOfflineFallback { _, _, _ in
                Issue.record("Apple fallback should not run on healthy live + batch take")
                return ""
            },
            audioSourceFactory: {
                let cap = FakeCohereCapture(samplesToDeliver: [])
                activeCapture = cap
                return cap
            }
        )

        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        let prep = try await provider.prepare(request)
        let session = try #require(
            provider.makeSession(request, preparation: prep, clock: SystemDictationClock()) as? CohereSession
        )
        _ = try await session.start()

        let recordedEvents = Mutex<[DictationEvent]>([])
        let collectTask = Task<Void, Error> {
            for try await event in session.events {
                recordedEvents.withLock { $0.append(event) }
            }
        }

        // Feed 4 x 160 ms of voiced audio (>= 0.5 s speech) so live agreement commits "ship it" and holds "tonight".
        let capture = try #require(activeCapture)
        try await push(capture, chunks: 4, stepping: fakeEngine)

        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            recordedEvents.withLock { events in
                events.contains { event in
                    if case .replaceFinalTranscript(let text, let snap, let committed, let active) = event {
                        return !snap && text == "ship it tonight" && committed == "ship it" && active == "tonight"
                    }
                    return false
                }
            }
        })

        // Both live and batch use the exact same transcript mode ("clean") and auto language (nil),
        // and live steps capture timing activations for the model's word timer.
        let windowCalls = await fakeEngine.recordedWindowCalls
        #expect(!windowCalls.isEmpty)
        #expect(windowCalls.allSatisfy { $0.mode == "clean" && $0.language == nil && $0.captureActivations })

        // Stop triggers the full-take batch pass replacing live text with snap = true.
        await session.stop()
        try await collectTask.value

        let allEvents = recordedEvents.withLock { $0 }
        if case .replaceFinalTranscript(let text, let snap, let committed, let active) = allEvents.last {
            #expect(text == "Ship it tonight, please.")
            #expect(snap)
            #expect(committed == "Ship it tonight, please.")
            #expect(active?.isEmpty == true)
        } else {
            Issue.record("Expected final snap replaceFinalTranscript event")
        }

        let batchCalls = await fakeEngine.recordedCalls
        #expect(batchCalls.count == 1)
        #expect(batchCalls.first?.mode == "clean")
        #expect(batchCalls.first?.samples.count == 2_560 * 4)

        let metrics = try #require(session.metrics)
        let cohere = try #require(session.cohereMetrics)
        #expect(metrics.stepP50Ms != nil)
        #expect(metrics.stepP99Ms != nil)
        #expect(cohere.stepsCoalesced != nil)
        #expect(metrics.firstCommittedMs != nil)
        #expect(cohere.thermalState == 0)
    }

    @Test("Mid-take Cohere live error keeps live text on screen and routes kept PCM to Apple offline fallback at stop")
    func midTakeLiveErrorKeepsLiveTextAndFallsBackToApple() async throws {
        let dir = try makeTempDir(prefix: "cohere-live-err")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)

        // Four chunks decode three times (one slice of speech is too little to decode).
        let fakeEngine = FakeCohereEngine(result: .success("should not run batch after live error")) { stepIdx, _ in
            if stepIdx >= 3 {
                throw CohereError.metalCommandFailed("mid-take GPU error")
            }
            return CohereWindowResult(text: "keep this live text", tokens: [1, 2, 3, 4])
        }

        let fallbackSamples = Mutex<[Float]>([])
        let thermal = Mutex(ProcessInfo.ThermalState.nominal)
        var activeCapture: FakeCohereCapture?
        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in fakeEngine },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { thermal.withLock { $0 } },
            isAppActive: { true },
            waitUntilAppActive: {},
            offlineFallback: ClosureOfflineFallback { kept, _, _ in
                fallbackSamples.withLock { $0 = kept.float32Samples() }
                return "keep this live text plus ending"
            },
            audioSourceFactory: {
                let cap = FakeCohereCapture(samplesToDeliver: [])
                activeCapture = cap
                return cap
            }
        )

        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        let prep = try await provider.prepare(request)
        let session = try #require(
            provider.makeSession(request, preparation: prep, clock: SystemDictationClock()) as? CohereSession
        )
        _ = try await session.start()

        let recordedEvents = Mutex<[DictationEvent]>([])
        let streamError = Mutex<Error?>(nil)
        let collectTask = Task<Void, Never> {
            do {
                for try await event in session.events {
                    recordedEvents.withLock { $0.append(event) }
                }
            } catch {
                streamError.withLock { $0 = error }
            }
        }

        let loudChunk = (0 ..< 2_560).map { i in
            Float(0.25 * sin(2 * Float.pi * 440 * Float(i) / 16_000))
        }
        let capture = try #require(activeCapture)

        // First 4 steps commit live text.
        try await push(capture, chunks: 4, stepping: fakeEngine)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            recordedEvents.withLock { events in
                events.contains { event in
                    if case .replaceFinalTranscript(let text, let snap, let committed, _) = event {
                        return !snap && text == "keep this live text" && committed == "keep this live"
                    }
                    return false
                }
            }
        })

        // 5th chunk triggers mid-take engine error; stream must NOT throw and live text must stay.
        capture.pushSamples(loudChunk)
        #expect(await waitForTestCondition(timeout: .seconds(3)) {
            await fakeEngine.windowFailures > 0
        })
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            recordedEvents.withLock { events in
                events.contains { if case .engineLost = $0 { true } else { false } }
            }
        })
        #expect(streamError.withLock { $0 } == nil, "Mid-take live error must not terminate the take")
        // User keeps speaking after the error; audio continues into the kept PCM buffer.
        capture.pushSamples(loudChunk)

        // The device is also critically hot at stop: still the engine-error pass, and heat is reported.
        thermal.withLock { $0 = .critical }
        await session.stop()
        await collectTask.value

        #expect(streamError.withLock { $0 } == nil)
        #expect(await fakeEngine.recordedCalls.isEmpty, "Should skip Cohere batch pass after mid-take live error")
        #expect(fallbackSamples.withLock { $0.count } == 2_560 * 6, "Apple fallback must receive all kept PCM samples")
        #expect(session.cohereMetrics?.finalPass == .engineError)
        #expect(session.cohereMetrics?.thermalFallback == true)
        if case .replaceFinalTranscript(let text, let snap, _, _) = recordedEvents.withLock({ $0.last }) {
            #expect(text == "keep this live text plus ending")
            #expect(snap)
        } else {
            Issue.record("Expected Apple offline fallback transcript at stop")
        }
    }

    @Test("When both mid-take live engine and Apple fallback return empty, kept live text is settled and preserved")
    func fallbackEmptyPreservesKeptLiveText() async throws {
        let dir = try makeTempDir(prefix: "cohere-live-keep")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)

        let fakeEngine = FakeCohereEngine(result: .failure(CohereError.metalCommandFailed("stop fail"))) { stepIdx, _ in
            if stepIdx >= 4 {
                throw CohereError.metalCommandFailed("live fail")
            }
            return CohereWindowResult(text: "preserved live words", tokens: [1, 2, 3])
        }

        var activeCapture: FakeCohereCapture?
        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in fakeEngine },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal },
            isAppActive: { true },
            waitUntilAppActive: {},
            offlineFallback: ClosureOfflineFallback { _, _, _ in "" },
            audioSourceFactory: {
                let cap = FakeCohereCapture(samplesToDeliver: [])
                activeCapture = cap
                return cap
            }
        )

        let request = DictationTakeRequest(locale: Locale(identifier: "en-US"))
        let prep = try await provider.prepare(request)
        let session = try #require(
            provider.makeSession(request, preparation: prep, clock: SystemDictationClock()) as? CohereSession
        )
        _ = try await session.start()

        let recordedEvents = Mutex<[DictationEvent]>([])
        let collectTask = Task<Void, Error> {
            for try await event in session.events {
                recordedEvents.withLock { $0.append(event) }
            }
        }

        let capture = try #require(activeCapture)
        try await push(capture, chunks: 5, stepping: fakeEngine)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            recordedEvents.withLock { events in
                events.contains {
                    if case .replaceFinalTranscript(let text, _, _, _) = $0 {
                        return text == "preserved live words"
                    }
                    return false
                }
            }
        })

        await session.stop()
        try await collectTask.value

        if case .replaceFinalTranscript(let text, let snap, _, _) = recordedEvents.withLock({ $0.last }) {
            #expect(text == "preserved live words")
            #expect(snap)
        } else {
            Issue.record("Expected kept live text to settle when Apple fallback returned empty")
        }
    }

    @Test("VoiceInputManager hands Cohere live text to slice 1 final-pass diff and emits live telemetry without transcript text")
    func voiceInputManagerFinalPassDiffAndTelemetry() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))

        let dir = try makeTempDir(prefix: "cohere-vim-diff")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)

        let fakeEngine = FakeCohereEngine(result: .success("Ship it tomorrow.")) { _, _ in
            CohereWindowResult(text: "ship it tonight", tokens: [1, 2, 3])
        }

        var activeCapture: FakeCohereCapture?
        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in fakeEngine },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal },
            isAppActive: { true },
            waitUntilAppActive: {},
            offlineFallback: ClosureOfflineFallback { _, _, _ in "" },
            audioSourceFactory: {
                let cap = FakeCohereCapture(samplesToDeliver: [])
                activeCapture = cap
                return cap
            }
        )

        let gates = CohereRoutingGates(
            isPlatformEnabled: { true },
            isDeviceSupported: { true },
            isModelReady: { true },
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal }
        )
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            routeResolver: VoiceInputRouteResolver(cohereGates: gates) { _, _ in true },
            systemAccess: MockVoiceInputSystemAccess(),
            noticeEnvironment: .neverExpiring,
            showsFinalPassChanges: { true }
        )

        let telemetryEvents = Mutex<[TelemetryEventPayload]>([])
        try await Telemetry.$_observerForTesting.withValue(
            { payload in
                telemetryEvents.withLock { $0.append(payload) }
            },
            operation: {
                try await manager.startRecording(keyboardLanguage: "en-US", source: "composer_mic")
                let capture = try #require(activeCapture)
                try await push(capture, chunks: 4, stepping: fakeEngine)

                #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
                    manager.currentTranscript == "ship it tonight"
                })
                #expect(manager.currentTranscriptVolatileSuffixLength == "tonight".count)

                let final = await manager.stopRecording()
                #expect(final == "Ship it tomorrow.")
            }
        )

        // Slice 1 final-pass diff received live -> final.
        let finalPass = try #require(manager.finalPass)
        #expect(finalPass.diff.liveText == "ship it tonight")
        #expect(finalPass.diff.finalText == "Ship it tomorrow.")
        #expect(finalPass.diff.changedWordCount == 1)

        // Dictation end telemetry carries Cohere live metrics and zero transcript text.
        let endEvent = try #require(
            telemetryEvents.withLock { $0 }.last { $0.name == "app.dictation_end" }
        )
        #expect(endEvent.tags?["voice_engine"] == "cohere")
        #expect(endEvent.fields["step_p50_ms"] != nil)
        #expect(endEvent.fields["step_p99_ms"] != nil)
        #expect(endEvent.fields["steps_coalesced"] == 0)
        #expect(endEvent.fields["first_committed_ms"] != nil)
        #expect(endEvent.fields["thermal_state"] == 0)
        #expect(endEvent.fields["thermal_state_max"] == 0)
        #expect(endEvent.fields["thermal_fallback"] == 0)
        #expect((endEvent.fields["decode_count"] ?? 0) >= 3)
        #expect((endEvent.fields["memory_peak_mb"] ?? 0) > 0)
        #expect(endEvent.fields["step_p95_ms"] != nil)
        #expect((endEvent.fields["step_max_ms"] ?? -1) >= (endEvent.fields["step_p99_ms"] ?? 0))
        // Every pushed chunk was loud, and the live text only grew.
        #expect(endEvent.fields["speech_ratio"] == 1)
        #expect(endEvent.fields["live_retracted_words"] == 0)
        // Every Cohere take runs the pause pass and reports it; this take never paused.
        #expect(endEvent.fields["pause_pass_count"] == 0)
        #expect(endEvent.fields["pause_pass_failures"] == 0)
        #expect(endEvent.tags?["live_final_pass"] == "stop")
        // "ship it" was committed live, and the final pass kept both words.
        #expect(endEvent.fields["live_committed_words"] == 2)
        #expect(endEvent.fields["live_missing_run_max"] == 0)
        #expect(endEvent.fields["batch_retried"] == 0)
        for (_, tagValue) in endEvent.tags ?? [:] {
            #expect(!tagValue.lowercased().contains("ship"))
            #expect(!tagValue.lowercased().contains("tomorrow"))
        }
    }

    @Test("A cold Cohere take is ready before the model loads, and the audio spoken during the load reaches live text and the batch")
    func coldTakeIsReadyBeforeModelLoads() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))

        let dir = try makeTempDir(prefix: "cohere-ready-at-mic")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let engine = FakeCohereEngine(result: .success("Ship it tonight.")) { _, _ in
            CohereWindowResult(text: "ship it tonight", tokens: [1, 2, 3])
        }
        let held = HeldCohereLoad()
        var activeCapture: FakeCohereCapture?
        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in await held.load(engine) },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal },
            isAppActive: { true },
            waitUntilAppActive: {},
            offlineFallback: ClosureOfflineFallback { _, _, _ in
                Issue.record("Apple's pass should not run when the model loads")
                return ""
            },
            audioSourceFactory: {
                let cap = FakeCohereCapture(samplesToDeliver: [])
                activeCapture = cap
                return cap
            }
        )
        let gates = CohereRoutingGates(
            isPlatformEnabled: { true },
            isDeviceSupported: { true },
            isModelReady: { true },
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal }
        )
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            routeResolver: VoiceInputRouteResolver(cohereGates: gates) { _, _ in true },
            systemAccess: MockVoiceInputSystemAccess(),
            noticeEnvironment: .neverExpiring
        )

        let telemetryEvents = Mutex<[TelemetryEventPayload]>([])
        try await Telemetry.$_observerForTesting.withValue(
            { payload in
                telemetryEvents.withLock { $0.append(payload) }
            },
            operation: {
                try await manager.startRecording(keyboardLanguage: "en-US", source: "composer_mic")
                // Recording, which is when the composer plays the ready haptic, while the model still loads.
                #expect(manager.isRecording)
                #expect(await waitForMainActorCondition(timeout: .seconds(3)) { held.started })
                #expect(!provider.isEngineLoaded)

                let capture = try #require(activeCapture)
                try await push(capture, chunks: 4)
                #expect(manager.currentTranscript.isEmpty)
                #expect(await engine.recordedWindowCalls.isEmpty)

                held.release()
                #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
                    manager.currentTranscript == "ship it tonight"
                })
                // The first live step decoded everything spoken during the load.
                #expect(await engine.recordedWindowCalls.first?.sampleCount == 2_560 * 4)

                let final = await manager.stopRecording()
                #expect(final == "Ship it tonight.")
            }
        )

        #expect(await engine.recordedCalls.first?.samples.count == 2_560 * 4)
        let events = telemetryEvents.withLock { $0 }
        let setup = try #require(events.last { $0.name == "app.dictation_setup" })
        #expect(setup.tags?["model_path"] == "cold")
        let end = try #require(events.last { $0.name == "app.dictation_end" })
        #expect(end.fields["steps_coalesced"] == 0)
        // Four 160 ms chunks were spoken before live text could start.
        #expect(end.fields["live_catchup_ms"] == 640)
        #expect(end.tags?["live_final_pass"] == "stop")
    }

    @Test("VoiceInputManager preserves Cohere live text even when both live engine and Apple fallback throw")
    func voiceInputManagerKeepsLiveTextWhenFallbackAlsoThrows() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))

        let dir = try makeTempDir(prefix: "cohere-vim-keep")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)

        let fakeEngine = FakeCohereEngine(result: .failure(CohereError.metalCommandFailed("stop fail"))) { stepIdx, _ in
            if stepIdx >= 4 {
                throw CohereError.metalCommandFailed("mid-take fail")
            }
            return CohereWindowResult(text: "never lose a take", tokens: [1, 2, 3, 4])
        }

        var activeCapture: FakeCohereCapture?
        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in fakeEngine },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal },
            isAppActive: { true },
            waitUntilAppActive: {},
            offlineFallback: ClosureOfflineFallback { _, _, _ in
                throw VoiceInputError.localeNotSupported("en-US")
            },
            audioSourceFactory: {
                let cap = FakeCohereCapture(samplesToDeliver: [])
                activeCapture = cap
                return cap
            }
        )

        let gates = CohereRoutingGates(
            isPlatformEnabled: { true },
            isDeviceSupported: { true },
            isModelReady: { true },
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal }
        )
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            routeResolver: VoiceInputRouteResolver(cohereGates: gates) { _, _ in true },
            systemAccess: MockVoiceInputSystemAccess(),
            noticeEnvironment: .neverExpiring
        )

        // The failed engine ends the take as Stop would; its words go to the caller.
        var kept: String?
        try await manager.startRecording(keyboardLanguage: "en-US", source: "composer_mic", onInterrupted: { kept = $0 })
        let capture = try #require(activeCapture)
        try await push(capture, chunks: 6, stepping: fakeEngine)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { kept != nil })
        #expect(kept == "never lose a take")
    }

    @Test("An audio session interruption on a Cohere take keeps the Cohere final, says why it stopped, and tags iOS's reason")
    func interruptedCohereTakeFinishesThroughCohereWithNotice() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))

        let dir = try makeTempDir(prefix: "cohere-interrupted")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let fakeEngine = FakeCohereEngine(result: .success("Ship it tomorrow.")) { _, _ in
            CohereWindowResult(text: "ship it tonight", tokens: [1, 2, 3])
        }
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(
            store: store,
            load: { fakeEngine },
            apple: { _ in Issue.record("Apple's pass should not run while the app stays active") }
        ) { activeCapture = $0 }
        let gates = CohereRoutingGates(
            isPlatformEnabled: { true },
            isDeviceSupported: { true },
            isModelReady: { true },
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal }
        )
        let systemEvents = NotificationCenter()
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            routeResolver: VoiceInputRouteResolver(cohereGates: gates) { _, _ in true },
            systemAccess: MockVoiceInputSystemAccess(),
            systemEvents: systemEvents,
            noticeEnvironment: .neverExpiring,
            showsFinalPassChanges: { true }
        )
        let owner = ComposerShared.VoiceInputOwner.inlineComposer

        var kept: String?
        let capture = TelemetryCapture()
        try await capture.run {
            try await manager.startRecording(
                keyboardLanguage: "en-US", source: owner.rawValue, onInterrupted: { kept = $0 }
            )
            try await push(activeCapture, chunks: 4, stepping: fakeEngine)
            #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
                manager.currentTranscript == "ship it tonight"
            })
            systemEvents.post(
                name: AVAudioSession.interruptionNotification, object: nil,
                userInfo: [
                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
                    AVAudioSessionInterruptionReasonKey: AVAudioSession.InterruptionReason.routeDisconnected.rawValue,
                ]
            )
            #expect(await waitForMainActorCondition(timeout: .seconds(3)) { kept != nil })
        }

        #expect(kept == "Ship it tomorrow.")
        #expect(await fakeEngine.recordedCalls.count == 1)
        let notice = try #require(ComposerShared.captureFailure(manager, owner: owner))
        #expect(notice.message == "The headset or another app took the microphone. What you said so far was kept.")
        // The final pass still replaced the live text, and Undo can bring it back.
        #expect(manager.finalPass?.diff.liveText == "ship it tonight")

        let interrupted = try #require(capture.events(named: AppDictationInterrupted.name).first)
        #expect(interrupted.tags?["interruption"] == "audio_session")
        #expect(interrupted.tags?["audio_interruption_reason"] == "route_disconnected")
        let end = try #require(capture.events(named: AppDictationEnd.name).first)
        #expect(end.tags?["live_final_pass"] == "stop")
    }
}

// MARK: - A lost take ends like Stop

extension CohereSessionTests {
    /// A Cohere take through the manager whose microphone can be lost and whose Apple pass
    /// answers `apple` (nil: it fails).
    private func makeLossManager(
        store: CohereModelStore,
        engine: FakeCohereEngine,
        apple: String?,
        applePasses: ApplePassCount,
        isAppActive: @escaping @MainActor () -> Bool = { true },
        waitUntilAppActive: @escaping @MainActor () async -> Void = {},
        stopLimits: CohereSession.StopLimits = CohereSession.StopLimits(),
        microphoneLost: @escaping @MainActor @Sendable () -> Bool = { false },
        capture: @escaping @MainActor @Sendable (FakeCohereCapture) -> Void
    ) -> VoiceInputManager {
        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in engine },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal },
            isAppActive: isAppActive,
            waitUntilAppActive: waitUntilAppActive,
            offlineFallback: ClosureOfflineFallback { _, _, _ in
                applePasses.count()
                guard let apple else { throw TestVoiceError("Speech assets missing") }
                return apple
            },
            stopLimits: stopLimits,
            audioSourceFactory: {
                let cap = FakeCohereCapture(samplesToDeliver: [], microphoneLost: microphoneLost)
                capture(cap)
                return cap
            }
        )
        let gates = CohereRoutingGates(
            isPlatformEnabled: { true },
            isDeviceSupported: { true },
            isModelReady: { true },
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal }
        )
        return VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            routeResolver: VoiceInputRouteResolver(cohereGates: gates) { _, _ in true },
            systemAccess: MockVoiceInputSystemAccess(),
            noticeEnvironment: .neverExpiring,
            showsFinalPassChanges: { true }
        )
    }

    @Test("AirPods lost mid-take: the Cohere take ends as Stop would, with its batch pass over the kept audio")
    func routeLostMidTakeEndsLikeStopWithTheBatchPass() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))
        let dir = try makeTempDir(prefix: "cohere-route-lost")
        defer { try? FileManager.default.removeItem(at: dir) }
        let engine = FakeCohereEngine(result: .success("Ship it tomorrow.")) { _, _ in
            CohereWindowResult(text: "ship it tonight", tokens: [1, 2, 3])
        }
        var lost = false
        var activeCapture: FakeCohereCapture?
        let applePasses = ApplePassCount()
        let manager = makeLossManager(
            store: try makeReadyStore(dir: dir), engine: engine, apple: "apple words", applePasses: applePasses,
            microphoneLost: { lost },
            capture: { activeCapture = $0 }
        )
        var kept: String?
        let capture = TelemetryCapture()
        try await capture.run {
            try await manager.startRecording(keyboardLanguage: "en-US", source: "composer_mic", onInterrupted: { kept = $0 })
            try await push(activeCapture, chunks: 4, stepping: engine)
            #expect(await waitForMainActorCondition(timeout: .seconds(3)) { manager.currentTranscript == "ship it tonight" })

            lost = true
            await manager.handleLostBluetoothRoute(
                rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                previousHadBluetooth: true
            )
            #expect(await waitForMainActorCondition(timeout: .seconds(3)) { kept != nil })
        }

        #expect(kept == "Ship it tomorrow.")
        let calls = await engine.recordedCalls
        #expect(calls.count == 1)
        #expect(calls.first?.samples.count == 4 * 2_560, "The batch pass hears every kept sample")
        #expect(applePasses.value == 0)
        #expect(manager.currentComposerCaptureFailure?.message.contains("Bluetooth microphone disconnected") == true)
        #expect(manager.finalPass?.diff.liveText == "ship it tonight")
        let interrupted = try #require(capture.events(named: AppDictationInterrupted.name).first)
        #expect(interrupted.tags?["interruption"] == "route_lost")
        #expect(interrupted.fields["kept_text"] == 1)
    }

    @Test("A Cohere engine that fails mid-take ends the take as Stop would, finished by Apple's pass")
    func engineFailureMidTakeEndsLikeStopWithApplesPass() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))
        let dir = try makeTempDir(prefix: "cohere-engine-lost")
        defer { try? FileManager.default.removeItem(at: dir) }
        let engine = FakeCohereEngine(result: .success("unused")) { index, _ in
            guard index == 0 else { throw TestVoiceError("Metal device lost") }
            return CohereWindowResult(text: "ship it tonight", tokens: [1, 2, 3])
        }
        var activeCapture: FakeCohereCapture?
        let applePasses = ApplePassCount()
        let manager = makeLossManager(
            store: try makeReadyStore(dir: dir), engine: engine, apple: "Ship it tomorrow.", applePasses: applePasses,
            capture: { activeCapture = $0 }
        )
        var kept: String?
        let capture = TelemetryCapture()
        try await capture.run {
            try await manager.startRecording(keyboardLanguage: "en-US", source: "composer_mic", onInterrupted: { kept = $0 })
            try await push(activeCapture, chunks: 4, stepping: engine)
            #expect(await waitForMainActorCondition(timeout: .seconds(3)) { kept != nil })
        }

        #expect(kept == "Ship it tomorrow.")
        #expect(applePasses.value == 1)
        #expect(await engine.recordedCalls.isEmpty, "A failed engine gets no batch pass")
        #expect(manager.currentComposerCaptureFailure?.message == VoiceInputManager.sessionLostMessage)
        let interrupted = try #require(capture.events(named: AppDictationInterrupted.name).first)
        #expect(interrupted.tags?["interruption"] == "backend_drop")
    }

    @Test("When Apple's pass fails after a lost Cohere engine, the live text stays")
    func failedApplePassKeepsTheLiveText() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))
        let dir = try makeTempDir(prefix: "cohere-apple-failed")
        defer { try? FileManager.default.removeItem(at: dir) }
        let engine = FakeCohereEngine(result: .success("unused")) { index, _ in
            guard index == 0 else { throw TestVoiceError("Metal device lost") }
            return CohereWindowResult(text: "ship it tonight", tokens: [1, 2, 3])
        }
        var activeCapture: FakeCohereCapture?
        let applePasses = ApplePassCount()
        let manager = makeLossManager(
            store: try makeReadyStore(dir: dir), engine: engine, apple: nil, applePasses: applePasses,
            capture: { activeCapture = $0 }
        )
        var kept: String?
        try await manager.startRecording(keyboardLanguage: "en-US", source: "composer_mic", onInterrupted: { kept = $0 })
        try await push(activeCapture, chunks: 4, stepping: engine)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { kept != nil })

        #expect(kept == "ship it tonight")
        #expect(applePasses.value == 1)
        #expect(manager.currentComposerCaptureFailure?.message == VoiceInputManager.sessionLostMessage)
    }

    @Test("Stop never waits forever for the app to come back: past the limit Apple's pass finishes the take")
    func appThatNeverBecomesActiveIsBounded() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))
        let dir = try makeTempDir(prefix: "cohere-never-active")
        defer { try? FileManager.default.removeItem(at: dir) }
        let engine = FakeCohereEngine(result: .success("Ship it tomorrow.")) { _, _ in
            CohereWindowResult(text: "ship it tonight", tokens: [1, 2, 3])
        }
        var active = true
        let neverActive = AsyncGate()
        var activeCapture: FakeCohereCapture?
        let applePasses = ApplePassCount()
        let manager = makeLossManager(
            store: try makeReadyStore(dir: dir), engine: engine, apple: "apple words", applePasses: applePasses,
            isAppActive: { active },
            waitUntilAppActive: { await neverActive.wait() },
            stopLimits: CohereSession.StopLimits(appActive: .milliseconds(100)),
            capture: { activeCapture = $0 }
        )
        try await manager.startRecording(keyboardLanguage: "en-US", source: "composer_mic")
        try await push(activeCapture, chunks: 4, stepping: engine)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { manager.currentTranscript == "ship it tonight" })

        active = false
        let started = ContinuousClock.now
        let final = await manager.stopRecording()
        await neverActive.open()

        #expect(started.duration(to: .now) < .seconds(5))
        #expect(final == "apple words")
        #expect(applePasses.value == 1)
        #expect(await engine.recordedCalls.isEmpty)
    }

    @Test("A Cohere batch pass that never returns is given up on, and Apple's pass finishes the take")
    func batchPassThatNeverReturnsIsBounded() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))
        let dir = try makeTempDir(prefix: "cohere-batch-hangs")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hang = DispatchSemaphore(value: 0)
        let engine = FakeCohereEngine(
            result: .success("unused"),
            windowHandler: { _, _ in CohereWindowResult(text: "ship it tonight", tokens: [1, 2, 3]) },
            batchHandler: { _ in
                _ = hang.wait(timeout: .now() + 30)
                return "too late"
            }
        )
        var activeCapture: FakeCohereCapture?
        let applePasses = ApplePassCount()
        let manager = makeLossManager(
            store: try makeReadyStore(dir: dir), engine: engine, apple: "apple words", applePasses: applePasses,
            stopLimits: CohereSession.StopLimits(minimumPass: .milliseconds(200)),
            capture: { activeCapture = $0 }
        )
        try await manager.startRecording(keyboardLanguage: "en-US", source: "composer_mic")
        try await push(activeCapture, chunks: 4, stepping: engine)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { manager.currentTranscript == "ship it tonight" })

        let started = ContinuousClock.now
        let final = await manager.stopRecording()
        hang.signal()

        #expect(started.duration(to: .now) < .seconds(5))
        #expect(final == "apple words")
        #expect(applePasses.value == 1)
    }

    @Test(
        "Cohere passes language nil (auto) for live, final, and prewarm across supported keyboards regardless of device language",
        arguments: ["en-US", "zh-Hans", "ja-JP"]
    )
    func cohereAlwaysUsesAutoLanguageRegardlessOfKeyboardOrDevice(keyboardID: String) async throws {
        let dir = try makeTempDir(prefix: "cohere-auto-\(keyboardID)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let engine = FakeCohereEngine(result: .success("Ship it tonight.")) { _, _ in
            CohereWindowResult(text: "ship it tonight", tokens: [1, 2, 3])
        }
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(
            store: store,
            load: { engine },
            apple: { _ in Issue.record("Apple fallback should not run") },
            capture: { activeCapture = $0 },
            preferredLanguages: ["fr-FR", "zh-Hans-CN"]
        )

        let request = DictationTakeRequest(locale: Locale(identifier: keyboardID))
        try await provider.prewarm(request)
        #expect(provider.isEngineLoaded)

        let prep = try await provider.prepare(request)
        #expect(prep.transcriptionLocale == nil)
        let session = try provider.makeSession(request, preparation: prep, clock: SystemDictationClock())
        _ = try await session.start()
        let collectTask = Task<Void, Error> {
            for try await _ in session.events {}
        }
        try await push(activeCapture, chunks: 4, stepping: engine)
        #expect(await waitForTestCondition(timeout: .seconds(3)) {
            await !engine.recordedWindowCalls.isEmpty
        })
        await session.stop()
        try await collectTask.value

        let windowCalls = await engine.recordedWindowCalls
        #expect(!windowCalls.isEmpty)
        #expect(windowCalls.allSatisfy { $0.language == nil })
        // The device prefers zh, not ja or ko: live decodes write no kana or Hangul.
        #expect(windowCalls.allSatisfy { $0.suppressing == [.kana, .hangul] })
        let batchCalls = await engine.recordedCalls
        #expect(batchCalls.count == 1)
        #expect(batchCalls.first?.language == nil)
    }

    @Test(
        "Cohere telemetry reports locale auto and hides keyboard label across supported keyboards",
        arguments: ["en-US", "zh-Hans", "ja-JP"]
    )
    func cohereTelemetryReportsAutoLocale(keyboardID: String) async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))

        let dir = try makeTempDir(prefix: "cohere-tel-\(keyboardID)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let engine = FakeCohereEngine(result: .success("Ship it tonight.")) { _, _ in
            CohereWindowResult(text: "ship it tonight", tokens: [1, 2, 3])
        }
        var activeCapture: FakeCohereCapture?
        let provider = makeLiveProvider(
            store: store,
            load: { engine },
            apple: { _ in Issue.record("Apple fallback should not run") },
            capture: { activeCapture = $0 }
        )
        let gates = CohereRoutingGates(
            isPlatformEnabled: { true },
            isDeviceSupported: { true },
            isModelReady: { true },
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal }
        )
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            routeResolver: VoiceInputRouteResolver(cohereGates: gates) { _, _ in true },
            systemAccess: MockVoiceInputSystemAccess(),
            noticeEnvironment: .neverExpiring
        )

        let events = Mutex<[TelemetryEventPayload]>([])
        try await Telemetry.$_observerForTesting.withValue({ payload in
            events.withLock { $0.append(payload) }
        }) {
            await manager.prewarm(keyboardLanguage: keyboardID, source: "test")
            try await manager.startRecording(keyboardLanguage: keyboardID, source: "composer_mic")
            #expect(manager.activeEngine == .cohere)
            #expect(manager.activeLanguageLabel == nil, "Cohere auto-detect must not show keyboard language")
            try await push(activeCapture, chunks: 4, stepping: engine)
            #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
                manager.currentTranscript == "ship it tonight"
            })
            _ = await manager.stopRecording()
        }

        let collected = events.withLock { $0 }
        for name in ["app.dictation_prewarm", "app.dictation_setup", "app.dictation_first_result", "app.dictation_end"] {
            let event = try #require(collected.last { $0.name == name }, "Missing \(name)")
            #expect(event.tags?["voice_engine"] == "cohere", "\(name)")
            #expect(event.tags?["locale"] == "auto", "\(name) should report auto, not \(keyboardID)")
        }
    }

    @Test(
        "Unsupported keyboard languages route Cohere takes to Apple with locale_unsupported, keyboard telemetry, and keyboard badge",
        arguments: [("ru-RU", "RU"), ("hi-IN", "HI"), ("th-TH", "TH"), ("zh-Hant-TW", "中")]
    )
    func unsupportedKeyboardFallsBackToAppleWithKeyboardTelemetryAndBadge(
        keyboardID: String,
        expectedBadge: String
    ) async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))

        let appleSession = MockVoiceSession()
        let appleProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        appleProvider.makeSessionHandler = { _, _ in appleSession }
        let cohereProvider = MockVoiceProvider(id: .cohere, engine: .cohere)
        let gates = CohereRoutingGates(
            isPlatformEnabled: { true },
            isDeviceSupported: { true },
            isModelReady: { true },
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { .nominal }
        )
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [appleProvider, cohereProvider]),
            routeResolver: VoiceInputRouteResolver(cohereGates: gates) { _, _ in true },
            systemAccess: MockVoiceInputSystemAccess(),
            noticeEnvironment: .neverExpiring
        )

        let events = Mutex<[TelemetryEventPayload]>([])
        try await Telemetry.$_observerForTesting.withValue({ payload in
            events.withLock { $0.append(payload) }
        }) {
            await manager.prewarm(keyboardLanguage: keyboardID, source: "test")
            try await manager.startRecording(keyboardLanguage: keyboardID, source: "composer_mic")
            #expect(manager.activeEngine == .classicDictation)
            #expect(manager.activeLanguageLabel == expectedBadge)
            #expect(appleProvider.lastRequest?.locale.identifier(.bcp47) == keyboardID)
            appleSession.yieldEvent(.partialTranscript("test"))
            #expect(await waitForMainActorCondition(timeout: .seconds(2)) { !manager.currentTranscript.isEmpty })
            _ = await manager.stopRecording()
        }

        let collected = events.withLock { $0 }
        let prewarm = try #require(collected.last { $0.name == "app.dictation_prewarm" })
        #expect(prewarm.tags?["voice_engine"] == "dictation")
        #expect(prewarm.tags?["fallback_reason"] == "locale_unsupported")
        #expect(prewarm.tags?["locale"] == keyboardID)
        let setup = try #require(collected.last { $0.name == "app.dictation_setup" })
        #expect(setup.tags?["voice_engine"] == "dictation")
        #expect(setup.tags?["fallback_reason"] == "locale_unsupported")
        #expect(setup.tags?["locale"] == keyboardID)
        let first = try #require(collected.last { $0.name == "app.dictation_first_result" })
        #expect(first.tags?["locale"] == keyboardID)
        let end = try #require(collected.last { $0.name == "app.dictation_end" })
        #expect(end.tags?["locale"] == keyboardID)
    }

    @Test("Memory gate failure routes Cohere take to Apple with keyboard locale in telemetry and mic badge")
    func memoryGateFallbackReportsKeyboardLocaleAndBadge() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .cohereNano))

        let appleSession = MockVoiceSession()
        let appleProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        appleProvider.makeSessionHandler = { _, _ in appleSession }
        let cohereProvider = MockVoiceProvider(id: .cohere, engine: .cohere)
        let gates = CohereRoutingGates(
            isPlatformEnabled: { true },
            isDeviceSupported: { true },
            isModelReady: { true },
            availableMemoryBytes: { 0 },
            thermalState: { .nominal }
        )
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [appleProvider, cohereProvider]),
            routeResolver: VoiceInputRouteResolver(cohereGates: gates) { _, _ in true },
            systemAccess: MockVoiceInputSystemAccess(),
            noticeEnvironment: .neverExpiring
        )

        let events = Mutex<[TelemetryEventPayload]>([])
        try await Telemetry.$_observerForTesting.withValue({ payload in
            events.withLock { $0.append(payload) }
        }) {
            try await manager.startRecording(keyboardLanguage: "zh-Hans", source: "composer_mic")
            #expect(manager.activeEngine == .classicDictation)
            #expect(manager.activeLanguageLabel == "中")
            appleSession.yieldEvent(.partialTranscript("你好"))
            #expect(await waitForMainActorCondition(timeout: .seconds(2)) { !manager.currentTranscript.isEmpty })
            _ = await manager.stopRecording()
        }

        let collected = events.withLock { $0 }
        let setup = try #require(collected.last { $0.name == "app.dictation_setup" })
        #expect(setup.tags?["voice_engine"] == "dictation")
        #expect(setup.tags?["fallback_reason"] == "insufficient_memory")
        #expect(setup.tags?["locale"] == "zh-Hans")
        let end = try #require(collected.last { $0.name == "app.dictation_end" })
        #expect(end.tags?["locale"] == "zh-Hans")
    }

    @Test("Mic button chrome shows a language-neutral symbol for Cohere takes and keeps keyboard mark for Apple takes")
    func micButtonChromeShowsNeutralSymbolForCohereAndKeyboardMarkForApple() throws {
        let savedStyle = AppPreferenceStore.Appearance.dictationIndicatorStyle
        defer { AppPreferenceStore.Appearance.setDictationIndicatorStyle(savedStyle) }

        func findLabel(in view: UIView) -> UILabel? {
            view.subviews.compactMap { $0 as? UILabel }.first
        }
        func findImageView(in view: UIView) -> UIImageView? {
            view.subviews.compactMap { $0 as? UIImageView }.first
        }

        // 1. Ring style: Cohere (languageLabel nil) shows "cpu" symbol (never "??" or Live Voice's
        // "waveform"); Apple shows "中".
        AppPreferenceStore.Appearance.setDictationIndicatorStyle(.ring)
        let ringChrome = MicButtonChromeView()
        let coherePresentation = ComposerShared.MicButtonPresentation(
            isRecording: true, isPreparing: false, isProcessing: false, isBlockedByOtherOwner: false,
            voiceSpectrum: .zero, languageLabel: nil, engineBadge: .onDevice, accessibilityValue: "On-device"
        )
        ringChrome.apply(presentation: coherePresentation, accentColor: .systemBlue, animated: false)
        #expect(findLabel(in: ringChrome)?.isHidden == true)
        #expect(findImageView(in: ringChrome)?.isHidden == false)
        let rendered = try #require(findImageView(in: ringChrome)?.image)
        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 44 * 0.4, weight: .bold)
        let expectedCpu = try #require(UIImage(systemName: "cpu", withConfiguration: symbolConfig))
        let liveVoiceWaveform = try #require(UIImage(systemName: "waveform", withConfiguration: symbolConfig))
        #expect(rendered.pngData() == expectedCpu.pngData())
        #expect(rendered.pngData() != liveVoiceWaveform.pngData())
        #expect(ringChrome.accessibilityValue == "On-device")

        let applePresentation = ComposerShared.MicButtonPresentation(
            isRecording: true, isPreparing: false, isProcessing: false, isBlockedByOtherOwner: false,
            voiceSpectrum: .zero, languageLabel: "中", engineBadge: .onDevice, accessibilityValue: "On-device"
        )
        ringChrome.apply(presentation: applePresentation, accentColor: .systemBlue, animated: false)
        #expect(findLabel(in: ringChrome)?.isHidden == false)
        #expect(findLabel(in: ringChrome)?.text == "中")
        #expect(findImageView(in: ringChrome)?.isHidden == true)

        // 2. Orb style: Apple speaks route + keyboard mark; switching to Cohere drops the keyboard mark.
        AppPreferenceStore.Appearance.setDictationIndicatorStyle(.composing)
        let orbChrome = MicButtonChromeView()
        orbChrome.apply(presentation: applePresentation, accentColor: .systemBlue, animated: false)
        #expect(orbChrome.accessibilityValue == "On-device, 中")

        orbChrome.apply(presentation: coherePresentation, accentColor: .systemBlue, animated: false)
        #expect(orbChrome.accessibilityValue == "On-device")
    }
}

/// How many times Apple's offline pass ran.
private final class ApplePassCount: Sendable {
    private let runs = Mutex(0)
    var value: Int { runs.withLock { $0 } }
    func count() { runs.withLock { $0 += 1 } }
}
