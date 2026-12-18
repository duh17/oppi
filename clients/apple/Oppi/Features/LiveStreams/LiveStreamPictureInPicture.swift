import AVKit
import UIKit

/// Picture in Picture for a live stream: one at a time, for the device. A viewer or an embed
/// hands over its player and picture (`start`); Picture in Picture shows that picture's layer
/// in the floating window and holds the player (`LiveStreamPlayer.setPictureInPicture`), so the
/// stream keeps playing off screen, in other sessions, and with the app in the background (the
/// `audio` background mode covers Picture in Picture). It plays the stream's sound, and its pause
/// and play are the lock screen's. It holds the playback audio session from the start, sound or
/// not, since AVKit offers Picture in Picture only with one active
/// (`LiveStreamPlayer.preparePictureInPicture`). Starting another replaces it; closing it lets go of the
/// stream, which disconnects unless its view shows it.
///
/// While the device is locked the stream keeps only its sound (`LiveStreamPlayer
/// .setDeviceLocked`). The lock is the protected-data notifications, the public signal for it:
/// they come only on a device with a passcode, and some seconds after the screen locks, so a
/// device with no passcode keeps the picture decoding while locked.
///
/// The window shows only the pictures the layer gets, so a state with words in place of a
/// picture (Paused, Not live, Stopped, Can't play) draws them as a still (`LiveStreamPictureView
/// .showCard`): the window has no pill, so a frozen picture there says Paused in its place. Restore returns to the view it started from while that still shows the stream,
/// and opens the stream's viewer otherwise.
@MainActor
final class LiveStreamPictureInPicture: NSObject {
    static let shared = LiveStreamPictureInPicture()

    /// Whether this device offers Picture in Picture; where it does not, nothing offers it.
    static var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    private final class Session {
        let player: LiveStreamPlayer
        let picture: LiveStreamPictureView
        let playback: LiveStreamPictureInPicturePlayback
        let controller: AVPictureInPictureController
        /// The view it started from still shows this stream: Restore goes back there.
        let sourceShows: @MainActor () -> Bool
        /// Opens the stream's viewer, for a Restore whose source is gone.
        let reopen: @MainActor () -> Void
        /// The attempts to start, until the window says it will.
        var starting: Task<Void, Never>?
        /// Starts asked of the controller while it said it was possible.
        var attempts = 0
        /// Logs each change of the controller's `isPictureInPicturePossible`.
        var possible: NSKeyValueObservation?
        var started = false
        /// The pause the window's button last showed.
        var windowShowsPaused = false

        init(
            player: LiveStreamPlayer,
            picture: LiveStreamPictureView,
            playback: LiveStreamPictureInPicturePlayback,
            controller: AVPictureInPictureController,
            sourceShows: @escaping @MainActor () -> Bool,
            reopen: @escaping @MainActor () -> Void
        ) {
            self.player = player
            self.picture = picture
            self.playback = playback
            self.controller = controller
            self.sourceShows = sourceShows
            self.reopen = reopen
        }
    }

    private var session: Session?
    /// Counts sessions, so a stale session's observation stops following.
    private var generation = 0
    private var lockObservers: [NSObjectProtocol] = []

