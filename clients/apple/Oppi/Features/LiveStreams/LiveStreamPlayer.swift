import CoreMedia
import Foundation
import Observation

/// One viewer of one live stream: the socket while the viewer is active, the decoder, and the
/// phase its screen shows. The full-screen viewer and the Markdown embed each own one.
///
/// Active means on screen in an active scene; the view decides that (`setActive`). Inactive,
/// the socket closes and the picture is removed, so nothing streams off screen or in the
/// background and the App Switcher snapshot shows no frame. Active again, a new socket starts at
/// the relay's cached keyframe group, so the picture is back within a round trip.
///
/// Picture in Picture holds the stream (`setPictureInPicture`): while it shows there, it streams
/// whether or not its view is on screen or the app is active, until Picture in Picture closes.
/// Its pause closes the socket and keeps the last picture; its play opens another.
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
/// `clear()`, and stays empty while it is not on screen.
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

    @ObservationIgnored private let open: () -> LiveStreamClient?
    /// Whether the stream's server offers Live Streams now (its switch): off, nothing connects.
    @ObservationIgnored private let isOffered: () -> Bool
    @ObservationIgnored private let decoder = LiveStreamDecoder()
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
    /// Streaming: shown or in Picture in Picture, and not paused there.
    @ObservationIgnored private var active = false
    /// The active period being measured; nil while inactive, or active on a final end.
    @ObservationIgnored private var visit: Visit?
    /// The codec of the last configuration frame.
    @ObservationIgnored private var codec: LiveStreamCodec?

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
        open: @escaping () -> LiveStreamClient?,
        isOffered: @escaping () -> Bool = { true }
    ) {
        self.name = name
        self.surface = surface
        self.open = open
        self.isOffered = isOffered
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

    /// On screen in an active scene, or not.
    func setActive(_ isActive: Bool) {
        shown = isActive
        updateActive()
    }

    /// Picture in Picture started or closed. Closed, it lets go of the stream unless its view
    /// shows it, forgets its pause, and drops the picture its pause or a card kept. Its time is a visit of its own (`surface` `pip`): the
    /// view's visit ends where it starts, and a view that still shows the stream when it closes
    /// starts another.
    func setPictureInPicture(_ isOn: Bool) {
        guard isOn != isInPictureInPicture else { return }
        endVisit()
        isInPictureInPicture = isOn
        if !isOn { isPlaybackPaused = false }
        updateActive()
        if !isOn, !active || picture?.showsCard == true {
            // What the window kept goes with it: its pause kept the last picture for a view that
            // is gone, and its card stood in for the frame. A view that still shows the stream
            // then has no frame to freeze on. A playing stream is left alone: a flush mid-stream
            // fails the frames after it.
            clearPicture()
            if phase == .frozen { phase = .notLive }
        }
        if active, !isFinal, visit == nil { visit = Visit() }
    }

    /// Picture in Picture's pause and play; nothing outside it.
    func setPlaybackPaused(_ paused: Bool) {
        guard isInPictureInPicture else { return }
        isPlaybackPaused = paused
        updateActive()
    }

    private func updateActive() {
        let streams = (shown || isInPictureInPicture) && !isPlaybackPaused
        guard streams != active else { return }
        active = streams
        if streams {
            if !isFinal {
                visit = Visit()
                start()
            }
        } else {
            endVisit()
            // A pause keeps the last picture in the Picture in Picture window.
            stop(clearingPicture: !isPlaybackPaused)
            if !isFinal { phase = .idle }
        }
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
        if visit == nil { visit = Visit() }
        visit?.retries += 1
        start()
    }

    private func endVisit() {
        guard let visit else { return }
        self.visit = nil
        Telemetry.record(AppLiveStreamVisit(
            durationMs: Double(visit.start.elapsedMs()),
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
    }

    private func handle(_ event: LiveStreamClient.Event, generation current: Int) {
        switch event {
        case .control(.hello(_, let live, let paused)), .control(.state(let live, let paused)):
            decoder.reset()
            if paused {
                clearPicture()
                phase = .paused
                visit?.waitingSince = nil
            } else if live {
                if phase != .live { phase = .waiting }
                if visit?.waitingSince == nil { visit?.waitingSince = .now }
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
        case .control(.ended(let reason)):
            stop(clearingPicture: true)
            phase = .ended(reason)
        case .control:
            break
        case .frame(let header, let data):
            show(header, payload: data[(data.startIndex + header.payloadOffset)...])
        case .closed(let refused):
            client = nil
            consume = nil
            if refused {
                stop(clearingPicture: true)
                phase = .unavailable
            } else {
                scheduleReconnect(current)
            }
        }
    }

    private func show(_ header: LiveStreamFrameHeader, payload: Data) {
        if header.config {
            codec = header.codec
            if decoder.configure(codec: header.codec, record: payload) {
                pictureSize = decoder.dimensions
            } else {
                // Its frames never decode: the view waits, and the visit says why.
                visit?.configureFailures += 1
            }
            return
        }
        guard let sample = decoder.sampleBuffer(header: header, payload: payload) else { return }
        let now = ContinuousClock.now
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

    private func scheduleReconnect(_ current: Int) {
        guard active, current == generation else { return }
        attempt += 1
        visit?.reconnects += 1
        phase = .reconnecting
        let delay = Self.reconnectDelay(attempt: attempt)
        reconnect = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, current == self.generation, self.active else { return }
            self.start()
        }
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
