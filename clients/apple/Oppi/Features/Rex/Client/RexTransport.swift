import Foundation

/// The Rex pane a terminal shows: a block in a session on the host's Rex
/// server, and what to call it. A terminal stands for the whole session; this
/// is the pane it opens on, and the one it reopens on after a reconnect.
struct RexPaneTarget: Hashable, Sendable {
    let sessionID: String
    let blockID: String
    /// The pane's name in the list (`claude`, a terminal title), for the
    /// terminal's label and the switcher.
    let label: String
}

enum RexClientError: Error, Equatable, LocalizedError {
    case notRunning
    case notInstalled
    case bridgeMissing
    /// Plain HTTP to Rex with no route onto the tailnet: it would cross
    /// another network unencrypted, so nothing is sent.
    case noTailnetRoute
    case connectionClosed
    /// The stream under the socket failed, and why (a network error, or the
    /// signal that ended the bridge).
    case lost(String)
    case timedOut
    /// The server answered a request with an error.
    case refused(code: String, message: String)
    case unreadable(String)
    /// Rex shares no API revision with this build and closed the hello (1008),
    /// with its reason, which names the side to update.
    case incompatible(String)
    /// An error from a Rex that welcomed this client, with which Rex it is
    /// (`RexServerIdentity.label`).
    indirect case at(Self, rex: String)

    var errorDescription: String? {
        switch self {
        case .notRunning: "Rex is not running on this host."
        case .notInstalled: "Rex is not installed on this host."
        case .bridgeMissing: "The host's rex is too old to bridge to Rex (rex __internal dial-stdio), and it has no nc that can reach Rex's socket (nc -U)."
        case .noTailnetRoute: "This device is not on the tailnet, and this Rex speaks plain HTTP that only Tailscale encrypts. Connect Tailscale, then try again."
        case .connectionClosed: "The connection to Rex closed."
        case .lost(let reason): "The connection to Rex was lost: \(reason)"
        case .timedOut: "Rex did not answer in time."
        case .refused(_, let message): "Rex refused: \(message)"
        case .unreadable(let detail): "Rex sent something Oppi cannot read: \(detail)"
        case .incompatible(let reason):
            "Oppi works with Rex API revisions \(RexControl.minimumRevision) to \(RexControl.apiRevision), and this Rex speaks none of them. Rex said: \(reason)"
        case .at(let error, let rex): (error.errorDescription ?? "Rex failed.") + " (\(rex))"
        }
    }
}

/// Which Rex a connection talks to: its version and the API revision this
/// connection uses. A Rex terminal's error and compatibility copy names it,
/// because Rex's beta changes its wire without notice: the person can tell
/// a Rex that changed from an Oppi that broke.
struct RexServerIdentity: Equatable, Sendable {
    /// `server.version`'s `rex_version`, such as `0.1.0-preview.25`.
    var version: String?
    /// The revision the welcome chose for this connection.
    var revision: Int?
    /// The newest revision the server speaks, when newer than `revision`.
    var serverRevision: Int?

    init(version: String? = nil, revision: Int? = nil, serverRevision: Int? = nil) {
        self.version = version
        self.revision = revision
        self.serverRevision = serverRevision
    }

    /// The revisions a welcomed control connection reports.
    init(control: RexControl) {
        self.init(revision: control.negotiatedRevision, serverRevision: control.serverRevision)
    }