    override private init() {
        super.init()
        let changes = [
            (UIApplication.protectedDataWillBecomeUnavailableNotification, true),
            (UIApplication.protectedDataDidBecomeAvailableNotification, false),
        ]
        for (name, locked) in changes {
            lockObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.session?.player.setDeviceLocked(locked) }
            })
        }
    }

    /// Shows `player`'s stream, drawn in `picture`, in Picture in Picture, in place of any
    /// other. `picture` must be on screen: the window grows out of it.
    func start(
        player: LiveStreamPlayer,
        picture: LiveStreamPictureView,
        sourceShows: @escaping @MainActor () -> Bool,
        reopen: @escaping @MainActor () -> Void
    ) {
        guard Self.isSupported, !player.isInPictureInPicture, let layer = picture.displayLayer else { return }
        stop()
        ClientLog.info("LiveStreams", "Picture in Picture start requested", metadata: Self.context(player, picture))
        guard player.preparePictureInPicture() else {
            var metadata = Self.context(player, picture)
            metadata["reason"] = "audio_session"
            ClientLog.warning("LiveStreams", "Picture in Picture not possible", metadata: metadata)
            return
        }
        let playback = LiveStreamPictureInPicturePlayback(player: player)
        let controller = AVPictureInPictureController(
            contentSource: AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer, playbackDelegate: playback)
        )
        controller.delegate = self
        // Live: no scrubbing; a skip button the window still shows does nothing (`skipByInterval`).
        controller.requiresLinearPlayback = true
        let session = Session(
            player: player, picture: picture, playback: playback, controller: controller,
            sourceShows: sourceShows, reopen: reopen
        )
        self.session = session
        generation += 1
        let current = generation
        session.possible = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { @Sendable [weak self] _, change in
            let possible = change.newValue ?? false
            Task { @MainActor in self?.possibilityChanged(possible, current) }
        }
        // A new controller takes a moment to settle: a start right after it is made fails
        // quietly, even when it already says it is possible, and calls no delegate. So it tries
        // a few times, then lets go.
        session.starting = Task { [weak self] in
            for delay in [100, 300, 300, 300, 500, 500] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard let self, let session = self.session, current == self.generation, !session.started else { return }
                if session.controller.isPictureInPicturePossible {
                    session.attempts += 1
                    session.controller.startPictureInPicture()
                }
            }
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, let session = self.session, current == self.generation, !session.started else { return }
            var metadata = Self.context(session.player, session.picture)
            metadata["possible"] = session.controller.isPictureInPicturePossible ? "1" : "0"
            metadata["attempts"] = String(session.attempts)
            ClientLog.warning("LiveStreams", "Picture in Picture did not start", metadata: metadata)
            self.release(session)
        }
    }

    /// Closes Picture in Picture and lets go of its stream at once.
    func stop() {
        guard let session else { return }
        if session.controller.isPictureInPictureActive { session.controller.stopPictureInPicture() }
        release(session)
    }

    private func release(_ session: Session) {
        guard self.session === session else { return }
        self.session = nil
        session.starting?.cancel()
        session.possible?.invalidate()
        // The player lets go of what the window kept: a card, or a paused picture no view shows.
        session.player.setPictureInPicture(false)
        session.player.setDeviceLocked(false)
        session.player.releasePictureInPictureSession()
    }

    /// AVKit says no reason when Picture in Picture is not possible: the log carries what
    /// decides it on this side (the audio session, the scene, the stream).
    private func possibilityChanged(_ possible: Bool, _ current: Int) {
        guard let session, current == generation else { return }
        ClientLog.info(
            "LiveStreams",
            possible ? "Picture in Picture possible" : "Picture in Picture not possible",
            metadata: Self.context(session.player, session.picture)
        )
    }

    private static func context(_ player: LiveStreamPlayer, _ picture: LiveStreamPictureView) -> [String: String] {
        let scene: String = switch picture.window?.windowScene?.activationState {
        case .foregroundActive: "active"
        case .foregroundInactive: "inactive"
        case .background: "background"
        case .unattached: "unattached"
        case nil: "none"
        @unknown default: "unknown"
        }
        return [
            "surface": player.surface,
            "phase": LiveStreamStatus.kind(player.phase),
            "has_audio": player.hasAudio ? "1" : "0",
            "audio_category": AVAudioSession.sharedInstance().category.rawValue,
            "scene": scene,
        ]
    }

    /// Draws the player's state in the window while it has words in place of a picture, and
    /// follows it while this session lasts. A pause or play from the lock screen shows on the
    /// window's own button.
    private func follow(_ current: Int) {
        guard let session, current == generation else { return }
        let (phase, paused) = withObservationTracking {
            (session.player.phase, session.player.isPlaybackPaused)
        } onChange: { [weak self] in
            Task { @MainActor in self?.follow(current) }
        }
        if paused != session.windowShowsPaused {
            session.windowShowsPaused = paused
            session.controller.invalidatePlaybackState()
        }
        if let card = LiveStreamStatus.pictureInPictureCard(phase, name: session.player.name) {
            session.picture.showCard(title: card.title, detail: card.detail, shape: session.player.pictureSize)
        }
    }
}

// AVKit calls both delegates on the main thread; `@preconcurrency` checks that at run time.
extension LiveStreamPictureInPicture: @preconcurrency AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard let session, session.controller === controller else { return }
        session.started = true
        session.player.setPictureInPicture(true)
        follow(generation)
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard let session, session.controller === controller else { return }
        ClientLog.info("LiveStreams", "Picture in Picture started", metadata: Self.context(session.player, session.picture))
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: any Error
    ) {
        let nsError = error as NSError
        ClientLog.warning("LiveStreams", "Picture in Picture failed to start", metadata: [
            "error_domain": nsError.domain,
            "error_code": String(nsError.code),
        ])
        guard let session, session.controller === controller else { return }
        release(session)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        ClientLog.info("LiveStreams", "Picture in Picture stopped")
        guard let session, session.controller === controller else { return }
        release(session)
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        if let session, session.controller === controller, !session.sourceShows() {
            session.reopen()
        }
        completionHandler(true)
    }
}

/// Picture in Picture's playback controls for a live stream: no time line and no skipping, and
/// pause and play stop and start the stream's socket (`LiveStreamPlayer.setPlaybackPaused`).
@MainActor
final class LiveStreamPictureInPicturePlayback: NSObject, @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    private weak var player: LiveStreamPlayer?

    init(player: LiveStreamPlayer) {
        self.player = player
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        player?.setPlaybackPaused(!playing)
        controller.invalidatePlaybackState()
    }

    /// Live: an unbounded range, which the window shows as live, with no scrubber.
    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        player?.isPlaybackPaused ?? false
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    /// A live stream has nowhere to skip to: nothing moves.
    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping @Sendable () -> Void
    ) {
        completionHandler()
    }
}
