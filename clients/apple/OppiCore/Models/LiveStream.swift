import Foundation

/// The live stream lane, `WS /media/v1/streams/{name}` (`protocol/live-streams.json`): a local
/// program publishes RTMP to the server, and a paired device watches it here, view only. Text
/// frames are control (`LiveStreamServerMessage`, and the app's `LiveStreamSubscription`); binary
/// frames are a 24-byte header (`LiveStreamFrameHeader`), then a decoder configuration record or
/// one access unit, of the video or of its AAC audio.
enum LiveStreamWire {
    static let pathPrefix = "/media/v1/streams"
    static let version: UInt8 = 1
    static let headerBytes = 24
    static let flagKeyframe: UInt8 = 1 << 0
    static let flagConfig: UInt8 = 1 << 1

    /// A stream name as the server takes one: 1–32 lowercase letters, digits and hyphens,
    /// starting with a letter or digit.
    static func isValidName(_ name: String) -> Bool {
        guard let first = name.utf8.first, (1...32).contains(name.utf8.count),
              isLowerAlphanumeric(first) else { return false }
        return name.utf8.allSatisfy { isLowerAlphanumeric($0) || $0 == UInt8(ascii: "-") }
    }

    private static func isLowerAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}

/// The live stream a tool result names in `details.liveStream` (`{ name, label? }`): the stream that
/// shows that tool's work as it runs, on the session's server. Any extension's tool may name one;
/// what shows it is the timeline (`TimelineLiveStreamTail`), never a check of the tool's name.
struct ToolLiveStream: Hashable, Sendable {
    let name: String
    /// What to call it: the result's `label`, else the stream's name.
    let label: String

    /// Nil without `details.liveStream`, or for a name the server would not take.
    static func from(details: JSONValue?) -> Self? {
        guard let stream = details?.objectValue?["liveStream"]?.objectValue,
              let name = stream["name"]?.stringValue, LiveStreamWire.isValidName(name) else { return nil }
        let label = stream["label"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self(name: name, label: label.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) } ?? name)
    }
}

/// The video codec a stream carries.
enum LiveStreamCodec: String, Sendable, Equatable {
    case h264
    case hevc
}

/// What a frame carries, as its header names it by number: video of a codec, or AAC audio, the
/// one audio codec the lane carries.
enum LiveStreamTrack: Sendable, Equatable {
    case video(LiveStreamCodec)
    case aac

    init?(wireID: UInt8) {
        switch wireID {
        case 1: self = .video(.h264)
        case 2: self = .video(.hevc)
        case 3: self = .aac
        default: return nil
        }
    }
}

/// A binary frame's header. A later version may grow the header: the payload starts at
/// `payloadOffset`, the size the frame states.
struct LiveStreamFrameHeader: Equatable, Sendable {
    var track: LiveStreamTrack
    /// Every AAC frame is one: it decodes without the frames before it.
    var keyframe: Bool
    /// The payload is a decoder configuration record (`avcC`, `hvcC`, or AAC's
    /// AudioSpecificConfig), not an access unit.
    var config: Bool
    /// Frames of one publish's track, from 0; a gap is a frame the relay dropped.
    var sequence: UInt32
    /// Epoch ms when the server's relay received the frame.
    var serverTimeMs: UInt64
    /// The publisher's decode timestamp, in ms.
    var dts: UInt32
    /// Composition offset in ms: presentation = `dts + cts`.
    var cts: Int32
    var payloadOffset: Int