    /// "Rex 0.1.0-preview.25, API 24", with "of 26" when the server speaks a
    /// newer revision than this build; nil when nothing is known yet.
    var label: String? {
        var parts: [String] = []
        if let version { parts.append("Rex \(version)") }
        if let revision {
            let newer = serverRevision.flatMap { $0 > revision ? " of \($0)" : nil } ?? ""
            parts.append(version == nil ? "Rex API \(revision)\(newer)" : "API \(revision)\(newer)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// `reason`, followed by which Rex said it when that is known.
    func annotate(_ reason: String) -> String {
        label.map { "\(reason) (\($0))" } ?? reason
    }

    /// `server.version`'s `rex_version`, or nil when Rex does not say.
    static func version(over control: RexControl) async -> String? {
        struct Version: Decodable {
            let rexVersion: String?
            enum CodingKeys: String, CodingKey { case rexVersion = "rex_version" }
        }
        guard let answer = try? await control.call("server.version", [:]) else { return nil }
        return (try? JSONDecoder().decode(Version.self, from: answer))?.rexVersion.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// How this device reaches one host's Rex, and opens its WebSockets: over the
/// SSH bridge, an exec stream of `RexBridge.command` per socket, or over a TLS
/// stream to Rex's Tailscale serving. Either way this side frames the
/// WebSocket (`RexPipeSocket`). `RexRoutePlan` picks the route.
struct RexLink: Sendable {
    typealias OpenStream = @Sendable (
        _ command: String, _ inboundFlow: SSHPTYInboundFlow?, _ sink: @escaping SSHPTYByteSink
    ) async throws -> SSHExecStream
    /// Opens a byte stream to Rex's Tailscale serving at a URL, within a
    /// timeout (`RexTLSStream.open`).
    typealias OpenDirect = @Sendable (
        _ url: URL, _ inboundFlow: SSHPTYInboundFlow?, _ timeout: Duration, _ sink: @escaping SSHPTYByteSink
    ) async throws -> SSHExecStream

    let route: RexRoute
    /// Opens an exec stream on the host's SSH connection.
    let openStream: OpenStream
    let openDirect: OpenDirect
    /// The SSH bridge starts the host's Rex when none runs (`RexBridge`): only
    /// for what the person opened on that host, never for a read.
    let autostart: Bool
    /// Whether this device has a route onto the tailnet (`RexTailnetPath`):
    /// plain HTTP to Rex goes nowhere without one.
    let tailnetUsable: @Sendable () -> Bool
    /// The control socket's pings. Its end is the whole connection's, which
    /// every owner of one already handles; a pane's stream relies on it and
    /// on Rex's own pings.
    let keepalive: RexKeepalive

    init(
        route: RexRoute = .ssh, autostart: Bool = false,
        openStream: @escaping OpenStream, openDirect: @escaping OpenDirect = RexTLSStream.open,
        tailnetUsable: @escaping @Sendable () -> Bool = { RexTailnetPath.usable() },
        keepalive: RexKeepalive = .standard
    ) {
        self.route = route
        self.autostart = autostart
        self.openStream = openStream
        self.openDirect = openDirect
        self.tailnetUsable = tailnetUsable
        self.keepalive = keepalive
    }

    /// Opens one of Rex's sockets within `timeout`; `onEvent` hears everything
    /// after the upgrade.
    func open(
        _ endpoint: RexEndpoint,
        inboundFlow: SSHPTYInboundFlow? = nil,
        timeout: Duration = RexControl.requestTimeout,
        onEvent: @escaping @Sendable (RexSocketEvent) -> Void
    ) async throws -> any RexSocket {
        let keepalive = endpoint == .control ? keepalive : nil
        switch route {
        case .ssh:
            return try await RexPipeSocket.open(
                endpoint, timeout: timeout, keepalive: keepalive,
                openStream: { [openStream, autostart] sink in
                    try await openStream(autostart ? RexBridge.command : RexBridge.commandWithoutAutostart, inboundFlow, sink)
                },
                onEvent: onEvent
            )
        case .tailscale(let url):
            // Plain HTTP is safe only inside WireGuard; HTTPS checks its certificate.
            if url.scheme == "http", !tailnetUsable() { throw RexClientError.noTailnetRoute }
            return try await RexPipeSocket.open(
                endpoint, host: Self.hostHeader(url), timeout: timeout, keepalive: keepalive,
                openStream: { [openDirect] sink in try await openDirect(url, inboundFlow, timeout, sink) },
                onEvent: onEvent
            )
        }
    }

    /// A control connection Rex has welcomed over this link, the upgrade and
    /// the welcome each within `timeout`. `onWritable` hears the control
    /// socket's writability, which typing waits on. Cancelling closes it, and
    /// so does a hello that fails: no bridge or stream is left behind.
    func connect(
        timeout: Duration = RexControl.requestTimeout,
        onWritable: (@Sendable (Bool) -> Void)? = nil,
        reconnectToken: String? = nil
    ) async throws -> RexControl {
        let control = RexControl()
        let socket = try await open(.control, timeout: timeout) { event in
            if case .writable(let writable) = event { onWritable?(writable) }
            control.receive(event)
        }
        control.attach(socket)
        do {
            try await withTaskCancellationHandler {
                try await control.open(timeout: timeout, reconnectToken: reconnectToken)
            } onCancel: {
                socket.close()
            }
        } catch {
            socket.close()
            throw error
        }
        return control
    }

    /// `Host` for an upgrade to Rex at `url`: its name (an IPv6 address in
    /// brackets), and its port when the URL names one.
    static func hostHeader(_ url: URL) -> String {
        var host = url.host ?? "localhost"
        if host.contains(":") { host = "[\(host)]" }
        return url.port.map { "\(host):\($0)" } ?? host
    }
}

/// What a Rex terminal needs of its host: a data socket per pane beside the
/// control connection, side commands and streams on SSH, and the connection's
/// own lifecycle. `RexHostTransport` is one; tests and previews stand in for
/// the host with another.
protocol RexTransport: Sendable {
    /// Which way Rex's sockets go.
    var route: RexRoute { get }
    /// One of Rex's data sockets (`/api/data`): a pane's terminal stream, or a
    /// file's bytes (`RexEndpoint.bytes`).
    func openData(
        _ endpoint: RexEndpoint, inboundFlow: SSHPTYInboundFlow?, onEvent: @escaping @Sendable (RexSocketEvent) -> Void
    ) async throws -> any RexSocket
    func openStream(command: String, inboundFlow: SSHPTYInboundFlow?, sink: @escaping SSHPTYByteSink) async throws -> SSHExecStream
    func run(_ command: String, input: Data) async throws -> SSHExecResult
    func checkAlive() async throws
    func close()
    func cancel() async
    /// Why side commands cannot run, or nil on a host with SSH beside Rex.
    var sideCommandsUnavailable: String? { get }
    /// Side commands would sign in to SSH first (`RexHostTransport`).
    var sideCommandsSignInPending: Bool { get }
}

extension RexTransport {
    var sideCommandsUnavailable: String? { nil }
    var sideCommandsSignInPending: Bool { false }

    /// A pane's terminal stream.
    func openData(
        inboundFlow: SSHPTYInboundFlow?, onEvent: @escaping @Sendable (RexSocketEvent) -> Void
    ) async throws -> any RexSocket {
        try await openData(.data, inboundFlow: inboundFlow, onEvent: onEvent)
    }
}
