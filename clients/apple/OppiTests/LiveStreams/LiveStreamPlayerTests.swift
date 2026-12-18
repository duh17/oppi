import AVFoundation
import AVKit
import Foundation
import MediaPlayer
import os
import Testing
@testable import Oppi

/// One viewer's stream over scripted sockets: what it shows, and when it opens another socket.
/// A socket that drops reconnects; a stream the server ended, or refused, or this device cannot
/// decode, stays as it is until Retry; a paused stream stays connected and follows its resume;
/// a viewer off screen holds no socket. `.timeLimit` is a hang guard.
@Suite("LiveStreamPlayer", .serialized)
@MainActor
struct LiveStreamPlayerTests {
    private func makePlayer(
        _ sockets: ScriptedStreamSockets,
        startsMuted: Bool = false,
        reconnectDelay: @escaping (Int) -> Duration = { _ in .milliseconds(10) },
        now: @escaping () -> ContinuousClock.Instant = { .now },
        sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) -> LiveStreamPlayer {
        LiveStreamPlayer(
            name: "sim",
            surface: startsMuted ? "inline" : "viewer",
            startsMuted: startsMuted,
            open: {
                LiveStreamClient(
                    url: URL(string: "wss://127.0.0.1:7749/media/v1/streams/sim")!,
                    token: { "test-token" },
                    renewer: nil,
                    tlsCertFingerprint: nil,
                    tlsServerName: nil,
                    tunnelRoute: .direct,
                    pingInterval: .seconds(60),
                    webSocketFactory: sockets.makeTransport
                )
            },
            reconnectDelay: reconnectDelay,
            now: now,
            sleep: sleep
        )
    }

