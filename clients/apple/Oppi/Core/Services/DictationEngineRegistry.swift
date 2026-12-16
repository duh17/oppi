import DictationCore
import Foundation

extension DictationEngineID {
    static let appleModernSpeech = Self(rawValue: "apple_modern_speech")
    static let appleClassicDictation = Self(rawValue: "apple_classic_dictation")
    static let oppiServer = Self(rawValue: "oppi_server_dictation")
    static let cohere = Self(rawValue: "cohere_on_device")
}

/// Oppi-side preparation control hooks not yet on YuwpKit 0.4.0's `DictationEngine`:
/// - synchronous `cancelPreparation()` without dropping already-loaded models
/// - synchronous `invalidateCache()` for synchronous credential/selection updates
/// - Oppi telemetry `modelPath` (`.warmCache` / `.joinPrewarm` / `.cold` / `.dictationAudioWs`)
@MainActor
protocol VoiceEnginePreparationControl: AnyObject {
    func cancelPreparation()
    func invalidateCache()
    var lastPreparedModelPath: TelemetryTag.ModelPath { get }
}

/// Oppi-side server context binding for engines whose transport depends on the
/// frozen composer's server credentials and connection (not carried on `DictationTakeRequest`).
@MainActor
protocol VoiceEngineServerContextBinding: AnyObject {
    func bindServerContext(credentials: ServerCredentials?, connection: ServerConnection?)
}

/// Cohere-only take metrics reported alongside `DictationEngineMetrics` at stop.
/// Neutral engine metrics stay on `DictationEngineSession.metrics`.
struct CohereTakeMetrics: Sendable, Equatable {
    struct FinalSplit: Sendable, Equatable {
        let languages: [String]
        let scoredCount: Int
    }

    let stepsCoalesced: Int?
    /// Thermal state at stop (0 nominal … 3 critical).
    let thermalState: Int?
    /// Heat stopped live partials or sent the final pass to Apple.
    let thermalFallback: Bool?
    /// Audio recorded before live text started, caught up in one step, in ms.
    let liveCatchupMs: Double?
    let finalPass: TelemetryTag.LiveFinalPass?
    /// The batch pass failed with the app inactive and ran again once it was active.
    let batchRetried: Bool?
    /// Tentative live words shown and then withdrawn without being committed.
    let liveRetractedWords: Int?
    /// Share of the audio live dictation took in that the speech gate judged as speech.
    let speechRatio: Double?
    /// Live decode steps the whole-window CTC blank veto suppressed.
    let liveVetoedSteps: Int?
    /// The final pass's stretches, when it split the take by language.
    let finalSplit: FinalSplit?
    /// True when the live pipeline ran and sampled pause-pass counters.
    let hasLiveSnapshot: Bool
}

@MainActor
struct VoiceProviderRegistry {
    private let enginesByID: [DictationEngineID: any DictationEngine]

    init(providers: [any DictationEngine]) {
        var byID: [DictationEngineID: any DictationEngine] = [:]
        for engine in providers {
            byID[engine.id] = engine
        }
        enginesByID = byID
    }

    static func makeDefault(includeCohere: Bool = PlatformCapabilities.cohereDictation) -> Self {
        var engines: [any DictationEngine] = [
            AppleOnDeviceVoiceProvider(engine: .modernSpeech),
            AppleOnDeviceVoiceProvider(engine: .classicDictation),
            OppiDictationProvider(),
        ]
        if includeCohere {
            engines.append(CohereVoiceProvider.shared)
        }
        return Self(providers: engines)
    }

    func engine(for id: DictationEngineID) -> (any DictationEngine)? {
        enginesByID[id]
    }

    func provider(
        for engine: VoiceInputManager.TranscriptionEngine
    ) -> (any DictationEngine)? {
        enginesByID[engine.engineID]
    }
}
