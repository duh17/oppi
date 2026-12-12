@preconcurrency import AVFoundation
import Foundation
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "VoiceInput")

@MainActor
protocol VoiceInputSystemAccessing {
    var hasMicPermission: Bool { get }
    func requestMicPermission() async -> Bool
    func activateAudioSession(
        inAppPlaybackActive: Bool,
        captureMode: AppPreferenceStore.DictationCapture.Mode
    ) throws
    func activateBuiltInAudioSession(
        inAppPlaybackActive: Bool,
        captureMode: AppPreferenceStore.DictationCapture.Mode
    ) throws
    func deactivateAudioSession()
    /// Ends the take's preference for no system-alert interruptions, also when in-app playback
    /// keeps the audio session active after the take.
    func allowSystemAlertInterruptions()
    /// Whether server dictation may stream the microphone to the server's speech backend:
    /// this device's AI sharing consent for `recipient` on `serverId`, asking in-app when it
    /// has none. Nil `serverId` (no paired server for the take) is refused.
    func allowServerDictation(to recipient: AISharingConsent.Recipient, serverId: String?) async -> Bool
}

@MainActor
struct VoiceInputSystemAccess: VoiceInputSystemAccessing {
    static let live = Self()

    #if os(iOS)
    // HFP couples input and output. Record-only produced a valid 24 kHz
    // AirPods input but a 0 Hz output and AURemoteIO start failure on device.
    static let recordingCategory: AVAudioSession.Category = .playAndRecord
    static let recordingCategoryOptions: AVAudioSession.CategoryOptions = VoiceInputAudioRoutePlanner.plan(
        availableInputs: []
    ).options
    #endif

    var hasMicPermission: Bool {
        AVAudioApplication.shared.recordPermission == .granted
    }

    func requestMicPermission() async -> Bool {
        await Self.requestMicPermission()
    }

    func allowServerDictation(to recipient: AISharingConsent.Recipient, serverId: String?) async -> Bool {
        guard let serverId else { return false }
        return await AISharingConsentPrompt.request([recipient], serverId: serverId, from: nil)
    }

    func activateAudioSession(
        inAppPlaybackActive: Bool,
        captureMode: AppPreferenceStore.DictationCapture.Mode
    ) throws {
        try activateAudioSession(
            preferBuiltIn: false, inAppPlaybackActive: inAppPlaybackActive, captureMode: captureMode
        )
    }

    func activateBuiltInAudioSession(
        inAppPlaybackActive: Bool,
        captureMode: AppPreferenceStore.DictationCapture.Mode
    ) throws {
        try activateAudioSession(
            preferBuiltIn: true, inAppPlaybackActive: inAppPlaybackActive, captureMode: captureMode
        )
    }

