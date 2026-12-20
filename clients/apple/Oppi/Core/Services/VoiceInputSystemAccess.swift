@preconcurrency import AVFoundation
import Foundation
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "VoiceInput")

@MainActor
protocol VoiceInputSystemAccessing {
    var hasMicPermission: Bool { get }
    func requestMicPermission() async -> Bool
    func activateAudioSession(inAppPlaybackActive: Bool) throws
    func activateBuiltInAudioSession(inAppPlaybackActive: Bool) throws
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
    static let recordingMode: AVAudioSession.Mode = .default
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

    func activateAudioSession(inAppPlaybackActive: Bool) throws {
        try activateAudioSession(preferBuiltIn: false, inAppPlaybackActive: inAppPlaybackActive)
    }

    func activateBuiltInAudioSession(inAppPlaybackActive: Bool) throws {
        try activateAudioSession(preferBuiltIn: true, inAppPlaybackActive: inAppPlaybackActive)
    }

    private func activateAudioSession(preferBuiltIn: Bool, inAppPlaybackActive: Bool) throws {
        #if os(iOS)
        let steps = SessionSteps()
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
        steps.mark("prelude_ms")
        let usedBuiltInFallback = try Self.configureAndActivate(
            preferBuiltIn: preferBuiltIn,
            preserveA2DPOutput: preserveA2DPOutput,
            setCategory: { category, mode, options in
                steps.mark("haptics_ms")
                try session.setCategory(category, mode: mode, options: options)
                steps.mark("category_ms")
            },
            setActive: { active, options in
                try session.setActive(active, options: options)
                steps.mark("activate_ms")
            },
            setAllowHaptics: { try session.setAllowHapticsAndSystemSoundsDuringRecording($0) }
        )
        // Apple requires category + mode + activation before preferred-input
        // changes. Read ports now, not from the previous playback session; each read
        // is a round trip to the audio server, so the rest of activation reuses them.
        // Clearing the preferred input does not change which ports are available.
        let ports = session.availableInputs ?? []
        let availableInputs = ports.map(VoiceInputAudioRouteInput.init)
        var preferred = session.preferredInput
        if usedBuiltInFallback || VoiceInputAudioRoutePlanner.shouldResetPreferredInput(
            preferredUID: preferred?.uid,
            availableInputs: availableInputs
        ) {
            try? session.setPreferredInput(nil)
            preferred = nil
        }
        if usedBuiltInFallback {
            // Restore the pre-routing-feature capture path: measurement mode,
            // primary built-in mic, no front/cardioid request. Applying the
            // normal planner here would immediately reapply the failing route.
            if let builtIn = ports.first(where: { $0.portType == .builtInMic }) {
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
        // Selected: preferred and already the route's input. A preference the route does not
        // follow yet (AirPods idle on A2DP) is set again, as before.
        let routeBefore = session.currentRoute
        let selected = preferred.flatMap { port in
            routeBefore.inputs.contains { $0.uid == port.uid } ? port : nil
        }
        steps.mark("inputs_ms")
        let changedInput = Self.apply(plan, ports: ports, selected: selected, to: session)
        steps.mark("route_ms")
        let route = changedInput ? session.currentRoute : routeBefore
        ClientLog.info("VoiceInput", "Dictation audio session activated", metadata: steps.metadata.merging([
            "preserve_a2dp": preserveA2DPOutput ? "1" : "0",
            "preferred_input_port": plan.preferredInputUID.flatMap { uid in
                availableInputs.first(where: { $0.uid == uid })?.portType.rawValue
            } ?? "system",
            "input_ports": route.inputs.map { $0.portType.rawValue }.joined(separator: ","),
            "output_ports": route.outputs.map { $0.portType.rawValue }.joined(separator: ","),
        ]) { _, new in new })
        #endif
    }

    #if os(iOS)
    /// How long each step of activation took, for the activated log.
    private final class SessionSteps {
        private var last = ContinuousClock.now
        private(set) var metadata: [String: String] = [:]

        func mark(_ step: String) {
            let now = ContinuousClock.now
            let elapsed = last.duration(to: now).components
            metadata[step] = String(Int((Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15).rounded()))
            last = now
        }
    }
    #endif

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

    /// The real configuration/activation sequence, with closures only at the
    /// hardware boundary so tests can reject category or activation separately.
    /// Bluetooth is optional: retry once with no Bluetooth category options.
    /// Returns true when the caller must prefer the built-in microphone.
    static func configureAndActivate(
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
                preferBuiltIn ? .measurement : recordingMode,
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

    // setPreferredPolarPattern, then setPreferredDataSource. An input, data source or polar
    // pattern already selected is not set again: each set can reconfigure the hardware.
    // `ports` and `selected` are this activation's reads. Returns whether it set the input.
    private static func apply(
        _ plan: VoiceInputAudioRoutePlan,
        ports: [AVAudioSessionPortDescription],
        selected: AVAudioSessionPortDescription?,
        to session: AVAudioSession
    ) -> Bool {
        guard let uid = plan.preferredInputUID else { return false }
        guard let port = ports.first(where: { $0.uid == uid }) else {
            logger.warning("Preferred input \(uid, privacy: .public) is not in availableInputs")
            return false
        }
        let changesInput = selected?.uid != uid
        if changesInput {
            do {
                try session.setPreferredInput(port)
            } catch {
                logger.warning("setPreferredInput failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        guard let dataSourceName = plan.preferredDataSourceName else { return changesInput }
        let resolvedPort = changesInput ? session.preferredInput ?? port : selected ?? port
        guard let dataSource = resolvedPort.dataSources?.first(where: {
            $0.dataSourceName == dataSourceName
        }) else {
            logger.warning(
                "Preferred data source \(dataSourceName, privacy: .public) is not available"
            )
            return changesInput
        }
        if let polar = plan.preferredPolarPattern, dataSource.selectedPolarPattern != polar {
            do {
                try dataSource.setPreferredPolarPattern(polar)
            } catch {
                logger.warning(
                    "setPreferredPolarPattern failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        guard resolvedPort.selectedDataSource?.dataSourceID != dataSource.dataSourceID else { return changesInput }
        do {
            try resolvedPort.setPreferredDataSource(dataSource)
        } catch {
            logger.warning(
                "setPreferredDataSource failed: \(error.localizedDescription, privacy: .public)"
            )
        }
        return changesInput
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
