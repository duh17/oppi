import AVFoundation
import MediaPlayer
import Testing
import DictationAudio
import DictationCore
@testable import Oppi

@Suite("AudioPlayerServiceLifecycle")
@MainActor
struct AudioPlayerServiceLifecycleTests {
    @Test func audioPlayerOnlyDeactivatesPlaybackOwnedSession() {
        #expect(AudioPlayerService.ownsPlaybackAudioSession(category: .playback))
        #expect(!AudioPlayerService.ownsPlaybackAudioSession(category: .record))
        #expect(!AudioPlayerService.ownsPlaybackAudioSession(category: .playAndRecord))
    }

    @Test func audioPlayerKeepsCurrentPlaybackButSuppressesNewAutoplayDuringCapture() {
        let restoreReplyMode = Self.allowReplyAutoplay()
        let player = AudioPlayerService()
        player._startPCMStreamForTesting(id: "voice-current")
        #expect(player.isPlaybackActiveForCapture)

        player.beginCaptureInterruption()
        #expect(player.playingItemID == "audio-stream-voice-current")
        #expect(player.hasActivePlayback)
        Self.offerLiveReply(player, id: "voice-late")
        #expect(player.playingItemID == "audio-stream-voice-current", "A late reply must not replace playback during capture")

        let audioSession = AVAudioSession.sharedInstance()
        let previousCategory = audioSession.category
        let previousMode = audioSession.mode
        let previousOptions = audioSession.categoryOptions
        defer {
            player.stop()
            try? audioSession.setCategory(previousCategory, mode: previousMode, options: previousOptions)
            restoreReplyMode()
        }
        try? audioSession.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers])

        player.endCaptureInterruption()
        #expect(player.playingItemID == "audio-stream-voice-current")
        #expect(audioSession.category == .playback)
        #expect(Self.startsNewPlayback(player))
    }

    @Test func pausedPlaybackItemDoesNotReassertExclusiveSessionAfterCapture() {
        let player = AudioPlayerService()
        player._setPlaybackStateForTesting(playing: "voice-paused", loading: nil)
        player._setPausedForTesting(true)
        #expect(player.hasActivePlayback)
        #expect(!player.isPlaybackActiveForCapture)

        let audioSession = AVAudioSession.sharedInstance()
        let previousCategory = audioSession.category
        let previousMode = audioSession.mode
        let previousOptions = audioSession.categoryOptions
        defer {
            player.stop()
            try? audioSession.setCategory(previousCategory, mode: previousMode, options: previousOptions)
        }
        try? audioSession.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers])

        player.beginCaptureInterruption()
        player.endCaptureInterruption()

        #expect(audioSession.category == .playAndRecord)
    }

    @Test(arguments: ["data", "file", "pcm"], [false, true])
    func pausedPlaybackResumeReclaimsRoutingOnlyAfterCaptureRelease(path: String, captureReleased: Bool) throws {
        let player = AudioPlayerService()
        let audioSession = AVAudioSession.sharedInstance()
        let previousCategory = audioSession.category
        let previousMode = audioSession.mode
        let previousOptions = audioSession.categoryOptions
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("resume-\(UUID()).wav")
        defer {
            player.stop()
            try? audioSession.setCategory(previousCategory, mode: previousMode, options: previousOptions)
            try? FileManager.default.removeItem(at: fileURL)
        }
        switch path {
        case "data":
            player.toggleDataPlayback(data: Self.makeSilentWAV(frames: 240_000), itemID: "retained-data")
        case "file":
            try Self.makeSilentWAV(frames: 240_000).write(to: fileURL)
            player.toggleFilePlayback(fileURL: fileURL, itemID: "retained-file")
        default:
            player._startPCMStreamForTesting(id: "retained-pcm")
        }
        let retainedItem = try #require(player.playingItemID)
        player.pause()
        #expect(player.isPaused)
        player.beginCaptureInterruption()
        let captureOptions: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .mixWithOthers, .duckOthers]
        // What capture leaves behind is the category and its options, which is all that is read below;
        // activating a play-and-record session as well costs 0.6 s of real audio hardware per case.
        try audioSession.setCategory(.playAndRecord, mode: .default, options: captureOptions)
        if captureReleased {
            player.endCaptureInterruption()
            // Mirrors the manager releasing an inactive/paused playback owner.
            try audioSession.setActive(false, options: .notifyOthersOnDeactivation)
        }
        #expect(audioSession.category == .playAndRecord, "Paused release must not restore playback prematurely")

        player.resume()

        #expect(player.playingItemID == retainedItem)
        #expect(!player.isPaused)
        #expect(audioSession.category == (captureReleased ? .playback : .playAndRecord))
        #expect(audioSession.categoryOptions == (captureReleased ? [] : captureOptions))
        if !captureReleased { player.endCaptureInterruption() }
    }

    @Test(arguments: ["data", "file", "pcm", "rebuilt pcm"])
    func hostedTestRunPlaysAtZeroOutputGain(path: String) throws {
        #expect(TestLaunchContract.silencesAudioOutput)
        let player = AudioPlayerService()
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("silent-\(UUID()).wav")
        defer {
            player.stop()
            try? FileManager.default.removeItem(at: fileURL)
        }
        switch path {
        case "data":
            player.toggleDataPlayback(data: Self.makeSilentWAV(), itemID: "silent-data")
        case "file":
            try Self.makeSilentWAV().write(to: fileURL)
            player.toggleFilePlayback(fileURL: fileURL, itemID: "silent-file")
        case "pcm":
            player._startPCMStreamForTesting(id: "silent-pcm")
        default:
            player._startPCMStreamForTesting(id: "silent-pcm")
            player._rebuildPCMStreamForTesting()
        }
        #expect(player._outputGainForTesting == 0)
    }

    @Test func currentPCMStreamIsNotSuppressedWhenCaptureBegins() {
        #expect(!AudioPlayerService.shouldSuppressAudioStreamDuringCapture(
            captureActive: true,
            incomingStreamID: "stream-current",
            activeStreamID: "stream-current"
        ))
        #expect(AudioPlayerService.shouldSuppressAudioStreamDuringCapture(
            captureActive: true,
            incomingStreamID: "stream-late",
            activeStreamID: "stream-current"
        ))
        #expect(!AudioPlayerService.shouldSuppressAudioStreamDuringCapture(
            captureActive: false,
            incomingStreamID: "stream-late",
            activeStreamID: "stream-current"
        ))
    }

    @Test func pcmPlaybackRebuildKeepsStreamIdentityAfterConfigurationChange() {
        let player = AudioPlayerService()
        player._startPCMStreamForTesting(id: "stream-recover")
        defer { player.stop() }
        let initialGeneration = player._streamEngineGenerationForTesting

        player._rebuildPCMStreamForTesting()

        #expect(player._streamEngineGenerationForTesting > initialGeneration)
        #expect(player.playingItemID == "audio-stream-stream-recover")
        #expect(player.hasActivePlayback)
    }

    @Test func pcmConfigurationCompletionCannotDiscardUnplayedPendingBuffer() {
        let player = AudioPlayerService()
        player._startPCMStreamForTesting(id: "stream-recover-pending")
        defer { player.stop() }
        let generation = player._streamEngineGenerationForTesting
        let token = player._appendUnscheduledPCMBufferForTesting()

        player._beginPCMConfigurationChangeForTesting(generation: generation)
        player._completePCMBufferForTesting(
            token: token,
            streamID: "stream-recover-pending",
            generation: generation
        )
        #expect(player._pendingPCMBufferCountForTesting == 1)

        player._finishPCMConfigurationChangeForTesting(
            generation: generation,
            engineIsRunning: false
        )
        #expect(player._pendingPCMBufferCountForTesting == 1)
        #expect(player.playingItemID == "audio-stream-stream-recover-pending")
    }

    @Test func pcmCompletionBeforeConfigurationNotificationRetainsRealPendingAudio() throws {
        let player = AudioPlayerService()
        player._startPCMStreamForTesting(id: "completion-first")
        defer { player.stop() }
        player.pause()
        let generation = player._streamEngineGenerationForTesting
        let samples = Data([0x00, 0x40, 0x00, 0xC0])
        let token = try #require(player._schedulePCMForTesting(samples))

        player._completePCMBufferForTesting(
            token: token, streamID: "completion-first", generation: generation,
            engineIsRunning: false
        )
        #expect(player._pendingPCMBufferCountForTesting == 1)
        // Once invalidated, neither a later completion nor a running snapshot can
        // rehabilitate this generation's stop-driven callbacks.
        player._completePCMBufferForTesting(
            token: token, streamID: "completion-first", generation: generation
        )
        player._beginPCMConfigurationChangeForTesting(generation: generation)
        player._finishPCMConfigurationChangeForTesting(generation: generation, engineIsRunning: true)
        #expect(player._pendingPCMSamplesForTesting == [[0.5, -0.5]])
        #expect(player._streamEngineGenerationForTesting > generation)

        // Late callbacks from the replaced graph cannot consume the rescheduled copy.
        player._completePCMBufferForTesting(
            token: token, streamID: "completion-first", generation: generation
        )
        #expect(player._pendingPCMBufferCountForTesting == 1)
    }

    @Test func pcmArrivingOnStoppedGraphIsRetainedForRecovery() throws {
        let player = AudioPlayerService()
        player._startPCMStreamForTesting(id: "chunk-before-notification")
        defer { player.stop() }
        player.pause()
        let generation = player._streamEngineGenerationForTesting
        player._stopPCMEngineForTesting()
        _ = try #require(player._schedulePCMForTesting(Data([0x00, 0x40])))
        #expect(player._pendingPCMSamplesForTesting == [[0.5]])
        player._finishPCMConfigurationChangeForTesting(generation: generation, engineIsRunning: false)
        #expect(player._streamEngineGenerationForTesting > generation)
        #expect(player._pendingPCMSamplesForTesting == [[0.5]])
    }

    @Test func pcmConsumedCallbackCannotRetireAudioBeforePlayback() throws {
        let player = AudioPlayerService()
        player._startPCMStreamForTesting(id: "consumed-not-played")
        defer { player.stop() }
        player.pause()
        let token = try #require(player._schedulePCMForTesting(Data([0x00, 0x40])))
        let generation = player._streamEngineGenerationForTesting
        player._completePCMBufferForTesting(
            token: token, streamID: "consumed-not-played", generation: generation,
            callbackType: .dataConsumed
        )
        #expect(player._pendingPCMSamplesForTesting == [[0.5]])
        player._completePCMBufferForTesting(
            token: token, streamID: "consumed-not-played", generation: generation,
            callbackType: .dataPlayedBack
        )
        #expect(player._pendingPCMBufferCountForTesting == 0)
    }

    @Test func audioPlayerUsesSessionReplyModeOverrideForAutoplay() {
        let player = AudioPlayerService()
        let sessionId = "session-voice-override"
        let restoreReplyMode = Self.allowReplyAutoplay()
        let previousSessionReplyMode = AppPreferences.Voice.sessionReplyMode(for: sessionId)
        defer {
            player.stop()
            restoreReplyMode()
            AppPreferences.Voice.setSessionReplyMode(previousSessionReplyMode, for: sessionId)
        }
        AppPreferences.Voice.setSessionReplyMode(.manual, for: sessionId)

        Self.offerLiveReply(player, id: "voice-session-manual", playbackBehavior: .tapToPlay, sessionId: sessionId)
        Self.offerLiveReply(player, id: "voice-session-direct", playbackBehavior: .playNow, sessionId: sessionId)
        #expect(!player.hasActivePlayback)

        Self.offerLiveReply(player, id: "voice-other-session", playbackBehavior: .playNow, sessionId: "session-without-override")
        #expect(player.playingItemID == "audio-stream-voice-other-session")
    }

    @Test func audioPlayerAgentDecidesModeOnlyAutoplaysPlayNowReplies() {
        let player = AudioPlayerService()
        let restoreReplyMode = Self.allowReplyAutoplay()
        defer {
            player.stop()
            restoreReplyMode()
        }

        Self.offerLiveReply(player, id: "voice-agent-manual", playbackBehavior: .tapToPlay)
        Self.offerLiveReply(player, id: "voice-agent-default", playbackBehavior: nil)
        #expect(!player.hasActivePlayback)

        Self.offerLiveReply(player, id: "voice-agent-direct", playbackBehavior: .playNow)
        #expect(player.playingItemID == "audio-stream-voice-agent-direct")
    }

    @Test func audioPlayerNowPlayingInfoDoesNotInstallArtwork() {
        let player = AudioPlayerService()
        player.setSessionContext(
            makeTestSession(
                id: "session-artwork-crash",
                name: "Artwork crash guard",
                model: "openai/o4-mini"
            )
        )
        player.toggleDataPlayback(data: Self.makeSilentWAV(), itemID: "voice-artwork-guard")
        defer { player.stop() }

        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        #expect(info?[MPMediaItemPropertyTitle] as? String == "Voice reply")
        #expect(info?[MPMediaItemPropertyArtwork] == nil)
    }

    @Test func audioPlayerStopsProgressTimerWhenDataPlaybackFinishes() {
        let player = AudioPlayerService()
        player.toggleDataPlayback(data: Self.makeSilentWAV(), itemID: "voice-finish-timer")
        defer { player.stop() }

        #expect(player._isProgressTimerRunningForTesting)
        player._finishDataPlaybackForTesting()
        #expect(!player._isProgressTimerRunningForTesting)
        #expect(player.playingItemID == nil)
    }

    /// Inline voice audio is local: the controls go from Play straight to
    /// playing, never through a loading spinner.
    @Test func inlineVoiceClipPlaysWithoutALoadingState() async {
        let player = AudioPlayerService()
        let states = StateLog()
        let observer = NotificationCenter.default.addObserver(
            forName: AudioPlayerService.stateDidChangeNotification,
            object: player,
            queue: nil
        ) { _ in
            MainActor.assumeIsolated { states.loadingIDs.append(player.loadingItemID) }
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            player.stop()
        }

        player.toggleVoiceClip(.base64(Self.makeSilentWAV(frames: 240_000).base64EncodedString()), itemID: "inline")

        #expect(await waitForMainActorCondition { player.playingItemID == "inline" })
        #expect(player.isPlaybackActiveForCapture)
        #expect(!states.loadingIDs.contains("inline"))
    }

    /// An attachment shows as loading while it resolves. A second tap cancels it
    /// for good, so the resolve finishing later never starts it; a failed resolve
    /// reports the audio unavailable.
    @Test(arguments: ["second tap", "resolve fails"])
    func voiceClipAttachmentLoadsUntilResolved(outcome: String) async throws {
        let player = AudioPlayerService()
        let gate = ResolveGate()
        let states = StateLog()
        defer { player.stop() }

        player.toggleVoiceClip(
            .attachment(id: "att-voice", resolve: { attachmentId, mimeType, sourceFileExtension in
                #expect(attachmentId == "att-voice" && mimeType == "audio/wav" && sourceFileExtension == "wav")
                return try await gate.wait()
            }),
            itemID: "voice",
            onUnavailable: { states.unavailableCount += 1 }
        )
        #expect(player.loadingItemID == "voice")
        try #require(await waitForMainActorCondition { gate.isWaiting }, "The attachment must be resolving")

        if outcome == "second tap" {
            player.toggleVoiceClip(.attachment(id: "att-voice", resolve: { _, _, _ in try await gate.wait() }), itemID: "voice")
            #expect(player.loadingItemID == nil)
            gate.open(.success(Self.unreachableMediaSource))
            #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) {
                player.loadingItemID == nil && player.playingItemID == nil
            })
            #expect(states.unavailableCount == 0)
        } else {
            gate.open(.failure(URLError(.cannotConnectToHost)))
            #expect(await waitForMainActorCondition { player.loadingItemID == nil })
            #expect(states.unavailableCount == 1)
            #expect(player.playbackFailure == nil)
        }
    }

    @Test func audioPlayerNowPlayingPresentationUsesSessionTitleAndModel() {
        let player = AudioPlayerService()
        player.setSessionContext(
            makeTestSession(
                id: "session-12345678",
                name: "Fix playback bar",
                model: "openai/o4-mini"
            )
        )
        player._setPlaybackStateForTesting(playing: "voice-1", loading: nil)

        let presentation = player.nowPlayingPresentation
        #expect(presentation?.sessionID == "session-12345678")
        #expect(presentation?.title == "Voice reply")
        #expect(presentation?.subtitle == "o4-mini")
        #expect(presentation?.provider == "openai")
    }

    @Test func audioPlayerNowPlayingPresentationFallsBackToSessionPrefixWithoutModel() {
        let player = AudioPlayerService()
        player.setSessionContext(
            makeTestSession(
                id: "abc12345-rest-of-session",
                name: nil,
                model: nil,
                firstMessage: nil
            )
        )
        player._setPlaybackStateForTesting(playing: "voice-2", loading: nil)

        let presentation = player.nowPlayingPresentation
        #expect(presentation?.title == "Voice reply")
        #expect(presentation?.subtitle == "Session abc12345")
        #expect(presentation?.provider == nil)
    }

    @Test func audioPlayerNowPlayingPresentationStaysBoundToOriginalSessionDuringPlayback() {
        let player = AudioPlayerService()
        player.setSessionContext(
            makeTestSession(
                id: "session-a",
                name: "Session A",
                model: "openai/o4-mini"
            )
        )
        player._setPlaybackStateForTesting(playing: "voice-3", loading: nil)

        player.setSessionContext(
            makeTestSession(
                id: "session-b",
                name: "Session B",
                model: "anthropic/claude-sonnet-4"
            )
        )

        let presentation = player.nowPlayingPresentation
        #expect(presentation?.sessionID == "session-a")
        #expect(presentation?.title == "Voice reply")
        #expect(presentation?.subtitle == "o4-mini")
        #expect(presentation?.provider == "openai")
    }

    @Test func validMicrophoneFormatPassesAudioEngineValidation() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))

        try DictationMicrophone.validateInputFormat(format)
    }

    @Test(arguments: ["data", "file", "pcm"], [(false, false), (false, true), (true, false), (true, true)])
    func otherServersPlaybackSurvivesCaptureWithoutStealingItsRoute(
        path: String, paused: (atStart: Bool, atRelease: Bool)
    ) async throws {
        let playerA = AudioPlayerService()
        let playerB = AudioPlayerService()
        let audioSession = AVAudioSession.sharedInstance()
        let previousCategory = audioSession.category
        let previousMode = audioSession.mode
        let previousOptions = audioSession.categoryOptions
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("other-server-\(UUID()).wav")
        let restoreReplyMode = Self.allowReplyAutoplay()
        defer {
            playerA.stop()
            playerB.stop()
            try? audioSession.setCategory(previousCategory, mode: previousMode, options: previousOptions)
            try? FileManager.default.removeItem(at: fileURL)
            restoreReplyMode()
        }
        switch path {
        case "data":
            playerA.toggleDataPlayback(data: Self.makeSilentWAV(frames: 240_000), itemID: "server-a-data")
        case "file":
            try Self.makeSilentWAV(frames: 240_000).write(to: fileURL)
            playerA.toggleFilePlayback(fileURL: fileURL, itemID: "server-a-file")
        default:
            playerA._startPCMStreamForTesting(id: "server-a-pcm")
        }
        let retainedItem = try #require(playerA.playingItemID)
        #expect(playerA.isPlaybackActiveForCapture)
        #expect(!playerB.hasActivePlayback)
        if paused.atStart { playerA.pause() }

        let access = MockVoiceInputSystemAccess()
        let captureOptions = VoiceInputAudioRoutePlanner.plan(availableInputs: [], preserveA2DPOutput: true).options
        // Capture's activation leaves its category and options, the only thing read below; activating the
        // play-and-record session too costs 0.55 s of real audio hardware per case.
        access.onActivateAudioSession = {
            try? audioSession.setCategory(.playAndRecord, mode: .default, options: captureOptions)
        }
        let session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleModernSpeech, engine: .modernSpeech)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]), systemAccess: access
        )
        manager.setEngineSelection(.init(mode: .onDevice))
        // Quick Session targets server B while server A still owns playback.
        manager.setPlaybackInterrupter(playerB)
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")

        #expect(access.lastInAppPlaybackActive == !paused.atStart)
        #expect(VoiceInputSystemAccess.shouldPreserveA2DPOutput(
            hasA2DPOutput: true, externalAudioPlaying: false,
            inAppPlaybackActive: access.lastInAppPlaybackActive
        ) == !paused.atStart)
        Self.offerLiveReply(playerA, id: "late-a")
        #expect(playerA.playingItemID == retainedItem)
        #expect(!Self.startsNewPlayback(playerB))
        // An unowned release must not remove B's capture protection.
        playerA.endCaptureInterruption()
        playerA.pause()
        playerA.resume()
        #expect(!playerA.isPaused)
        #expect(audioSession.category == .playAndRecord)
        #expect(audioSession.categoryOptions == captureOptions)
        if paused.atRelease { playerA.pause() }
        // Rebinding cannot strand the original selected player's suppression.
        manager.setPlaybackInterrupter(playerA)

        await manager.cancelRecording()

        #expect(playerA.playingItemID == retainedItem)
        #expect(!playerB.hasActivePlayback)
        #expect(audioSession.category == (paused.atRelease ? .playAndRecord : .playback))
        // Paused media cannot block notifyOthersOnDeactivation / external resume.
        #expect(access.deactivateAudioSessionCallCount == (paused.atRelease ? 1 : 0))
        if paused.atRelease {
            playerA.resume()
            #expect(audioSession.category == .playback)
            #expect(audioSession.categoryOptions.isEmpty)
        }
        // Released for every server, not only the one capture was bound to last.
        #expect(Self.startsNewPlayback(playerB))
        #expect(Self.startsNewPlayback(playerA))
    }

    @Test func captureWithoutSelectedPlayerProtectsNewPlayersAndDoesNotRetainDepartedServers() async throws {
        let audioSession = AVAudioSession.sharedInstance()
        let previousCategory = audioSession.category
        let previousMode = audioSession.mode
        let previousOptions = audioSession.categoryOptions
        var playerA: AudioPlayerService? = AudioPlayerService()
        weak var departedPlayerA = playerA
        defer {
            playerA?.stop()
            try? audioSession.setCategory(previousCategory, mode: previousMode, options: previousOptions)
        }
        playerA?.toggleDataPlayback(data: Self.makeSilentWAV(frames: 240_000), itemID: "departing-server")
        #expect(playerA?.isPlaybackActiveForCapture == true)

        let access = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleModernSpeech, engine: .modernSpeech)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]), systemAccess: access
        )
        manager.setEngineSelection(.init(mode: .onDevice))
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
        #expect(access.lastInAppPlaybackActive)
        let captureOptions: AVAudioSession.CategoryOptions = [.mixWithOthers, .duckOthers]
        try audioSession.setCategory(.playAndRecord, mode: .default, options: captureOptions)

        var playerB: AudioPlayerService? = AudioPlayerService()
        weak var departedPlayerB = playerB
        playerB?.toggleDataPlayback(data: Self.makeSilentWAV(), itemID: "blocked-start")
        #expect(playerB?.hasActivePlayback == false)
        manager.setPlaybackInterrupter(playerB)
        playerB = nil
        #expect(departedPlayerB == nil)
        // Stop the real progress timer via ordinary pause before dropping the
        // server. The process playback pointer must not keep its player alive.
        playerA?.pause()
        playerA = nil
        #expect(departedPlayerA == nil)

        let survivingPlayer = AudioPlayerService()
        #expect(!Self.startsNewPlayback(survivingPlayer))
        #expect(audioSession.category == .playAndRecord)
        await manager.cancelRecording()
        #expect(access.deactivateAudioSessionCallCount == 1)
        #expect(audioSession.category == .playAndRecord)
        #expect(Self.startsNewPlayback(survivingPlayer))
    }

    @Test func captureClaimsAreIdentityScopedAndWeak() {
        let playerA = AudioPlayerService()
        let playerB = AudioPlayerService()
        playerA.beginCaptureInterruption()
        playerB.beginCaptureInterruption()
        playerA.endCaptureInterruption()
        playerA.endCaptureInterruption()
        #expect(!Self.startsNewPlayback(playerA))
        playerB.endCaptureInterruption()
        #expect(Self.startsNewPlayback(playerA))

        var departedPlayer: AudioPlayerService? = AudioPlayerService()
        weak var weakPlayer = departedPlayer
        departedPlayer?.beginCaptureInterruption()
        #expect(!Self.startsNewPlayback(playerA))
        departedPlayer = nil
        #expect(weakPlayer == nil)
        #expect(Self.startsNewPlayback(playerA))
    }

    /// Voice replies set to autoplay, so a reply that stays silent proves a capture or
    /// an override held it, not the setting. Returns the restore.
    private static func allowReplyAutoplay() -> () -> Void {
        let previous = AppPreferences.Voice.replyMode
        AppPreferences.Voice.setReplyMode(.autoplay)
        return { AppPreferences.Voice.setReplyMode(previous) }
    }

    /// The first event of a live voice reply, as the server streams it.
    private static func offerLiveReply(
        _ player: AudioPlayerService,
        id: String,
        playbackBehavior: AudioPlaybackBehavior? = .playNow,
        sessionId: String? = nil
    ) {
        player.handleAudioStream(
            AudioStreamMessage(
                id: id, event: .metadata, mimeType: "audio/pcm; codecs=s16le", sampleRate: 24_000,
                channels: 1, chunkIndex: nil, audioBase64: nil, text: nil, durationSeconds: nil,
                playbackBehavior: playbackBehavior
            ),
            sessionId: sessionId
        )
    }

    /// Whether `player` may start new audio now; a capture claim refuses it. Stops
    /// what it started, and anything `player` was playing.
    private static func startsNewPlayback(_ player: AudioPlayerService) -> Bool {
        player.toggleDataPlayback(data: makeSilentWAV(), itemID: "start-probe")
        defer { player.stop() }
        return player.playingItemID == "start-probe"
    }

    @MainActor private final class StateLog {
        var loadingIDs: [String?] = []
        var unavailableCount = 0
    }

    /// Holds an attachment's resolve until the test decides how it ends.
    @MainActor private final class ResolveGate {
        private var continuation: CheckedContinuation<AuthenticatedMediaSource, Error>?
        var isWaiting: Bool { continuation != nil }

        func wait() async throws -> AuthenticatedMediaSource {
            try await withCheckedThrowingContinuation { continuation = $0 }
        }

        func open(_ result: Result<AuthenticatedMediaSource, Error>) {
            continuation?.resume(with: result)
            continuation = nil
        }
    }

    private static var unreachableMediaSource: AuthenticatedMediaSource {
        AuthenticatedMediaSource(
            url: URL(fileURLWithPath: "/nonexistent/voice.wav"),
            authorizationHeaderValue: "Bearer test",
            tlsCertFingerprint: nil,
            contentTypeHint: "audio/wav",
            sourceFileExtension: "wav"
        )
    }

    private static func makeSilentWAV(sampleRate: Int = 24_000, frames: Int = 2_400) -> Data {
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
}
