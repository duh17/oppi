import CryptoKit
import Foundation
import Synchronization
import Testing
import UIKit
@testable import Oppi

// MARK: - Test Doubles

private actor FakeCohereEngine: CohereTranscribing {
    let residentBytes: Int
    var recordedCalls: [(samples: [Float], language: String?, mode: String)] = []
    var result: Result<String, Error>

    init(residentBytes: Int = 540 * 1024 * 1024, result: Result<String, Error> = .success("hello from cohere")) {
        self.residentBytes = residentBytes
        self.result = result
    }

    func transcribe(samples: [Float], language: String?, mode: String) async throws -> String {
        recordedCalls.append((samples, language, mode))
        return try result.get()
    }
}

private final class FakeCohereCapture: CohereAudioCapturing {
    let audioLevels: AsyncStream<VoiceSpectrumFrame>
    private let levelContinuation: AsyncStream<VoiceSpectrumFrame>.Continuation
    private let sampleBuffer: CohereTakeSampleBuffer
    private let samplesToDeliver: [Float]
    private(set) var isRunning = true
    private(set) var stopFlushValues: [Bool] = []

    init(sampleBuffer: CohereTakeSampleBuffer, samplesToDeliver: [Float]) {
        self.sampleBuffer = sampleBuffer
        self.samplesToDeliver = samplesToDeliver
        let (stream, continuation) = AsyncStream.makeStream(of: VoiceSpectrumFrame.self)
        self.audioLevels = stream
        self.levelContinuation = continuation
        sampleBuffer.append(samplesToDeliver)
        continuation.yield(VoiceSpectrumFrame(level: 0.4, bands: .zero))
    }

