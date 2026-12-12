@preconcurrency import AVFoundation
import Foundation
import Synchronization

/// Stable identifiers for pluggable voice transcription backends.
enum VoiceProviderID: String, Sendable {
    case appleModernSpeech
    case appleClassicDictation
    case oppiServer
    case cohere
}

@MainActor
struct VoiceProviderContext {
    let locale: Locale
    let source: String
    let serverCredentials: ServerCredentials?
    let serverConnection: ServerConnection?
    /// Selected dictionary hints frozen for this take (not a promise of application).
    let contextualStrings: [String]
    /// Hints for a take that started without waiting for the dictionary; filled if the fetch
    /// finishes during the take.
    let lateContextualStrings: DictationLateHints?
    /// How this take captures the microphone, read once when the take started.
    let captureMode: AppPreferenceStore.DictationCapture.Mode

    init(
        locale: Locale,
        source: String,
        serverCredentials: ServerCredentials? = nil,
        serverConnection: ServerConnection? = nil,
        contextualStrings: [String] = [],
        lateContextualStrings: DictationLateHints? = nil,
        captureMode: AppPreferenceStore.DictationCapture.Mode = .raw
    ) {
        self.locale = locale
        self.source = source
        self.serverCredentials = serverCredentials
        self.serverConnection = serverConnection
        self.contextualStrings = contextualStrings
        self.lateContextualStrings = lateContextualStrings
        self.captureMode = captureMode
    }
}

/// Dictionary hints that arrive after a take has started: Cohere does not wait for them, and
/// hands them to its Apple fallback if they came before it runs.
final class DictationLateHints: Sendable {
    private let phrases = Mutex<[String]>([])

    var current: [String] { phrases.withLock { $0 } }

    func deliver(_ value: [String]) {
        phrases.withLock { $0 = value }
    }
}

/// Cached preparation output used to create a recording session quickly.
struct VoiceProviderPreparation {
    let audioFormat: AVAudioFormat?
    /// Concrete locale selected by a provider after matching the requested locale
    /// against its supported model inventory.
    let transcriptionLocale: Locale?
    /// How the model or stream was obtained, for telemetry.
    let modelPath: TelemetryTag.ModelPath
    /// The STT backend, as far as it is known before the session is ready.
    let provider: VoiceProviderTelemetry

    init(
        audioFormat: AVAudioFormat?,
        transcriptionLocale: Locale? = nil,
        modelPath: TelemetryTag.ModelPath,
        provider: VoiceProviderTelemetry = VoiceProviderTelemetry()
    ) {
        self.audioFormat = audioFormat
        self.transcriptionLocale = transcriptionLocale
        self.modelPath = modelPath
        self.provider = provider
    }
}

/// Timing breakdown reported by provider-owned recording sessions.
struct VoiceSessionStartTimings: Sendable {
    let analyzerStartMs: Int
    let audioStartMs: Int
    /// Split of `audioStartMs`: bounded wait for a preferred Bluetooth HFP route to settle.
    let routeSettleMs: Int?
    /// Split of `audioStartMs`: failed capture attempt + retry backoff (0 when first attempt succeeds).
    let retryMs: Int?
    /// Split of `audioStartMs`: pure `AVAudioEngine.start()` duration, excluding route settle and retries.
    /// Nil when the provider does not measure the split.
    let engineStartMs: Int?
    /// Split of `audioStartMs`: engine started until first real buffer accepted.
    let firstAudioWaitMs: Int?

    init(
        analyzerStartMs: Int,
        audioStartMs: Int,
        routeSettleMs: Int? = nil,
        retryMs: Int? = nil,
        engineStartMs: Int? = nil,
        firstAudioWaitMs: Int? = nil
    ) {
        self.analyzerStartMs = analyzerStartMs
        self.audioStartMs = audioStartMs
        self.routeSettleMs = routeSettleMs
        self.retryMs = retryMs
        self.engineStartMs = engineStartMs
        self.firstAudioWaitMs = firstAudioWaitMs
    }
}

/// Provider-agnostic session events streamed back to the manager.
enum VoiceSessionEvent: Sendable {
    case partialTranscript(String)
    case appendFinalTranscript(String)
    case replaceFinalTranscript(
        String,
        snap: Bool = false,
        committedText: String? = nil,
        activeText: String? = nil
    )
    /// The STT backend and model the server resolved after async readiness;
    /// unknown at setup time, so later events of the take carry the real values.
    case sttResolved(backend: String, model: String)
    /// The take's final text may miss part of what was said; the text is kept.
    case transcriptIncomplete
    /// The take reached its length limit: the audio so far is kept, and the take
    /// ends as Stop would end it, final pass included.
    case captureLimitReached
    /// The engine or its connection died mid-take. The session keeps the take's audio and
    /// finishes it at Stop (Apple's offline pass when the engine cannot); the take ends as
    /// Stop would end it.
    case engineLost(Error)
}

