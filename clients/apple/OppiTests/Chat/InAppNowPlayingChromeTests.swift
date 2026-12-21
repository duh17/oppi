import MediaPlayer
import Testing
import UIKit
@testable import Oppi

@Suite("In-app Now Playing chrome")
@MainActor
struct InAppNowPlayingChromeTests {
    @Test func hidesChatPillWhenPlayingStripIsVisible() {
        #expect(
            !InAppNowPlayingChrome.shouldShowChatPill(
                hasActivePlayback: true,
                playbackItemID: "voice-1",
                visibleStripItemIDs: ["voice-1"]
            )
        )
    }

    @Test func showsChatPillWhenPlayingStripIsNotVisible() {
        #expect(
            InAppNowPlayingChrome.shouldShowChatPill(
                hasActivePlayback: true,
                playbackItemID: "voice-1",
                visibleStripItemIDs: ["other-row"]
            )
        )
    }

    @Test func hidesChatPillWhenIdle() {
        #expect(
            !InAppNowPlayingChrome.shouldShowChatPill(
                hasActivePlayback: false,
                playbackItemID: nil,
                visibleStripItemIDs: []
            )
        )
    }

    @Test func hidesChatPillWhenVoiceStreamPlaybackMatchesVisibleToolStrip() {
        #expect(
            !InAppNowPlayingChrome.shouldShowChatPill(
                hasActivePlayback: true,
                playbackItemID: "audio-stream-tool-voice-1",
                visibleStripItemIDs: ["tool-voice-1"]
            )
        )
    }

    @Test func showsChatPillWhenVoiceStreamPlaybackHasNoMatchingVisibleCell() {
        #expect(
            InAppNowPlayingChrome.shouldShowChatPill(
                hasActivePlayback: true,
                playbackItemID: "audio-stream-tool-voice-1",
                visibleStripItemIDs: ["other-row"]
            )
        )
    }

    @Test func hidesChatPillWhenMarkdownPlaybackItemIsVisible() {
        let embed = MarkdownAudioEmbed(
            reference: ResourceReference(
                target: "clips/reply.wav",
                sourceServerID: "server-1",
                workspaceID: "ws-1",
                sourceSessionID: "session-1",
                fileCandidatePath: "clips/reply.wav"
            )
        )
        let playbackID = AudioPlaybackItemID.markdown(embed: embed, worktreeID: "wt-1")
        #expect(
            !InAppNowPlayingChrome.shouldShowChatPill(
                hasActivePlayback: true,
                playbackItemID: playbackID,
                visibleStripItemIDs: [playbackID]
            )
        )
    }






    @Test func playbackControlsExposeLoadingAsCancel() {
        #expect(AudioPlaybackControlAction.resolve(
            isLoading: true,
            isActive: false,
            isPaused: false
        ) == .cancelLoading)
        #expect(AudioPlaybackControlAction.resolve(
            isLoading: false,
            isActive: true,
            isPaused: false
        ) == .pause)
        #expect(AudioPlaybackControlAction.resolve(
            isLoading: false,
            isActive: true,
            isPaused: true
        ) == .resume)
        #expect(AudioPlaybackControlAction.resolve(
            isLoading: false,
            isActive: false,
            isPaused: false
        ) == .start)
    }

    @Test func selectedLanguageIsIncludedInThePlaybackRequest() {
        let timedText = TimedText.LoadResult(
            tracks: [
                TimedText.Track(
                    candidate: TimedText.Candidate(
                        fileName: "clip.en.srt",
                        path: "clip.en.srt",
                        format: .srt,
                        language: "en"
                    ),
                    cues: []
                ),
                TimedText.Track(
                    candidate: TimedText.Candidate(
                        fileName: "clip.zh.srt",
                        path: "clip.zh.srt",
                        format: .srt,
                        language: "zh"
                    ),
                    cues: []
                ),
            ],
            selectedIndex: 0
        )

        let selected = AudioLyricsPlayerViewController.selectedTimedTextForPlayback(
            timedText,
            selectedTrackIndex: 1
        )
        #expect(selected?.selectedIndex == 1)
    }

    @Test func pausedStreamsNeverRestartForIncomingChunks() {
        #expect(!AudioPlayerService.shouldStartStreamNode(isPaused: true, isNodePlaying: false))
        #expect(!AudioPlayerService.shouldStartStreamNode(isPaused: false, isNodePlaying: true))
        #expect(AudioPlayerService.shouldStartStreamNode(isPaused: false, isNodePlaying: false))
    }







    @Test func activePlaybackKeepsTimedTextForExpandedAndFullScreenPlayers() {
        let player = AudioPlayerService()
        player._setPlaybackStateForTesting(playing: "file-1", loading: nil)
        let timedText = TimedText.LoadResult(
            tracks: [
                TimedText.Track(
                    candidate: TimedText.Candidate(
                        fileName: "clip.srt",
                        path: "clip.srt",
                        format: .srt,
                        language: nil
                    ),
                    cues: [TimedText.Cue(text: "Follow me", startTime: 0, endTime: 4)]
                ),
            ],
            selectedIndex: 0
        )

        player.setNowPlayingTimedText(timedText, for: "other-item")
        #expect(player.nowPlayingTimedText == .empty)

        player.setNowPlayingTimedText(timedText, for: "file-1")
        #expect(player.nowPlayingTimedText == timedText)

        player.stop()
        #expect(player.nowPlayingTimedText == .empty)
    }

    @Test func serviceOwnedTimedTextLoadSurvivesItsCaller() async {
        let player = AudioPlayerService()
        player._setPlaybackStateForTesting(playing: nil, loading: "file-1")
        let timedText = TimedText.LoadResult(
            tracks: [
                TimedText.Track(
                    candidate: TimedText.Candidate(
                        fileName: "clip.srt",
                        path: "clip.srt",
                        format: .srt,
                        language: nil
                    ),
                    cues: [TimedText.Cue(text: "Still loading", startTime: 0, endTime: 4)]
                ),
            ],
            selectedIndex: 0
        )

        player.loadNowPlayingTimedText(for: "file-1") {
            try? await Task.sleep(for: .milliseconds(20))
            return timedText
        }
        #expect(player.isNowPlayingTimedTextLoading)
        try? await Task.sleep(for: .milliseconds(60))

        #expect(player.nowPlayingTimedText == timedText)
        #expect(!player.isNowPlayingTimedTextLoading)
    }

    @Test func stoppingPlaybackRejectsLateTimedText() async {
        let player = AudioPlayerService()
        player._setPlaybackStateForTesting(playing: nil, loading: "file-1")
        let timedText = TimedText.LoadResult(
            tracks: [
                TimedText.Track(
                    candidate: TimedText.Candidate(
                        fileName: "late.srt",
                        path: "late.srt",
                        format: .srt,
                        language: nil
                    ),
                    cues: [TimedText.Cue(text: "Too late", startTime: 0, endTime: 4)]
                ),
            ],
            selectedIndex: 0
        )

        player.loadNowPlayingTimedText(for: "file-1") {
            try? await Task.sleep(for: .milliseconds(40))
            return timedText
        }
        player.stop()
        try? await Task.sleep(for: .milliseconds(80))

        #expect(player.nowPlayingTimedText == .empty)
        #expect(!player.isNowPlayingTimedTextLoading)
    }

    @Test func adoptedLanguageCancelsTheDefaultTimedTextLoader() async {
        let player = AudioPlayerService()
        player._setPlaybackStateForTesting(playing: nil, loading: "file-1")
        let defaultTimedText = TimedText.LoadResult(
            tracks: [
                TimedText.Track(
                    candidate: TimedText.Candidate(
                        fileName: "clip.en.srt",
                        path: "clip.en.srt",
                        format: .srt,
                        language: "en"
                    ),
                    cues: []
                ),
                TimedText.Track(
                    candidate: TimedText.Candidate(
                        fileName: "clip.zh.srt",
                        path: "clip.zh.srt",
                        format: .srt,
                        language: "zh"
                    ),
                    cues: []
                ),
            ],
            selectedIndex: 0
        )
        var selectedTimedText = defaultTimedText
        selectedTimedText.selectedIndex = 1

        player.loadNowPlayingTimedText(for: "file-1") {
            try? await Task.sleep(for: .milliseconds(40))
            return defaultTimedText
        }
        player.setNowPlayingTimedText(selectedTimedText, for: "file-1")
        try? await Task.sleep(for: .milliseconds(80))

        #expect(player.nowPlayingTimedText.selectedIndex == 1)
        #expect(!player.isNowPlayingTimedTextLoading)
    }






    private func descendant(of root: UIView, identifiedBy identifier: String) -> UIView? {
        if root.accessibilityIdentifier == identifier { return root }
        for subview in root.subviews {
            if let match = descendant(of: subview, identifiedBy: identifier) { return match }
        }
        return nil
    }




    @Test func stopEndsActivePlaybackWhilePauseDoesNot() {
        let player = AudioPlayerService()
        player._setPlaybackStateForTesting(playing: "voice-1", loading: nil)
        player.pause()
        #expect(player.hasActivePlayback)
        #expect(player.isPaused)
        player.stop()
        #expect(!player.hasActivePlayback)
    }






}