    private func activateAudioSession(
        preferBuiltIn: Bool,
        inAppPlaybackActive: Bool,
        captureMode: AppPreferenceStore.DictationCapture.Mode
    ) throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        // Snapshot before changing category: once HFP is offered it outranks A2DP,
        // erasing the signal that media was already playing through AirPods.
        let preserveA2DPOutput = Self.shouldPreserveA2DPOutput(
            hasA2DPOutput: session.currentRoute.outputs.contains { $0.portType == .bluetoothA2DP },
            externalAudioPlaying: session.isOtherAudioPlaying,
            inAppPlaybackActive: inAppPlaybackActive
        )
        // With banner-style call alerts, an incoming call interrupts the take only once answered
        // (it then ends as Stop does); full-screen alerts interrupt as before. Optional, like the
        // recording haptics, and cleared when the take ends so playback keeps the system default.
        do {
            try session.setPrefersNoInterruptionsFromSystemAlerts(true)
        } catch {
            logger.warning("Could not prefer no system-alert interruptions: \(error.localizedDescription, privacy: .public)")
        }
        let usedBuiltInFallback = try Self.configureAndActivate(
            captureMode: captureMode,
            preferBuiltIn: preferBuiltIn,
            preserveA2DPOutput: preserveA2DPOutput,
            setCategory: { category, mode, options in
                try session.setCategory(category, mode: mode, options: options)
            },
            setActive: { active, options in try session.setActive(active, options: options) },
            setAllowHaptics: { try session.setAllowHapticsAndSystemSoundsDuringRecording($0) }
        )
        // Apple requires category + mode + activation before preferred-input
        // changes. Re-read ports now, not from the previous playback session.
        var availableInputs = (session.availableInputs ?? []).map(VoiceInputAudioRouteInput.init)
        if usedBuiltInFallback || VoiceInputAudioRoutePlanner.shouldResetPreferredInput(
            preferredUID: session.preferredInput?.uid,
            availableInputs: availableInputs
        ) {
            try? session.setPreferredInput(nil)
            availableInputs = (session.availableInputs ?? []).map(VoiceInputAudioRouteInput.init)
        }
        if usedBuiltInFallback {
            // Restore the pre-routing-feature capture path: measurement mode,
            // primary built-in mic, no front/cardioid request. Applying the
            // normal planner here would immediately reapply the failing route.
            if let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                for source in builtIn.dataSources ?? [] where source.preferredPolarPattern != nil {
                    try? source.setPreferredPolarPattern(nil)
                }
                try? builtIn.setPreferredDataSource(nil)
                try session.setPreferredInput(builtIn)
            }
            return
        }
        let plan = VoiceInputAudioRoutePlanner.plan(
            availableInputs: availableInputs,
            preserveA2DPOutput: preserveA2DPOutput
        )
        Self.apply(plan, to: session)
        // The picker is how a person turns Voice Isolation on; the take records in
        // whatever mode they leave. Their saved mode says whether it is already on, where
        // the active mode only reports one while voice processing is capturing.
        if captureMode == .voiceProcessingIsolation,
           Self.shouldPromptMicrophoneModes(preferred: AVCaptureDevice.preferredMicrophoneMode) {
            AVCaptureDevice.showSystemUserInterface(.microphoneModes)
        }
        ClientLog.info("VoiceInput", "Dictation audio session activated", metadata: [
            "preserve_a2dp": preserveA2DPOutput ? "1" : "0",
            "capture_mode": captureMode.rawValue,
            "microphone_mode": DictationAudioCapture.microphoneModeTag().rawValue,
            "preferred_input_port": plan.preferredInputUID.flatMap { uid in
                availableInputs.first(where: { $0.uid == uid })?.portType.rawValue
            } ?? "system",
            "input_ports": session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ","),
            "output_ports": session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","),
        ])
        #endif
    }

    func deactivateAudioSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    func allowSystemAlertInterruptions() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setPrefersNoInterruptionsFromSystemAlerts(false)
        #endif
    }

    #if os(iOS)
    static func shouldPreserveA2DPOutput(
        hasA2DPOutput: Bool,
        externalAudioPlaying: Bool,
        inAppPlaybackActive: Bool
    ) -> Bool {
        hasA2DPOutput && (externalAudioPlaying || inAppPlaybackActive)
    }

    /// Whether to show the system microphone mode picker: only while the person's saved
    /// microphone mode is not Voice Isolation, since the picker is what turns it on.
    static func shouldPromptMicrophoneModes(preferred: AVCaptureDevice.MicrophoneMode) -> Bool {
        preferred != .voiceIsolation
    }

    /// The real configuration/activation sequence, with closures only at the
    /// hardware boundary so tests can reject category or activation separately.
    /// Bluetooth is optional: retry once with no Bluetooth category options.
    /// Returns true when the caller must prefer the built-in microphone.
    static func configureAndActivate(
        captureMode: AppPreferenceStore.DictationCapture.Mode = .raw,
        preferBuiltIn: Bool = false,
        preserveA2DPOutput: Bool = false,
        setCategory: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions) throws -> Void,
        setActive: (Bool, AVAudioSession.SetActiveOptions) throws -> Void,
        setAllowHaptics: (Bool) throws -> Void = { _ in }
    ) throws -> Bool {
        // iOS suppresses feedback during recording by default. Permission to
        // play it is separate from AppHaptics' user preference; never let an
        // optional feedback failure prevent microphone capture.
        do {
            try setAllowHaptics(true)
        } catch {
            logger.warning("Could not enable recording haptics: \(error.localizedDescription, privacy: .public)")
        }
        let plannedOptions = VoiceInputAudioRoutePlanner.plan(
            availableInputs: [],
            preserveA2DPOutput: preserveA2DPOutput
        ).options
        let fallbackOptions = VoiceInputAudioRoutePlanner.builtInFallbackOptions(
            preserveA2DPOutput: preserveA2DPOutput
        )
        do {
            try setCategory(
                recordingCategory,
                preferBuiltIn ? .measurement : captureMode.sessionMode,
                preferBuiltIn ? fallbackOptions : plannedOptions
            )
            // notifyOthersOnDeactivation is only valid with active=false.
            try setActive(true, [])
            return preferBuiltIn
        } catch {
            guard !preferBuiltIn else { throw error }
            let failure = error as NSError
            logger.warning(
                "Dictation audio configuration failed (\(failure.domain, privacy: .public)/\(failure.code)); retrying without HFP"
            )
            // Do not deactivate between attempts. Capture may be joining a
            // session that already has mixed playback; deactivation would stop
            // that surviving player before the built-in retry.
            try setCategory(recordingCategory, .measurement, fallbackOptions)
            try setActive(true, [])
            return true
        }
    }

    // setPreferredPolarPattern, then setPreferredDataSource.
    private static func apply(_ plan: VoiceInputAudioRoutePlan, to session: AVAudioSession) {
        guard let uid = plan.preferredInputUID else { return }
        guard let port = session.availableInputs?.first(where: { $0.uid == uid }) else {
            logger.warning("Preferred input \(uid, privacy: .public) is not in availableInputs")
            return
        }
        do {
            try session.setPreferredInput(port)
        } catch {
            logger.warning("setPreferredInput failed: \(error.localizedDescription, privacy: .public)")
        }

        guard let dataSourceName = plan.preferredDataSourceName else { return }
        let resolvedPort = session.preferredInput ?? port
        guard let dataSource = resolvedPort.dataSources?.first(where: {
            $0.dataSourceName == dataSourceName
        }) else {
            logger.warning(
                "Preferred data source \(dataSourceName, privacy: .public) is not available"
            )
            return
        }
        if let polar = plan.preferredPolarPattern {
            do {
                try dataSource.setPreferredPolarPattern(polar)
            } catch {
                logger.warning(
                    "setPreferredPolarPattern failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        do {
            try resolvedPort.setPreferredDataSource(dataSource)
        } catch {
            logger.warning(
                "setPreferredDataSource failed: \(error.localizedDescription, privacy: .public)"
            )
        }
    }
    #endif

    nonisolated private static func requestMicPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }
}

#if os(iOS)
extension AppPreferenceStore.DictationCapture.Mode {
    /// The session mode a take records in. Voice processing needs the system's voice
    /// mode, the same pairing Live Voice records in; `raw` keeps the `.default` mode every
    /// take recorded in before this comparison.
    var sessionMode: AVAudioSession.Mode {
        switch self {
        case .raw: .default
        case .voiceProcessing, .voiceProcessingIsolation: .voiceChat
        }
    }

    /// Whether the capture asks `AVAudioEngine`'s input node for voice processing.
    var usesVoiceProcessing: Bool {
        self != .raw
    }
}
#endif
