import Foundation
import os

/// Where a dictation selection sends a take before the per-take gates.
enum DictationRoute: Hashable, Sendable {
    case server
    case onDevice(AppPreferences.Voice.OnDeviceModel)
}

extension AppPreferences.Voice.DictationEngineSelection {
    /// The server only while Engine is Server and the server dictates
    /// (`capabilities.dictationStream`); otherwise the chosen on-device model.
    func route(serverDictationAvailable: Bool) -> DictationRoute {
        mode == .remote && serverDictationAvailable ? .server : .onDevice(onDeviceModel)
    }
}

/// Why a take routed to Cohere fell back to Apple on-device dictation.
enum CohereFallbackReason: String, Sendable, Equatable {
    case platformDisabled = "platform_disabled"
    case deviceUnsupported = "device_unsupported"
    case modelNotReady = "model_not_ready"
    case localeUnsupported = "locale_unsupported"
    case insufficientMemory = "insufficient_memory"
    case thermal = "thermal"
}

/// Result of resolving which transcription engine a take will use.
struct VoiceRouteResolution: Sendable, Equatable {
    let engine: VoiceInputManager.TranscriptionEngine
    let cohereFallbackReason: CohereFallbackReason?

    init(
        engine: VoiceInputManager.TranscriptionEngine,
        cohereFallbackReason: CohereFallbackReason? = nil
    ) {
        self.engine = engine
        self.cohereFallbackReason = cohereFallbackReason
    }

    /// Tests and previews often register only one on-device provider. Keep
    /// capability-aware production routing while allowing narrow registries
    /// to exercise startup behavior with their registered fallback provider.
    @MainActor
    func applyingProviderRegistry(
        _ registry: VoiceProviderRegistry,
        fallback: VoiceInputManager.TranscriptionEngine
    ) -> Self {
        guard registry.provider(for: engine) == nil, engine != .serverDictation else {
            return self
        }
        if registry.provider(for: fallback) != nil {
            return Self(engine: fallback, cohereFallbackReason: cohereFallbackReason)
        }
        let alternative: VoiceInputManager.TranscriptionEngine = fallback == .modernSpeech
            ? .classicDictation
            : .modernSpeech
        if registry.provider(for: alternative) != nil {
            return Self(engine: alternative, cohereFallbackReason: cohereFallbackReason)
        }
        return self
    }
}

/// Runtime hardware, model, memory, and thermal gates for on-device Cohere dictation.
@MainActor
struct CohereRoutingGates {
    var isPlatformEnabled: () -> Bool
    var isDeviceSupported: () async -> Bool
    var isModelReady: () -> Bool
    var isModelLoaded: () -> Bool
    var availableMemoryBytes: () -> Int
    var thermalState: () -> ProcessInfo.ThermalState

    init(
        isPlatformEnabled: @escaping () -> Bool,
        isDeviceSupported: @escaping () async -> Bool,
        isModelReady: @escaping () -> Bool,
        isModelLoaded: @escaping () -> Bool = { false },
        availableMemoryBytes: @escaping () -> Int,
        thermalState: @escaping () -> ProcessInfo.ThermalState
    ) {
        self.isPlatformEnabled = isPlatformEnabled
        self.isDeviceSupported = isDeviceSupported
        self.isModelReady = isModelReady
        self.isModelLoaded = isModelLoaded
        self.availableMemoryBytes = availableMemoryBytes
        self.thermalState = thermalState
    }

    static func live(
        modelStore: CohereModelStore? = nil,
        isModelLoaded: (() -> Bool)? = nil
    ) -> Self {
        Self(
            isPlatformEnabled: { PlatformCapabilities.cohereDictation },
            isDeviceSupported: { await (modelStore ?? .shared).resolveDeviceSupportIfNeeded() },
            isModelReady: { (modelStore ?? .shared).isNanoReady },
            isModelLoaded: isModelLoaded ?? {
                guard PlatformCapabilities.cohereDictation else { return false }
                return CohereVoiceProvider.shared.isEngineLoaded
            },
            availableMemoryBytes: { Int(clamping: os_proc_available_memory()) },
            thermalState: { ProcessInfo.processInfo.thermalState }
        )
    }

