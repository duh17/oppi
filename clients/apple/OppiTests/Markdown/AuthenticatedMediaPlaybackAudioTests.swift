import AVFoundation
import Foundation
import Testing
@testable import Oppi

@Suite("Authenticated media playback audio route and mute", .serialized)
@MainActor
struct AuthenticatedMediaPlaybackAudioTests {
    @Test("playback audio session replaces leftover dictation HFP instead of mixing with it")
    func playbackCategoryReplacesDictationRoute() throws {
        #expect(MediaPlaybackAudioSession.category == .playback)
        #expect(MediaPlaybackAudioSession.mode == .default)
        #expect(!MediaPlaybackAudioSession.options.contains(.allowBluetoothHFP))
        #expect(MediaPlaybackAudioSession.needsPlaybackCategory(.playAndRecord))
        #expect(MediaPlaybackAudioSession.needsPlaybackCategory(.record))
        #expect(!MediaPlaybackAudioSession.needsPlaybackCategory(.playback))

        var assignedCategory: AVAudioSession.Category?
        var assignedMode: AVAudioSession.Mode?
        var assignedAllowsHFP = false
        try MediaPlaybackAudioSession.prepare(currentCategory: .playAndRecord) { category, mode, options in
            assignedCategory = category
            assignedMode = mode
            assignedAllowsHFP = options.contains(.allowBluetoothHFP)
        }
        #expect(assignedCategory == .playback)
        #expect(assignedMode == .default)
        #expect(!assignedAllowsHFP)

        var didReplacePlayback = false
        try MediaPlaybackAudioSession.prepare(currentCategory: .playback) { _, _, _ in
            didReplacePlayback = true
        }
        #expect(!didReplacePlayback)
    }

