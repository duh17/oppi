import Foundation
import DictationCore

/// Which speech-to-text backend a take uses. Identifies the backend by catalog
/// tag values; never the server host.
struct VoiceProviderTelemetry: Sendable, Equatable {
    var sttProvider: String?
    var sttProviderKind: TelemetryTag.SttProviderKind?
    var sttBackend: String?
    var sttModel: String?
}

/// The AVAudioSession route a take recorded through. Port types only: never
/// Bluetooth names or hardware identifiers.
struct VoiceAudioRouteTelemetry: Sendable, Equatable {
    var category: String?
    var mode: String?
    var inputs: String?
    var outputs: String?
    var sampleRate: Int?
    /// Capture fell back to the built-in microphone after the first engine failed.
    var builtInFallback = false

    init() {}

    /// From `DictationMicrophone.sessionRouteMetadata()`. Port lists are
    /// joined with `/`: a name tag cannot hold a comma.
    init(routeMetadata: [String: String]) {
        category = routeMetadata["category"]
        mode = routeMetadata["mode"]
        inputs = routeMetadata["input_ports"].flatMap(Self.portList)
        outputs = routeMetadata["output_ports"].flatMap(Self.portList)
        sampleRate = routeMetadata["session_hz"].flatMap(Double.init).map { Int($0.rounded()) }
    }

    /// The route as of `routeMetadata`, keeping the fallback flag: a rebuild
    /// re-reads the route but the take still fell back earlier.
    func refreshed(from routeMetadata: [String: String]) -> Self {
        var route = Self(routeMetadata: routeMetadata)
        route.builtInFallback = builtInFallback
        return route
    }

    private static func portList(_ commaSeparated: String) -> String? {
        let ports = commaSeparated.split(separator: ",").map(String.init)
        return ports.isEmpty ? nil : ports.joined(separator: "/")
    }
}

/// Phase durations of one dictation start, in milliseconds.
struct VoiceSetupTimings: Sendable, Equatable {
    var modelReadyMs = 0
    var transcriberCreateMs = 0
    var analyzerStartMs = 0
    var audioSessionMs = 0
    var audioStartMs = 0
    /// Split of `audioStartMs`; nil when the provider does not measure it.
    var routeSettleMs: Int?
    var retryMs: Int?
    var engineStartMs: Int?
    var firstAudioWaitMs: Int?
    var totalMs = 0
}

/// Everything one dictation take reports about itself: engine, locale, what
/// started it, and (once setup finishes) the model path, STT backend, and audio
/// route. Each method builds one catalog event with these facts attached, so
/// every event of a take carries the same tags and none is dropped.
struct VoiceTakeTelemetry: Sendable, Equatable {
    let voiceEngine: TelemetryTag.VoiceEngine
    let locale: String
    /// What started the take (`composer_mic`, `quick_session`, …).
    let trigger: String
    /// Why Cohere routing fell back to Apple on-device dictation, if it did.
    var fallbackReason: String?
    var modelPath: TelemetryTag.ModelPath?
    var provider = VoiceProviderTelemetry()
    var route = VoiceAudioRouteTelemetry()

    init(
        voiceEngine: TelemetryTag.VoiceEngine,
        locale: String,
        trigger: String,
        fallbackReason: String? = nil
    ) {
        self.voiceEngine = voiceEngine
        self.locale = locale
        self.trigger = trigger
        self.fallbackReason = fallbackReason
    }

    func prewarmEvent(
        durationMs: Int,
        status: AppDictationPrewarm.Status,
        errorKind: TelemetryTag.ErrorKind? = nil
    ) -> AppDictationPrewarm {
        AppDictationPrewarm(
            durationMs: Double(max(0, durationMs)),
            voiceEngine: voiceEngine,
            locale: locale,
            trigger: trigger,
            fallbackReason: fallbackReason,
            status: status,
            errorKind: errorKind
        )
    }

