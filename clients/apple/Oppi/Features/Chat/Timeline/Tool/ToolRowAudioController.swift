import Foundation
import UIKit

/// Owns collapsed voice-message playback for native tool timeline rows.
///
/// Keeps audio side effects out of `ToolTimelineRowContentView`: replayability
/// detection, play/stop button state, and AudioPlayerService state observation.
@MainActor
final class ToolRowAudioController: NSObject {
    private let button: UIButton
    private var currentConfiguration: ToolTimelineRowConfiguration?
    /// The row's replayable voice message, read once per configuration.
    private var voiceClip: AudioPlayerService.VoiceClipSource?
    nonisolated(unsafe) private var audioStateObserver: NSObjectProtocol?

    init(button: UIButton) {
        self.button = button
        super.init()
        button.addTarget(self, action: #selector(togglePlayback), for: .touchUpInside)
    }

    deinit {
        if let audioStateObserver {
            NotificationCenter.default.removeObserver(audioStateObserver)
        }
    }

    func apply(configuration: ToolTimelineRowConfiguration) {
        currentConfiguration = configuration
        voiceClip = Self.voiceClip(in: configuration)

        let hasLiveStreamPlayback = configuration.audioPlayer?.isStreamingPlaybackActive(itemID: configuration.itemID) ?? false
        guard !configuration.isExpanded, voiceClip != nil || hasLiveStreamPlayback else {
            button.isHidden = true
            button.isAccessibilityElement = false
            button.accessibilityIdentifier = nil
            button.accessibilityLabel = nil
            return
        }

        bindAudioStateObservationIfNeeded()
        button.isHidden = false
        button.isAccessibilityElement = true
        button.tintColor = UIColor.themePurple
        button.accessibilityIdentifier = "chat.timeline.row.\(configuration.itemID).audio.play"
        updateButtonImage(configuration: configuration)
    }

    private func bindAudioStateObservationIfNeeded() {
        guard audioStateObserver == nil else { return }
        audioStateObserver = NotificationCenter.default.addObserver(
            forName: AudioPlayerService.stateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let configuration = self.currentConfiguration else { return }
                self.updateButtonImage(configuration: configuration)
            }
        }
    }

    private func updateButtonImage(configuration: ToolTimelineRowConfiguration) {
        let isPlaying = isCollapsedVoiceAudioPlaying(configuration: configuration)
        button.accessibilityLabel = isPlaying ? "Stop voice message" : "Play voice message"
        let imageName = isPlaying ? "stop.fill" : "play.fill"
        let image = UIImage(
            systemName: imageName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        )
        button.setImage(image, for: .normal)
    }

    private func isCollapsedVoiceAudioPlaying(configuration: ToolTimelineRowConfiguration) -> Bool {
        guard let audioPlayer = configuration.audioPlayer else { return false }
        let itemID = configuration.itemID
        if audioPlayer.isStreamingPlaybackActive(itemID: itemID) { return true }
        return voiceClip != nil && (audioPlayer.playingItemID == itemID || audioPlayer.loadingItemID == itemID)
    }

    /// A stored WAV attachment, or the WAV inline in a "Voice message" read.
    private static func voiceClip(in configuration: ToolTimelineRowConfiguration) -> AudioPlayerService.VoiceClipSource? {
        switch configuration.expandedContent {
        case .audioMessage(_, let attachmentId, let mimeType, _, _):
            guard !attachmentId.isEmpty,
                  MediaMimeType.normalized(mimeType) == "audio/wav",
                  let resolve = configuration.sessionMedia.makeAttachmentMediaSource else {
                return nil
            }
            return .attachment(id: attachmentId, resolve: resolve)
        case .readMedia(let output, let filePath, _, _, _):
            guard filePath == "Voice message",
                  let clip = AudioExtractor.extract(from: output).first,
                  MediaMimeType.normalized(clip.mimeType) == "audio/wav" else {
                return nil
            }
            return .base64(clip.base64)
        default:
            return nil
        }
    }

    @objc
    private func togglePlayback() {
        guard let configuration = currentConfiguration,
              let audioPlayer = configuration.audioPlayer else {
            return
        }
        let itemID = configuration.itemID
        if audioPlayer.isStreamingPlaybackActive(itemID: itemID) {
            audioPlayer.stop()
        } else if let voiceClip {
            audioPlayer.toggleVoiceClip(voiceClip, itemID: itemID)
        }
        updateButtonImage(configuration: configuration)
    }
}
