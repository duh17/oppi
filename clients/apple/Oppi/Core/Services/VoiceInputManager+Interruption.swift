import AVFoundation

/// A take iOS ended by interrupting the audio session: the notice it shows and the reason iOS gave.
extension VoiceInputManager {
    /// The dictation notice for a take iOS ended by interrupting the audio session: the words
    /// after it were not heard.
    static func interruptedTakeMessage(_ reason: TelemetryTag.AudioInterruptionReason?) -> String {
        let cause = reason == .builtInMicMuted
            ? "The microphone was muted."
            : "The headset or another app took the microphone."
        return cause + " What you said so far was kept."
    }

    #if os(iOS)
    /// iOS's `AVAudioSessionInterruptionReasonKey` value as a telemetry tag; nil when iOS gave none.
    nonisolated static func audioInterruptionReason(rawValue: UInt?) -> TelemetryTag.AudioInterruptionReason? {
        guard let rawValue else { return nil }
        return switch rawValue {
        case AVAudioSession.InterruptionReason.default.rawValue: .otherSession
        // `.appWasSuspended`, deprecated since iOS 16 and no longer sent.
        case 1: .appWasSuspended
        case AVAudioSession.InterruptionReason.builtInMicMuted.rawValue: .builtInMicMuted
        case AVAudioSession.InterruptionReason.routeDisconnected.rawValue: .routeDisconnected
        default: .unknown
        }
    }
    #endif
}