private func firstSubview<View: UIView>(ofType type: View.Type, in root: UIView) -> View? {
    if let match = root as? View { return match }
    for subview in root.subviews {
        if let match = firstSubview(ofType: type, in: subview) { return match }
    }
    return nil
}

private func firstSubview(withAccessibilityIdentifier identifier: String, in root: UIView) -> UIView? {
    if root.accessibilityIdentifier == identifier { return root }
    for subview in root.subviews {
        if let match = firstSubview(withAccessibilityIdentifier: identifier, in: subview) { return match }
    }
    return nil
}

private func makeSilentWAV(sampleRate: Int = 24_000, frames: Int = 2_400) -> Data {
    var data = Data()
    let pcmBytes = frames * 2
    func appendString(_ value: String) { data.append(contentsOf: value.utf8) }
    func appendUInt16(_ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
    func appendUInt32(_ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    appendString("RIFF")
    appendUInt32(UInt32(36 + pcmBytes))
    appendString("WAVE")
    appendString("fmt ")
    appendUInt32(16)
    appendUInt16(1)
    appendUInt16(1)
    appendUInt32(UInt32(sampleRate))
    appendUInt32(UInt32(sampleRate * 2))
    appendUInt16(2)
    appendUInt16(16)
    appendString("data")
    appendUInt32(UInt32(pcmBytes))
    data.append(Data(repeating: 0, count: pcmBytes))
    return data
}