/// Optional live-streaming metrics reported by a session at stop (no transcript text).
struct VoiceSessionLiveMetrics: Sendable, Equatable {
    let stepP50Ms: Double?
    let stepP95Ms: Double?
    let stepP99Ms: Double?
    let stepMaxMs: Double?
    let stepsCoalesced: Int?
    let firstCommittedMs: Double?
    /// Thermal state at stop (0 nominal … 3 critical).
    let thermalState: Int?
    let decodeCount: Int?
    /// Highest thermal state sampled during the take (0 nominal … 3 critical).
    let thermalStateMax: Int?
    /// Heat stopped live partials or sent the final pass to Apple.
    let thermalFallback: Bool?
    /// Highest process phys_footprint sampled during the take, in MB.
    let memoryPeakMb: Double?
    /// Audio recorded before live text started, caught up in one step, in ms.
    let liveCatchupMs: Double?
    let finalPass: TelemetryTag.LiveFinalPass?
    /// The committed live words shown at stop and the longest run of them the final text lacks.
    let liveRetention: DictationLiveRetention?
    /// The batch pass failed with the app inactive and ran again once it was active.
    let batchRetried: Bool?
    /// Tentative live words shown and then withdrawn without being committed.
    let liveRetractedWords: Int?
    /// Share of the audio live dictation took in that the speech gate judged as speech.
    let speechRatio: Double?
    /// Live decode steps the whole-window CTC blank veto suppressed.
    let liveVetoedSteps: Int?
    struct FinalSplit: Sendable, Equatable {
        let languages: [String]
        let scoredCount: Int
    }

    /// The final pass's stretches (their languages, how many the model's score decided), when
    /// it split the take by language.
    let finalSplit: FinalSplit?
}

/// How a session's Stop gave the take its text, for `app.dictation_final_pass`: whether its
/// own final pass finished, timed out or failed, and what gave the text instead.
struct VoiceSessionFinalPass: Sendable, Equatable {
    var result: AppDictationFinalPass.Result = .finished
    var fallback: TelemetryTag.Fallback = .none
}

@MainActor
protocol VoiceTranscriptionSession: AnyObject {
    var events: AsyncThrowingStream<VoiceSessionEvent, Error> { get }
    var audioLevels: AsyncStream<VoiceSpectrumFrame> { get }
    var liveMetrics: VoiceSessionLiveMetrics? { get }
    /// Set by `stop()`.
    var finalPassReport: VoiceSessionFinalPass { get }

    func start() async throws -> VoiceSessionStartTimings
    /// Rebuild the microphone graph onto the current route without finishing
    /// the transcription session. Used when Bluetooth/built-in handoff kills the engine.
    func rebuildAudioCapture() async throws
    func stop() async
    func cancel() async
}

extension VoiceTranscriptionSession {
    var liveMetrics: VoiceSessionLiveMetrics? { nil }
    var finalPassReport: VoiceSessionFinalPass { VoiceSessionFinalPass() }
}

@MainActor
protocol VoiceTranscriptionProvider: AnyObject {
    // periphery:ignore - protocol requirement; used by VoiceProviderRegistryTests via @testable import
    var id: VoiceProviderID { get }
    var engine: VoiceInputManager.TranscriptionEngine { get }

    func invalidateCache()
    func cancelPreparation()
    func prewarm(context: VoiceProviderContext) async throws
    func prepareSession(context: VoiceProviderContext) async throws -> VoiceProviderPreparation
    func makeSession(
        context: VoiceProviderContext,
        preparation: VoiceProviderPreparation
    ) throws -> any VoiceTranscriptionSession
}

@MainActor
struct VoiceProviderRegistry {
    private let providersByEngine: [VoiceInputManager.TranscriptionEngine: any VoiceTranscriptionProvider]

    init(providers: [any VoiceTranscriptionProvider]) {
        var byEngine: [VoiceInputManager.TranscriptionEngine: any VoiceTranscriptionProvider] = [:]
        for provider in providers {
            byEngine[provider.engine] = provider
        }
        providersByEngine = byEngine
    }

    static func makeDefault(includeCohere: Bool = PlatformCapabilities.cohereDictation) -> Self {
        var providers: [any VoiceTranscriptionProvider] = [
            AppleOnDeviceVoiceProvider(engine: .modernSpeech),
            AppleOnDeviceVoiceProvider(engine: .classicDictation),
            OppiDictationProvider(),
        ]
        if includeCohere {
            providers.append(CohereVoiceProvider.shared)
        }
        return Self(providers: providers)
    }

    func provider(
        for engine: VoiceInputManager.TranscriptionEngine
    ) -> (any VoiceTranscriptionProvider)? {
        providersByEngine[engine]
    }
}
