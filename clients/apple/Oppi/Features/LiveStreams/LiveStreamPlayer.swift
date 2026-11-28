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
/// A socket that closes on its own reconnects with capped backoff while active. Two ends are
/// final until Retry: `ended` from the server (the stream was removed, or Live Streams turned
/// off) and a refused upgrade (no such stream for this device). A frame the renderer cannot
/// decode reconnects too, because a new socket starts at a keyframe.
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
        /// Connected, with no publisher.
        case notLive
        /// The socket dropped; another opens after a pause.
        case reconnecting
        case ended(LiveStreamEndReason)
        /// The server refused the stream: no stream of that name, or Live Streams is off.
        case unavailable
    }

    let name: String
    private(set) var phase: Phase = .idle
    /// The picture's size from the stream's own configuration; nil before one.
    private(set) var pictureSize: CGSize?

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
    @ObservationIgnored private var active = false

    init(name: String, open: @escaping () -> LiveStreamClient?, isOffered: @escaping () -> Bool = { true }) {
        self.name = name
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
        picture.onDecodeFailed = { [weak self] in self?.restart() }
    }

    /// On screen in an active scene, or not.
    func setActive(_ isActive: Bool) {
        guard isActive != active else { return }
        active = isActive
        if isActive {
            if !isFinal { start() }
        } else {
            stop(clearingPicture: true)
            if !isFinal { phase = .idle }
        }
    }

    /// Starts again after an end or a refusal.
    func retry() {
        attempt = 0
        if active { start() } else { phase = .idle }
    }

    private var isFinal: Bool {
        switch phase {
        case .ended, .unavailable: true
        default: false
        }
    }

    /// A new socket. The last picture stays up until the new one's first frame replaces it.
    private func start() {
        stop(clearingPicture: false)
        guard isOffered() else {
            picture?.clear()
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
        if clearingPicture { picture?.clear() }
    }

    /// A frame the renderer failed: it needs a flush, and a new socket starts at the cached
    /// keyframe.
    private func restart() {
        guard active, !isFinal else { return }
        picture?.clear()
        start()
    }

    private func handle(_ event: LiveStreamClient.Event, generation current: Int) {
        switch event {
        case .control(.hello(_, let live)), .control(.state(let live)):
            attempt = 0
            decoder.reset()
            if live {
                if phase != .live { phase = .waiting }
            } else {
                picture?.clear()
                phase = .notLive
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
            if decoder.configure(codec: header.codec, record: payload) { pictureSize = decoder.dimensions }
            return
        }
        guard let sample = decoder.sampleBuffer(header: header, payload: payload) else { return }
        guard picture?.enqueue(sample) != false else {
            restart()
            return
        }
        pictureSize = decoder.dimensions
        attempt = 0
        phase = .live
    }

    private func scheduleReconnect(_ current: Int) {
        guard active, current == generation else { return }
        attempt += 1
        phase = .reconnecting
        let delay = Self.reconnectDelay(attempt: attempt)
        reconnect = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, current == self.generation, self.active else { return }
            self.start()
        }
    }
}
