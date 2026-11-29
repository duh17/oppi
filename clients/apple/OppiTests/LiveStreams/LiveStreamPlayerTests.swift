import AVFoundation
import AVKit
import Foundation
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
    private func makePlayer(_ sockets: ScriptedStreamSockets) -> LiveStreamPlayer {
        LiveStreamPlayer(name: "sim", surface: "viewer", open: {
            LiveStreamClient(
                url: URL(string: "wss://127.0.0.1:7749/media/v1/streams/sim")!,
                token: { "test-token" },
                renewer: nil,
                tlsCertFingerprint: nil,
                tlsServerName: nil,
                tailnetRoute: .direct,
                pingInterval: .seconds(60),
                webSocketFactory: sockets.makeTransport
            )
        })
    }

    /// A stream that was never live here says Not live in place of the picture. A publish that
    /// ends after its pictures showed leaves the last one up with a word over it, through a
    /// dropped socket too, and the next publish plays by itself.
    @Test(.timeLimit(.minutes(1)))
    func aPublishThatEndsAfterItsPicturesShowedFreezesTheLastUntilTheNext() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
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
        #expect(await waitForMainActorCondition { player.phase == .reconnecting })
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
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) { sockets.count == 1 && socket.closeCode == nil })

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
        let player = makePlayer(sockets)
        player.setActive(true)
        let first = try await sockets.socket(0)
        first.close()
        #expect(await waitForMainActorCondition { player.phase == .reconnecting })
        let second = try await sockets.socket(1)
        second.close(status: 404)
        #expect(await waitForMainActorCondition { player.phase == .unavailable })
        #expect(await waitForMainActorConditionToStayTrue(for: .seconds(1)) { sockets.count == 2 })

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
        #expect(await waitForMainActorConditionToStayTrue(for: .seconds(1)) { sockets.count == 1 })
        #expect(player.phase == .ended(.off))

        player.retry()
        _ = try await sockets.socket(1)
        player.setActive(false)
    }

    @Test(.timeLimit(.minutes(1)))
    func aStreamThatNeverDecodesBacksOffThenStopsUntilRetry() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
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
                #expect(await waitForMainActorCondition { player.phase == .reconnecting })
                #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { sockets.count == index + 1 })
            }
        }
        // Three failures with no playback between them: it stops and says so, with Retry, and
        // nothing that spins.
        #expect(await waitForMainActorCondition { LiveStreamStatus.kind(player.phase) == "undecodable" })
        let status = LiveStreamStatus(player.phase, name: "sim")
        #expect(status.retries)
        #expect(status.pill == nil)
        #expect(await waitForMainActorConditionToStayTrue(for: .seconds(1)) { sockets.count == 3 })

        player.retry()
        _ = try await sockets.socket(3)
        player.setActive(false)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSecondOfPlaybackBetweenDecodeFailuresStartsTheirCountOver() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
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
        func failDecoding() async {
            NotificationCenter.default.post(name: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: renderer)
            #expect(await waitForMainActorCondition { player.phase == .reconnecting })
        }
        player.setActive(true)
        _ = try await open(0)
        await failDecoding()
        // This socket plays for a second before the network drops it.
        let playing = try await open(1)
        try await Task.sleep(for: .milliseconds(1100))
        playing.yield(frames[2])
        playing.close()
        #expect(await waitForMainActorCondition { player.phase == .reconnecting })
        // So it takes three more failures in a row, not two, to give up.
        for index in 2 ..< 4 {
            _ = try await open(index)
            await failDecoding()
        }
        _ = try await open(4)
        NotificationCenter.default.post(name: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: renderer)
        #expect(await waitForMainActorCondition { player.phase == .undecodable })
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
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) {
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
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { sockets.count == 1 })

        playback.pictureInPictureController(controller, setPlaying: true)
        let second = try await sockets.socket(1)
        #expect(!playback.pictureInPictureControllerIsPlaybackPaused(controller))

        player.setPictureInPicture(false)
        #expect(second.closeCode == .goingAway)
        playback.pictureInPictureController(controller, setPlaying: false)
        playback.pictureInPictureController(controller, setPlaying: true)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { sockets.count == 2 })
        #expect(player.phase == .idle)
    }

    /// The renderer inside a picture view, whose failures the test posts as the system does.
    private static func renderer(of picture: LiveStreamPictureView) -> AVSampleBufferVideoRenderer? {
        func displayLayer(in layer: CALayer) -> AVSampleBufferDisplayLayer? {
            (layer as? AVSampleBufferDisplayLayer) ?? layer.sublayers?.lazy.compactMap(displayLayer(in:)).first
        }
        return displayLayer(in: picture.layer)?.sampleBufferRenderer
    }
}
