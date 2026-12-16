@preconcurrency import AVFoundation
import CoreHaptics
import DictationAudio
import DictationCore
import Foundation

/// Oppi's platform audio session: AVAudioSession route metadata and HFP route settling,
/// interruptions, and the app hooks (mic-outside-take telemetry, ready haptic, ClientLog)
/// behind `DictationAudioSession` and `DictationAudioSourceFactory`.
@MainActor
final class OppiDictationAudioSession: DictationAudioSession, @unchecked Sendable {
    private let notificationCenter: NotificationCenter
    private var routeChangeCount = 0
    #if os(iOS)
    private var routeChangeObserver: NSObjectProtocol?
    #endif

    init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
    }

    deinit {
        #if os(iOS)
        if let routeChangeObserver { notificationCenter.removeObserver(routeChangeObserver) }
        #endif
    }

    /// The manager owns interruptions until S9a consumes one; every take gets an ended stream.
    var interruptions: AsyncStream<DictationInterruption> {
        AsyncStream { $0.finish() }
    }

    func configure(_ engine: AVAudioEngine) throws {}

    func prepareForCapture(_ format: DictationCaptureFormat) async throws -> DictationRouteInfo {
        #if os(iOS)
        if format.waitForPreferredRoute { startCountingRouteChanges() }
        #endif
        let routeChangesAtStart = routeChangeCount
        return DictationRouteInfo(
            preferredRoute: { Self.preferredHFPRoute() },
            routeChangedSinceWaitBegan: { [weak self] in
                guard let self else { return false }
                return self.routeChangeCount != routeChangesAtStart
            }
        )
    }

    nonisolated func routeMetadata() -> [String: String] {
        DictationMicrophone.preferredInputMetadata()
    }

    nonisolated func captureMetadata(_ engine: AVAudioEngine) -> [String: String] {
        DictationMicrophone.captureMetadata(engine: engine)
    }

    func captureEnded() {
        #if os(iOS)
        stopCountingRouteChanges()
        #endif
    }

    // MARK: - AVAudioSession HFP route plan

    /// Whether the headset is the current input, or activation asked for it and the
    /// OS route has not followed yet (`setPreferredInput` returns before the switch).
    nonisolated static func preferredHFPRoute() -> DictationPreferredRoute {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if session.currentRoute.inputs.contains(where: { $0.portType == .bluetoothHFP }) { return .active }
        return session.preferredInput?.portType == .bluetoothHFP ? .pending : .notPreferred
        #else
        return .notPreferred
        #endif
    }

    /// True when the ready haptic would play through the phone's own speaker/mic route.
    nonisolated static var hearsReadyHaptic: Bool {
        #if os(iOS)
        AppPreferences.Interaction.isHapticFeedbackEnabled
            && CHHapticEngine.capabilitiesForHardware().supportsHaptics
            && AVAudioSession.sharedInstance().currentRoute.inputs.contains { $0.portType == .builtInMic }
        #else
        false
        #endif
    }

    #if os(iOS)
    /// A route change that lands while the headset is still pending and does not
    /// bring it in (device logs: a built-in route change within ~230 ms, HFP never
    /// arrives) means the headset is not coming.
    nonisolated static func shouldCountRouteSettleChange(reason: AVAudioSession.RouteChangeReason?) -> Bool {
        reason != .categoryChange
    }

    func startCountingRouteChanges() {
        guard routeChangeObserver == nil else { return }
        routeChangeObserver = notificationCenter.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            guard Self.shouldCountRouteSettleChange(reason: reason) else { return }
            MainActor.assumeIsolated { self?.routeChangeCount += 1 }
        }
    }

    func stopCountingRouteChanges() {
        guard let observer = routeChangeObserver else { return }
        notificationCenter.removeObserver(observer)
        routeChangeObserver = nil
    }

    #endif

    // MARK: - App source factory

    nonisolated static func sourceFactory(
        voiceEngine: TelemetryTag.VoiceEngine,
        openerFallback: DictationMicWatch.Opener = .unknown,
        engineStopLimit: Duration = DictationMicrophone.defaultEngineStopLimit
    ) -> DictationAudioSourceFactory {
        { @MainActor in
            let micWatch = MicWatchTracker(voiceEngine: voiceEngine, openerFallback: openerFallback)
            return DictationMicrophone(
                session: Self(),
                engineStopLimit: engineStopLimit,
                hearsReadyHaptic: { Self.hearsReadyHaptic },
                hooks: DictationAudioHooks(
                    onMicOpened: { micWatch.opened() },
                    onMicClosed: { micWatch.closed($0) },
                    log: { level, message, metadata in
                        switch level {
                        case .info:
                            ClientLog.info("VoiceInput", message, metadata: metadata)
                        case .warning:
                            ClientLog.warning("VoiceInput", message, metadata: metadata)
                        case .error:
                            ClientLog.error("VoiceInput", message, metadata: metadata)
                        }
                    }
                )
            )
        }
    }
}

/// Reports each capture open/close to `DictationMicWatch`, carried across the source's
/// nonisolated hooks. The open returns its own token so an old engine's late close cannot
/// consume a rebuilt engine's open.
private final class MicWatchTracker: Sendable {
    private let voiceEngine: TelemetryTag.VoiceEngine
    private let openerFallback: DictationMicWatch.Opener

    init(voiceEngine: TelemetryTag.VoiceEngine, openerFallback: DictationMicWatch.Opener) {
        self.voiceEngine = voiceEngine
        self.openerFallback = openerFallback
    }

    func opened() -> (any Sendable)? {
        DictationMicWatch.shared.micOpened(voiceEngine: voiceEngine, fallback: openerFallback)
    }

    func closed(_ token: (any Sendable)?) {
        DictationMicWatch.shared.micClosed(token as? DictationMicWatch.Open)
    }
}

#if DEBUG
extension OppiDictationAudioSession {
    // periphery:ignore - exercises production route-change filtering without microphone hardware
    func _startCountingRouteChangesForTesting() { startCountingRouteChanges() }

    // periphery:ignore - exercises production route-change filtering without microphone hardware
    func _stopCountingRouteChangesForTesting() { stopCountingRouteChanges() }

    // periphery:ignore - exercises production route-change filtering without microphone hardware
    var _routeChangeCountForTesting: Int { routeChangeCount }
}
#endif
