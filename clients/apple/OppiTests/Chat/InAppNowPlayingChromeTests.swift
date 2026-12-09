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

    @Test func playingShowsNowPlayingWithoutPinningSearchInTheBottomBar() {
        let toolbar = InAppNowPlayingChrome.sessionListToolbar(
            hasActivePlayback: true,
            isSearchPresented: false
        )
        #expect(toolbar.showsNowPlayingPill)
        #expect(!toolbar.parksNowPlayingNextToCompose)
        #expect(toolbar.avoidsHidingContentWhileSearching)
    }

    @Test func playingSearchParksCompactPlayPauseNextToCompose() {
        let toolbar = InAppNowPlayingChrome.sessionListToolbar(
            hasActivePlayback: true,
            isSearchPresented: true
        )
        #expect(toolbar.showsNowPlayingPill)
        #expect(toolbar.parksNowPlayingNextToCompose)
        #expect(toolbar.avoidsHidingContentWhileSearching)
    }

    @Test func idleOmitsNowPlayingPill() {
        let toolbar = InAppNowPlayingChrome.sessionListToolbar(
            hasActivePlayback: false,
            isSearchPresented: false
        )
        #expect(!toolbar.showsNowPlayingPill)
        #expect(!toolbar.parksNowPlayingNextToCompose)
        #expect(!toolbar.avoidsHidingContentWhileSearching)
    }

    @Test func idleSearchDoesNotShowNowPlaying() {
        let toolbar = InAppNowPlayingChrome.sessionListToolbar(
            hasActivePlayback: false,
            isSearchPresented: true
        )
        #expect(!toolbar.showsNowPlayingPill)
        #expect(!toolbar.parksNowPlayingNextToCompose)
    }

    @Test func pillsKeep44ptPlayPauseAndStopHitRegions() {
        #expect(InAppNowPlayingChrome.PillDensity.sessionList.showsTitle)
        #expect(InAppNowPlayingChrome.PillDensity.sessionList.playPauseHitSize == 44)
        #expect(InAppNowPlayingChrome.PillDensity.sessionList.stopHitSize == 44)
        #expect(!InAppNowPlayingChrome.PillDensity.sessionListCompact.showsTitle)
        #expect(InAppNowPlayingChrome.PillDensity.sessionListCompact.playPauseHitSize == 44)
        #expect(InAppNowPlayingChrome.PillDensity.sessionListCompact.stopHitSize == 44)
        #expect(InAppNowPlayingChrome.PillDensity.chat.showsTitle)
        #expect(InAppNowPlayingChrome.PillDensity.chat.playPauseHitSize == 44)
        #expect(InAppNowPlayingChrome.PillDensity.chat.stopHitSize == 44)
        #expect(InAppNowPlayingChrome.PillDensity.chat.titleMaxWidth > 180)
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

    @Test func globalPlayerDismissesWhenPlaybackEnds() {
        #expect(InAppNowPlayingChrome.shouldDismissPlayer(hasActivePlayback: false))
        #expect(!InAppNowPlayingChrome.shouldDismissPlayer(hasActivePlayback: true))
    }

    @Test func nowPlayingTitleUsesFileNameNotSessionTitle() {
        #expect(
            AudioPlayerService.nowPlayingDisplayTitle(
                fileURL: URL(fileURLWithPath: "/tmp/clips/continue-96cbb6f6.wav")
            ) == "continue-96cbb6f6.wav"
        )
        #expect(
            AudioPlayerService.nowPlayingDisplayTitle(
                mediaURL: URL(string: "https://oppi.local/files/current?origin=workspace&workspaceId=ws&path=music%2Fbridge.m4a")
            ) == "bridge.m4a"
        )
        #expect(
            AudioPlayerService.nowPlayingDisplayTitle(
                mediaURL: URL(string: "https://oppi.local/files/current?origin=host&path=%2FUsers%2Falex%2Fvoice-memo.wav")
            ) == "voice-memo.wav"
        )
        #expect(
            AudioPlayerService.nowPlayingDisplayTitle(embedName: "lyrics/chorus.mp3") == "chorus.mp3"
        )
        #expect(AudioPlayerService.nowPlayingDisplayTitle() == "Voice reply")
        #expect(AudioPlayerService.nowPlayingDisplayTitle(embedName: "   ") == "Voice reply")
        #expect(
            AudioPlayerService.nowPlayingDisplayTitle(
                mediaURL: URL(string: "https://oppi.local/sessions/abc/attachments/96cbb6f6-rest")
            ) == "Voice reply"
        )
    }

    @Test func nowPlayingPresentationFallsBackToVoiceReplyInsteadOfSessionTitle() {
        let player = AudioPlayerService()
        player.setSessionContext(
            makeTestSession(
                id: "96cbb6f6-rest-of-session",
                name: "continue 96cbb6f6…",
                model: "openai/o4-mini"
            )
        )
        player._setPlaybackStateForTesting(playing: "voice-1", loading: nil)

        let presentation = player.nowPlayingPresentation
        #expect(presentation?.sessionID == "96cbb6f6-rest-of-session")
        #expect(presentation?.title == "Voice reply")
        #expect(presentation?.subtitle == "o4-mini")
    }

    @Test func nowPlayingPresentationKeepsGeminiPrefixInModelSubtitle() {
        let player = AudioPlayerService()
        player.setSessionContext(
            makeTestSession(
                id: "session-gemini",
                name: "Gemini check",
                model: "google-ai-ultra/gemini-4-neon"
            )
        )
        player._setPlaybackStateForTesting(playing: "voice-1", loading: nil)

        let presentation = player.nowPlayingPresentation
        #expect(presentation?.provider == "google-ai-ultra")
        #expect(presentation?.subtitle == "gemini-4-neon")

        let proContext = AudioPlayerService.SessionContext(
            sessionID: "session-pro",
            sessionTitle: "Pro",
            modelID: "google/gemini-2.5-pro"
        )
        #expect(proContext.modelTitle == "gemini-2.5-pro")

        let claudeContext = AudioPlayerService.SessionContext(
            sessionID: "session-claude",
            sessionTitle: "Claude",
            modelID: "anthropic/claude-sonnet-4-0"
        )
        #expect(claudeContext.modelTitle == "sonnet-4-0")
    }

    @Test func nowPlayingPresentationUsesStoredFileName() {
        let player = AudioPlayerService()
        player.setSessionContext(
            makeTestSession(
                id: "session-file",
                name: "continue 96cbb6f6",
                model: "openai/o4-mini"
            )
        )
        player._setPlaybackStateForTesting(playing: "file-1", loading: nil)
        player._setNowPlayingItemTitleForTesting("bridge.m4a")

        #expect(player.nowPlayingPresentation?.title == "bridge.m4a")
    }

    /// The lock screen names a tagged file by its title and artist, never by
    /// its file name and the chat's model, and shows a cover.
    @Test func lockScreenNamesATaggedFileByItsTagsWithACover() async throws {
        let player = AudioPlayerService()
        defer { player.stop() }
        player.setSessionContext(makeTestSession(id: "session-song", name: "Mixdown", model: "openai/o4-mini"))
        let info = MediaInfo(
            durationSeconds: 92,
            format: nil,
            tags: MediaInfo.Tags(title: "Harbor Lights", artist: "Mara Ellison", album: "Low Tide Sessions")
        )
        let label = AudioTrackLabel(fileName: "harbor-lights.mp3", info: info)
        let source = AuthenticatedMediaSource(
            url: try #require(URL(string: "https://oppi.local/files/current?origin=host&path=%2Fmusic%2Fharbor-lights.mp3")),
            authorizationHeaderValue: "Bearer test",
            tlsCertFingerprint: nil,
            contentTypeHint: "audio/mpeg",
            sourceFileExtension: "mp3"
        )
        player.toggleMediaPlayback(
            source: source,
            itemID: "song-1",
            track: NowPlayingTrack(
                label: label,
                info: info,
                artwork: AudioArtworkRequest(label: label, info: info, source: source)
            )
        )

        #expect(player.nowPlayingPresentation?.title == "Harbor Lights")
        #expect(player.nowPlayingPresentation?.subtitle == "Mara Ellison")
        let shown = MPNowPlayingInfoCenter.default().nowPlayingInfo
        #expect(shown?[MPMediaItemPropertyTitle] as? String == "Harbor Lights")
        #expect(shown?[MPMediaItemPropertyArtist] as? String == "Mara Ellison")
        #expect(shown?[MPMediaItemPropertyAlbumTitle] as? String == "Low Tide Sessions")
        // The file names no cover, so the drawn one follows.
        #expect(await waitForTimelineCondition(timeoutMs: 2_000) { @MainActor in
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] is MPMediaItemArtwork
        })
        // MediaPlayer draws the cover on its own queue; a handler bound to the
        // main actor traps there (it crashed the app once).
        nonisolated(unsafe) let artwork = try #require(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork
        )
        let drawn = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: artwork.image(at: CGSize(width: 64, height: 64)) != nil)
            }
        }
        #expect(drawn)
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

    @Test func playPathTitleUsesFileNameNotSessionTitle() throws {
        let session = makeTestSession(
            id: "session-play-path",
            name: "continue 96cbb6f6",
            model: "openai/o4-mini"
        )
        let fileName = "bridge-clip.wav"
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        try makeSilentWAV().write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let filePlayer = AudioPlayerService()
        filePlayer.setSessionContext(session)
        filePlayer.toggleFilePlayback(fileURL: fileURL, itemID: "file-play-1")
        defer { filePlayer.stop() }

        #expect(filePlayer.nowPlayingPresentation?.title == fileName)
        #expect(filePlayer.nowPlayingPresentation?.title != session.displayTitle)

        let mediaURL = try #require(
            URL(string: "https://oppi.local/files/current?origin=workspace&workspaceId=ws&path=music%2Fvoice-memo.wav")
        )
        let queryURL = try #require(
            URL(string: "https://oppi.local/files/current?origin=host&path=%2FUsers%2Falex%2Fchorus.m4a")
        )
        let mediaPlayer = AudioPlayerService()
        mediaPlayer.setSessionContext(session)
        mediaPlayer.toggleMediaPlayback(
            source: AuthenticatedMediaSource(
                url: mediaURL,
                authorizationHeaderValue: "Bearer test",
                tlsCertFingerprint: nil,
                contentTypeHint: "audio/wav",
                sourceFileExtension: "wav"
            ),
            itemID: "media-play-raw"
        )
        #expect(mediaPlayer.nowPlayingPresentation?.title == "voice-memo.wav")
        #expect(mediaPlayer.nowPlayingPresentation?.title != session.displayTitle)
        mediaPlayer.stop()

        mediaPlayer.toggleMediaPlayback(
            source: AuthenticatedMediaSource(
                url: queryURL,
                authorizationHeaderValue: "Bearer test",
                tlsCertFingerprint: nil,
                contentTypeHint: "audio/mp4",
                sourceFileExtension: "m4a"
            ),
            itemID: "media-play-query"
        )
        defer { mediaPlayer.stop() }
        #expect(mediaPlayer.nowPlayingPresentation?.title == "chorus.m4a")
        #expect(mediaPlayer.nowPlayingPresentation?.title != session.displayTitle)
    }

    @Test func expandedSubtitleFollowsTimedTextAtThePlayhead() {
        let timedText = TimedText.LoadResult(
            tracks: [
                TimedText.Track(
                    candidate: TimedText.Candidate(
                        fileName: "lesson.en.srt",
                        path: "lesson.en.srt",
                        format: .srt,
                        language: "en"
                    ),
                    cues: [
                        TimedText.Cue(text: "First line", startTime: 0, endTime: 2),
                        TimedText.Cue(text: "Second line", startTime: 2, endTime: 5),
                    ]
                ),
            ],
            selectedIndex: 0
        )

        #expect(InAppNowPlayingChrome.currentSubtitle(in: timedText, at: 0.5) == "First line")
        #expect(InAppNowPlayingChrome.currentSubtitle(in: timedText, at: 3) == "Second line")
        #expect(InAppNowPlayingChrome.currentSubtitle(in: timedText, at: 6) == nil)
    }

    @Test func subtitlePresentationDistinguishesLoadingGapsAndNoLyrics() {
        let gapTrack = TimedText.LoadResult(
            tracks: [
                TimedText.Track(
                    candidate: TimedText.Candidate(
                        fileName: "lesson.srt",
                        path: "lesson.srt",
                        format: .srt,
                        language: nil
                    ),
                    cues: [TimedText.Cue(text: "A line", startTime: 0, endTime: 2)]
                ),
            ],
            selectedIndex: 0
        )

        #expect(InAppNowPlayingChrome.subtitlePresentation(
            in: .empty,
            at: 0,
            isLoading: true
        ) == .loading)
        #expect(InAppNowPlayingChrome.subtitlePresentation(
            in: .empty,
            at: 0,
            isLoading: false
        ) == .unavailable)
        #expect(InAppNowPlayingChrome.subtitlePresentation(
            in: gapTrack,
            at: 3,
            isLoading: false
        ) == .gap)
        #expect(InAppNowPlayingChrome.subtitlePresentation(
            in: gapTrack,
            at: 1,
            isLoading: false
        ) == .cue("A line"))
    }

    @Test func chatTitleTapExpandsAndDoubleTapOpensFullscreen() {
        #expect(InAppNowPlayingChrome.titleAction(tapCount: 1, expandsOnTap: true) == .expandOrCollapse)
        #expect(InAppNowPlayingChrome.titleAction(tapCount: 2, expandsOnTap: true) == .openFullScreen)
        #expect(InAppNowPlayingChrome.titleAction(tapCount: 1, expandsOnTap: false) == .openFullScreen)
        #expect(InAppNowPlayingChrome.titleAction(tapCount: 3, expandsOnTap: true) == nil)
    }

    /// The title is the pill's VoiceOver stop, and activating it is the tap:
    /// the owner toggles the drawer for a touch and for VoiceOver alike.
    @Test func chatPillTitleAccessibilityActivationAsksTheOwnerToExpand() throws {
        let player = AudioPlayerService()
        player._setPlaybackStateForTesting(playing: "voice-1", loading: nil)
        var expansions = 0
        let pill = InAppNowPlayingPillView(
            audioPlayer: player,
            accessibilityPrefix: "chat.nowPlaying",
            density: .chat,
            onExpand: { expansions += 1 },
            onOpen: {}
        )
        pill.frame = CGRect(x: 0, y: 0, width: 320, height: 44)
        pill.update(audioPlayer: player, density: .chat)

        let title = try #require(descendant(of: pill, identifiedBy: "chat.nowPlaying.pill.title"))
        #expect(title.accessibilityTraits.contains(.button))
        #expect(title.isAccessibilityElement)
        #expect(title.accessibilityActivate())
        #expect(expansions == 1, "Activating the title must ask the chat to toggle its drawer")
    }

    private func descendant(of root: UIView, identifiedBy identifier: String) -> UIView? {
        if root.accessibilityIdentifier == identifier { return root }
        for subview in root.subviews {
            if let match = descendant(of: subview, identifiedBy: identifier) { return match }
        }
        return nil
    }

    @Test func visibleStripCollectorFindsOnscreenNativeAudioStrip() {
        let fixture = nestedAudioStripFixture(
            itemID: "voice-visible",
            stripFrame: CGRect(x: 12, y: 40, width: 296, height: 64)
        )

        let ids = InAppNowPlayingChrome.visibleStripItemIDs(
            from: [fixture.contentView],
            in: fixture.root,
            unobstructedRect: fixture.root.bounds
        )
        #expect(ids == ["voice-visible"])
    }

    @Test func visibleStripCollectorIgnoresCoveredNativeAudioStrip() {
        let fixture = nestedAudioStripFixture(
            itemID: "voice-covered",
            stripFrame: CGRect(x: 12, y: 360, width: 296, height: 64)
        )

        let unobstructed = CGRect(x: 0, y: 0, width: 320, height: 300)
        let ids = InAppNowPlayingChrome.visibleStripItemIDs(
            from: [fixture.contentView],
            in: fixture.root,
            unobstructedRect: unobstructed
        )
        #expect(ids.isEmpty)
    }

    @Test func visibleStripCollectorIgnoresStripIntersectingOnlyBottomOverlapInset() {
        let rootHeight: CGFloat = 400
        let bottomOverlap: CGFloat = 100
        let fixture = nestedAudioStripFixture(
            itemID: "voice-composer-covered",
            rootHeight: rootHeight,
            stripFrame: CGRect(x: 12, y: 320, width: 296, height: 64)
        )
        let unobstructed = fixture.root.bounds.inset(
            by: UIEdgeInsets(top: 0, left: 0, bottom: bottomOverlap, right: 0)
        )

        #expect(fixture.stripFrame.intersects(fixture.root.bounds))
        #expect(!fixture.stripFrame.intersects(unobstructed))

        let ids = InAppNowPlayingChrome.visibleStripItemIDs(
            from: [fixture.contentView],
            in: fixture.root,
            unobstructedRect: unobstructed
        )
        #expect(ids.isEmpty)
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

    /// Stop belongs to presented players (modal Done, pushed Back). The file
    /// browser embeds the player over the shared service, so Stop there could
    /// kill unrelated playback.
    @Test func stopShowsOnlyOnPresentedPlayerChrome() {
        let player = AudioPlayerService()
        func stopIsVisible(showsCloseButton: Bool, usesNavigationBackButton: Bool) -> Bool {
            let controller = AudioLyricsPlayerViewController(configuration: .init(
                title: "clip.m4a",
                lyrics: nil,
                itemID: "audio-1",
                audioPlayer: player,
                play: { _ in },
                openFile: nil,
                showsCloseButton: showsCloseButton,
                usesNavigationBackButton: usesNavigationBackButton
            ))
            controller.loadViewIfNeeded()
            guard let stop = firstSubview(withAccessibilityIdentifier: "audioLyrics.stop", in: controller.view) else {
                return false
            }
            return !stop.isHidden
        }

        #expect(stopIsVisible(showsCloseButton: true, usesNavigationBackButton: false))
        #expect(stopIsVisible(showsCloseButton: false, usesNavigationBackButton: true))
        #expect(!stopIsVisible(showsCloseButton: false, usesNavigationBackButton: false))
    }

    /// The Now Playing page stays while something plays and leaves, once, the
    /// moment playback ends; Back leaves too.
    @Test func nowPlayingPageLeavesWhenPlaybackEnds() async {
        let player = AudioPlayerService()
        player._setPlaybackStateForTesting(playing: "audio-1", loading: nil)
        var leaves = 0
        let page = InAppNowPlayingPlayerViewController(audioPlayer: player, onLeave: { leaves += 1 })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        window.rootViewController = page
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        page.view.layoutIfNeeded()

        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { leaves == 0 })

        player._setPlaybackStateForTesting(playing: nil, loading: nil)
        // Observation marks the page's properties dirty; the display link that
        // would run the pass does not tick in a unit-test window.
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            page.updatePropertiesIfNeeded()
            return leaves == 1
        })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            page.updatePropertiesIfNeeded()
            return leaves == 1
        })
    }

    /// The session lists present the page as a modal: Back dismisses it and
    /// reports the dismissal once.
    @Test func nowPlayingModalBackDismissesIt() async throws {
        let player = AudioPlayerService()
        player._setPlaybackStateForTesting(playing: "audio-1", loading: nil)
        let presenter = UIViewController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let page = InAppNowPlayingPlayerViewController(audioPlayer: player)
        var dismissals = 0

        Router.present(page, presentation: .fullScreen, from: presenter, onDismiss: { dismissals += 1 })
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            presenter.presentedViewController === page && page.viewIfLoaded?.window != nil
        })
        let back = try #require(firstSubview(withAccessibilityIdentifier: "fullscreen-audio.back", in: page.view) as? UIControl)
        back.sendActions(for: .primaryActionTriggered)

        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            presenter.presentedViewController == nil && dismissals == 1
        }, "Back did not dismiss the modal and report it once")
    }

    /// Back, the back swipe, and playback ending can all ask to leave while the
    /// page animates out; the page asks its host once.
    @Test func nowPlayingPageLeavesOnlyOnce() async throws {
        let player = AudioPlayerService()
        player._setPlaybackStateForTesting(playing: "audio-1", loading: nil)
        var leaves = 0
        let page = InAppNowPlayingPlayerViewController(audioPlayer: player, onLeave: { leaves += 1 })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        window.rootViewController = page
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        page.view.layoutIfNeeded()
        let back = try #require(firstSubview(withAccessibilityIdentifier: "fullscreen-audio.back", in: page.view) as? UIControl)

        back.sendActions(for: .primaryActionTriggered)
        back.sendActions(for: .primaryActionTriggered)
        player._setPlaybackStateForTesting(playing: nil, loading: nil)

        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) {
            page.updatePropertiesIfNeeded()
            return leaves == 1
        })
    }

    @Test func nowPlayingBackButtonLeaves() throws {
        let player = AudioPlayerService()
        player._setPlaybackStateForTesting(playing: "audio-1", loading: nil)
        var leaves = 0
        let page = InAppNowPlayingPlayerViewController(audioPlayer: player, onLeave: { leaves += 1 })
        page.loadViewIfNeeded()
        let back = try #require(firstSubview(withAccessibilityIdentifier: "fullscreen-audio.back", in: page.view) as? UIControl)

        back.sendActions(for: .primaryActionTriggered)
        #expect(leaves == 1)
    }

    /// The listening row sits near the bottom, so its menus open upward, and
    /// UIKit's `.automatic` order would list chapter 1 last. Every listening
    /// menu is an ordered list and keeps its built order.
    @Test func listeningMenusKeepTheirOrderWhenOpeningUpward() async throws {
        // 22 s of silence with chapter markers "Part 1"…"Part 11", two seconds each.
        let player = AudioPlayerService()
        player.toggleFilePlayback(fileURL: try TestFixtures.url("eleven-chapters.m4a"), itemID: "audio-1")
        defer { player.stop() }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { player.chapters.count == 11 })
        player.seek(to: 5)
        let page = InAppNowPlayingPlayerViewController(audioPlayer: player)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        window.rootViewController = page
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        page.view.layoutIfNeeded()
        let transport = try #require(firstSubview(ofType: AudioPlaybackTransportView.self, in: page.view))
        transport.updatePropertiesIfNeeded()
        transport.layoutIfNeeded()

        let chaptersButton = try #require(
            firstSubview(withAccessibilityIdentifier: "audioLyrics.chapters", in: page.view) as? UIButton
        )
        #expect(!chaptersButton.isHidden)
        #expect(chaptersButton.convert(chaptersButton.bounds, to: window).midY > window.bounds.midY)
        for identifier in ["audioLyrics.speed", "audioLyrics.chapters", "audioLyrics.sleepTimer"] {
            let button = try #require(firstSubview(withAccessibilityIdentifier: identifier, in: page.view) as? UIButton)
            #expect(button.preferredMenuElementOrder == .fixed, "\(identifier) menu reverses when it opens upward")
        }

        let rows = transport.chapterMenuElements(player).compactMap { $0 as? UIAction }
        #expect(rows.map(\.title) == (1...11).map { "Part \($0)" })
        #expect(rows.map(\.state) == (0..<11).map { $0 == 2 ? .on : .off })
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