    /// A stream that was never live here says Not live in place of the picture. A publish that
    /// ends after its pictures showed leaves the last one up with a word over it, through a
    /// dropped socket too, and the next publish plays by itself.
    @Test(.timeLimit(.minutes(1)))
    func aPublishThatEndsAfterItsPicturesShowedFreezesTheLastUntilTheNext() async throws {
        let sockets = ScriptedStreamSockets()
        let sleeper = ControlledReconnectSleep()
        defer { sleeper.cancelAll() }
        let player = makePlayer(sockets, sleep: sleeper.sleep)
        // The player holds its picture weakly, as a view's: the test owns it.
        let picture = LiveStreamPictureView()
        defer { withExtendedLifetime(picture) {} }
        player.attach(picture)
        let frames = try ScriptedStreamSockets.h264Frames()
        player.setActive(true)
        let socket = try await sockets.socket(0)
        socket.hello(live: false)
        #expect(await waitForMainActorCondition { player.phase == .notLive })
        #expect(LiveStreamStatus(player.phase, name: "sim").message != nil, "words in place of a picture it never had")

        socket.state(live: true)
        #expect(await waitForMainActorCondition { player.phase == .waiting })
        for frame in frames { socket.yield(frame) }
        #expect(await waitForMainActorCondition { player.phase == .live })
        #expect(player.pictureSize == CGSize(width: 64, height: 64))

        socket.state(live: false)
        #expect(await waitForMainActorCondition { player.phase == .frozen })
        let frozen = LiveStreamStatus(player.phase, name: "sim")
        #expect(frozen.message == nil && frozen.pill != nil && !frozen.live, "the picture stays, with a word over it")
        #expect(player.pictureSize == CGSize(width: 64, height: 64), "its box keeps the picture's shape")

        // The socket drops while nothing publishes: the next one still finds the picture up.
        socket.close()
        #expect(await waitForMainActorCondition {
            player.phase == .reconnecting && sleeper.durations.count == 1
        })
        sleeper.releaseAll()
        let second = try await sockets.socket(1)
        second.hello(live: false)
        #expect(await waitForMainActorCondition { player.phase == .frozen })

        second.state(live: true)
        for frame in frames.prefix(2) { second.yield(frame) }
        #expect(await waitForMainActorCondition { player.phase == .live })
        #expect(sockets.count == 2)
        player.setActive(false)
        #expect(second.closeCode == .goingAway)
        #expect(player.phase == .idle)
    }

    /// The frozen picture goes with the view: back on screen while nothing publishes, it says
    /// Not live. A pause by the owner does not end by itself, so it says Stopped rather than
    /// keeping the picture as if it waited.
    @Test(.timeLimit(.minutes(1)))
    func goingOffScreenOrAPauseDropsTheFrozenPicture() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        let picture = LiveStreamPictureView()
        defer { withExtendedLifetime(picture) {} }
        player.attach(picture)
        let frames = try ScriptedStreamSockets.h264Frames()
        player.setActive(true)
        let first = try await sockets.socket(0)
        first.hello(live: true)
        for frame in frames { first.yield(frame) }
        #expect(await waitForMainActorCondition { player.phase == .live })
        first.state(live: false)
        #expect(await waitForMainActorCondition { player.phase == .frozen })

        player.setActive(false)
        player.setActive(true)
        let second = try await sockets.socket(1)
        second.hello(live: false)
        #expect(await waitForMainActorCondition { player.phase == .notLive })

        second.state(live: true)
        for frame in frames.prefix(2) { second.yield(frame) }
        #expect(await waitForMainActorCondition { player.phase == .live })
        second.state(live: false, paused: true)
        #expect(await waitForMainActorCondition { player.phase == .paused })
        second.state(live: false)
        #expect(await waitForMainActorCondition { player.phase == .notLive })
        player.setActive(false)
    }

    /// A pause ends the publish but not the socket: the viewer says Stopped, holds no other
    /// socket, and a resume from anywhere brings it back to Not live, then Live.
    @Test(.timeLimit(.minutes(1)))
    func aPausedStreamStaysConnectedAndFollowsItsResume() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        player.setActive(true)
        let socket = try await sockets.socket(0)
        socket.hello(live: true)
        for frame in try ScriptedStreamSockets.h264Frames() { socket.yield(frame) }
        #expect(await waitForMainActorCondition { player.phase == .live })

        socket.state(live: false, paused: true)
        #expect(await waitForMainActorCondition { player.phase == .paused })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) { sockets.count == 1 && socket.closeCode == nil })

        socket.state(live: false, paused: false)
        #expect(await waitForMainActorCondition { player.phase == .notLive })
        socket.state(live: true)
        for frame in try ScriptedStreamSockets.h264Frames() { socket.yield(frame) }
        #expect(await waitForMainActorCondition { player.phase == .live })
        player.setActive(false)
    }

    @Test(.timeLimit(.minutes(1)))
    func aDroppedSocketReconnectsAndARefusedOneDoesNot() async throws {
        let sockets = ScriptedStreamSockets()
        let sleeper = ControlledReconnectSleep()
        defer { sleeper.cancelAll() }
        let player = makePlayer(sockets, sleep: sleeper.sleep)
        player.setActive(true)
        let first = try await sockets.socket(0)
        first.close()
        #expect(await waitForMainActorCondition {
            player.phase == .reconnecting && sleeper.durations.count == 1
        })
        sleeper.releaseAll()
        let second = try await sockets.socket(1)
        second.close(status: 404)
        #expect(await waitForMainActorCondition { player.phase == .unavailable })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) {
            sockets.count == 2 && sleeper.durations.count == 1
        })

        player.retry()
        _ = try await sockets.socket(2)
        player.setActive(false)
    }

    @Test(.timeLimit(.minutes(1)))
    func aStreamTheServerEndedStaysEndedUntilRetry() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        player.setActive(true)
        let socket = try await sockets.socket(0)
        socket.hello(live: false)
        #expect(await waitForMainActorCondition { player.phase == .notLive })
        socket.yield(#"{"type":"ended","reason":"off"}"#)
        #expect(await waitForMainActorCondition { player.phase == .ended(.off) })
        socket.close()
        // Leaving and coming back does not open it again either.
        player.setActive(false)
        player.setActive(true)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) { sockets.count == 1 })
        #expect(player.phase == .ended(.off))

        player.retry()
        _ = try await sockets.socket(1)
        player.setActive(false)
    }

    @Test(.timeLimit(.minutes(1)))
    func aStreamThatNeverDecodesBacksOffThenStopsUntilRetry() async throws {
        let sockets = ScriptedStreamSockets()
        let sleeper = ControlledReconnectSleep()
        defer { sleeper.cancelAll() }
        let player = makePlayer(
            sockets,
            reconnectDelay: LiveStreamPlayer.reconnectDelay(attempt:),
            sleep: sleeper.sleep
        )
        let picture = LiveStreamPictureView()
        player.attach(picture)
        let renderer = try #require(Self.renderer(of: picture))
        // The configuration and the keyframe: each socket starts at the cached group.
        let frames = try Array(ScriptedStreamSockets.h264Frames().prefix(2))
        player.setActive(true)
        for index in 0 ..< 3 {
            let socket = try await sockets.socket(index)
            socket.hello(live: true)
            for frame in frames { socket.yield(frame) }
            #expect(await waitForMainActorCondition { player.phase == .live })
            // The renderer fails it, as it does a format this device cannot decode.
            NotificationCenter.default.post(name: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: renderer)
            if index < 2 {
                // Another socket after a pause, not at once.
                #expect(await waitForMainActorCondition {
                    player.phase == .reconnecting && sleeper.durations.count == index + 1
                })
                #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(40)) { sockets.count == index + 1 })
                sleeper.releaseAll()
            }
        }
        // Three failures with no playback between them: it stops and says so, with Retry, and
        // nothing that spins.
        #expect(await waitForMainActorCondition { LiveStreamStatus.kind(player.phase) == "undecodable" })
        #expect(sleeper.durations == [.milliseconds(500), .seconds(1)])
        let status = LiveStreamStatus(player.phase, name: "sim")
        #expect(status.retries)
        #expect(status.pill == nil)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) {
            sockets.count == 3 && sleeper.durations.count == 2
        })

        player.retry()
        _ = try await sockets.socket(3)
        player.setActive(false)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSecondOfPlaybackBetweenDecodeFailuresStartsTheirCountOver() async throws {
        let sockets = ScriptedStreamSockets()
        let sleeper = ControlledReconnectSleep()
        defer { sleeper.cancelAll() }
        let origin = ContinuousClock.now
        var offset: Duration = .zero
        let player = makePlayer(
            sockets,
            reconnectDelay: LiveStreamPlayer.reconnectDelay(attempt:),
            now: { origin + offset },
            sleep: sleeper.sleep
        )
        let picture = LiveStreamPictureView()
        player.attach(picture)
        let renderer = try #require(Self.renderer(of: picture))
        // The configuration, the keyframe and the P-frame after it.
        let frames = try ScriptedStreamSockets.h264Frames()
        func open(_ index: Int) async throws -> ScriptedStreamSocket {
            let socket = try await sockets.socket(index)
            socket.hello(live: true)
            for frame in frames.prefix(2) { socket.yield(frame) }
            #expect(await waitForMainActorCondition { player.phase == .live })
            return socket
        }
        func failDecoding(expectedSleeps: Int) async {
            NotificationCenter.default.post(name: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: renderer)
            #expect(await waitForMainActorCondition {
                player.phase == .reconnecting && sleeper.durations.count == expectedSleeps
            })
            sleeper.releaseAll()
        }
        player.setActive(true)
        _ = try await open(0)
        await failDecoding(expectedSleeps: 1)
        // This socket plays for a second before the network drops it.
        let playing = try await open(1)
        offset += .milliseconds(1_100)
        playing.yield(frames[2])
        playing.close()
        #expect(await waitForMainActorCondition {
            player.phase == .reconnecting && sleeper.durations.count == 2
        })
        sleeper.releaseAll()
        // So it takes three more failures in a row, not two, to give up.
        for index in 2 ..< 4 {
            _ = try await open(index)
            await failDecoding(expectedSleeps: index + 1)
        }
        _ = try await open(4)
        NotificationCenter.default.post(name: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: renderer)
        #expect(await waitForMainActorCondition { player.phase == .undecodable })
        #expect(sleeper.durations == [.milliseconds(500), .milliseconds(500), .seconds(1), .seconds(2)])
        player.setActive(false)
    }

    @Test(.timeLimit(.minutes(1)))
    func eachOnScreenPeriodRecordsOneVisitWithItsFirstPictureReconnectsAndEnd() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        player.attach(LiveStreamPictureView())
        let frames = try ScriptedStreamSockets.h264Frames()
        let capture = TelemetryCapture()
        try await capture.run {
            // A view that plays, loses its socket, and plays again before it leaves the screen.
            player.setActive(true)
            let first = try await sockets.socket(0)
            first.yield(#"{"type":"hello","v":1,"name":"sim","live":true}"#)
            for frame in frames { first.yield(frame) }
            #expect(await waitForMainActorCondition { player.phase == .live })
            first.close()
            let second = try await sockets.socket(1)
            second.yield(#"{"type":"hello","v":1,"name":"sim","live":true}"#)
            for frame in frames.prefix(2) { second.yield(frame) }
            #expect(await waitForMainActorCondition { player.phase == .live })
            player.setActive(false)

            // A view the server refuses: no picture, final until Retry.
            player.setActive(true)
            try await sockets.socket(2).close(status: 404)
            #expect(await waitForMainActorCondition { player.phase == .unavailable })
            player.setActive(false)
        }

        let visits = capture.events(named: AppLiveStreamVisit.name)
        #expect(visits.count == 2)
        let played = try #require(visits.first)
        #expect(played.tags == ["result": "live", "surface": "viewer", "video_codec": "h264"])
        #expect(played.fields["reconnects"] == 1)
        #expect(played.fields["decode_failures"] == 0)
        #expect(played.fields["configure_failures"] == 0)
        let firstFrameMs = try #require(played.fields["first_frame_ms"])
        #expect(firstFrameMs <= (played.fields["duration_ms"] ?? 0))
        let refused = try #require(visits.last)
        #expect(refused.tags?["result"] == "unavailable")
        #expect(refused.fields["first_frame_ms"] == nil)
    }

    /// Picture in Picture holds the stream when its view goes off screen or the app leaves the
    /// foreground, and closing it lets the socket go.
    @Test(.timeLimit(.minutes(1)))
    func pictureInPictureKeepsTheStreamOffScreenUntilItCloses() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        player.setActive(true)
        let socket = try await sockets.socket(0)
        socket.hello(live: true)
        for frame in try ScriptedStreamSockets.h264Frames() { socket.yield(frame) }
        #expect(await waitForMainActorCondition { player.phase == .live })

        player.setPictureInPicture(true)
        player.setActive(false)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) {
            sockets.count == 1 && socket.closeCode == nil && player.phase == .live
        })

        player.setPictureInPicture(false)
        #expect(socket.closeCode == .goingAway)
        #expect(player.phase == .idle)
        #expect(!player.isInPictureInPicture)
    }

    /// Picture in Picture's pause keeps the last picture for its window, not for a view that has
    /// gone: closed with nothing showing the stream, it lets the picture go, so the view back on
    /// screen says Not live rather than freezing on a frame from before it left.
    @Test(.timeLimit(.minutes(1)))
    func closingAPausedPictureInPictureLetsItsLastPictureGo() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        let picture = LiveStreamPictureView()
        defer { withExtendedLifetime(picture) {} }
        player.attach(picture)
        player.setActive(true)
        let first = try await sockets.socket(0)
        first.hello(live: true)
        for frame in try ScriptedStreamSockets.h264Frames() { first.yield(frame) }
        #expect(await waitForMainActorCondition { player.phase == .live })

        player.setPictureInPicture(true)
        player.setActive(false)
        player.setPlaybackPaused(true)
        player.setPictureInPicture(false)
        player.setActive(true)
        let second = try await sockets.socket(1)
        second.hello(live: false)
        #expect(await waitForMainActorCondition { player.phase == .notLive })
        player.setActive(false)
    }

    /// The window has no pill, so it says a frozen picture is paused on a card in its place.
    /// Closed while the view still shows the stream, the card goes and leaves no frame to freeze
    /// on: the view says Not live on the same socket.
    @Test(.timeLimit(.minutes(1)))
    func closingPictureInPictureOnItsPausedCardLeavesTheViewNotLive() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        let picture = LiveStreamPictureView()
        defer { withExtendedLifetime(picture) {} }
        player.attach(picture)
        player.setActive(true)
        let socket = try await sockets.socket(0)
        socket.hello(live: true)
        for frame in try ScriptedStreamSockets.h264Frames() { socket.yield(frame) }
        #expect(await waitForMainActorCondition { player.phase == .live })
        player.setPictureInPicture(true)
        socket.state(live: false)
        #expect(await waitForMainActorCondition { player.phase == .frozen })

        // What the window draws for it (`LiveStreamPictureInPicture.follow`).
        let card = try #require(LiveStreamStatus.pictureInPictureCard(player.phase, name: "sim"))
        picture.showCard(title: card.title, detail: card.detail, shape: player.pictureSize)
        #expect(picture.showsCard)
        player.setPictureInPicture(false)
        #expect(player.phase == .notLive)
        #expect(!picture.showsCard)
        #expect(sockets.count == 1 && socket.closeCode == nil)
        player.setActive(false)
    }

    /// Picture in Picture's time is a visit of its own: the view's visit ends where it starts, and
    /// the Picture in Picture visit ends when the window closes, off screen or not.
    @Test(.timeLimit(.minutes(1)))
    func aPictureInPicturePeriodRecordsItsOwnVisit() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        player.attach(LiveStreamPictureView())
        let frames = try ScriptedStreamSockets.h264Frames()
        let capture = TelemetryCapture()
        try await capture.run {
            player.setActive(true)
            let socket = try await sockets.socket(0)
            socket.hello(live: true)
            for frame in frames { socket.yield(frame) }
            #expect(await waitForMainActorCondition { player.phase == .live })
            player.setPictureInPicture(true)
            player.setActive(false)
            player.setPictureInPicture(false)
        }

        let visits = capture.events(named: AppLiveStreamVisit.name)
        #expect(visits.map { $0.tags?["surface"] } == ["viewer", "pip"])
        #expect(visits.map { $0.tags?["result"] } == ["live", "live"])
        #expect(sockets.count == 1)
    }

    /// The window's controls for a live stream: an unbounded time range, no skipping, and pause
    /// and play that close the socket and open another. Once Picture in Picture closes, a late
    /// play from it opens nothing.
    @Test(.timeLimit(.minutes(1)))
    func pictureInPicturePlaysLiveAndItsPauseClosesTheSocket() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        let picture = LiveStreamPictureView()
        player.attach(picture)
        let playback = LiveStreamPictureInPicturePlayback(player: player)
        let layer = try #require(picture.displayLayer)
        let controller = AVPictureInPictureController(
            contentSource: AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer, playbackDelegate: playback)
        )
        let range = playback.pictureInPictureControllerTimeRangeForPlayback(controller)
        #expect(range.start.flags.contains(.negativeInfinity))
        #expect(range.duration.flags.contains(.positiveInfinity))

        // Picture in Picture alone streams: nothing shows it in the app.
        player.setPictureInPicture(true)
        let first = try await sockets.socket(0)
        first.hello(live: true)
        for frame in try ScriptedStreamSockets.h264Frames() { first.yield(frame) }
        #expect(await waitForMainActorCondition { player.phase == .live })
        #expect(!playback.pictureInPictureControllerIsPlaybackPaused(controller))

        playback.pictureInPictureController(controller, setPlaying: false)
        #expect(first.closeCode == .goingAway)
        #expect(playback.pictureInPictureControllerIsPlaybackPaused(controller))
        #expect(player.isInPictureInPicture)

        let skipped = OSAllocatedUnfairLock(initialState: false)
        playback.pictureInPictureController(controller, skipByInterval: CMTime(value: 15, timescale: 1)) {
            skipped.withLock { $0 = true }
        }
        #expect(skipped.withLock { $0 })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) { sockets.count == 1 })

        playback.pictureInPictureController(controller, setPlaying: true)
        let second = try await sockets.socket(1)
        #expect(!playback.pictureInPictureControllerIsPlaybackPaused(controller))

        player.setPictureInPicture(false)
        #expect(second.closeCode == .goingAway)
        playback.pictureInPictureController(controller, setPlaying: false)
        playback.pictureInPictureController(controller, setPlaying: true)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) { sockets.count == 2 })
        #expect(player.phase == .idle)
    }

    /// AVKit offers Picture in Picture only to an app with an active `.playback` audio session,
    /// and a stream with no sound never takes one for its own sound: Picture in Picture takes it
    /// before it starts, and keeps it while it shows, though the stream's own sound comes and goes.
    @Test(.timeLimit(.minutes(1)))
    func pictureInPictureOfASilentStreamTakesThePlaybackSession() async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.soloAmbient)
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        player.setActive(true)
        let socket = try await sockets.socket(0)
        socket.hello(live: true)
        for frame in try ScriptedStreamSockets.h264Frames() { socket.yield(frame) }
        #expect(await waitForMainActorCondition { player.phase == .live })
        #expect(!player.hasAudio)
        #expect(session.category == .soloAmbient, "a silent stream on screen takes no session")

        #expect(player.preparePictureInPicture())
        #expect(session.category == .playback)
        player.setPictureInPicture(true)
        player.setActive(false)
        #expect(session.category == .playback)

        player.setPictureInPicture(false)
        player.releasePictureInPictureSession()
        #expect(AudioPlayerService.externalPlaybackOwner == nil)
        try session.setCategory(.soloAmbient)
    }

    // MARK: Sound

    /// A publish with audio, as the relay sends one to a viewer that subscribed to it.
    private func publishWithAudio(on socket: ScriptedStreamSocket) throws {
        socket.hello(live: true, audio: true)
        let video = try ScriptedStreamSockets.h264Frames()
        let audio = try ScriptedStreamSockets.aacFrames()
        socket.yield(video[0])
        socket.yield(audio[0])
        socket.yield(video[1])
        for frame in audio.dropFirst() { socket.yield(frame) }
    }

    private func subscription(_ socket: ScriptedStreamSocket, video: Bool, audio: Bool) async -> Bool {
        await waitForMainActorCondition { socket.subscription.map { $0 == (video, audio) } ?? false }
    }

    /// The viewer plays a stream's sound from the start: it asks the relay for audio, takes the
    /// app's playback slot once the publish has some, and names the stream on the lock screen.
    /// Muted, it asks for no audio and lets the slot and the lock screen go.
    @Test(.timeLimit(.minutes(1)))
    func theViewerPlaysTheStreamsSoundUntilMuted() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        let picture = LiveStreamPictureView()
        defer { withExtendedLifetime(picture) {} }
        player.attach(picture)
        player.setActive(true)
        let socket = try await sockets.socket(0)
        #expect(await subscription(socket, video: true, audio: true))
        #expect(AudioPlayerService.externalPlaybackOwner == nil, "no audio yet: nothing else is stopped")

        try publishWithAudio(on: socket)
        #expect(await waitForMainActorCondition { player.phase == .live && player.hasAudio })
        #expect(player.sound == .on)
        #expect(AudioPlayerService.externalPlaybackOwner === player)
        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        #expect(info?[MPMediaItemPropertyTitle] as? String == "sim")
        #expect(info?[MPNowPlayingInfoPropertyIsLiveStream] as? Bool == true)
        #expect(info?[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 1)

        player.setMuted(true)
        #expect(await subscription(socket, video: true, audio: false))
        #expect(AudioPlayerService.externalPlaybackOwner == nil)
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo == nil)
        #expect(player.phase == .live, "muting leaves the picture alone")
        player.setActive(false)
    }

    /// An embed starts muted: no audio over its socket and nothing taken from other playback,
    /// though it knows the stream has sound, so its speaker shows. Unmuted, it plays.
    @Test(.timeLimit(.minutes(1)))
    func anEmbedStartsMutedUntilItsSpeakerIsTapped() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets, startsMuted: true)
        player.setActive(true)
        let socket = try await sockets.socket(0)
        #expect(await subscription(socket, video: true, audio: false))
        socket.hello(live: true, audio: true)
        #expect(await waitForMainActorCondition { player.hasAudio })
        #expect(player.isMuted)
        #expect(AudioPlayerService.externalPlaybackOwner == nil)

        player.setMuted(false)
        #expect(await subscription(socket, video: true, audio: true))
        #expect(AudioPlayerService.externalPlaybackOwner === player)
        player.setActive(false)
        #expect(AudioPlayerService.externalPlaybackOwner == nil, "off screen, the sound goes with the socket")
    }

    /// Subscriptions reach the socket in the order they were made, even when the first is slow
    /// to send: the relay keeps the last one it reads, so a mute made right after an unmute
    /// (a publish back while other audio plays) must arrive last.
    @Test(.timeLimit(.minutes(1)))
    func subscriptionsReachTheSocketInTheOrderTheyWereMade() async throws {
        let sockets = ScriptedStreamSockets()
        let client = LiveStreamClient(
            url: URL(string: "wss://127.0.0.1:7749/media/v1/streams/sim")!,
            token: { "test-token" },
            renewer: nil,
            tlsCertFingerprint: nil,
            tlsServerName: nil,
            tunnelRoute: .direct,
            pingInterval: .seconds(60),
            webSocketFactory: sockets.makeTransport
        )
        let events = client.connect()
        defer { withExtendedLifetime(events) {} }
        let socket = try await sockets.socket(0)
        socket.sendDelays = [.milliseconds(30)]
        client.subscribe(LiveStreamSubscription(video: true, audio: true))
        client.subscribe(LiveStreamSubscription(video: true, audio: false))
        #expect(await waitForMainActorCondition { socket.sent.count == 2 })
        #expect(socket.sent.map { $0.contains(#""audio":true"#) } == [true, false])
        client.disconnect()
    }

    /// A publish that ends leaves its last picture, Paused, and stops its sound: the slot and
    /// the lock screen go. The next publish's audio takes them back by itself while nothing
    /// else plays.
    @Test(.timeLimit(.minutes(1)))
    func aPublishThatEndsStopsTheSoundAndTheNextOneBringsItBack() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        let picture = LiveStreamPictureView()
        defer { withExtendedLifetime(picture) {} }
        player.attach(picture)
        player.setActive(true)
        let socket = try await sockets.socket(0)
        try publishWithAudio(on: socket)
        #expect(await waitForMainActorCondition { player.phase == .live && AudioPlayerService.externalPlaybackOwner === player })

        socket.state(live: false)
        #expect(await waitForMainActorCondition { player.phase == .frozen })
        #expect(!player.hasAudio)
        #expect(AudioPlayerService.externalPlaybackOwner == nil)
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo == nil)
        #expect(player.sound == .on, "still unmuted for the next publish")

        socket.state(live: true)
        socket.tracks(audio: true)
        #expect(await waitForMainActorCondition { AudioPlayerService.externalPlaybackOwner === player })
        player.setActive(false)
    }

    /// In the background with its sound on, the viewer listens: the socket stays, asks for audio
    /// only, the picture goes and video that still arrives is dropped. Back on screen, it asks
    /// for video again and plays from the keyframe group the relay sends. A muted viewer in the
    /// background lets its socket go, as before.
    @Test(.timeLimit(.minutes(1)))
    func inTheBackgroundItListensAndBackOnScreenThePictureReturns() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        let picture = LiveStreamPictureView()
        defer { withExtendedLifetime(picture) {} }
        player.attach(picture)
        player.setActive(true)
        let socket = try await sockets.socket(0)
        try publishWithAudio(on: socket)
        #expect(await waitForMainActorCondition { player.phase == .live && player.hasAudio })

        player.setActive(false, inBackground: true)
        #expect(await subscription(socket, video: false, audio: true))
        #expect(socket.closeCode == nil && sockets.count == 1)
        #expect(player.phase == .waiting, "no picture while it listens")
        #expect(AudioPlayerService.externalPlaybackOwner === player, "the lock screen keeps the stream")
        // A group the relay sent before it heard: dropped, not decoded in the background.
        for frame in try ScriptedStreamSockets.h264Frames() { socket.yield(frame) }
        for frame in try ScriptedStreamSockets.aacFrames().dropFirst() { socket.yield(frame) }
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) { player.phase == .waiting })

        player.setActive(true)
        #expect(await subscription(socket, video: true, audio: true))
        for frame in try ScriptedStreamSockets.h264Frames() { socket.yield(frame) }
        #expect(await waitForMainActorCondition { player.phase == .live })
        #expect(sockets.count == 1)

        player.setMuted(true)
        player.setActive(false, inBackground: true)
        #expect(socket.closeCode == .goingAway)
        #expect(player.phase == .idle)
    }

    /// Picture in Picture plays with sound, even from an embed that started muted; its pause
    /// pauses the sound and keeps the stream on the lock screen, paused; its play brings the
    /// sound back. Closed, the embed is muted again.
    @Test(.timeLimit(.minutes(1)))
    func pictureInPicturePlaysWithSoundAndItsPausePausesIt() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets, startsMuted: true)
        player.setActive(true)
        let socket = try await sockets.socket(0)
        socket.hello(live: true, audio: true)
        #expect(await waitForMainActorCondition { player.hasAudio })

        player.setPictureInPicture(true)
        #expect(player.sound == .on)
        #expect(await subscription(socket, video: true, audio: true))
        #expect(AudioPlayerService.externalPlaybackOwner === player)

        player.setActive(false)
        player.setPlaybackPaused(true)
        #expect(player.sound == .paused)
        #expect(AudioPlayerService.externalPlaybackOwner === player)
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0)
        #expect(player.isRemotePaused)

        // The lock screen's play is the window's play.
        player.remotePlay()
        #expect(!player.isPlaybackPaused)
        #expect(player.sound == .on)
        _ = try await sockets.socket(1)

        player.setPictureInPicture(false)
        #expect(player.sound == .off)
        #expect(AudioPlayerService.externalPlaybackOwner == nil)
    }

    /// Picture in Picture with the device locked keeps the sound and asks for no picture on the
    /// same socket, dropping video that still arrives; unlocked, it asks for the picture again and
    /// plays from the keyframe group the relay sends, as a view back from the background does. A
    /// stream with no sound lets its socket go while locked and opens another once unlocked.
    @Test(.timeLimit(.minutes(1)))
    func pictureInPictureWhileLockedOnlyListensUntilUnlocked() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets, startsMuted: true)
        let picture = LiveStreamPictureView()
        defer { withExtendedLifetime(picture) {} }
        player.attach(picture)
        player.setActive(true)
        let socket = try await sockets.socket(0)
        try publishWithAudio(on: socket)
        #expect(await waitForMainActorCondition { player.phase == .live && player.hasAudio })
        player.setPictureInPicture(true)
        player.setActive(false)
        #expect(await subscription(socket, video: true, audio: true))

        player.setDeviceLocked(true)
        #expect(await subscription(socket, video: false, audio: true))
        #expect(socket.closeCode == nil && sockets.count == 1)
        #expect(player.phase == .waiting, "no picture while locked")
        #expect(AudioPlayerService.externalPlaybackOwner === player, "the sound plays on")
        for frame in try ScriptedStreamSockets.h264Frames() { socket.yield(frame) }
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) { player.phase == .waiting })

        player.setDeviceLocked(false)
        #expect(await subscription(socket, video: true, audio: true))
        for frame in try ScriptedStreamSockets.h264Frames() { socket.yield(frame) }
        #expect(await waitForMainActorCondition { player.phase == .live })
        #expect(sockets.count == 1)

        // With no sound to keep, the lock lets the socket go.
        socket.state(live: true)
        #expect(await waitForMainActorCondition { !player.hasAudio })
        player.setDeviceLocked(true)
        #expect(socket.closeCode == .goingAway)
        #expect(player.phase == .idle)
        player.setDeviceLocked(false)
        _ = try await sockets.socket(1)
        player.setPictureInPicture(false)
        #expect(AudioPlayerService.externalPlaybackOwner == nil)
    }

    /// One sound at a time: the app's other playback starting mutes the stream. The lock screen's
    /// pause pauses it and keeps its name up; a call pauses it and its end resumes it.
    @Test(.timeLimit(.minutes(1)))
    func otherPlaybackMutesItAndTheLockScreenAndACallPauseIt() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        player.setActive(true)
        let socket = try await sockets.socket(0)
        socket.hello(live: true, audio: true)
        #expect(await waitForMainActorCondition { AudioPlayerService.externalPlaybackOwner === player })

        player.remotePause()
        #expect(player.sound == .paused)
        #expect(await subscription(socket, video: true, audio: false))
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String == "sim")
        player.remotePlay()
        #expect(player.sound == .on)

        player.handleInterruption(.began, options: [])
        #expect(player.sound == .paused)
        player.handleInterruption(.ended, options: .shouldResume)
        #expect(player.sound == .on)
        player.handleOutputRouteLost()
        player.handleInterruption(.ended, options: .shouldResume)
        #expect(player.sound == .paused, "headphones out stays paused")
        player.remotePlay()

        // What `AudioPlayerService` does as its own playback starts.
        AudioPlayerService.silenceExternalPlayback()
        #expect(player.sound == .off)
        #expect(await subscription(socket, video: true, audio: false))
        player.setActive(false)
    }

    /// The renderer inside a picture view, whose failures the test posts as the system does.
    private static func renderer(of picture: LiveStreamPictureView) -> AVSampleBufferVideoRenderer? {
        func displayLayer(in layer: CALayer) -> AVSampleBufferDisplayLayer? {
            (layer as? AVSampleBufferDisplayLayer) ?? layer.sublayers?.lazy.compactMap(displayLayer(in:)).first
        }
        return displayLayer(in: picture.layer)?.sampleBufferRenderer
    }
}

@MainActor
private final class ControlledReconnectSleep {
    private(set) var durations: [Duration] = []
    private var pending: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    func sleep(_ duration: Duration) async throws {
        durations.append(duration)
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending.append((id, continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let index = self.pending.firstIndex(where: { $0.id == id }) else { return }
                let entry = self.pending.remove(at: index)
                entry.continuation.resume(throwing: CancellationError())
            }
        }
    }

    func releaseAll() {
        let ready = pending
        pending.removeAll()
        for entry in ready {
            entry.continuation.resume()
        }
    }

    func cancelAll() {
        let ready = pending
        pending.removeAll()
        for entry in ready {
            entry.continuation.resume(throwing: CancellationError())
        }
    }
}