    /// One event for the whole start. A failed or cancelled start has only its
    /// total; `phases` is the per-phase breakdown of a successful one.
    func setupEvent(
        timings: VoiceSetupTimings,
        includesPhases: Bool,
        status: AppDictationSetup.Status,
        errorKind: TelemetryTag.ErrorKind? = nil
    ) -> AppDictationSetup {
        AppDictationSetup(
            totalMs: Double(max(0, timings.totalMs)),
            modelReadyMs: includesPhases ? Double(max(0, timings.modelReadyMs)) : nil,
            transcriberCreateMs: includesPhases ? Double(max(0, timings.transcriberCreateMs)) : nil,
            analyzerStartMs: includesPhases ? Double(max(0, timings.analyzerStartMs)) : nil,
            audioSessionMs: includesPhases ? Double(max(0, timings.audioSessionMs)) : nil,
            audioStartMs: includesPhases ? Double(max(0, timings.audioStartMs)) : nil,
            routeSettleMs: includesPhases ? timings.routeSettleMs.map { Double(max(0, $0)) } : nil,
            retryMs: includesPhases ? timings.retryMs.map { Double(max(0, $0)) } : nil,
            engineStartMs: includesPhases ? timings.engineStartMs.map { Double(max(0, $0)) } : nil,
            firstAudioWaitMs: includesPhases ? timings.firstAudioWaitMs.map { Double(max(0, $0)) } : nil,
            audioSampleRate: route.sampleRate,
            voiceEngine: voiceEngine,
            locale: locale,
            trigger: trigger,
            modelPath: modelPath,
            sttProvider: provider.sttProvider,
            sttProviderKind: provider.sttProviderKind,
            sttBackend: provider.sttBackend,
            sttModel: provider.sttModel,
            audioCategory: route.category,
            audioMode: route.mode,
            audioInputs: route.inputs,
            audioOutputs: route.outputs,
            audioRoute: route.builtInFallback ? .builtInFallback : nil,
            fallbackReason: fallbackReason,
            status: status,
            errorKind: errorKind
        )
    }

    func firstResultEvent(latencyMs: Int, resultType: String) -> AppDictationFirstResult {
        AppDictationFirstResult(
            durationMs: Double(max(0, latencyMs)),
            voiceEngine: voiceEngine,
            locale: locale,
            trigger: trigger,
            modelPath: modelPath,
            sttProvider: provider.sttProvider,
            sttProviderKind: provider.sttProviderKind,
            sttBackend: provider.sttBackend,
            sttModel: provider.sttModel,
            audioCategory: route.category,
            audioMode: route.mode,
            audioInputs: route.inputs,
            audioOutputs: route.outputs,
            audioRoute: route.builtInFallback ? .builtInFallback : nil,
            resultType: resultType
        )
    }