    /// Nil for a frame of another version, a codec this build does not know, or one shorter
    /// than its header. A build that predates audio returns nil for AAC, and so skips it.
    static func parse(_ frame: Data) -> Self? {
        guard frame.count >= LiveStreamWire.headerBytes else { return nil }
        let base = frame.startIndex
        func u32(_ at: Int) -> UInt32 {
            frame[base + at ..< base + at + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }
        let size = Int(frame[base + 2])
        guard frame[base] == LiveStreamWire.version, size >= LiveStreamWire.headerBytes, size <= frame.count,
              let track = LiveStreamTrack(wireID: frame[base + 3]) else { return nil }
        let flags = frame[base + 1]
        return Self(
            track: track,
            keyframe: flags & LiveStreamWire.flagKeyframe != 0,
            config: flags & LiveStreamWire.flagConfig != 0,
            sequence: u32(4),
            serverTimeMs: UInt64(u32(8)) << 32 | UInt64(u32(12)),
            dts: u32(16),
            cts: Int32(bitPattern: u32(20)),
            payloadOffset: size
        )
    }
}

/// Why the server ended a viewer's stream for good.
enum LiveStreamEndReason: String, Sendable, Equatable {
    /// The owner removed the stream.
    case removed
    /// The server's Live Streams switch is off.
    case off
}

/// A control frame of the lane.
enum LiveStreamServerMessage: Decodable, Equatable, Sendable {
    /// First frame: whether a publisher is connected now, whether the stream is paused
    /// (stopped: nothing publishes until it is resumed), and whether the publish carries audio
    /// (false from a server that predates audio).
    case hello(name: String, live: Bool, paused: Bool, audio: Bool)
    /// The publisher connected or left, or the stream was paused or resumed. A paused
    /// stream keeps its viewers. A publish starts without audio.
    case state(live: Bool, paused: Bool)
    /// The publish's audio came after `hello` or the `state` that said it went live.
    case tracks(audio: Bool)
    /// Terminal: the socket closes next and the app does not reconnect.
    case ended(LiveStreamEndReason)
    case authRenewResult(StreamAuthRenewResult)
    case unknown

    private enum Keys: String, CodingKey { case type, name, live, paused, reason, audio }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        switch try container.decode(String.self, forKey: .type) {
        case "hello":
            self = .hello(
                name: try container.decode(String.self, forKey: .name),
                live: try container.decode(Bool.self, forKey: .live),
                paused: try container.decode(Bool.self, forKey: .paused),
                audio: try container.decodeIfPresent(Bool.self, forKey: .audio) ?? false
            )
        case "tracks":
            self = .tracks(audio: try container.decode(Bool.self, forKey: .audio))
        case "state":
            self = .state(
                live: try container.decode(Bool.self, forKey: .live),
                paused: try container.decode(Bool.self, forKey: .paused)
            )
        case "ended":
            let reason = try container.decode(String.self, forKey: .reason)
            // A reason this build does not know still ends the stream; say only that it is gone.
            self = .ended(LiveStreamEndReason(rawValue: reason) ?? .removed)
        case "auth_renew_result":
            self = .authRenewResult(try StreamAuthRenewResult(from: decoder))
        default:
            self = .unknown
        }
    }
}

/// Who started a stream or its publish (`LiveStreamOrigin` on the server): the owner, a session's
/// tool call (`oppi stream add` or `show`), or a plugin publishing from a session.
struct LiveStreamOrigin: Decodable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case owner, session, plugin
        /// A kind a newer server names: who it is stays unsaid.
        case unknown
    }

    let kind: Kind
    let sessionId: String?
    /// The session's name now.
    let sessionName: String?
    /// The Agent the session runs.
    let agentName: String?

    init(kind: Kind, sessionId: String? = nil, sessionName: String? = nil, agentName: String? = nil) {
        self.kind = kind
        self.sessionId = sessionId
        self.sessionName = sessionName
        self.agentName = agentName
    }

    private enum Keys: String, CodingKey { case kind, sessionId, sessionName, agentName }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        self.kind = switch kind {
        case "owner": .owner
        case "session": .session
        case "plugin": .plugin
        default: .unknown
        }
        sessionId = try container.decodeIfPresent(String.self, forKey: .sessionId)
        sessionName = try container.decodeIfPresent(String.self, forKey: .sessionName)
        agentName = try container.decodeIfPresent(String.self, forKey: .agentName)
    }
}

/// The tracks this viewer wants from now on (`subscribe`, app → server). Before it sends one the
/// relay sends video and no audio, as it does to a build that predates audio.
struct LiveStreamSubscription: Encodable, Equatable, Sendable {
    private let type = "subscribe"
    var video: Bool
    var audio: Bool

    init(video: Bool, audio: Bool) {
        self.video = video
        self.audio = audio
    }
}

/// One stream as a paired device lists it (`GET /media/v1/streams`): never its publish key.
struct LiveStreamSummary: Decodable, Equatable, Sendable {
    let name: String
    /// A publisher is connected.
    let live: Bool
    /// Stopped: nothing publishes until it is resumed.
    let paused: Bool
    let viewers: Int
    /// Who added the stream; nil from a server that predates it, or for a stream added before.
    var origin: LiveStreamOrigin?
    /// While `live`: who started this publish.
    var publisher: LiveStreamOrigin?
}

/// `GET /media/v1/streams` as a device reads it.
struct LiveStreamList: Decodable, Equatable, Sendable {
    let streams: [LiveStreamSummary]
}