    /// Returns `nil` when Cohere can run for `locale`, or the gate reason that forces Apple fallback.
    ///
    /// Awaits the background device support probe if it is still running so a take or prewarm
    /// at launch never spuriously falls back with `.deviceUnsupported`.
    /// Skips the `os_proc_available_memory()` check when `CohereVoiceProvider` already holds
    /// the model in memory so a loaded model is never counted against itself; the load-time
    /// gate in `CohereVoiceProvider.ensureEngineLoaded` still guards cold loads.
    func fallbackReason(for locale: Locale, spec: CohereModelSpec = .nano) async -> CohereFallbackReason? {
        guard isPlatformEnabled() else { return .platformDisabled }
        guard await isDeviceSupported() else { return .deviceUnsupported }
        guard isModelReady() else { return .modelNotReady }
        guard CohereModelCatalog.supports(keyboard: locale) else { return .localeUnsupported }
        if !isModelLoaded() {
            guard availableMemoryBytes() >= CohereModelCatalog.requiredAvailableMemoryBytes(for: spec) else {
                return .insufficientMemory
            }
        }
        guard thermalState() != .serious, thermalState() != .critical else {
            return .thermal
        }
        return nil
    }

    func canUseCohere(for locale: Locale, spec: CohereModelSpec = .nano) async -> Bool {
        await fallbackReason(for: locale, spec: spec) == nil
    }
}

@MainActor
final class VoiceInputRouteResolver {
    typealias AvailabilityCheck = (
        VoiceInputManager.TranscriptionEngine,
        Locale
    ) async -> Bool

    private let isAvailable: AvailabilityCheck
    private let cohereGates: CohereRoutingGates

    init(
        cohereGates: CohereRoutingGates = .live(),
        isAvailable: @escaping AvailabilityCheck = { engine, locale in
            await AppleOnDeviceVoiceProvider.isAvailable(for: engine, locale: locale)
        }
    ) {
        self.cohereGates = cohereGates
        self.isAvailable = isAvailable
    }

    /// `serverDictationAvailable` is the server's `capabilities.dictationStream`: its
    /// dictation backend is configured and answering. Engine Server uses the server only
    /// then; otherwise the take goes to the chosen on-device model, which always works
    /// (through Apple at worst), instead of failing.
    ///
    /// Cohere Nano dictates when the model is ready, the device supports it, the keyboard's
    /// language is one of the 14 Cohere Nano supports (excluding `zh-Hant` and `yue`), and
    /// memory and thermal gates pass. Cohere itself decodes in auto (`language: nil`),
    /// ignoring which supported language the keyboard is. Otherwise the take falls back to
    /// Apple (never the server). `fallback` is the Apple engine preferred for `locale`.
    func resolveRoute(
        selection: AppPreferences.Voice.DictationEngineSelection,
        serverDictationAvailable: Bool = false,
        locale: Locale = .current,
        fallback: VoiceInputManager.TranscriptionEngine
    ) async -> VoiceRouteResolution {
        switch selection.route(serverDictationAvailable: serverDictationAvailable) {
        case .server:
            return VoiceRouteResolution(engine: .serverDictation)
        case .onDevice(.apple):
            return VoiceRouteResolution(
                engine: await resolveOnDeviceEngine(preferred: fallback, locale: locale)
            )
        case .onDevice(.cohereNano):
            if let reason = await cohereGates.fallbackReason(for: locale, spec: .nano) {
                let appleEngine = await resolveOnDeviceEngine(preferred: fallback, locale: locale)
                return VoiceRouteResolution(engine: appleEngine, cohereFallbackReason: reason)
            }
            return VoiceRouteResolution(engine: .cohere)
        }
    }

    private func resolveOnDeviceEngine(
        preferred: VoiceInputManager.TranscriptionEngine,
        locale: Locale
    ) async -> VoiceInputManager.TranscriptionEngine {
        guard preferred != .serverDictation, preferred != .cohere else { return preferred }
        if await isAvailable(preferred, locale) {
            return preferred
        }

        let alternative: VoiceInputManager.TranscriptionEngine = preferred == .modernSpeech
            ? .classicDictation
            : .modernSpeech
        if await isAvailable(alternative, locale) {
            return alternative
        }

        // Keep the preferred route so its provider can surface a deterministic
        // locale/device error instead of silently switching to server dictation.
        return preferred
    }
}