    func endEvent(
        finalizeMs: Int,
        sessionMs: Int,
        audioDurationMs: Int,
        resultUpdates: Int,
        previewFinalDeltaRatio: Double,
        inputLevelPeakRatio: Double,
        engineMetrics: DictationEngineMetrics? = nil,
        cohereMetrics: CohereTakeMetrics? = nil
    ) -> AppDictationEnd {
        let includePausePass = engineMetrics != nil && (cohereMetrics?.hasLiveSnapshot ?? true)
        return AppDictationEnd(
            finalizeMs: Double(max(0, finalizeMs)),
            sessionMs: Double(max(0, sessionMs)),
            audioDurationMs: Double(max(0, audioDurationMs)),
            resultUpdates: max(0, resultUpdates),
            previewFinalDeltaRatio: previewFinalDeltaRatio,
            inputLevelPeakRatio: inputLevelPeakRatio,
            stepP50Ms: engineMetrics?.stepP50Ms,
            stepP95Ms: engineMetrics?.stepP95Ms,
            stepP99Ms: engineMetrics?.stepP99Ms,
            stepMaxMs: engineMetrics?.stepMaxMs,
            stepsCoalesced: cohereMetrics?.stepsCoalesced,
            firstCommittedMs: engineMetrics?.firstCommittedMs,
            thermalState: cohereMetrics?.thermalState,
            decodeCount: engineMetrics?.decodeCount,
            thermalStateMax: engineMetrics?.thermalStateMax,
            thermalFallback: cohereMetrics?.thermalFallback,
            memoryPeakMb: engineMetrics?.memoryPeakMb,
            liveCatchupMs: cohereMetrics?.liveCatchupMs,
            liveCommittedWords: engineMetrics?.liveRetention?.committedWords,
            liveMissingRunMax: engineMetrics?.liveRetention?.missingRunMax,
            batchRetried: cohereMetrics?.batchRetried,
            liveRetractedWords: cohereMetrics?.liveRetractedWords,
            speechRatio: cohereMetrics?.speechRatio,
            liveVetoedSteps: cohereMetrics?.liveVetoedSteps,
            pausePassCount: includePausePass ? engineMetrics?.pausePassCount : nil,
            pausePassFailures: includePausePass ? engineMetrics?.pausePassFailures : nil,
            pausePassP50Ms: engineMetrics?.pausePassP50Ms,
            pausePassP95Ms: engineMetrics?.pausePassP95Ms,
            pausePassMaxMs: engineMetrics?.pausePassMaxMs,
            finalSegments: cohereMetrics?.finalSplit?.languages.count,
            finalSegmentsScored: cohereMetrics?.finalSplit?.scoredCount,
            voiceEngine: voiceEngine,
            locale: locale,
            trigger: trigger,
            modelPath: modelPath,
            sttProvider: provider.sttProvider,
            sttProviderKind: provider.sttProviderKind,
            sttBackend: provider.sttBackend,
            sttModel: provider.sttModel,
            audioCategory: route.category,
            audioMode: route.mode,
            audioInputs: route.inputs,
            audioOutputs: route.outputs,
            audioRoute: route.builtInFallback ? .builtInFallback : nil,
            liveFinalPass: cohereMetrics?.finalPass,
            finalSegmentLanguages: cohereMetrics?.finalSplit?.languages.prefix(8).joined(separator: "-")
        )
    }

    func captureErrorEvent(errorKind: TelemetryTag.ErrorKind) -> AppDictationCaptureError {
        AppDictationCaptureError(
            voiceEngine: voiceEngine,
            locale: locale,
            trigger: trigger,
            modelPath: modelPath,
            sttProvider: provider.sttProvider,
            sttProviderKind: provider.sttProviderKind,
            sttBackend: provider.sttBackend,
            sttModel: provider.sttModel,
            audioCategory: route.category,
            audioMode: route.mode,
            audioInputs: route.inputs,
            audioOutputs: route.outputs,
            audioRoute: route.builtInFallback ? .builtInFallback : nil,
            errorKind: errorKind
        )
    }

    func interruptedEvent(
        _ interruption: TelemetryTag.Interruption,
        audioReason: TelemetryTag.AudioInterruptionReason? = nil,
        sessionMs: Int?,
        keptText: Bool
    ) -> AppDictationInterrupted {
        AppDictationInterrupted(
            sessionMs: sessionMs.map { Double(max(0, $0)) },
            keptText: keptText,
            voiceEngine: voiceEngine,
            locale: locale,
            trigger: trigger,
            modelPath: modelPath,
            sttProvider: provider.sttProvider,
            sttProviderKind: provider.sttProviderKind,
            sttBackend: provider.sttBackend,
            sttModel: provider.sttModel,
            audioCategory: route.category,
            audioMode: route.mode,
            audioInputs: route.inputs,
            audioOutputs: route.outputs,
            audioRoute: route.builtInFallback ? .builtInFallback : nil,
            interruption: interruption,
            audioInterruptionReason: audioReason
        )
    }

    func finalPassEvent(
        _ pass: DictationFinalPassReport,
        durationMs: Int,
        stopPath: TelemetryTag.StopPath
    ) -> AppDictationFinalPass {
        AppDictationFinalPass(
            durationMs: Double(max(0, durationMs)),
            voiceEngine: voiceEngine,
            locale: locale,
            trigger: trigger,
            modelPath: modelPath,
            sttProvider: provider.sttProvider,
            sttProviderKind: provider.sttProviderKind,
            sttBackend: provider.sttBackend,
            sttModel: provider.sttModel,
            audioCategory: route.category,
            audioMode: route.mode,
            audioInputs: route.inputs,
            audioOutputs: route.outputs,
            audioRoute: route.builtInFallback ? .builtInFallback : nil,
            result: AppDictationFinalPass.Result(pass.result),
            fallback: TelemetryTag.Fallback(pass.fallback),
            stopPath: stopPath
        )
    }

