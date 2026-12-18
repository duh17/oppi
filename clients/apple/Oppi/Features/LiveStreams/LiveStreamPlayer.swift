import AVFoundation
import CoreMedia
import Foundation
import MediaPlayer
import Observation
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "LiveStream")

/// One viewer of one live stream: the socket while the viewer is active, the decoders, the
/// viewer's sound, and the phase its screen shows. The full-screen viewer and the Markdown embed
/// each own one.
///
/// Active means on screen in an active scene; the view decides that (`setActive`). Inactive,
/// the socket closes and the picture is removed, so nothing streams off screen or in the
/// background and the App Switcher snapshot shows no frame. Active again, a new socket starts at
/// the relay's cached keyframe group, so the picture is back within a round trip.
///
/// Picture in Picture holds the stream (`setPictureInPicture`): while it shows there, it streams
/// whether or not its view is on screen or the app is active, until Picture in Picture closes.
/// Its pause closes the socket and keeps the last picture; its play opens another. While the
/// device is locked (`setDeviceLocked`) the lock screen hides the window, so it keeps only the
/// sound, as a view in the background does, or closes the socket when there is none to play;
/// unlocked, the picture starts again at the relay's cached keyframe group.
///
/// Sound (`Sound`): a publish that carries AAC plays it in sync with the picture, both on one
/// clock a small playout delay behind the newest frame (`LiveStreamPlayout`). The viewer starts
/// with its sound on and the embed muted (`startsMuted`); Picture in Picture turns it on, and
/// for a view that starts muted, off again when it closes. The socket carries only the tracks
/// the viewer uses (`LiveStreamSubscription`): no audio while muted, no video while nothing
/// shows the picture. Sound that plays holds the app's one now-playing slot
/// (`AudioPlayerService.claimPlayback`): it stops the app's other playback, other playback or
/// another stream's sound mutes it, and the lock screen names the stream, with play and pause.
/// A publish that comes back with audio takes the slot again by itself only while nothing else
/// plays. An interruption (a call) pauses the sound and resumes it when the system says to; a
/// lost output route (headphones out) pauses it for good.
///
/// Listening: a view whose scene goes to the background or locks (`setActive(false,
/// inBackground: true)`) while its sound plays keeps the socket, audio only, so the stream goes
/// on with the lock screen's controls; back on screen, the picture starts again at the relay's
/// cached keyframe group. The picture is removed meanwhile, as for any inactive view.
///
/// A paused stream (Stop stream, `oppi stream pause`) keeps the socket: the server says so in
/// `hello` and `state`, and says so again when the stream is resumed, so every viewer of it
/// follows a Resume from anywhere.
///
/// A publish that ends while the picture holds a frame this viewer showed leaves that frame up
/// (`frozen`) until the next publish's first frame replaces it, so a producer that goes quiet
/// between bursts (a tool that stops publishing while its agent thinks) does not blank the view.
/// The frame lives only in the picture's renderer: going inactive still removes it, and so does
/// a pause, which does not end by itself. A viewer that never showed a frame says not live.
/// The sound stops with the publish, and the slot goes with it.
///
/// A socket that closes on its own reconnects with capped backoff while active. Three ends are
/// final until Retry: `ended` from the server (the stream was removed, or Live Streams turned
/// off), a refused upgrade (no such stream for this device), and a stream this device cannot
/// decode. A frame the renderer fails reconnects after the same backoff, because a new socket
/// starts at a keyframe; the third failure with no playback between them is final, so a format
/// the device cannot decode (10-bit or 4:4:4 HEVC) or broken parameter sets never loop at
/// round-trip speed. Only playback resets the backoff and that count: a socket whose frames have
/// gone to the renderer for a second with no decode failure, which would have ended the socket.
/// The renderer reports failures, never a decoded frame: its displayed pixel buffer outlives
/// `clear()`, and stays empty while it is not on screen. Audio this device cannot decode turns
/// the sound off for that publish and leaves the picture alone.
///
/// Each active period is one `app.live_stream_visit` event when it ends: the wait for its first
/// picture, its reconnects and decode failures, Retry taps, and what it showed at the end. It
/// never carries the stream's name. A period in Picture in Picture reports `surface` `pip`.
@MainActor
@Observable
final class LiveStreamPlayer {
    enum Phase: Equatable {
        /// Not active: no socket, no picture.
        case idle
        /// A socket is opening; nothing heard yet.
        case connecting
        /// A publisher is connected and the first picture has not decoded yet.
        case waiting
        /// Pictures are showing.
        case live
        /// Connected, with no publisher, and no picture from this viewer.
        case notLive
        /// Connected, with no publisher, and the last picture this viewer showed still up.
        case frozen
        /// Connected, and the stream is stopped: nothing publishes until it is resumed.
        case paused
        /// The socket dropped; another opens after a pause.
        case reconnecting
        case ended(LiveStreamEndReason)
        /// The server refused the stream: no stream of that name, or Live Streams is off.
        case unavailable
        /// The renderer failed the stream three times with no playback between: this device
        /// cannot play it.
        case undecodable
    }

