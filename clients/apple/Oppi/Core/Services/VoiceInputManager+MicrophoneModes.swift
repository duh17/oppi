import AVFoundation

/// The system's microphone mode control, where a person turns Voice Isolation on during a take.
extension VoiceInputManager {
    /// Whether the take in progress offers the control: it records in the capture mode that
    /// offers it. The system lists modes only while voice processing captures, so the control
    /// waits for the microphone to run; opened earlier it is an empty overlay. A take that fell
    /// back to the built-in microphone records without voice processing and still offers it.
    var offersMicrophoneModes: Bool {
        state == .recording && activeCaptureMode == .voiceProcessingIsolation
    }

    /// Opens the control, for the person to turn Voice Isolation on; the take keeps recording
    /// in whatever mode they leave. Only a person's tap calls this: nothing opens it when a
    /// take starts.
    func showMicrophoneModes() {
        guard offersMicrophoneModes else { return }
        ClientLog.info("VoiceInput", "Microphone mode control opened", metadata: [
            "capture_mode": activeCaptureMode.rawValue,
            "microphone_mode": DictationAudioCapture.microphoneModeTag().rawValue,
        ])
        AVCaptureDevice.showSystemUserInterface(.microphoneModes)
    }
}