    func finalPassWaitingEvent(waitedMs: Double, stopPath: TelemetryTag.StopPath) -> AppDictationFinalPassWaiting {
        AppDictationFinalPassWaiting(
            waitedMs: waitedMs,
            voiceEngine: voiceEngine,
            locale: locale,
            trigger: trigger,
            modelPath: modelPath,
            sttProvider: provider.sttProvider,
            sttProviderKind: provider.sttProviderKind,
            sttBackend: provider.sttBackend,
            sttModel: provider.sttModel,
            audioCategory: route.category,
            audioMode: route.mode,
            audioInputs: route.inputs,
            audioOutputs: route.outputs,
            audioRoute: route.builtInFallback ? .builtInFallback : nil,
            stopPath: stopPath
        )
    }

    func cancelEvent() -> AppDictationCancel {
        AppDictationCancel(
            voiceEngine: voiceEngine,
            locale: locale,
            trigger: trigger,
            modelPath: modelPath,
            sttProvider: provider.sttProvider,
            sttProviderKind: provider.sttProviderKind,
            sttBackend: provider.sttBackend,
            sttModel: provider.sttModel,
            audioCategory: route.category,
            audioMode: route.mode,
            audioInputs: route.inputs,
            audioOutputs: route.outputs,
            audioRoute: route.builtInFallback ? .builtInFallback : nil
        )
    }

    func finalPassUndoneEvent(changedWords: Int) -> AppDictationFinalPassUndone {
        AppDictationFinalPassUndone(
            changedWords: max(0, changedWords),
            voiceEngine: voiceEngine,
            locale: locale,
            trigger: trigger,
            modelPath: modelPath,
            sttProvider: provider.sttProvider,
            sttProviderKind: provider.sttProviderKind,
            sttBackend: provider.sttBackend,
            sttModel: provider.sttModel,
            audioCategory: route.category,
            audioMode: route.mode,
            audioInputs: route.inputs,
            audioOutputs: route.outputs,
            audioRoute: route.builtInFallback ? .builtInFallback : nil
        )
    }
}

extension AppDictationFinalPass.Result {
    init(_ result: DictationFinalPassReport.Result) {
        switch result {
        case .finished: self = .finished
        case .timedOut: self = .timedOut
        case .failed: self = .failed
        }
    }
}

extension TelemetryTag.Fallback {
    init(_ fallback: DictationFinalPassReport.Fallback) {
        switch fallback {
        case .none: self = .none
        case .liveText: self = .liveText
        case .appleOffline: self = .appleOffline
        }
    }
}

enum VoiceInputTelemetry {
    /// Classifies voice capture and setup errors, mapping CoreAudio/AVAudioSession
    /// `NSOSStatusErrorDomain` errors to `.avfoundation` without applying OSStatus
    /// app-wide (where Security/Keychain also use `NSOSStatusErrorDomain`).
    static func classifyCaptureError(_ error: Error) -> TelemetryTag.ErrorKind {
        let kind = TelemetryErrorKind.classify(error)
        if kind == .other, (error as NSError).domain == NSOSStatusErrorDomain {
            return .avfoundation
        }
        return kind
    }

    static func userFacingMessage(for error: Error) -> String {
        if let voiceError = error as? VoiceInputError,
           let description = voiceError.errorDescription,
           !description.isEmpty {
            return description
        }

        if let captureError = error as? DictationCaptureError,
           let description = VoiceInputError(capture: captureError).errorDescription,
           !description.isEmpty {
            return description
        }

        if let localizedError = error as? LocalizedError,
           let description = localizedError.errorDescription,
           !description.isEmpty {
            return description
        }

        return error.localizedDescription
    }
}