    @Test("mounting an authenticated player does not acquire the audio session")
    func mountingDoesNotReplaceCaptureCategory() throws {
        let audio = AVAudioSession.sharedInstance()
        let previousCategory = audio.category
        let previousMode = audio.mode
        let previousOptions = audio.categoryOptions
        defer { try? audio.setCategory(previousCategory, mode: previousMode, options: previousOptions) }
        try audio.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP])
        let session = AuthenticatedMediaPlaybackSession(source: dummyMediaSource())
        defer { session.teardown() }
        #expect(audio.category == .playAndRecord)
        #expect(audio.categoryOptions.contains(.allowBluetoothHFP))
    }

    @Test("playback admission keeps the mixed capture route while dictation is active")
    func playbackPreparationRespectsCaptureOwner() throws {
        let manager = VoiceInputManager.shared
        let previousState = manager.state
        let audio = AVAudioSession.sharedInstance()
        let previousCategory = audio.category
        let previousMode = audio.mode
        let previousOptions = audio.categoryOptions
        defer {
            manager._testState = previousState
            try? audio.setCategory(previousCategory, mode: previousMode, options: previousOptions)
        }
        for state: VoiceInputManager.State in [.preparingModel, .recording, .processing] {
            manager._testState = state
            try audio.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .duckOthers])
            #expect(MediaPlaybackAudioSession.prepareSharedSession())
            #expect(audio.category == .playAndRecord)
        }
        manager._testState = .idle
        #expect(MediaPlaybackAudioSession.prepareSharedSession())
        #expect(audio.category == .playback)
    }

    @Test("capture acquisition keeps authenticated media active on the mixed route")
    func captureKeepsAuthenticatedMediaPlaying() throws {
        let manager = VoiceInputManager.shared
        let previousState = manager.state
        let audio = AVAudioSession.sharedInstance()
        let previousCategory = audio.category
        let previousMode = audio.mode
        let previousOptions = audio.categoryOptions
        let session = AuthenticatedMediaPlaybackSession(source: dummyMediaSource())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("capture-media-\(UUID()).wav")
        defer {
            session.teardown()
            manager._testState = previousState
            try? audio.setCategory(previousCategory, mode: previousMode, options: previousOptions)
            try? FileManager.default.removeItem(at: url)
        }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160_000))
        buffer.frameLength = buffer.frameCapacity
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }

        // Stay synchronous on @MainActor while holding shared audio-session and
        // VoiceInputManager state so sibling suites cannot interleave and nothing
        // depends on simulator audio hardware rendering.
        manager._testState = .idle
        try audio.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP])
        let player = session.player
        player.actionAtItemEnd = .none
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        player.play()
        #expect(player.rate > 0, "Fixture must accept playback before capture begins")
        #expect(audio.category == .playback)
        #expect(audio.categoryOptions.isEmpty)

        manager._testState = .preparingModel
        let captureOptions: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .mixWithOthers, .duckOthers]
        try audio.setCategory(.playAndRecord, mode: .default, options: captureOptions)
        #expect(player.rate > 0, "Starting capture must not pause Oppi authenticated media")
        #expect(audio.category == .playAndRecord)
        #expect(audio.categoryOptions == captureOptions)

        manager._testState = .recording
        player.pause()
        #expect(player.rate == 0)
        player.play()
        #expect(player.rate > 0, "Playback admission must stay allowed during mixed capture")
        #expect(audio.category == .playAndRecord, "Playback admission must not replace the capture route")
        #expect(audio.categoryOptions == captureOptions)

        #expect(manager._testRestoreCaptureReleaseObservers())
        #expect(audio.category == .playback, "Capture release must restore the surviving media route")
        #expect(audio.categoryOptions.isEmpty)
        #expect(player.rate > 0)
    }

    @Test("media playback active predicate tracks both commanded rate and timeControlStatus")
    func mediaPlaybackActivePredicate() {
        #expect(!AudioPlayerService.isMediaPlaybackActive(rate: 0, timeControlStatus: .paused))
        #expect(AudioPlayerService.isMediaPlaybackActive(rate: 0, timeControlStatus: .waitingToPlayAtSpecifiedRate))
        #expect(AudioPlayerService.isMediaPlaybackActive(rate: 0, timeControlStatus: .playing))
        #expect(AudioPlayerService.isMediaPlaybackActive(rate: 1, timeControlStatus: .paused))
    }

    @Test("muted output is silent and unmute restores the previous volume")
    func mutePolicyZerosVolumeAndRestoresPrevious() {
        let muted = MediaPlaybackMutePolicy.appliedVolume(
            isMuted: true,
            currentVolume: 0.8,
            lastUnmutedVolume: 1
        )
        #expect(muted.volume == 0)
        #expect(abs(muted.lastUnmutedVolume - 0.8) < 0.000_1)

        let unmuted = MediaPlaybackMutePolicy.appliedVolume(
            isMuted: false,
            currentVolume: 0,
            lastUnmutedVolume: 0.8
        )
        #expect(abs(unmuted.volume - 0.8) < 0.000_1)
        #expect(abs(unmuted.lastUnmutedVolume - 0.8) < 0.000_1)

        let alreadyRestored = MediaPlaybackMutePolicy.appliedVolume(
            isMuted: false,
            currentVolume: 0.4,
            lastUnmutedVolume: 0.8
        )
        #expect(abs(alreadyRestored.volume - 0.4) < 0.000_1)
    }

    @Test("muting the authenticated player also zeros volume so AirPods cannot keep playing")
    func mutedPlayerZerosVolume() async {
        let session = AuthenticatedMediaPlaybackSession(source: dummyMediaSource())
        defer { session.teardown() }
        let player = session.player
        #expect(!player.isMuted)
        #expect(player.volume > 0)

        player.isMuted = true
        let silenced = await waitForMainActorCondition(timeout: .seconds(1)) {
            player.isMuted && player.volume == 0
        }
        #expect(silenced, "muted player still has volume=\(player.volume)")

        player.isMuted = false
        let restored = await waitForMainActorCondition(timeout: .seconds(1)) {
            !player.isMuted && player.volume > 0
        }
        #expect(restored, "unmute left volume=\(player.volume)")
    }

    @Test("a hosted test run plays authenticated media at zero output gain")
    func hostedTestRunSilencesMediaOutput() async throws {
        #expect(TestLaunchContract.silencesAudioOutput)
        let body = try Data(contentsOf: try TestFixtures.url("eleven-chapters.m4a"))
        let server = try AuthenticatedRangeHTTPServer(
            body: body, token: "Bearer test", filename: "eleven-chapters.m4a", contentType: "audio/mp4"
        )
        defer { server.stop() }
        let session = AuthenticatedMediaPlaybackSession(source: AuthenticatedMediaSource(
            url: server.url,
            authorizationHeaderValue: "Bearer test",
            tlsCertFingerprint: nil,
            contentTypeHint: "audio/mp4",
            sourceFileExtension: "m4a"
        ))
        defer { session.teardown() }
        let item = try #require(session.player.currentItem)

        let silenced = await waitForMainActorCondition(timeout: .seconds(8)) {
            guard let parameters = item.audioMix?.inputParameters, !parameters.isEmpty else { return false }
            return parameters.allSatisfy { parameters in
                var start: Float = 1
                var end: Float = 1
                var range = CMTimeRange.zero
                return parameters.getVolumeRamp(for: .zero, startVolume: &start, endVolume: &end, timeRange: &range)
                    && start == 0 && end == 0
            }
        }
        #expect(silenced, "audio mix=\(String(describing: item.audioMix?.inputParameters))")
        #expect(session.player.volume > 0, "the app-managed volume stays as is")
    }
}

private func dummyMediaSource() -> AuthenticatedMediaSource {
    AuthenticatedMediaSource(
        url: URL(fileURLWithPath: "/tmp/oppi-muted-inline-video.mp4"),
        authorizationHeaderValue: "Bearer test",
        tlsCertFingerprint: nil,
        contentTypeHint: "video/mp4",
        sourceFileExtension: "mp4"
    )
}