    /// The viewer's sound.
    enum Sound: Equatable {
        /// Muted: no audio from the relay, no audio output, nothing on the lock screen.
        case off
        /// The stream's audio plays whenever its publish has some.
        case on
        /// Paused from the lock screen or Picture in Picture, or by an interruption: silent, and
        /// the lock screen still names the stream, so Play brings it back.
        case paused
    }

    /// Decode failures in a row, with no playback between them, that end in `.undecodable`.
    private static let decodeFailureLimit = 3
    /// How long a socket's frames play with no decode failure before the stream counts as
    /// decoding here. A failure surfaces within a frame or two of its sample.
    private static let playbackThatDecodes: Duration = .seconds(1)

    let name: String
    /// Where the viewer shows (`viewer`, `inline`), for its telemetry; `pip` reports in its place
    /// while the stream is in Picture in Picture.
    let surface: String
    private(set) var phase: Phase = .idle
    /// The picture's size from the stream's own configuration; nil before one.
    private(set) var pictureSize: CGSize?
    /// The stream shows in Picture in Picture, which keeps it streaming off screen.
    private(set) var isInPictureInPicture = false
    /// Picture in Picture's pause: no socket, and the last picture stays. Not Stop Stream.
    private(set) var isPlaybackPaused = false
    private(set) var sound: Sound
    /// The current publish carries audio (`hello`, `tracks`): the mute control shows only then.
    private(set) var hasAudio = false

    /// The sound is not playing (muted or paused): what the mute control shows.
    var isMuted: Bool { sound != .on }

    @ObservationIgnored private let open: () -> LiveStreamClient?
    /// Whether the stream's server offers Live Streams now (its switch): off, nothing connects.
    @ObservationIgnored private let isOffered: () -> Bool
    @ObservationIgnored private let reconnectDelay: (Int) -> Duration
    @ObservationIgnored private let now: () -> ContinuousClock.Instant
    @ObservationIgnored private let sleep: (Duration) async throws -> Void
    /// The sound a view starts with, and goes back to when Picture in Picture closes.
    @ObservationIgnored private let startsMuted: Bool
    @ObservationIgnored private let decoder = LiveStreamDecoder()
    @ObservationIgnored private let playout = LiveStreamPlayout()
    /// A display sink, not state: the view owns it.
    @ObservationIgnored private weak var picture: LiveStreamPictureView?
    @ObservationIgnored private var client: LiveStreamClient?
    @ObservationIgnored private var consume: Task<Void, Never>?
    @ObservationIgnored private var reconnect: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var attempt = 0
    /// Decode failures since the stream last played.
    @ObservationIgnored private var decodeFailures = 0
    /// The picture holds a frame this player showed: a publish that ends freezes it.
    @ObservationIgnored private var holdsPicture = false
    /// When this socket first handed the renderer a sample; nil before. A decode failure counts
    /// only once it has, so a late one about an earlier socket's flushed samples does not.
    @ObservationIgnored private var playingSince: ContinuousClock.Instant?
    /// The view shows the stream: on screen, in an active, unlocked scene.
    @ObservationIgnored private var shown = false
    /// The view still holds the stream, but its scene is in the background or locked.
    @ObservationIgnored private var inBackground = false
    /// The device is locked: Picture in Picture, hidden by the lock screen, wants no picture.
    @ObservationIgnored private var deviceLocked = false
    /// Streaming: shown, in Picture in Picture, or listening, and not paused there.
    @ObservationIgnored private var active = false
    /// The picture has been cleared for a socket that only listens.
    @ObservationIgnored private var listening = false
    /// The active period being measured; nil while inactive, or active on a final end.
    @ObservationIgnored private var visit: Visit?
    /// The codec of the last configuration frame.
    @ObservationIgnored private var codec: LiveStreamCodec?
    /// This socket has the publish's AAC configuration.
    @ObservationIgnored private var audioConfigured = false
    /// The sound holds the app's now-playing slot (`AudioPlayerService.claimPlayback`).
    @ObservationIgnored private var holdsSoundSlot = false
    /// The listener asked for sound (a start unmuted, Unmute, Picture in Picture, Play): the
    /// next claim stops other playback. A claim a returning publish makes on its own does not.
    @ObservationIgnored private var claimsOverOtherPlayback: Bool
    /// An interruption paused the sound; its end may resume it.
    @ObservationIgnored private var interruptedSound = false
    /// What the lock screen shows now, so it is written only when that changes.
    @ObservationIgnored private var nowPlaying: Sound?
    @ObservationIgnored private var captureReleaseObserver: UUID?
    /// Picture in Picture holds the playback session for this stream, sound or not
    /// (`preparePictureInPicture`).
    @ObservationIgnored private var holdsPictureInPictureSession = false