    func stop(flush: Bool) {
        isRunning = false
        stopFlushValues.append(flush)
        levelContinuation.finish()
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
                mode: .cohere,
                fallback: .classicDictation,
                locale: Locale(identifier: id),
                serverDictationAvailable: true
            )
            #expect(route.engine == .cohere, "Expected .cohere for \(id)")
            #expect(route.cohereFallbackReason == nil)
        }
    }

    @Test("Traditional Chinese, Cantonese, and unsupported languages fall back to Apple (never server)")
    func unsupportedLocalesFallBackToApple() async {
        let resolver = VoiceInputRouteResolver(cohereGates: makeGates()) { engine, _ in
            engine == .classicDictation
        }
        let excluded = ["zh-Hant", "zh-Hant-TW", "zh-TW", "zh-HK", "zh-MO", "yue", "yue-HK", "ru-RU", "hi-IN", "sv-SE"]
        for id in excluded {
            let route = await resolver.resolveRoute(
                mode: .cohere,
                fallback: .classicDictation,
                locale: Locale(identifier: id),
                serverDictationAvailable: true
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
            mode: .cohere,
            fallback: .classicDictation,
            locale: Locale(identifier: "en-US"),
            serverDictationAvailable: true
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
            mode: .cohere,
            fallback: .classicDictation,
            locale: Locale(identifier: "en-US"),
            serverDictationAvailable: true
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
            mode: .cohere,
            fallback: .classicDictation,
            locale: Locale(identifier: "en-US"),
            serverDictationAvailable: true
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
            mode: .cohere,
            fallback: .classicDictation,
            locale: Locale(identifier: "en-US"),
            serverDictationAvailable: true
        )
        #expect(belowRoute.engine == .classicDictation)
        #expect(belowRoute.cohereFallbackReason == .insufficientMemory)

        // Loaded model + low free memory -> still Cohere (never counts loaded weights against itself).
        let loadedLowMem = VoiceInputRouteResolver(
            cohereGates: makeGates(modelLoaded: true, availableMemoryBytes: 400_000_000)
        ) { engine, _ in engine == .classicDictation }
        let loadedRoute = await loadedLowMem.resolveRoute(
            mode: .cohere,
            fallback: .classicDictation,
            locale: Locale(identifier: "en-US"),
            serverDictationAvailable: true
        )
        #expect(loadedRoute.engine == .cohere)
        #expect(loadedRoute.cohereFallbackReason == nil)

        // Not loaded + at threshold -> Cohere.
        let atThreshold = VoiceInputRouteResolver(
            cohereGates: makeGates(modelLoaded: false, availableMemoryBytes: threshold)
        ) { engine, _ in engine == .classicDictation }
        let atThresholdRoute = await atThreshold.resolveRoute(
            mode: .cohere,
            fallback: .classicDictation,
            locale: Locale(identifier: "en-US"),
            serverDictationAvailable: true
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
        fallbackManager.setEngineMode(.cohere)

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
        loadedManager.setEngineMode(.cohere)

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
                mode: .cohere,
                fallback: .classicDictation,
                locale: Locale(identifier: "en-US"),
                serverDictationAvailable: true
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
                mode: .cohere,
                fallback: .classicDictation,
                locale: Locale(identifier: "en-US"),
                serverDictationAvailable: true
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
                mode: .cohere,
                fallback: .classicDictation,
                locale: Locale(identifier: "en-US"),
                serverDictationAvailable: true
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

// MARK: - 2. effectiveEngineMode & Settings Rows Per State

@Suite("Cohere Settings Voice page", .serialized)
@MainActor
struct CohereSettingsVoiceTests {
    private func makePage(
        modelStore: CohereModelStore,
        showsCohere: Bool = true,
        serverDictation: Bool = true
    ) throws -> (page: SettingsVoiceViewController, window: UIWindow, cleanup: () -> Void) {
        let savedEngine = AppPreferences.Voice.engineMode
        let savedReply = AppPreferences.Voice.replyMode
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
            AppPreferences.Voice.setEngineMode(savedEngine)
            AppPreferences.Voice.setReplyMode(savedReply)
            window.isHidden = true
            window.rootViewController = nil
        })
    }

    private func makePage(
        state: CohereModelStore.State,
        showsCohere: Bool = true,
        serverDictation: Bool = true
    ) throws -> (page: SettingsVoiceViewController, window: UIWindow, cleanup: () -> Void) {
        try makePage(
            modelStore: CohereModelStore.preview(state: state),
            showsCohere: showsCohere,
            serverDictation: serverDictation
        )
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

    @Test("effectiveEngineMode overrides only .remote when server lacks dictation, keeping .cohere")
    func effectiveEngineModePreservesCohere() {
        let saved = AppPreferences.Voice.engineMode
        defer { AppPreferences.Voice.setEngineMode(saved) }

        AppPreferences.Voice.setEngineMode(.cohere)
        #expect(SettingsVoiceViewController.effectiveEngineMode(serverDictation: false, cohereAvailable: true) == .cohere)
        #expect(SettingsVoiceViewController.effectiveEngineMode(serverDictation: true, cohereAvailable: true) == .cohere)
        #expect(SettingsVoiceViewController.effectiveEngineMode(serverDictation: nil, cohereAvailable: true) == .cohere)
        #expect(SettingsVoiceViewController.effectiveEngineMode(serverDictation: true, cohereAvailable: false) == .onDevice)

        AppPreferences.Voice.setEngineMode(.remote)
        #expect(SettingsVoiceViewController.effectiveEngineMode(serverDictation: false, cohereAvailable: true) == .onDevice)
        #expect(SettingsVoiceViewController.effectiveEngineMode(serverDictation: true, cohereAvailable: true) == .remote)

        AppPreferences.Voice.setEngineMode(.onDevice)
        #expect(SettingsVoiceViewController.effectiveEngineMode(serverDictation: false, cohereAvailable: true) == .onDevice)
    }

    @Test("dictationFooter renders Cohere ready and not-ready copy")
    func dictationFooterCohereStates() {
        let notReady = SettingsVoiceViewController.dictationFooter(
            engine: .cohere, serverDictation: false, cohereReady: false, deviceName: "iPhone"
        )
        #expect(notReady.contains("Cohere needs its model"))
        #expect(notReady.contains("Apple's on-device engine"))

        let ready = SettingsVoiceViewController.dictationFooter(
            engine: .cohere, serverDictation: false, cohereReady: true, deviceName: "iPhone"
        )
        #expect(ready.contains("Cohere runs on this iPhone."))
        #expect(!ready.contains("needs its model"))
    }

    @Test("Settings Nano row renders every model state with scoped identifiers")
    func nanoRowAllStates() async throws {
        let expectedOnDisk = CohereModelStore.formattedSize(CohereModelCatalog.nano.expectedConvertedBytes)
        let cases: [(CohereModelStore.State, String, String?)] = [
            (.notDownloaded, "914 MB download · 855 MB on this", "Download"),
            (.downloading(progress: 0.34, downloadedBytes: 312_000_000, totalBytes: 912_147_414), "Downloading", "Cancel download"),
            (.converting(progress: 0.64), "64%", "Cancel preparation"),
            (.ready(bytes: CohereModelCatalog.nano.expectedConvertedBytes), expectedOnDisk, "Model actions"),
            (.failed(reason: "Download stopped. Check your connection.", resumable: true, keptBytes: 312_000_000), "Check your connection", "Resume"),
            (.failed(reason: "Download couldn’t be verified. Try again.", resumable: false, keptBytes: 0), "verified", "Retry"),
            (.unsupported(reason: CohereModelStore.unsupportedReasonText), "Not available", nil),
        ]

        for (state, expectedSubtitlePart, expectedActionLabel) in cases {
            let h = try makePage(state: state)
            defer { h.cleanup() }
            #expect(await waitForMainActorCondition {
                cell(for: .cohereNano, in: h.page) != nil
            })
            let nanoCell = try #require(cell(for: .cohereNano, in: h.page))
            nanoCell.layoutIfNeeded()
            let summary = try #require(accessibilityView(id: "settings.voice.models.nano", in: nanoCell))
            #expect(summary.accessibilityLabel == "Cohere Transcribe 2 Nano")
            #expect(summary.accessibilityValue?.contains(expectedSubtitlePart) == true, "State \(state) value=\(summary.accessibilityValue ?? "nil")")

            let action = accessibilityView(id: "settings.voice.models.nano.action", in: nanoCell) as? UIButton
            if let expectedActionLabel {
                let button = try #require(action, "Expected action button for state \(state)")
                #expect(button.accessibilityLabel == expectedActionLabel)
                #expect(button.bounds.width >= 44, "Action button width < 44pt for \(state): \(button.bounds.width)")
                #expect(button.bounds.height >= 44, "Action button height < 44pt for \(state): \(button.bounds.height)")
                if case .ready = state {
                    let menuTitles = button.menu?.children.compactMap { ($0 as? UIAction)?.title } ?? []
                    #expect(menuTitles == ["Delete Model"])
                }
            } else {
                #expect(action == nil, "Unsupported state should hide action button")
            }
        }
    }

    @Test("Delete confirmation popover anchors to the ellipsis action button rather than the full cell")
    func deleteConfirmationAnchorsToEllipsisButton() async throws {
        let h = try makePage(state: .ready(bytes: CohereModelCatalog.nano.expectedConvertedBytes))
        defer { h.cleanup() }
        #expect(await waitForMainActorCondition {
            cell(for: .cohereNano, in: h.page) != nil
        })
        let nanoCell = try #require(cell(for: .cohereNano, in: h.page) as? SettingsCohereModelRowCell)
        let menuButton = try #require(accessibilityView(id: "settings.voice.models.nano.action", in: nanoCell) as? UIButton)
        let deleteAction = try #require(menuButton.menu?.children.compactMap { $0 as? UIAction }.first { $0.title == "Delete Model" })

        deleteAction.performWithSender(menuButton, target: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            h.page.presentedViewController is UIAlertController
        })
        let alert = try #require(h.page.presentedViewController as? UIAlertController)
        #expect(alert.popoverPresentationController?.sourceView === menuButton)
        alert.dismiss(animated: false)
    }

    @Test("Unsupported device disables Cohere in engine menu; Catalyst hides section and option")
    func unsupportedAndCatalystHiding() async throws {
        // Unsupported iOS device: Cohere option present but disabled
        let unsupported = try makePage(state: .unsupported(reason: CohereModelStore.unsupportedReasonText), showsCohere: true)
        defer { unsupported.cleanup() }
        #expect(await waitForMainActorCondition {
            cell(for: .engine, in: unsupported.page) != nil
        })
        let engineBtn = try #require(accessibilityView(id: "settings.voice.engine", in: cell(for: .engine, in: unsupported.page)) as? UIButton)
        let cohereAction = try #require(KitMenuRow.actions(of: engineBtn).first { $0.title == "On-device (Cohere)" })
        #expect(cohereAction.attributes.contains(.disabled))

        // Catalyst (`showsCohere: false`): option and models section hidden
        let catalyst = try makePage(state: .notDownloaded, showsCohere: false)
        defer { catalyst.cleanup() }
        #expect(await waitForMainActorCondition {
            cell(for: .engine, in: catalyst.page) != nil
        })
        let macBtn = try #require(accessibilityView(id: "settings.voice.engine", in: cell(for: .engine, in: catalyst.page)) as? UIButton)
        #expect(!KitMenuRow.actions(of: macBtn).contains { $0.title == "On-device (Cohere)" })
        #expect(catalyst.page.indexPath(for: .cohereNano) == nil)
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

        let savedEngine = AppPreferences.Voice.engineMode
        AppPreferences.Voice.setEngineMode(.cohere)
        let h = try makePage(modelStore: store, showsCohere: true)
        defer {
            h.cleanup()
            AppPreferences.Voice.setEngineMode(savedEngine)
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            cell(for: .engine, in: h.page) != nil && !footers(in: h.page).isEmpty
        })
        let engineBtn = try #require(accessibilityView(id: "settings.voice.engine", in: cell(for: .engine, in: h.page)) as? UIButton)
        #expect(store.deviceSupport == .unknown)
        #expect(engineBtn.accessibilityValue == "On-device (Cohere)")
        let cohereWhileProbing = try #require(KitMenuRow.actions(of: engineBtn).first { $0.title == "On-device (Cohere)" })
        #expect(!cohereWhileProbing.attributes.contains(.disabled))
        #expect(!(cohereWhileProbing.subtitle?.contains("Needs a newer") ?? false))
        #expect(!footers(in: h.page).contains { $0.contains("needs a newer") })

        // Once the probe confirms the device is unsupported, Settings updates to disabled/unsupported copy.
        signaled = true
        gate.signal()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            store.deviceSupport == .unsupported && store.state.isUnsupported
        })
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            guard let btn = accessibilityView(id: "settings.voice.engine", in: cell(for: .engine, in: h.page)) as? UIButton,
                  let action = KitMenuRow.actions(of: btn).first(where: { $0.title == "On-device (Cohere)" }) else {
                return false
            }
            return action.attributes.contains(.disabled)
                && (action.subtitle?.contains("Needs a newer") ?? false)
                && footers(in: h.page).contains { $0.contains("needs a newer") }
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
        // Catalog constants match measured device nano8 size and >= 1.9 GB coexist requirement.
        #expect(CohereModelCatalog.nano.expectedConvertedBytes == 854_517_443)
        #expect(CohereModelCatalog.nano.requiredFreeSpaceBytes == 1_900_000_000)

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
            availableDiskSpace: { 1_800_000_000 }, // < 1.9 GB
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
        #expect(CohereModelStore.formattedSize(CohereModelCatalog.nano.totalDownloadBytes) == "914 MB")
        #expect(CohereModelStore.formattedSize(CohereModelCatalog.nano.expectedConvertedBytes) == "855 MB")
        #expect(CohereModelStore.formattedSize(CohereModelCatalog.nano.requiredFreeSpaceBytes) == "1.9 GB")
    }

    @Test("Download progress publishes only when the whole percent changes")
    func downloadProgressPublishesWholePercentOnly() async throws {
        let dir = try makeTempDir(prefix: "cohere-pct")
        defer { try? FileManager.default.removeItem(at: dir) }

        let weightsData = Data(repeating: 0x77, count: 1_000)
        let spec = CohereModelSpec(
            id: "cohere-transcribe-2.0-nano",
            displayName: "Cohere Transcribe 2 Nano",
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
}

// MARK: - 4. CohereVoiceProvider & CohereSession

@Suite("CohereVoiceProvider and CohereSession")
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
            appleOfflineFallback: { _, _, _ in
                Issue.record("Apple fallback should not run on successful Cohere transcribe")
                return ""
            },
            captureFactory: { buffer, _ in
                FakeCohereCapture(sampleBuffer: buffer, samplesToDeliver: expectedSamples)
            }
        )

        let context = VoiceProviderContext(locale: Locale(identifier: "en-US"), source: "test")
        try await provider.prewarm(context: context)
        #expect(provider.isEngineLoaded)

        let prep = try await provider.prepareSession(context: context)
        #expect(prep.modelPath == .warmCache)
        let session = try provider.makeSession(context: context, preparation: prep)
        _ = try await session.start()

        let collectTask = Task<[VoiceSessionEvent], Error> {
            var collected: [VoiceSessionEvent] = []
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
        #expect(calls.first?.language == "en")
        #expect(calls.first?.mode == "clean")
    }

    @Test("Cohere transcribe error falls back to Apple offline over kept PCM without losing take")
    func sessionErrorFallsBackToAppleOffline() async throws {
        let dir = try makeTempDir(prefix: "cohere-sess-err")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let fakeEngine = FakeCohereEngine(result: .failure(CohereError.metalCommandFailed("simulated GPU failure")))
        let expectedSamples: [Float] = [0.25, 0.5, -0.5]
        let fallbackSamples = Mutex<[Float]>([])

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
            appleOfflineFallback: { samples, _, _ in
                fallbackSamples.withLock { $0 = samples }
                return "saved by apple fallback"
            },
            captureFactory: { buffer, _ in
                FakeCohereCapture(sampleBuffer: buffer, samplesToDeliver: expectedSamples)
            }
        )

        let context = VoiceProviderContext(locale: Locale(identifier: "en-US"), source: "test")
        let prep = try await provider.prepareSession(context: context)
        let session = try provider.makeSession(context: context, preparation: prep)
        _ = try await session.start()

        let collectTask = Task<[VoiceSessionEvent], Error> {
            var collected: [VoiceSessionEvent] = []
            for try await event in session.events { collected.append(event) }
            return collected
        }

        await session.stop()
        let events = try await collectTask.value
        #expect(fallbackSamples.withLock { $0 } == expectedSamples)
        if case .replaceFinalTranscript(let text, let snap, _, _) = events.first {
            #expect(text == "saved by apple fallback")
            #expect(snap)
        } else {
            Issue.record("Expected fallback replaceFinalTranscript")
        }
    }

    @Test("Thermal serious at stop skips Cohere GPU and falls back to Apple offline")
    func thermalSeriousAtStopUsesAppleFallback() async throws {
        let dir = try makeTempDir(prefix: "cohere-sess-therm")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeReadyStore(dir: dir)
        let fakeEngine = FakeCohereEngine(result: .success("should not run"))
        let currentThermal = Mutex<ProcessInfo.ThermalState>(.nominal)

        let provider = CohereVoiceProvider(
            modelStore: store,
            factory: CohereEngineFactory(
                support: { (metal4: true, physicalMemory: 8 * 1024 * 1024 * 1024) },
                load: { _ in fakeEngine },
                convert: { _, _, _ in }
            ),
            availableMemoryBytes: { 2 * 1024 * 1024 * 1024 },
            thermalState: { currentThermal.withLock { $0 } },
            isAppActive: { true },
            waitUntilAppActive: {},
            appleOfflineFallback: { _, _, _ in "apple thermal fallback" },
            captureFactory: { buffer, _ in
                FakeCohereCapture(sampleBuffer: buffer, samplesToDeliver: [0.1, 0.2])
            }
        )

        let context = VoiceProviderContext(locale: Locale(identifier: "en-US"), source: "test")
        let prep = try await provider.prepareSession(context: context)
        let session = try provider.makeSession(context: context, preparation: prep)
        _ = try await session.start()

        currentThermal.withLock { $0 = .serious }
        let collectTask = Task<[VoiceSessionEvent], Error> {
            var collected: [VoiceSessionEvent] = []
            for try await event in session.events { collected.append(event) }
            return collected
        }
        await session.stop()
        let events = try await collectTask.value

        #expect(await fakeEngine.recordedCalls.isEmpty)
        if case .replaceFinalTranscript(let text, _, _, _) = events.first {
            #expect(text == "apple thermal fallback")
        } else {
            Issue.record("Expected thermal fallback transcript")
        }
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
            appleOfflineFallback: { _, _, _ in "" },
            captureFactory: { buffer, _ in
                FakeCohereCapture(sampleBuffer: buffer, samplesToDeliver: [0.5, 0.5])
            }
        )

        let context = VoiceProviderContext(locale: Locale(identifier: "en-US"), source: "test")
        let prep = try await provider.prepareSession(context: context)
        let session = try provider.makeSession(context: context, preparation: prep)
        _ = try await session.start()

        let collectTask = Task<[VoiceSessionEvent], Error> {
            var collected: [VoiceSessionEvent] = []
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
        let context = VoiceProviderContext(locale: Locale(identifier: "en-US"), source: "test")

        try await provider.prewarm(context: context)
        #expect(provider.isEngineLoaded)
        provider.handleMemoryWarning()
        #expect(!provider.isEngineLoaded)

        try await provider.prewarm(context: context)
        #expect(provider.isEngineLoaded)
        provider.handleDidEnterBackground()
        #expect(!provider.isEngineLoaded)

        try await provider.prewarm(context: context)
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
        let context = VoiceProviderContext(locale: Locale(identifier: "en-US"), source: "test")

        await Telemetry.$_observerForTesting.withValue({ payload in
            events.withLock { $0.append(payload) }
        }) {
            do {
                _ = try await provider.prepareSession(context: context)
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
}