@MainActor
private struct NestedAudioStripFixture {
    let root: UIView
    let contentView: UIView
    let stripFrame: CGRect
}

@MainActor
private func nestedAudioStripFixture(
    itemID: String,
    rootHeight: CGFloat = 400,
    stripFrame: CGRect
) -> NestedAudioStripFixture {
    let root = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: rootHeight))
    let cell = UICollectionViewCell(frame: stripFrame)
    cell.contentView.frame = cell.bounds
    let wrapper = UIView(frame: cell.contentView.bounds)
    let strip = NativeAudioPlayerStripView(frame: wrapper.bounds)
    strip.apply(
        itemID: itemID,
        durationSeconds: 4,
        audioPlayer: nil,
        isUnavailable: false,
        onPlay: {},
        onExpand: {}
    )
    wrapper.addSubview(strip)
    cell.contentView.addSubview(wrapper)
    root.addSubview(cell)
    return NestedAudioStripFixture(
        root: root,
        contentView: cell.contentView,
        stripFrame: stripFrame
    )
}

/// The cast strip above an audio script's transcript: each speaker's chip is
/// measured to its label, and the current speaker's label goes bold.
@Suite("Audio cast strip")
@MainActor
struct AudioCastStripLayoutTests {
    /// A chip's own horizontal padding: 10 either side, the 8pt dot and 6pt spacing.
    private static let chipPadding: CGFloat = 34