    /// One active period, for its `app.live_stream_visit` event.
    private struct Visit {
        let start: ContinuousClock.Instant
        /// Where the wait for the first picture began: the period's start, or the moment the
        /// stream went live after it showed not live. Nil while it is not live.
        var waitingSince: ContinuousClock.Instant?
        var firstFrameMs: Int?
        var reconnects = 0
        var decodeFailures = 0
        var configureFailures = 0
        var retries = 0

        init(at start: ContinuousClock.Instant = .now) {
            self.start = start
            waitingSince = start
        }
    }

    init(
        name: String,
        surface: String,
        startsMuted: Bool = false,
        open: @escaping () -> LiveStreamClient?,
        isOffered: @escaping () -> Bool = { true },
        reconnectDelay: ((Int) -> Duration)? = nil,
        now: @escaping () -> ContinuousClock.Instant = { .now },
        sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.name = name
        self.surface = surface
        self.startsMuted = startsMuted
        self.open = open
        self.isOffered = isOffered
        self.reconnectDelay = reconnectDelay ?? Self.reconnectDelay(attempt:)
        self.now = now
        self.sleep = sleep
        sound = startsMuted ? .off : .on
        claimsOverOtherPlayback = !startsMuted
    }

    isolated deinit {
        if let captureReleaseObserver { VoiceInputManager.shared.removeCaptureReleaseObserver(captureReleaseObserver) }
        // A view lets go before it goes; this is for one that did not. The slot's weak hold on
        // this player is already empty here, so only the lock screen needs clearing.
        if holdsSoundSlot { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
    }

    /// The backoff before reconnect attempt `attempt` (from 1).
    nonisolated static func reconnectDelay(attempt: Int) -> Duration {
        switch attempt {
        case ...1: .milliseconds(500)
        case 2: .seconds(1)
        case 3: .seconds(2)
        case 4: .seconds(4)
        default: .seconds(8)
        }
    }

    func attach(_ picture: LiveStreamPictureView) {
        self.picture = picture
        picture.onDecodeFailed = { [weak self] in self?.decodeFailed() }
    }

    /// On screen in an active scene, or not. `inBackground`: not shown only because the scene is
    /// in the background or locked; the view still holds the stream, so sound that plays goes on.
    func setActive(_ isActive: Bool, inBackground: Bool = false) {
        shown = isActive
        self.inBackground = inBackground && !isActive
        refresh()
    }

    /// The viewer's mute control. Unmuted, the stream's sound takes the app's playback slot.
    func setMuted(_ muted: Bool) {
        if muted {
            sound = .off
        } else if sound != .on {
            sound = .on
            claimsOverOtherPlayback = true
        }
        interruptedSound = false
        refresh()
    }

    /// Picture in Picture started or closed. Closed, it lets go of the stream unless its view
    /// shows it, forgets its pause, and drops the picture its pause or a card kept. Its time is a visit of its own (`surface` `pip`): the
    /// view's visit ends where it starts, and a view that still shows the stream when it closes
    /// starts another. It plays with sound; a view that starts muted is muted again after.
    func setPictureInPicture(_ isOn: Bool) {
        guard isOn != isInPictureInPicture else { return }
        endVisit()
        isInPictureInPicture = isOn
        if isOn, sound == .off {
            sound = .on
            claimsOverOtherPlayback = true
        }
        if !isOn {
            if isPlaybackPaused, sound == .paused { sound = .on }
            isPlaybackPaused = false
            if startsMuted { sound = .off }
        }
        refresh()
        if !isOn, !active || picture?.showsCard == true {
            // What the window kept goes with it: its pause kept the last picture for a view that
            // is gone, and its card stood in for the frame. A view that still shows the stream
            // then has no frame to freeze on. A playing stream is left alone: a flush mid-stream
            // fails the frames after it.
            clearPicture()
            if phase == .frozen { phase = .notLive }
        }
        if active, !isFinal, visit == nil { visit = Visit(at: now()) }
    }

    /// Takes the playback audio session for Picture in Picture before it starts. AVKit offers
    /// Picture in Picture only to an app whose `.playback` session is active, and a stream with no
    /// sound never activates one for its own sound: without this its window never becomes possible
    /// and a start does nothing, with no error. False when the session cannot be had.
    func preparePictureInPicture() -> Bool {
        guard Self.activateSession() else { return false }
        holdsPictureInPictureSession = true
        return true
    }

    /// Picture in Picture let go of the stream, or never started: the session goes back to
    /// other apps unless sound in the app still plays on it.
    func releasePictureInPictureSession() {
        guard holdsPictureInPictureSession else { return }
        holdsPictureInPictureSession = false
        guard !holdsSoundSlot, AudioPlayerService.externalPlaybackOwner == nil,
              AudioPlayerService.activePlaybackOwner?.hasActivePlayback != true else { return }
        Self.deactivateSession()
    }

    /// The device locked or unlocked, as Picture in Picture hears it
    /// (`LiveStreamPictureInPicture`). Only Picture in Picture reads it: a view's scene leaves
    /// the foreground when the device locks.
    func setDeviceLocked(_ locked: Bool) {
        guard locked != deviceLocked else { return }
        deviceLocked = locked
        refresh()
    }

    /// Picture in Picture's pause and play; nothing outside it. Its pause pauses the sound too.
    func setPlaybackPaused(_ paused: Bool) {
        guard isInPictureInPicture else { return }
        isPlaybackPaused = paused
        if paused, sound == .on { sound = .paused }
        if !paused, sound == .paused { sound = .on }
        refresh()
    }

    /// Everything that follows the inputs: the socket, the tracks it carries, and the sound.
    private func refresh() {
        updateActive()
        updateTracks()
        updateSound()
    }

    /// The picture is wanted: on screen, or in Picture in Picture while the device is unlocked.
    private var wantsVideo: Bool { shown || (isInPictureInPicture && !deviceLocked) }

    /// The view or Picture in Picture still holds the stream, though nothing shows its picture.
    private var holdsStream: Bool { inBackground || isInPictureInPicture }

    private func updateActive() {
        let listens = holdsStream && sound == .on && hasAudio
        let streams = (wantsVideo || listens) && !isPlaybackPaused
        if streams != active {
            active = streams
            if streams {
                if !isFinal {
                    visit = Visit(at: now())
                    start()
                }
            } else {
                endVisit()
                // A pause keeps the last picture in the Picture in Picture window.
                stop(clearingPicture: !isPlaybackPaused)
                if !isFinal { phase = .idle }
            }
        }
        // Listening: the picture goes, as it does for any view off screen, and comes back from
        // the next keyframe group the socket gets once the view shows it again.
        let listening = active && !wantsVideo
        guard listening != self.listening else { return }
        self.listening = listening
        guard listening else { return }
        clearPicture()
        decoder.reset()
        if phase == .live { phase = .waiting }
        if phase == .frozen { phase = .notLive }
    }

    /// The socket carries the picture while it is wanted, and the audio while the sound is on.
    private func updateTracks() {
        client?.subscribe(LiveStreamSubscription(video: wantsVideo, audio: sound == .on))
    }

    /// The now-playing slot, the audio renderer, and the audio session follow the sound.
    private func updateSound() {
        let holds = hasAudio && sound != .off && (wantsVideo || holdsStream)
        if holds != holdsSoundSlot {
            if holds {
                if !claimsOverOtherPlayback, AudioPlayerService.activePlaybackOwner?.isPlaybackActiveForCapture == true {
                    // A publish came back while something else plays: that stays, muted here.
                    sound = .off
                    return refresh()
                }
                claimsOverOtherPlayback = false
                holdsSoundSlot = true
                AudioPlayerService.claimPlayback(for: self)
                observeCaptureRelease()
            } else {
                holdsSoundSlot = false
                let owned = AudioPlayerService.externalPlaybackOwner === self
                AudioPlayerService.releasePlayback(for: self)
                if let captureReleaseObserver { VoiceInputManager.shared.removeCaptureReleaseObserver(captureReleaseObserver) }
                captureReleaseObserver = nil
                nowPlaying = nil
                playout.setSound(false)
                // Picture in Picture still needs the session after the sound ends.
                if owned, !holdsPictureInPictureSession { Self.deactivateSession() }
            }
        }
        let audible = holds && sound == .on && active && audioConfigured && !playout.audioFailed
        if audible != playout.soundOn {
            if audible, !Self.activateSession() {
                sound = .paused
                return refresh()
            }
            playout.setSound(audible)
        }
        if holds, nowPlaying != sound {
            nowPlaying = sound
            writeNowPlaying()
        }
    }

    /// The lock screen and Control Center: the stream's name, live, playing or paused.
    private func writeNowPlaying() {
        guard AudioPlayerService.externalPlaybackOwner === self else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: name,
            MPMediaItemPropertyArtist: String(localized: "Live stream"),
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyPlaybackRate: sound == .on ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
    }

    /// The playback session, as the app's other media take it (`MediaPlaybackAudioSession`);
    /// during dictation the stream plays on the capture session's route instead.
    private static func activateSession() -> Bool {
        guard MediaPlaybackAudioSession.prepareSharedSession() else { return false }
        guard !VoiceInputManager.shared.ownsCaptureAudioSession else { return true }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            return true
        } catch {
            logger.warning("Live stream sound could not start: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Other apps' audio comes back once the stream's sound is done.
    private static func deactivateSession() {
        let session = AVAudioSession.sharedInstance()
        guard !VoiceInputManager.shared.ownsCaptureAudioSession, session.category == .playback else { return }
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// After dictation, sound that still plays gets the playback route back.
    private func observeCaptureRelease() {
        guard captureReleaseObserver == nil else { return }
        captureReleaseObserver = VoiceInputManager.shared.observeCaptureRelease(
            isPlaybackActive: { [weak self] in self?.playout.soundOn == true },
            restorePlaybackSession: { Self.activateSession() }
        )
    }

    /// Starts again after an end, a refusal, or a stream that would not decode.
    func retry() {
        attempt = 0
        decodeFailures = 0
        guard active else {
            phase = .idle
            return
        }
        // A view that opened on a final end measures from its Retry.
        if visit == nil { visit = Visit(at: now()) }
        visit?.retries += 1
        start()
    }

    private func endVisit() {
        guard let visit else { return }
        self.visit = nil
        Telemetry.record(AppLiveStreamVisit(
            durationMs: Double(visit.start.elapsedMs(until: now())),
            firstFrameMs: visit.firstFrameMs.map(Double.init),
            reconnects: visit.reconnects,
            decodeFailures: visit.decodeFailures,
            configureFailures: visit.configureFailures,
            retries: visit.retries,
            result: Self.visitResult(phase),
            surface: isInPictureInPicture ? "pip" : surface,
            videoCodec: codec?.telemetryCodec
        ))
    }

    /// What the viewer showed when a view ended. An active viewer is never idle; one that is
    /// counts as still connecting.
    private static func visitResult(_ phase: Phase) -> AppLiveStreamVisit.Result {
        switch phase {
        case .idle, .connecting: .connecting
        case .waiting: .waiting
        case .live: .live
        case .notLive, .frozen: .notLive
        case .paused: .paused
        case .reconnecting: .reconnecting
        case .ended: .ended
        case .unavailable: .unavailable
        case .undecodable: .undecodable
        }
    }

    private var isFinal: Bool {
        switch phase {
        case .ended, .unavailable, .undecodable: true
        default: false
        }
    }

    /// A new socket. The last picture stays up until the new one's first frame replaces it.
    private func start() {
        stop(clearingPicture: false)
        guard isOffered() else {
            clearPicture()
            phase = .ended(.off)
            return
        }
        generation += 1
        let current = generation
        phase = .connecting
        guard let client = open() else {
            scheduleReconnect(current)
            return
        }
        self.client = client
        let events = client.connect()
        updateTracks()
        consume = Task { [weak self] in
            for await event in events {
                guard let self, current == self.generation else { return }
                self.handle(event, generation: current)
            }
        }
    }

    private func stop(clearingPicture: Bool) {
        generation += 1
        reconnect?.cancel()
        reconnect = nil
        consume?.cancel()
        consume = nil
        client?.disconnect()
        client = nil
        decoder.reset()
        playout.reset()
        audioConfigured = false
        playingSince = nil
        if clearingPicture { clearPicture() }
    }

    private func clearPicture() {
        picture?.clear()
        holdsPicture = false
    }

    /// The renderer failed this socket's frames: it needs a flush, and a new socket, after the
    /// backoff, starts at the cached keyframe. Failures in a row with no playback between them
    /// end at `.undecodable`.
    private func decodeFailed() {
        guard active, !isFinal, playingSince != nil else { return }
        decodeFailures += 1
        visit?.decodeFailures += 1
        stop(clearingPicture: true)
        if decodeFailures >= Self.decodeFailureLimit {
            phase = .undecodable
        } else {
            scheduleReconnect(generation)
        }
        updateSound()
    }

    private func handle(_ event: LiveStreamClient.Event, generation current: Int) {
        switch event {
        case .control(.hello(_, let live, let paused, let audio)):
            publishChanged(live: live, paused: paused, audio: live && audio)
        case .control(.state(let live, let paused)):
            // A publish starts without audio, and takes its audio with it when it ends.
            publishChanged(live: live, paused: paused, audio: false)
        case .control(.tracks(let audio)):
            hasAudio = audio
            refresh()
        case .control(.ended(let reason)):
            stop(clearingPicture: true)
            phase = .ended(reason)
            hasAudio = false
            refresh()
        case .control:
            break
        case .frame(let header, let data):
            let payload = data[(data.startIndex + header.payloadOffset)...]
            switch header.track {
            case .video:
                // A socket that only listens may still get a group sent before it said so: a
                // picture decoded in the background fails.
                if wantsVideo { show(header, payload: payload) }
            case .aac:
                hear(header, payload: payload)
            }
        case .closed(let refused):
            client = nil
            consume = nil
            if refused {
                stop(clearingPicture: true)
                phase = .unavailable
                hasAudio = false
                refresh()
            } else {
                scheduleReconnect(current)
            }
        }
    }

    /// A `hello` or `state`: the publish, the stream's pause, and whether it has audio now.
    private func publishChanged(live: Bool, paused: Bool, audio: Bool) {
        decoder.reset()
        // The next publish's clock starts over, from its own first frame.
        playout.reset()
        playout.timePicture(nil)
        audioConfigured = false
        hasAudio = audio
        if paused {
            clearPicture()
            phase = .paused
            visit?.waitingSince = nil
        } else if live {
            if phase != .live { phase = .waiting }
            if visit?.waitingSince == nil { visit?.waitingSince = now() }
        } else if holdsPicture {
            // No flush: the next publish starts at a keyframe (the decoder was reset), as a
            // new socket's does, and its first frame replaces this one.
            phase = .frozen
            visit?.waitingSince = nil
        } else {
            clearPicture()
            phase = .notLive
            visit?.waitingSince = nil
        }
        refresh()
    }

    private func show(_ header: LiveStreamFrameHeader, payload: Data) {
        if header.config {
            guard case .video(let codec) = header.track else { return }
            self.codec = codec
            if decoder.configure(codec: codec, record: payload) {
                pictureSize = decoder.dimensions
            } else {
                // Its frames never decode: the view waits, and the visit says why.
                visit?.configureFailures += 1
            }
            return
        }
        // With audio, the picture runs on the sound's clock; without, it shows as it decodes.
        let timed = hasAudio
        playout.timePicture(timed ? picture?.videoRenderer : nil)
        guard let sample = decoder.sampleBuffer(header: header, payload: payload, timed: timed) else { return }
        if timed {
            playout.arrived(
                CMTime(value: Int64(header.dts), timescale: 1000),
                presentation: CMSampleBufferGetPresentationTimeStamp(sample),
                audio: false,
                serverTimeMs: header.serverTimeMs
            )
        }
        let now = self.now()
        if let playingSince {
            // The stream decodes here, so the backoff and the failure count start over. A hello
            // is not enough: a stream this device cannot decode connects, and fails, every time.
            if now - playingSince >= Self.playbackThatDecodes {
                attempt = 0
                decodeFailures = 0
            }
        } else {
            playingSince = now
        }
        guard picture?.enqueue(sample) != false else {
            decodeFailed()
            return
        }
        pictureSize = decoder.dimensions
        holdsPicture = picture != nil
        phase = .live
        if let waitingSince = visit?.waitingSince, visit?.firstFrameMs == nil {
            visit?.firstFrameMs = waitingSince.elapsedMs(until: now)
        }
    }

    /// AAC: its configuration, or a frame for the clock and, while the sound plays, the speaker.
    private func hear(_ header: LiveStreamFrameHeader, payload: Data) {
        if header.config {
            audioConfigured = playout.configureAudio(record: payload)
            if !audioConfigured {
                logger.warning("Live stream audio configuration this device cannot read; playing without sound")
            }
            updateSound()
            return
        }
        guard audioConfigured, let sample = playout.audioSample(header: header, payload: payload) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        playout.arrived(time, presentation: time, audio: true, serverTimeMs: header.serverTimeMs)
        if !playout.enqueueAudio(sample) {
            logger.warning("Live stream audio did not decode; playing without sound")
            updateSound()
        }
    }

    private func scheduleReconnect(_ current: Int) {
        guard active, current == generation else { return }
        attempt += 1
        visit?.reconnects += 1
        phase = .reconnecting
        let delay = reconnectDelay(attempt)
        let sleep = self.sleep
        reconnect = Task { [weak self] in
            try? await sleep(delay)
            guard let self, !Task.isCancelled, current == self.generation, self.active else { return }
            self.start()
        }
    }
}

// The lock screen and the audio session reach the sound that holds the app's playback slot.
extension LiveStreamPlayer: ExternalPlaybackOwner {
    func yieldPlayback() {
        // Other playback has the slot and the session now: leave both to it.
        holdsSoundSlot = false
        nowPlaying = nil
        if let captureReleaseObserver { VoiceInputManager.shared.removeCaptureReleaseObserver(captureReleaseObserver) }
        captureReleaseObserver = nil
        playout.setSound(false)
        sound = .off
        refresh()
    }

    func remotePlay() {
        interruptedSound = false
        claimsOverOtherPlayback = true
        if isInPictureInPicture, isPlaybackPaused { return setPlaybackPaused(false) }
        guard sound != .on else { return }
        sound = .on
        refresh()
    }

    func remotePause() {
        interruptedSound = false
        if isInPictureInPicture { return setPlaybackPaused(true) }
        guard sound == .on else { return }
        sound = .paused
        refresh()
    }

    func remoteStop() {
        setMuted(true)
    }

    var isRemotePaused: Bool { sound != .on || isPlaybackPaused }

    func handleInterruption(_ type: AVAudioSession.InterruptionType, options: AVAudioSession.InterruptionOptions) {
        switch type {
        case .began:
            guard sound == .on else { return }
            sound = .paused
            interruptedSound = true
            refresh()
        case .ended:
            guard interruptedSound else { return }
            interruptedSound = false
            guard options.contains(.shouldResume), sound == .paused else { return }
            sound = .on
            refresh()
        @unknown default:
            break
        }
    }

    func handleOutputRouteLost() {
        interruptedSound = false
        guard sound == .on else { return }
        sound = .paused
        refresh()
    }
}

private extension LiveStreamCodec {
    var telemetryCodec: TelemetryTag.VideoCodec {
        switch self {
        case .h264: .h264
        case .hevc: .hevc
        }
    }
}