    /// Turning a speaker bold widens their label. The chip's frame is measured in
    /// the strip's layout pass, so that pass has to run again for the chip to
    /// grow; before, the name stayed in its regular-width capsule and was cut
    /// short ("Te…") until something else laid the strip out.
    @Test func theSpeakingChipLaysOutForItsBoldNameAtOnce() throws {
        let strip = AudioCastStripView(style: AudioPlayerChromeStyle())
        strip.setCast([
            (name: "Narrator", color: .systemGray),
            (name: "MAXIMILIAN", color: .systemTeal),
            (name: "Caleb", color: .systemOrange),
        ])
        strip.frame = CGRect(x: 0, y: 0, width: 360, height: 60)
        strip.layoutIfNeeded()

        let chip = try #require(
            timelineAllViews(in: strip).first { $0.accessibilityLabel == "MAXIMILIAN" },
            "The cast strip builds one chip per speaker"
        )
        let regularWidth = chip.frame.width

        strip.setSpeaking("MAXIMILIAN")
        // Only a layout pass that UIKit was asked for runs; without
        // `setNeedsLayout` the strip keeps the frames it measured at the
        // regular weight.
        strip.layoutIfNeeded()

        let bold = UIFont.scaled(.footnote, .semibold)
        let boldLabel = ("MAXIMILIAN" as NSString).size(withAttributes: [.font: bold]).width
        #expect(chip.frame.width > regularWidth, "The bold chip is wider than the regular one")
        #expect(
            chip.frame.width + 0.5 >= boldLabel + Self.chipPadding,
            "The bold name fits in its capsule: chip \(chip.frame.width), name \(boldLabel)"
        )
    }
}
