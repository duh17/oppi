import Foundation
import Synchronization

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

/// One Rex session shown as a terminal, over the connection to its host:
/// one control connection attached to the session, and one data connection per
/// pane the screen keeps live.
///
/// A pane's data connection first opens on the first resize, so the snapshot
/// Rex starts the shown pane with is already at this screen's size. This client
/// takes the pane it shows (`session.own_block`, take), so that pane follows
/// the phone's size; a neighbour streams untaken, at the size its owner gave
/// it, until it is shown (Rex streams a pane to a client that does not own
/// it). A pane whose lane closes is handed back
/// (`session.disown_block`), and when the connection drops Rex hands the rest
/// back to the client in line, such as the Mac app. That client can take a
/// pane back meanwhile (the Mac app has taken the panes of a session whose
/// layout changed, after a new split) and size it for its own window, which the
/// program then draws for, while a resize from this client waits until it owns
/// the pane again. Rex announces each new owner (`block_owner_changed`): a pane
/// another client took is no longer `owned`, and while the page shows the
/// session (`setOnScreen`) the shown pane is taken back and sized again
/// (`reclaim`). Neighbours wait until they are shown; nothing is taken back off
/// the page. It never focuses anything: the host's own focus stays where it is.
///
/// Showing another pane (`show`) moves what typing and sizing go to, and takes
/// that pane (on a page that shows, `paneToReclaim`): the
/// pane's stream is already open when the screen keeps it live
/// (`keepLive` — the shown pane and its neighbours, `maximumLivePanes`), so its
/// engine already has its screen and nothing is reloaded. Lanes open and close
/// one at a time, so a fast double swipe ends on the last pane asked for, and
/// the stream of a pane whose lane closed is dropped by generation: it is never
/// fed to the grid and never ends the terminal. The pane switcher and minimap
/// follow `session.view`, read again at each `session_view_changed` (at most one
/// read at a time, again if another came meanwhile, an older answer dropped).
///
/// Typing goes to the pane as `com.superlogical.terminal.write`, one call at a
/// time (the channel waits for each), so keys keep their order. A pane's colors
/// are the ones its stream reports (`RexPaneTheme`), which Rex also answers its
/// program's color queries with; this client sets none, so a take keeps them.
/// Side commands (uploads, keybindings) run on the same SSH connection as for
/// a shell, since the pane is on the same host.
final class RexSessionConnection: SSHTerminalConnection, Sendable {
    /// A screen that never sizes the terminal still gets its pane.
    static let firstResizeWait: Duration = .milliseconds(1500)
    /// The most panes one Rex screen keeps streaming: the pane it shows and its
    /// two neighbours in strip order. Each has an engine, a renderer's worth of
    /// screen, and its own data stream, so the number is the memory and battery
    /// budget of a swipe (`SSHTerminalPanePreview` draws the incoming one).
    static let maximumLivePanes = 3
    /// Takes back of one pane between two actions of this phone's user (a
    /// switch, the page showing, typing, a resize): a client that takes the
    /// pane again each time would otherwise trade it with this one forever,
    /// redrawing the program on both.
    static let maximumReclaims = 2

    /// The last size the screen asked for, which each pane taken is given
    /// before its snapshot is made.
    private struct Geometry: Equatable, Sendable {
        let columns: Int
        let rows: Int
        let cellWidth: Int?
        let cellHeight: Int?

        var arguments: [String: Any] {
            var args: [String: Any] = ["columns": columns, "rows": rows]
            if let cellWidth, let cellHeight {
                args["cell_width_px"] = cellWidth
                args["cell_height_px"] = cellHeight
            }
            return args
        }
    }

    /// One pane's data connection: its socket, the parser that splits its
    /// snapshot from its output, and the generation its events carry so a
    /// replaced stream's bytes are dropped.
    private struct Lane: Sendable {
        var stream: (any RexSocket)?
        /// The parser that splits this pane's snapshot from its output. Set when
        /// the lane is made, so a lane always has one.
        var parser: RexDataStream
        var generation: Int
        /// Its reader, pooled with the terminal's queue's backpressure.
        var flow: SSHPTYInboundFlow?
    }

    private struct State: Sendable {
        /// The pane asked for last: typing and sizing go here.
        var requested: String
        /// The panes the screen keeps streaming: the shown one and, while the
        /// screen shows this session, its neighbours (at most
        /// `maximumLivePanes`). Each has a lane; nothing else does.
        var live: Set<String> = []
        /// Panes this client has taken for size and not handed back. A live
        /// pane missing here is a neighbour it never took, or one another
        /// client took from it (`block_owner_changed`).
        var owned: Set<String> = []
        /// This client, as `session.attach` names it: the owner Rex announces
        /// when a take is this client's own.
        var me: String?
        /// The page shows this session and the app is active: only then is a
        /// pane another client took taken back (`paneToReclaim`).
        var onScreen = false
        /// Takes back per pane since this phone's user last acted
        /// (`userActed`), at most `maximumReclaims`.
        var reclaims: [String: Int] = [:]
        /// Neighbours a drag named (`takeAhead`): each taken once, by the lane
        /// loop's next passes, and forgotten when the loop is done.
        var ahead: Set<String> = []
        /// The pane `newPane` made, until a view lists it: the view that does
        /// makes it the shown pane in the same lock (`apply(view:to:)`), so its
        /// stream opens as the shown pane's, never as an untaken neighbour's.
        var created: String?
        /// The panes before `newPane` asked for a split, while it is out: a
        /// pane a view lists that is not among them is that split's, and gets
        /// no lane as a neighbour before it is shown (a view event's read can
        /// list it before `newPane` knows its block).
        var splitBaseline: Set<String>?
        /// The size each owned pane was last given, so a switch does not
        /// size again a pane the screen just sized (the first pane, on the
        /// first layout).
        var sized: [String: Geometry] = [:]
        /// One lane per live pane, by block.
        var lanes: [String: Lane] = [:]
        /// Panes whose lane could not open (Rex refused it, its stream failed,
        /// or its snapshot was unreadable). A pane that leaves the window is
        /// forgotten here, so a way back tries again.
        var deadLanes: Set<String> = []
        /// How many times a pane's lane was opened since it was last shown,
        /// so a pane that keeps failing cannot spin.
        var attempts: [String: Int] = [:]
        var nextGeneration = 0
        /// Generations whose pane Rex closed. The socket's end follows the
        /// close frame (over the bridge, `nc` exits when Rex closes its
        /// socket): that end is the pane leaving, not the connection failing.
        var retired: Set<Int> = []
        /// Panes Rex closed (by event, by their stream, or by dropping out of
        /// the view). The layout held here is stale until the next view is
        /// read, so a pane in it is not a pane that is still there.
        var closedBlocks: Set<String> = []
        /// Sockets and readers whose lane is gone, released outside the lock.
        var graveyard: [(any RexSocket)?] = []
        var retiredFlows: [SSHPTYInboundFlow] = []
        /// The first resize came (or its wait ran out): data may open.
        var armed = false
        /// The lane loop is running.
        var switching = false
        var ended = false
        var geometry: Geometry?
        /// The pane whose stream last said HELLO: the one that was on screen
        /// before the switch now under way, which recovery goes back to.
        var lastServed: String?
        /// Panes whose program exited, and how. Rex closes such a pane by
        /// default; one made to stay open keeps its screen, which says this.
        var exit: [String: RexPaneExit] = [:]
        /// Panes an event already gave the exit of: a read that comes later is older.
        var exitTouched: Set<String> = []
        /// Each pane's default colors, as its stream last reported them.
        var themes: [String: RexPaneTheme] = [:]
        /// When a pane's stream was asked for, until its snapshot came.
        var snapshotAsked: [String: ContinuousClock.Instant] = [:]
        /// The connection to Rex was lost and is being opened again (`lost`):
        /// no lane opens, typing waits, and the screen says so.
        var reconnecting = false
        /// Each lane's stream as it was when the connection was lost, with the
        /// RESUME that continues it on a new connection (`RexDataStream.resume`).
        var suspended: [String: (parser: RexDataStream, resume: RexSocketMessage)] = [:]
        /// Typing that waits for the connection to come back: true once it
        /// has, false when the terminal ended instead.
        var waiting: [CheckedContinuation<Bool, Never>] = []
        /// The reconnect loop, waiting for the page to show the session in
        /// the foreground: true once it does, false when the terminal ended.
        var shownWaiters: [CheckedContinuation<Bool, Never>] = []
        /// A network change or the page showing again came during a try:
        /// the next one goes without waiting (`retryNow`).
        var retryNow = false

        var layout: RexSessionLayout?
        var revision: Int?
        /// The highest revision a `session_view_changed` announced.
        var wanted = -1
        /// A block was created since the last read: a detached one changes no
        /// view revision, so only the block list shows it.
        var listStale = false
        var reading = false
        /// Which Rex this is, for the error copy (`identified`).
        var identity = RexServerIdentity()

        /// The view or the block list is older than what Rex announced.
        var viewStale: Bool { listStale || wanted > (revision ?? -1) }
        var labels: [String: String]
        var titles: [String: String] = [:]
        var titlesAsked: Set<String> = []
        /// Each pane's OSC 7501 records, from one read and then its events.
        var records: [String: [SSHTerminalPaneRecord]] = [:]
        /// Panes whose records an event already set: an older read does not overwrite them.
        var recordsTouched: Set<String> = []

        /// The panes whose lanes should exist: the window, minus the panes Rex
        /// closed and the ones whose lane failed, never more than
        /// `RexSessionConnection.maximumLivePanes`, always including the pane
        /// on screen.
        var wantedLanes: Set<String> {
            var wanted = live.subtracting(closedBlocks).subtracting(deadLanes)
            if let splitBaseline { wanted.formIntersection(splitBaseline) }
            if !closedBlocks.contains(requested) { wanted.insert(requested) }
            if let layout { wanted = wanted.filter { layout.contains($0) } }
            return capped(wanted)
        }

        /// Panes to open a lane for, the pane on screen first. A pane whose
        /// lane failed twice while it was in the window waits for the window to
        /// leave it and come back.
        var lanesToOpen: [String] {
            let wanted = wantedLanes
            return ordered(wanted).filter { lanes[$0] == nil && !deadLanes.contains($0) && (attempts[$0] ?? 0) < 2 }
        }

        /// Lanes to close: panes the window no longer keeps.
        var lanesToClose: [String] {
            let wanted = wantedLanes
            return lanes.keys.filter { !wanted.contains($0) }
        }

        /// The shown pane, when this client does not own it and should take
        /// it: another client took it, or it streamed untaken as a neighbour
        /// until it was shown. The page shows the session, the pane has a lane
        /// (one without takes it as it opens), and the takes since the user
        /// last acted are under the cap. A neighbour waits until it is shown.
        /// Before it, the neighbour a drag named (`ahead`), on the same terms.
        var paneToReclaim: String? {
            if takeable(requested) { return requested }
            if let next = ordered(ahead).first(where: takeable) { return next }
            return nil
        }

        /// `block` streams on a page that shows, this client does not own it,
        /// and the takes since the user last acted are under the cap.
        func takeable(_ block: String) -> Bool {
            onScreen && lanes[block] != nil && !owned.contains(block) && wantedLanes.contains(block)
                && reclaims[block, default: 0] < RexSessionConnection.maximumReclaims
        }

        var laneWork: Bool {
            !reconnecting && (!lanesToOpen.isEmpty || !lanesToClose.isEmpty || paneToReclaim != nil
                || !owned.subtracting(wantedLanes).isEmpty)
        }

        /// Forgets `block`'s lane, queuing its socket and its reader for release
        /// outside the lock (`reap`).
        mutating func dropLane(_ block: String) {
            graveyard.append(lanes[block]?.stream)
            lanes[block]?.flow.map { retiredFlows.append($0) }
            lanes[block] = nil
            reclaims[block] = nil
        }

        /// `blocks` in strip order, nearest the pane on screen first.
        func ordered(_ blocks: Set<String>) -> [String] {
            let order = layout?.panes.map(\.blockID) ?? []
            let start = order.firstIndex(of: requested)
            func distance(_ block: String) -> Int {
                guard let start, let at = order.firstIndex(of: block) else { return Int.max }
                return abs(at - start)
            }
            func position(_ block: String) -> Int { order.firstIndex(of: block) ?? Int.max }
            return blocks.sorted { left, right in
                (distance(left), position(left)) < (distance(right), position(right))
            }
        }

        /// `blocks` kept to `RexSessionConnection.maximumLivePanes`, the pane on
        /// screen and the ones nearest it.
        func capped(_ blocks: Set<String>) -> Set<String> {
            guard blocks.count > RexSessionConnection.maximumLivePanes else { return blocks }
            var kept: Set<String> = [requested]
            for block in ordered(blocks) where kept.count < RexSessionConnection.maximumLivePanes { kept.insert(block) }
            return kept
        }
    }

    /// Opens Rex again after its connection was lost: a new transport, and a
    /// control connection Rex welcomed with `reconnectToken`, the newest one
    /// the last welcome gave (nil when there was none).
    typealias Reopen = @Sendable (_ reconnectToken: String?) async throws -> (any RexTransport, RexControl)

    /// How a lost connection is opened again: tries while the page shows the
    /// session in the foreground, the first at once, then after `firstDelay`,
    /// doubling to `maximumDelay`. Tries give up on the clock, after `limit`,
    /// rather than after a count: a network that keeps changing starts one at
    /// once each time (`retryNow`), and a count would end the terminal in
    /// seconds where the terminal says it tries for about a minute.
    struct ReconnectPolicy: Sendable {
        /// How long the tries go on for, however many of them there are.
        let limit: Duration
        let firstDelay: Duration
        let maximumDelay: Duration

        /// About a minute of tries and waits between them.
        static let standard = Self(limit: .seconds(60), firstDelay: .seconds(1), maximumDelay: .seconds(15))

        /// The wait after the `failures`-th failed try in a row.
        func delay(after failures: Int) -> Duration {
            min(maximumDelay, firstDelay * (1 << min(max(failures - 1, 0), 16)))
        }
    }

    let sessionID: String
    /// The pane switcher and minimap, newest only. Ends with the connection.
    let updates: AsyncStream<RexSessionState>
    private let updateSink: AsyncStream<RexSessionState>.Continuation
    /// What carries Rex now: replaced when the connection comes back (`relink`).
    private let link: Mutex<(transport: any RexTransport, control: RexControl)>
    private var transport: any RexTransport { link.withLock { $0.transport } }
    private var control: RexControl { link.withLock { $0.control } }
    private let reopen: Reopen?
    private let policy: ReconnectPolicy
    /// The wait before the next try to open Rex again; a network change or
    /// the page showing the session again cuts it short.
    private let backoff = Mutex<Task<Void, Never>?>(nil)
    private let queue: SSHTerminalEventQueue
    private let core: Mutex<State>

    private init(
        transport: any RexTransport, control: RexControl, target: RexPaneTarget, queue: SSHTerminalEventQueue,
        reopen: Reopen?, policy: ReconnectPolicy
    ) {
        link = Mutex((transport, control))
        self.reopen = reopen
        self.policy = policy
        self.queue = queue
        sessionID = target.sessionID
        core = Mutex(State(requested: target.blockID, labels: [target.blockID: target.label]))
        (updates, updateSink) = AsyncStream.makeStream(of: RexSessionState.self, bufferingPolicy: .bufferingNewest(1))
    }

    /// Over a control connection Rex has welcomed on `transport`, attaches to
    /// the pane's session (which starts its events, and answers with its
    /// view), and takes the pane. Cancelling it closes the connection, so a
    /// background cancel leaves nothing open.
    ///
    /// With `reopen`, a connection that is lost comes back by itself, as Rex's
    /// own apps do (`lost`): the terminal stays up and says it is
    /// reconnecting, and Rex continues this client and each pane's stream
    /// where they were, by `policy`. Without it, a lost connection ends the terminal.
    static func open(
        transport: any RexTransport,
        control: RexControl,
        target: RexPaneTarget,
        queue: SSHTerminalEventQueue,
        reopen: Reopen? = nil,
        policy: ReconnectPolicy = .standard
    ) async throws -> RexSessionConnection {
        do {
            return try await attach(
                transport: transport, control: control, target: target, queue: queue, reopen: reopen, policy: policy
            )
        } catch let error as RexClientError {
            // Rex welcomed this client: the failure names which Rex it is.
            guard let rex = RexServerIdentity(control: control).label else { throw error }
            throw RexClientError.at(error, rex: rex)
        }
    }

    private static func attach(
        transport: any RexTransport,
        control: RexControl,
        target: RexPaneTarget,
        queue: SSHTerminalEventQueue,
        reopen: Reopen?,
        policy: ReconnectPolicy
    ) async throws -> RexSessionConnection {
        try await withTaskCancellationHandler {
            let connection = RexSessionConnection(
                transport: transport, control: control, target: target, queue: queue, reopen: reopen, policy: policy
            )
            control.onEvent { [weak connection] frame in
                if let event = RexEvent(frame: frame) { connection?.receive(event) }
            }
            connection.learnIdentity(over: control)
            // Attach, then take, each awaited: Rex does not process one connection's
            // requests in order, so a request sent right behind the attach (a take, a
            // `data.connect`) can be answered as if the stream were not attached.
            let attached = try await control.call("session.attach", ["session_id": target.sessionID])
            // Read apart: a view this client cannot read must not lose who it is.
            struct Attached: Decodable { let client_id: String? }
            struct Viewed: Decodable { let view: RexView? }
            let me = (try? JSONDecoder().decode(Attached.self, from: attached))?.client_id
            connection.core.withLock { $0.me = me }
            let detached = await RexBlockList.detached(in: target.sessionID, over: control)
            if let view = (try? JSONDecoder().decode(Viewed.self, from: attached))?.view {
                connection.core.withLock { _ = connection.apply(view: view, detached: detached, to: &$0) }
            }
            // Owned before the take is answered: another client's take Rex
            // announces meanwhile must find it (`ownerChanged`).
            connection.core.withLock { _ = $0.owned.insert(target.blockID) }
            _ = try await control.call("session.own_block", [
                "session_id": target.sessionID, "block_ids": [target.blockID], "mode": "take",
            ])
            try Task.checkCancellation()
            control.onEnd { [weak connection, weak control] error in
                guard let connection, let control else { return }
                connection.lost(control, reason: error.localizedDescription)
            }
            Task { [weak connection] in
                try? await Task.sleep(for: firstResizeWait)
                connection?.arm()
            }
            return connection
        } onCancel: {
            transport.close()
        }
    }

    // MARK: - What the screen reads and asks for

    /// What the pane switcher and minimap show now.
    var state: RexSessionState { core.withLock { Self.snapshot($0) } }

    /// Which way Rex is reached.
    var route: RexRoute { transport.route }

    /// Shows `blockID`: the screen's one way to change pane, for a tap, a
    /// swipe, and VoiceOver alike. A pane the view does not list is ignored
    /// (false); true means the pane is now the one asked for.
    @discardableResult
    func show(_ blockID: String) -> Bool {
        let (accepted, start) = core.withLock { state -> (Bool, Bool) in
            guard !state.ended, blockID != state.requested, !state.closedBlocks.contains(blockID) else { return (false, false) }
            if let layout = state.layout, !layout.contains(blockID) { return (false, false) }
            Self.select(blockID, in: &state)
            publish(state)
            return (true, startSwitching(&state))
        }
        if start { Task { await runLanes() } }
        return accepted
    }

    /// `newPane`'s pane, once the layout lists it: the pane asked for from
    /// now on, unless it closed already. The caller publishes and starts the
    /// lane loop.
    private static func showCreated(in state: inout State) {
        guard let block = state.created, state.layout?.contains(block) == true else { return }
        state.created = nil
        guard block != state.requested, !state.closedBlocks.contains(block) else { return }
        select(block, in: &state)
    }

    /// Makes `block` the pane asked for: a switch, or a new pane its view lists.
    private static func select(_ block: String, in state: inout State) {
        state.requested = block
        state.live.insert(block)
        // A pane asked for gets its stream again, even if one failed before.
        state.deadLanes.remove(block)
        state.attempts[block] = nil
        // The user chose it: another client's take is taken back again.
        state.reclaims[block] = nil
        state.live = state.capped(state.live)
    }

    /// The screen says which panes to keep streaming: the shown one and its
    /// neighbours (`RexSessionModel.keepLivePanes`), or the shown one alone when
    /// the screen goes away. Idempotent, so the screen can call it as often as
    /// its state changes.
    func keepLive(_ blocks: Set<String>) {
        let start = core.withLock { state -> Bool in
            guard !state.ended else { return false }
            var next = state.capped(blocks.union([state.requested]))
            if let layout = state.layout { next = next.filter { layout.contains($0) } }
            guard next != state.live else { return false }
            // A pane that leaves the window is forgotten, so a way back to it
            // tries its stream again.
            for block in state.live.subtracting(next) {
                state.deadLanes.remove(block)
                state.attempts[block] = nil
            }
            state.live = next
            return startSwitching(&state)
        }
        if start { Task { await runLanes() } }
    }

    /// The page shows this session with the app active, or stops doing so.
    /// Showing it again is the user's action: the shown pane, if another
    /// client took it meanwhile, is taken back, and a lost connection is
    /// tried again at once (`reconnect` waits for this).
    func setOnScreen(_ onScreen: Bool) {
        let (start, waiters, reconnecting) = core.withLock { state -> (Bool, [CheckedContinuation<Bool, Never>], Bool) in
            guard state.onScreen != onScreen else { return (false, [], false) }
            state.onScreen = onScreen
            guard onScreen else { return (false, [], false) }
            state.reclaims[state.requested] = nil
            defer { state.shownWaiters = [] }
            return (startSwitching(&state), state.shownWaiters, state.reconnecting)
        }
        for waiter in waiters { waiter.resume(returning: true) }
        if reconnecting { retryNow() }
        if start { Task { await runLanes() } }
    }

    /// A drag toward `block`, a neighbour, named it: take it now and size it
    /// for this screen, through the same take as the shown pane's, so its
    /// program has redrawn for the phone by the release. The drag is the
    /// user's action, so the pane's take count starts again. On a page that
    /// shows and under the cap only; a pane this client owns is left as it
    /// is. A swipe that springs back keeps the pane.
    func takeAhead(_ block: String) {
        let start = core.withLock { state -> Bool in
            guard !state.ended, state.armed, block != state.requested else { return false }
            state.reclaims[block] = nil
            guard state.takeable(block) else { return false }
            state.ahead.insert(block)
            return startSwitching(&state)
        }
        if start { Task { await runLanes() } }
    }

    /// The user typed or the screen resized: the shown pane may be taken back
    /// again (`maximumReclaims`).
    private func userActed() {
        let start = core.withLock { state -> Bool in
            guard state.reclaims[state.requested] != nil else { return false }
            state.reclaims[state.requested] = nil
            return startSwitching(&state)
        }
        if start { Task { await runLanes() } }
    }

    /// A pane's lane has failed: drop it and let the screen fall back to that
    /// pane's card if a swipe reaches it.
    func dropLane(_ block: String) {
        let start = core.withLock { state -> Bool in
            guard !state.ended else { return false }
            state.dropLane(block)
            state.deadLanes.insert(block)
            return startSwitching(&state)
        }
        reap()
        if start { Task { await runLanes() } }
    }

    /// Shows the pane `delta` places along the strip from the one last asked
    /// for, so two quick swipes go two panes. False past either end.
    @discardableResult
    func step(_ delta: Int) -> Bool {
        guard let next = state.pane(offsetBy: delta) else { return false }
        return show(next)
    }

    /// Opens a shell in a new split of `anchor` (the pane last asked for by
    /// default; the last pane in a window when that one is detached, since Rex
    /// splits only a placed block) and returns its block id, once the session's view lists it. The
    /// view that first lists it makes it the shown pane (`State.created`), so
    /// its lane opens as the shown pane's: taken and sized before
    /// `data.connect`. It starts in the anchor's folder when Rex has one (`pwd`,
    /// which a shell reports with OSC 7), else Rex's default. Display only:
    /// `focus` is false, so the host's own focus stays where it is. Rex creates
    /// all of it or none of it; a refusal (the anchor closed, the session full)
    /// throws.
    func newPane(direction: RexSplitDirection = .right, anchor: String? = nil) async throws -> String {
        let splitAnchor = core.withLock { state in
            state.splitBaseline = Set(state.layout?.panes.map(\.blockID) ?? [state.requested])
            // A detached pane is in no window to split: the new pane goes beside
            // the last one that is.
            let base = anchor ?? state.requested
            return state.layout?.isDetached(base) == true ? state.layout?.lastPlaced ?? base : base
        }
        defer {
            // Done, shown or not: the panes the split added open as any other.
            let start = core.withLock { state -> Bool in
                state.splitBaseline = nil
                return startSwitching(&state)
            }
            if start { Task { await runLanes() } }
        }
        var shell: [String: Any] = ["flavor": Self.shellFlavor]
        let pwd = try? await control.call("com.superlogical.terminal.pwd", blockCall([:], block: splitAnchor))
        if let folder = pwd.flatMap({ try? JSONDecoder().decode(Pwd.self, from: $0).pwd }).flatMap(Self.folder(fromPwd:)) {
            shell["options"] = ["cwd": folder]
        }
        let answer = try await control.call("session.new_split", [
            "session_id": sessionID, "anchor_id": splitAnchor, "direction": direction.direction, "side": "after",
            "focus": false, "layout": ["block": shell],
        ])
        struct Created: Decodable { let block_ids: [String?]? }
        guard let block = (try? JSONDecoder().decode(Created.self, from: answer))?.block_ids?.compactMap({ $0 }).first else {
            throw RexClientError.unreadable("the new pane's block")
        }
        // The first view that lists it shows it; one applied already did not
        // know it yet, so it is shown here.
        let early = core.withLock { state -> Bool in
            state.created = block
            guard state.layout?.contains(block) == true else { return false }
            Self.showCreated(in: &state)
            publish(state)
            return startSwitching(&state)
        }
        if early { Task { await runLanes() } }
        // The view event that lists it may not have arrived yet: read it now.
        let decoded: RexView
        do {
            let view = try await control.call("session.view", ["session_id": sessionID])
            decoded = try JSONDecoder().decode(RexView.self, from: view)
        } catch {
            core.withLock { if $0.created == block { $0.created = nil } }
            throw error
        }
        let (gone, start) = core.withLock { state in (apply(view: decoded, to: &state), startSwitching(&state)) }
        if start { Task { await runLanes() } }
        if let gone { leave(gone.0, order: gone.1, surviving: gone.2, reason: "The pane closed in Rex.") }
        guard core.withLock({ state in
            if state.created == block { state.created = nil }
            return state.layout?.contains(block) == true
        }) else {
            throw RexClientError.unreadable("a view without the new pane")
        }
        return block
    }

    private struct Pwd: Decodable { let pwd: String? }

    static let shellFlavor = "com.superlogical.terminal.shell"

    /// The folder a `pwd` answer names: a path, or the `file://` URL a program
    /// reports with OSC 7. Nil for anything else (Rex gave none).
    static func folder(fromPwd pwd: String) -> String? {
        if pwd.hasPrefix("/") { return pwd }
        guard pwd.hasPrefix("file://"), let path = URL(string: pwd)?.path, path.hasPrefix("/") else { return nil }
        return path
    }

    // MARK: - SSHTerminalConnection

    func send(_ bytes: Data) async throws {
        userActed()
        // Typing while the connection comes back waits for it, in order.
        guard await linked() else { throw RexClientError.connectionClosed }
        let control = control
        do {
            _ = try await control.call("com.superlogical.terminal.write", blockCall([
                // Keys, pastes, and SGR mouse reports are UTF-8; only legacy X10
                // mouse coordinates past column 95 are not, and they arrive mangled.
                "data": String(decoding: bytes, as: UTF8.self),
            ]))
        } catch RexClientError.refused {
            // The pane closed before this terminal heard: it is leaving, and
            // the session goes on. Anything else is the connection failing.
        } catch where reopen != nil {
            // Rex may or may not have typed it: it is not sent twice.
            lost(control, reason: error.localizedDescription)
        }
    }

    func resize(columns: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) async throws {
        guard columns > 0, rows > 0 else { return }
        let geometry = Geometry(
            columns: columns, rows: rows,
            cellWidth: pixelWidth >= columns && pixelHeight >= rows ? pixelWidth / columns : nil,
            cellHeight: pixelWidth >= columns && pixelHeight >= rows ? pixelHeight / rows : nil
        )
        // The shown pane and the panes this phone still owns are this
        // screen's size; a neighbour it never took keeps its owner's. Rex lays
        // out a pane at the size its owner asks for, and holds this one's for
        // a pane it does not own until it does.
        let (targets, shown, reconnecting) = core.withLock { state -> ([String], String, Bool) in
            state.geometry = geometry
            return ([state.requested] + state.owned.subtracting([state.requested]).sorted(), state.requested, state.reconnecting)
        }
        // Kept for the panes once the connection is back (`openLane`, `reclaim`).
        guard !reconnecting else { return }
        let control = control
        // After the size is set, so a take back it starts sends this one.
        userActed()
        for target in targets {
            do {
                _ = try await control.call("com.superlogical.terminal.resize", blockCall(geometry.arguments, block: target))
                core.withLock { state in
                    // A newer size went out meanwhile: this one is not the pane's.
                    if state.owned.contains(target), state.geometry == geometry { state.sized[target] = geometry }
                }
            } catch RexClientError.refused {
                // A pane that closed meanwhile, as for a write.
            } catch {
                // The pane on screen failing is this terminal failing, as it
                // always was; a neighbour only loses its lane.
                guard target == shown else { dropLane(target); continue }
                guard reopen != nil else { throw error }
                lost(control, reason: error.localizedDescription)
                return
            }
        }
        arm()
    }

    func run(_ command: String, input: Data) async throws -> SSHExecResult {
        try await transport.run(command, input: input)
    }

    func openStream(command: String, sink: @escaping SSHPTYByteSink) async throws -> SSHExecStream {
        try await transport.openStream(command: command, inboundFlow: nil, sink: sink)
    }

    /// One round trip on what carries Rex (after a network change). With
    /// `reopen`, a failure is the connection lost, which comes back by itself,
    /// and a try waiting to open it again goes at once.
    func checkAlive() async throws {
        let (transport, control) = link.withLock { ($0.transport, $0.control) }
        if core.withLock({ $0.reconnecting }) {
            retryNow()
            return
        }
        do {
            try await transport.checkAlive()
        } catch {
            guard reopen != nil else { throw error }
            lost(control, reason: error.localizedDescription)
        }
    }

    var sideCommandsUnavailable: String? { transport.sideCommandsUnavailable }

    var sideCommandsSignInPending: Bool { transport.sideCommandsSignInPending }

    /// Rex takes uploads at this connection's API revision: attachments go
    /// through Rex on every route, and Rex types their paths.
    var uploadsFiles: Bool { (control.negotiatedRevision ?? 0) >= RexControl.uploadRevision }

    /// Closes the pane in Rex (`block.close`), as the Rex screen's Close does.
    /// What the screen shows then follows Rex's events: the next pane for a
    /// session that keeps others, its end for the pane that was the last.
    func closePane(_ block: String) async throws {
        userActed()
        try await control.closeBlock(block, in: sessionID)
    }

    /// Types Ctrl-C into one pane, as the pause key does for the pane on screen:
    /// a program waiting on input stops, and a shell at its prompt ignores it.
    func interrupt(_ block: String) async throws {
        userActed()
        _ = try await control.call("com.superlogical.terminal.write", blockCall(["data": "\u{03}"], block: block))
    }

    /// Sends `files` to the pane on screen through Rex (`RexUpload`).
    func uploadFiles(_ files: [SSHTerminalUpload.File]) async throws {
        userActed()
        guard await linked() else { throw RexClientError.connectionClosed }
        let (transport, control) = link.withLock { ($0.transport, $0.control) }
        let block = core.withLock { $0.requested }
        try await RexUpload.send(files, to: block, session: sessionID, control: control, transport: transport)
    }

    func close() {
        let streams = endLanes()
        updateSink.finish()
        streams.forEach { $0?.close() }
        backoff.withLock { $0 }?.cancel()
        transport.close()
    }

    func cancel() async {
        let streams = endLanes()
        updateSink.finish()
        streams.forEach { $0?.close() }
        backoff.withLock { $0 }?.cancel()
        await transport.cancel()
    }

    /// The connection is over: every pane's stream ends with it. Nothing opens
    /// another (the loop's `ended` check), and a stream that ends anyway is not
    /// the pane's.
    private func endLanes() -> [(any RexSocket)?] {
        core.withLock { state in
            state.ended = true
            Self.releaseWaiters(&state)
            state.suspended = [:]
            state.nextGeneration += 1
            for block in Array(state.lanes.keys) { state.dropLane(block) }
            state.deadLanes = []
            defer { state.graveyard = [] }
            return state.graveyard
        }
    }

    // MARK: - Switching panes

    private func blockCall(_ args: [String: Any], block: String? = nil) -> [String: Any] {
        let target = block ?? core.withLock { $0.requested }
        return ["session_id": sessionID, "block_id": target, "args": args]
    }

    /// Data may open: the first time, for the panes the screen keeps live;
    /// after that, again for whatever changed since.
    private func arm() {
        let start = core.withLock { state -> Bool in
            guard !state.ended else { return false }
            state.armed = true
            return startSwitching(&state)
        }
        if start { Task { await runLanes() } }
    }

    /// Decides, under the lock, whether the caller starts the lane loop: data
    /// is allowed, the set of lanes it wants is not the set it has, and no
    /// loop is running.
    private func startSwitching(_ state: inout State) -> Bool {
        guard state.armed, !state.ended, !state.switching, state.laneWork else { return false }
        state.switching = true
        return true
    }

    /// Opens and closes lanes until they are exactly the panes the screen keeps
    /// live: one open at a time, then the panes that dropped out of the window
    /// handed back. A pane taken for a lane that then goes quiet is handed back
    /// here too, so nothing stays owned at this screen's size.
    private func runLanes() async {
        while true {
            enum Work {
                case done
                case open(String)
                case close([String])
                case reclaim(String)
                case handBack([String])
            }
            let work = core.withLock { state -> Work in
                guard !state.ended, state.armed, !state.reconnecting else {
                    state.switching = false
                    return .done
                }
                let extra = state.lanesToClose
                if !extra.isEmpty { return .close(extra) }
                if let taken = state.paneToReclaim {
                    // Marked before the call, so this pass cannot pick it again.
                    state.owned.insert(taken)
                    state.sized[taken] = nil
                    state.reclaims[taken, default: 0] += 1
                    state.ahead.remove(taken)
                    return .reclaim(taken)
                }
                if let next = state.lanesToOpen.first { return .open(next) }
                // A pane taken for size that no lane carries goes back.
                let behind = state.owned.subtracting(state.wantedLanes)
                if !behind.isEmpty {
                    state.owned = behind.isEmpty ? state.owned : state.owned.subtracting(behind)
                    for block in behind { state.sized[block] = nil }
                    return .handBack(Array(behind))
                }
                // A drag's neighbour not taken by now (owned, or no longer
                // takeable) is not taken later, by a fight or a page return.
                state.ahead = []
                state.switching = false
                return .done
            }
            switch work {
            case .done:
                reap()
                return
            case .handBack(let behind):
                reap()
                // Best effort: a pane that closed has nothing to give back.
                _ = try? await control.call("session.disown_block", ["session_id": sessionID, "block_ids": behind])
            case .close(let blocks):
                core.withLock { state in
                    for block in blocks { state.dropLane(block) }
                }
                reap()
                // Best effort, as a hand-back: the pane may be gone already.
                _ = try? await control.call("session.disown_block", ["session_id": sessionID, "block_ids": blocks])
                core.withLock { state in for block in blocks { state.owned.remove(block); state.sized[block] = nil } }
            case .reclaim(let block):
                await reclaim(block)
            case .open(let block):
                do {
                    try await openLane(block)
                } catch {
                    guard recover(from: error, opening: block) else { return }
                }
                reap()
            }
        }
    }

    /// `block`'s lane could not open. Rex refusing it means the pane closed
    /// before this terminal heard; for the pane on screen that moves to its
    /// neighbour, as it always has, and anything else is the connection
    /// failing. A pane off screen only loses its lane.
    private func recover(from error: any Error, opening block: String) -> Bool {
        enum Recovery { case carryOn, ended, failed, lost }
        let recovery = core.withLock { state -> Recovery in
            state.dropLane(block)
            state.deadLanes.insert(block)
            // A pane off screen only loses its lane, whatever went wrong: the
            // terminal goes on showing the pane it has.
            guard state.requested == block, !state.reconnecting else { return .carryOn }
            guard case RexClientError.refused = error, !state.ended else { return reopen == nil ? .failed : .lost }
            state.closedBlocks.insert(block)
            // Back to the pane that was on screen if it is still there, else the
            // nearest one by strip order, preferring a pane whose lane is open
            // (the best evidence Rex still has it); with none left there is
            // nothing to show. Lanes and ownership are about streams: a lane that
            // closed because the window moved on is not a pane that went away.
            let order = state.layout?.panes.map(\.blockID) ?? []
            let alive = Set(order).subtracting(state.closedBlocks)
            let streaming = alive.intersection(state.lanes.keys)
            let before = state.lastServed.flatMap { alive.contains($0) ? $0 : nil }
            let next = before ?? state.ordered(streaming).first ?? state.ordered(alive).first
            guard let next else { return .ended }
            state.requested = next
            state.live.insert(next)
            state.live = state.capped(state.live)
            publish(state)
            return .carryOn
        }
        switch recovery {
        case .carryOn:
            return true
        case .ended:
            core.withLock { $0.switching = false }
            end("The pane closed in Rex.")
            return false
        case .lost:
            core.withLock { $0.switching = false }
            lost(control, reason: error.localizedDescription)
            return false
        case .failed:
            core.withLock { $0.switching = false }
            end(error.localizedDescription)
            return false
        }
    }

    /// Takes `block` for size if it is the shown pane on a page that shows
    /// (and this client has not taken it), sizes a pane this client owns to the screen (unless it
    /// already has this size), and opens a data connection for it. A
    /// neighbour streams untaken, at its owner's size, until it is shown: Rex
    /// streams a pane to a client that does not own it. The connection's
    /// channel, its bridge, and its WebSocket upgrade need no ticket, so they
    /// open while `data.connect` issues one; HELLO waits for it. Another
    /// pane's lane is untouched: a switch shows a pane that is already
    /// streaming. A request overtaken while this waits on Rex closes the new
    /// connection before it says HELLO.
    private func openLane(_ block: String) async throws {
        func wanted() -> Bool { core.withLock { !$0.ended && $0.wantedLanes.contains(block) } }
        /// This screen's size, for a pane this client owns that does not have it yet.
        func unsized() -> Geometry? {
            core.withLock { state in
                guard state.owned.contains(block), let geometry = state.geometry, state.sized[block] != geometry else { return nil }
                return geometry
            }
        }
        // Off the page nothing is taken, not even the shown pane (one a pane
        // closing in Rex moved to): `paneToReclaim` takes it when the page returns.
        let take = core.withLock { state -> Bool in
            guard state.onScreen, state.requested == block, !state.owned.contains(block) else { return false }
            // Owned before the take is answered: another client's take Rex
            // announces meanwhile must find it (`ownerChanged`).
            state.owned.insert(block)
            return true
        }
        if take {
            do {
                _ = try await control.call("session.own_block", [
                    "session_id": sessionID, "block_ids": [block], "mode": "take",
                ])
            } catch {
                core.withLock { _ = $0.owned.remove(block) }
                throw error
            }
        }
        // The pane takes this screen's size before its snapshot is made.
        if let geometry = unsized() {
            _ = try await control.call("com.superlogical.terminal.resize", blockCall(geometry.arguments, block: block))
            core.withLock { state in
                if state.owned.contains(block), state.geometry == geometry { state.sized[block] = geometry }
            }
        }
        guard wanted() else { return }
        // A stream the lost connection carried goes on where it was.
        if let suspended = core.withLock({ $0.suspended.removeValue(forKey: block) }) {
            return try await resumeLane(block, parser: suspended.parser, message: suspended.resume)
        }
        core.withLock { state in
            state.snapshotAsked[block] = .now
            state.attempts[block, default: 0] += 1
        }
        let ticketAnswer = Task { [control, sessionID] in
            try await control.call("data.connect", [
                "session_id": sessionID, "block_id": block,
                "data_ref_id": "terminal", "subprotocol": RexEndpoint.data.subprotocol,
            ])
        }
        let parser = RexDataStream()
        let flow = queue.makeFlow()
        let generation = core.withLock { state -> Int in
            state.nextGeneration += 1
            state.lanes[block] = Lane(stream: nil, parser: parser, generation: state.nextGeneration, flow: flow)
            return state.nextGeneration
        }
        /// This connection will never say HELLO: its end is not the pane's.
        func abandon(_ stream: (any RexSocket)?) {
            core.withLock { state in
                guard state.lanes[block]?.generation == generation else { return }
                state.retired.insert(generation)
                state.dropLane(block)
            }
            stream?.close()
        }
        // The socket opens and upgrades while the ticket is issued.
        let stream: any RexSocket
        do {
            stream = try await transport.openData(inboundFlow: flow) { [weak self] event in
                self?.receiveData(event, block: block, generation: generation)
            }
        } catch {
            ticketAnswer.cancel()
            core.withLock { state in
                guard state.lanes[block]?.generation == generation else { return }
                state.dropLane(block)
            }
            reap()
            throw error
        }
        let kept = core.withLock { state -> Bool in
            guard !state.ended, state.lanes[block]?.generation == generation else { return false }
            state.lanes[block]?.stream = stream
            return true
        }
        guard kept else {
            ticketAnswer.cancel()
            stream.close()
            return
        }
        let bytes: Data
        do {
            struct Ticket: Decodable { let ticket: String }
            let answer = try await ticketAnswer.value
            guard let ticket = try? JSONDecoder().decode(Ticket.self, from: answer),
                  let decoded = Self.base64URL(ticket.ticket), decoded.count == 16 else {
                throw RexClientError.unreadable("a data ticket")
            }
            bytes = decoded
        } catch {
            ticketAnswer.cancel()
            abandon(stream)
            throw error
        }
        guard wanted() else {
            abandon(stream)
            return
        }
        let current = core.withLock { state -> Bool in
            guard !state.ended, state.lanes[block]?.generation == generation else { return false }
            state.deadLanes.remove(block)
            return true
        }
        guard current else { return }
        try await stream.send(RexDataStream.hello(ticket: bytes))
        // A rotation or keyboard resize that landed while this lane opened was
        // not for a lane yet: give the pane the size the screen has now.
        if let geometry = unsized() {
            _ = try? await control.call("com.superlogical.terminal.resize", blockCall(geometry.arguments, block: block))
            core.withLock { state in
                if state.owned.contains(block), state.geometry == geometry { state.sized[block] = geometry }
            }
        }
    }

    /// Another client took `block` and sized it for its own window: take it
    /// again and give it this screen's size. Best effort, as a hand-back: a
    /// pane that closed meanwhile has nothing to take, and its lane hears so.
    private func reclaim(_ block: String) async {
        _ = try? await control.call("session.own_block", [
            "session_id": sessionID, "block_ids": [block], "mode": "take",
        ])
        // A resize that landed since the pane was marked owned sized it already.
        guard let geometry = core.withLock({ state in state.sized[block] == state.geometry ? nil : state.geometry }) else { return }
        _ = try? await control.call("com.superlogical.terminal.resize", blockCall(geometry.arguments, block: block))
        core.withLock { state in
            // A newer size went out meanwhile: this one is not the pane's.
            if state.owned.contains(block), state.geometry == geometry { state.sized[block] = geometry }
        }
    }

    /// Rex announced `block`'s owner. Another client (or none) owning a pane
    /// this one owned means its resizes wait and the program draws for that
    /// client's window: the pane is no longer `owned`, and the lane loop takes
    /// it back if it is the shown pane on a page that shows (`paneToReclaim`).
    /// This client's own takes are announced too: the pane is its own again
    /// (a take another client made in between may have been announced first),
    /// unless it has been handed back since.
    private func ownerChanged(_ block: String, owner: String?) {
        let start = core.withLock { state -> Bool in
            guard !state.ended, let me = state.me else { return false }
            if owner == me {
                if state.wantedLanes.contains(block) { state.owned.insert(block) }
                return false
            }
            guard state.owned.remove(block) != nil else { return false }
            state.sized[block] = nil
            return startSwitching(&state)
        }
        if start { Task { await runLanes() } }
    }

    /// Closes the sockets of lanes that are gone, outside the lock: a socket's
    /// close can call back into this connection.
    private func reap() {
        let (sockets, flows) = core.withLock { state -> ([(any RexSocket)?], [SSHPTYInboundFlow]) in
            defer {
                state.graveyard = []
                state.retiredFlows = []
            }
            return (state.graveyard, state.retiredFlows)
        }
        for socket in sockets { socket?.close() }
        for flow in flows { queue.retire(flow) }
    }

    /// A lane's events, on the socket's thread and in order, so a pane's
    /// snapshot and output reach the queue in the order Rex sent them. Events
    /// of a stream that was replaced (`generation`) are dropped.
    private func receiveData(_ event: RexSocketEvent, block: String, generation mine: Int) {
        switch event {
        case .message(let message):
            let outputs = core.withLock { state -> [RexDataStream.Output] in
                guard !state.ended, var lane = state.lanes[block], lane.generation == mine else { return [] }
                var parser = lane.parser
                let outputs = parser.receive(message)
                lane.parser = parser
                state.lanes[block] = lane
                return outputs
            }
            for output in outputs {
                switch output {
                case .snapshot(let snapshot):
                    // The screen is up (READY); its history follows.
                    if let asked = core.withLock({ $0.snapshotAsked.removeValue(forKey: block) }) {
                        let elapsed = ContinuousClock.now - asked
                        RexRouteLog.snapshot(route, milliseconds: Int(elapsed / .milliseconds(1)), bytes: snapshot.count)
                    }
                    core.withLock { state in
                        // It drew on screen: this is the pane a recovery goes back
                        // to. A neighbour's snapshot is not.
                        if block == state.requested, !state.closedBlocks.contains(block) { state.lastServed = block }
                    }
                    queue.pushSnapshot(snapshot, block: block)
                case .snapshotRecords(let records): queue.pushSnapshotRecords(records, block: block)
                case .output(let bytes): queue.pushData(bytes, block: block)
                case .exited(let exit):
                    core.withLock { state in
                        state.exit[block] = exit
                        state.exitTouched.insert(block)
                        publish(state)
                    }
                case .theme(let theme):
                    core.withLock { state in
                        guard state.themes[block, default: .builtIn] != theme else { return }
                        state.themes[block] = theme
                        publish(state)
                    }
                case .paneClosed:
                    // The socket's end follows this frame; it is not a failure.
                    core.withLock { _ = $0.retired.insert(mine) }
                    closed(block, reason: "The pane closed in Rex.")
                case .ended(let reason):
                    laneEnded(block, generation: mine, reason: reason)
                case .dropped(let reason):
                    // The socket's end follows; this is when it went.
                    laneDropped(block, generation: mine, reason: reason)
                case .startOver:
                    // Rex did not keep the stream: a new one starts, with a snapshot.
                    let start = core.withLock { state -> Bool in
                        guard state.lanes[block]?.generation == mine else { return false }
                        state.retired.insert(mine)
                        state.dropLane(block)
                        state.attempts[block] = nil
                        return startSwitching(&state)
                    }
                    reap()
                    if start { Task { await runLanes() } }
                }
            }
        case .ended(let error):
            laneDropped(block, generation: mine, reason: error.localizedDescription)
        case .writable:
            break
        }
    }

    /// One lane's connection went, its stream still on Rex. The shown pane's
    /// is the connection lost, which comes back by itself and resumes the
    /// stream; a neighbour's only loses its lane.
    private func laneDropped(_ block: String, generation mine: Int, reason: String) {
        let (current, shown) = core.withLock { state in
            (!state.ended && state.lanes[block]?.generation == mine && !state.retired.contains(mine), state.requested == block)
        }
        guard current else { return }
        if shown, reopen != nil {
            lost(control, reason: reason)
        } else {
            laneEnded(block, generation: mine, reason: reason)
        }
    }

    /// One lane's stream is over. The pane on screen ends the terminal with the
    /// reason, as it always has; a pane off screen only loses its lane, and the
    /// screen falls back to that pane's card if a swipe reaches it.
    private func laneEnded(_ block: String, generation mine: Int, reason: String) {
        let onScreen = core.withLock { state -> Bool in
            guard !state.ended, state.lanes[block]?.generation == mine else { return false }
            state.dropLane(block)
            state.deadLanes.insert(block)
            return state.requested == block
        }
        reap()
        guard onScreen else { return }
        end(reason)
    }

    /// Ends the terminal with `reason`. `final` false is only its connection
    /// ending (Rex could not be reached again): the screen stays, with Reconnect.
    private func end(_ reason: String, final: Bool = true) {
        let first = core.withLock { state -> Bool in
            guard !state.ended else { return false }
            state.ended = true
            Self.releaseWaiters(&state)
            return true
        }
        guard first else { return }
        backoff.withLock { $0 }?.cancel()
        updateSink.finish()
        queue.end(reason, final: final)
    }

    /// The terminal ended: nothing waits for the connection or the page any more.
    private static func releaseWaiters(_ state: inout State) {
        for waiter in state.waiting + state.shownWaiters { waiter.resume(returning: false) }
        state.waiting = []
        state.shownWaiters = []
    }

    // MARK: - Coming back after a lost connection

    /// The connection `lostControl` carried is gone (the network dropped, the
    /// SSH connection under the bridge closed, a probe failed). Without
    /// `reopen` that ends the terminal, as it always did. With it the terminal
    /// stays, says it is reconnecting, keeps each pane's stream to resume,
    /// and opens Rex again (`reconnect`). Once per loss: a connection already
    /// replaced, or one being replaced, is not lost again.
    private func lost(_ lostControl: RexControl, reason: String) {
        guard link.withLock({ $0.control === lostControl }) else { return }
        guard reopen != nil else { return end(identified(reason)) }
        let start = core.withLock { state -> Bool in
            guard !state.ended, !state.reconnecting else { return false }
            state.reconnecting = true
            for (block, lane) in state.lanes {
                var parser = lane.parser
                if let resume = parser.resume() { state.suspended[block] = (parser, resume) }
            }
            for block in Array(state.lanes.keys) { state.dropLane(block) }
            publish(state)
            return true
        }
        reap()
        guard start else { return }
        RexRouteLog.lost(route)
        transport.close()
        Task { [weak self] in await self?.reconnect() }
    }

    /// Opens Rex again by `policy`, while the page shows the session in the
    /// foreground (a terminal off screen waits until it shows again): at once,
    /// then after each wait; a network change or the page showing again cuts
    /// a wait short (`checkAlive`, `setOnScreen`). Each hello carries the
    /// newest reconnect token, so Rex continues this client. Once the tries
    /// have gone on for the policy's minute, or a sign-in failed (it would ask
    /// again on every try), the terminal gives up: its screen says it is
    /// disconnected, with Reconnect.
    private func reconnect() async {
        guard let reopen else { return }
        let lostRoute = route
        let started = ContinuousClock.now
        var token = control.reconnectToken
        var failures = 0
        while await pageShows() {
            core.withLock { $0.retryNow = false }
            do {
                let (transport, control) = try await reopen(token)
                // A welcome replaces the token, even if the rest fails.
                token = control.reconnectToken ?? token
                if try await relink(transport, control) {
                    RexRouteLog.reconnected(
                        transport.route, result: control.resumed ? .resumed : .attached,
                        attempts: failures + 1, since: started
                    )
                }
                return
            } catch is CancellationError {
                return
            } catch {
                RexRouteLog.reconnectFailed(error)
                failures += 1
                let spent = ContinuousClock.now - started
                guard spent < policy.limit, !SSHApprovalCache.isAuthenticationFailure(error) else {
                    RexRouteLog.reconnected(lostRoute, result: .gaveUp, attempts: failures, since: started)
                    return end(identified(error.localizedDescription), final: false)
                }
            }
            let delay = policy.delay(after: failures)
            let wait = Task<Void, Never> { _ = try? await Task.sleep(for: delay) }
            backoff.withLock { $0 = wait }
            if core.withLock({ $0.ended || $0.retryNow }) { wait.cancel() }
            await wait.value
        }
    }

    /// The next try goes now: the one waiting goes at once, and one under way
    /// is followed without a wait.
    private func retryNow() {
        core.withLock { $0.retryNow = true }
        backoff.withLock { $0 }?.cancel()
    }

    /// Waits for the page to show the session in the foreground: true once it
    /// does, false when the terminal ended.
    private func pageShows() async -> Bool {
        await withCheckedContinuation { continuation in
            let now = core.withLock { state -> Bool? in
                if state.ended { return false }
                if state.onScreen { return true }
                state.shownWaiters.append(continuation)
                return nil
            }
            if let now { continuation.resume(returning: now) }
        }
    }

    /// Carries the session over a control connection Rex welcomed again. A
    /// continued client (`RexControl.resumed`) is still attached and owns its
    /// panes: only the view is read, since the events sent while it was away
    /// are lost. A new client attaches again and takes the shown pane as it
    /// opens. Then the lanes open: each stream that was kept resumes, the rest
    /// start over. True once carried; false when the terminal ended meanwhile,
    /// or Rex says the session is gone, which ends it. Throws why to try again.
    private func relink(_ transport: any RexTransport, _ control: RexControl) async throws -> Bool {
        link.withLock { $0 = (transport, control) }
        control.onEvent { [weak self] frame in
            if let event = RexEvent(frame: frame) { self?.receive(event) }
        }
        // Rex may have been updated while the connection was down.
        learnIdentity(over: control)
        control.onEnd { [weak self, weak control] error in
            guard let self, let control else { return }
            self.lost(control, reason: error.localizedDescription)
        }
        let view: RexView?
        do {
            if control.resumed {
                let answer = try await control.call("session.view", ["session_id": sessionID])
                view = try? JSONDecoder().decode(RexView.self, from: answer)
            } else {
                let attached = try await control.call("session.attach", ["session_id": sessionID])
                struct Attached: Decodable { let client_id: String?; let view: RexView? }
                let decoded = try? JSONDecoder().decode(Attached.self, from: attached)
                core.withLock { state in
                    state.me = decoded?.client_id
                    state.owned = []
                    state.sized = [:]
                }
                view = decoded?.view
            }
        } catch RexClientError.refused(_, let message) {
            end(identified("Rex no longer has this session: \(message)"))
            return false
        } catch {
            transport.close()
            throw error
        }
        let detached = await RexBlockList.detached(in: sessionID, over: control)
        let (installed, gone, start) = core.withLock { state -> (Bool, (String, [String], Set<String>)?, Bool) in
            guard !state.ended else { return (false, nil, false) }
            state.reconnecting = false
            // Every pane gets its stream again, those that failed on the way down too.
            state.deadLanes = []
            state.attempts = [:]
            for waiter in state.waiting { waiter.resume(returning: true) }
            state.waiting = []
            let gone = view.flatMap { apply(view: $0, detached: detached, to: &state) }
            publish(state)
            return (true, gone, startSwitching(&state))
        }
        guard installed else {
            transport.close()
            return false
        }
        if start { Task { await runLanes() } }
        if let gone { leave(gone.0, order: gone.1, surviving: gone.2, reason: "The pane closed in Rex.") }
        return true
    }

    /// Notes the revision `control`'s welcome chose, then asks its Rex for its
    /// version, off the path that opens the pane.
    private func learnIdentity(over control: RexControl) {
        core.withLock { $0.identity = RexServerIdentity(control: control) }
        Task { [weak self] in
            guard let version = await RexServerIdentity.version(over: control), let self,
                  // A newer connection's Rex is not this one's to name.
                  link.withLock({ $0.control === control }) else { return }
            core.withLock { $0.identity.version = version }
        }
    }

    /// An error the terminal ends with, followed by which Rex said it.
    private func identified(_ reason: String) -> String {
        core.withLock { $0.identity }.annotate(reason)
    }

    /// Typing waits here while the connection comes back: true once it is
    /// back, false when the terminal ended instead.
    private func linked() async -> Bool {
        await withCheckedContinuation { continuation in
            let now = core.withLock { state -> Bool? in
                if state.ended { return false }
                guard state.reconnecting else { return true }
                state.waiting.append(continuation)
                return nil
            }
            if let now { continuation.resume(returning: now) }
        }
    }

    /// Continues `block`'s stream on a new connection with RESUME: Rex sends
    /// what the pane wrote since, from the first byte this side has not used,
    /// with no ticket and no snapshot, so the pane's screen and history carry
    /// on as they were. A refusal starts the stream over (`startOver`).
    private func resumeLane(_ block: String, parser: RexDataStream, message: RexSocketMessage) async throws {
        let flow = queue.makeFlow()
        let generation = core.withLock { state -> Int in
            state.nextGeneration += 1
            state.lanes[block] = Lane(stream: nil, parser: parser, generation: state.nextGeneration, flow: flow)
            return state.nextGeneration
        }
        let stream: any RexSocket
        do {
            stream = try await transport.openData(inboundFlow: flow) { [weak self] event in
                self?.receiveData(event, block: block, generation: generation)
            }
        } catch {
            core.withLock { state in
                guard state.lanes[block]?.generation == generation else { return }
                state.dropLane(block)
            }
            reap()
            throw error
        }
        let kept = core.withLock { state -> Bool in
            guard !state.ended, state.lanes[block]?.generation == generation else { return false }
            state.lanes[block]?.stream = stream
            state.deadLanes.remove(block)
            return true
        }
        guard kept else {
            stream.close()
            return
        }
        try await stream.send(message)
    }

    /// `block` is gone from the host. If it is the pane on screen, move to its
    /// neighbour (the next, else the one before); with none left the terminal
    /// ends with `reason`.
    private func closed(_ block: String, reason: String) {
        let order = core.withLock { $0.layout?.panes.map(\.blockID) ?? [block] }
        leave(block, order: order, surviving: Set(order), reason: reason)
        // A detached block's close changes no view revision, so no view read drops it.
        core.withLock { state in
            guard state.layout?.isDetached(block) == true else { return }
            state.layout?.removeDetached(block)
            publish(state)
        }
    }

    /// The pane on screen is `block`, and it is gone: show the neighbour it
    /// had in `order` among `surviving`, or end the terminal with `reason`.
    /// Nothing happens for a pane that is not on screen.
    private func leave(_ block: String, order: [String], surviving: Set<String>, reason: String) {
        // `surviving` comes from a view that may be stale: what Rex has closed since is not in it.
        let (onScreen, alive) = core.withLock { state -> (Bool, Set<String>) in
            state.closedBlocks.insert(block)
            // Its lane goes with it; the socket closes outside the lock.
            state.dropLane(block)
            state.deadLanes.insert(block)
            state.live.remove(block)
            state.owned.remove(block)
            state.sized[block] = nil
            return (!state.ended && state.requested == block, surviving.subtracting(state.closedBlocks))
        }
        reap()
        guard onScreen else { return }
        if let next = RexSessionLayout.neighbour(of: block, in: order, surviving: alive) {
            show(next)
        } else {
            // The last pane: its program's exit status is what the person wants to know.
            let exited = core.withLock { state in
                state.exit[block].map { exit in
                    exit.error.map { "\(Self.name(of: block, in: state)) exited: \($0)." }
                        ?? "\(Self.name(of: block, in: state)) exited with status \(exit.code)."
                }
            }
            end(exited ?? reason)
        }
    }

    // MARK: - The session's view

    private func receive(_ event: RexEvent) {
        guard event.session == sessionID else { return }
        switch event {
        case .viewChanged(_, let revision):
            core.withLock { $0.wanted = max($0.wanted, revision) }
            readView()
        case .title(_, let block, let title):
            core.withLock { state in
                state.titles[block] = title
                publish(state)
            }
        case .status(_, let block, let record):
            changeRecords(of: block) { records in
                if let index = records.firstIndex(where: { $0.id == record.id }) {
                    records[index] = record
                } else {
                    records.append(record)
                }
            }
        case .statusRemoved(_, let block, let ids):
            changeRecords(of: block) { $0.removeAll { ids.contains($0.id) } }
        case .childExited(_, let block):
            // The program is gone; so is whatever it reported.
            changeRecords(of: block) { $0 = [] }
        case .blockCreated:
            core.withLock { $0.listStale = true }
            readView()
        case .dropped:
            // An event too large to send was dropped: what it changed is read again.
            core.withLock { $0.listStale = true }
            readView()
        case .blockClosed(_, let block):
            closed(block, reason: "The pane closed in Rex.")
        case .ownerChanged(_, let block, let owner):
            ownerChanged(block, owner: owner)
        case .sessionDestroyed:
            end("The Rex session was closed.")
        default:
            break
        }
    }

    private func changeRecords(of block: String, _ change: (inout [SSHTerminalPaneRecord]) -> Void) {
        core.withLock { state in
            var records = state.records[block] ?? []
            change(&records)
            state.records[block] = records
            state.recordsTouched.insert(block)
            publish(state)
        }
    }

    /// Reads the view again if an event announced a newer one than the one
    /// applied: one read at a time, again if another event came meanwhile.
    private func readView() {
        let start = core.withLock { state -> Bool in
            guard !state.ended, !state.reading, state.viewStale else { return false }
            state.reading = true
            return true
        }
        guard start else { return }
        Task { [weak self] in
            while let self {
                core.withLock { $0.listStale = false }
                let control = control, sessionID = sessionID
                async let answer = try? control.call("session.view", ["session_id": sessionID])
                async let detached = RexBlockList.detached(in: sessionID, over: control)
                let decoded = await answer.flatMap { try? JSONDecoder().decode(RexView.self, from: $0) }
                let listed = await detached
                let (again, gone, start) = core.withLock { state -> (Bool, (String, [String], Set<String>)?, Bool) in
                    var gone: (String, [String], Set<String>)?
                    if let decoded { gone = apply(view: decoded, detached: listed, to: &state) }
                    // A read that failed waits for the next event.
                    let again = decoded != nil && !state.ended && state.viewStale
                    if !again { state.reading = false }
                    // A new pane this view lists is shown now: its lane opens.
                    return (again, gone, startSwitching(&state))
                }
                if start { Task { await runLanes() } }
                if let gone { leave(gone.0, order: gone.1, surviving: gone.2, reason: "The pane closed in Rex.") }
                if !again { return }
            }
        }
    }

    /// Applies a view unless a newer one already is (replies can overtake each
    /// other), publishes it, and asks for the titles of panes not yet read. A
    /// view without a revision counts as at least the newest one announced.
    /// Returns the pane on screen, with its neighbours, if the view no longer
    /// lists it.
    /// `detached` is the session's detached terminals as read with the view;
    /// nil keeps the ones the last layout had.
    @discardableResult
    private func apply(view: RexView, detached: [RexBlockList.Block]? = nil, to state: inout State) -> (String, [String], Set<String>)? {
        if let revision = view.revision, let applied = state.revision, revision < applied { return nil }
        state.revision = view.revision ?? max(state.revision ?? -1, state.wanted)
        // A list read before a detached block closed does not bring it back.
        let closed = state.closedBlocks
        let listed = (detached ?? state.layout?.detached ?? []).filter { $0.blockID.map { !closed.contains($0) } ?? false }
        let layout = RexSessionLayout(view: view, detached: listed)
        let before = state.layout?.panes.map(\.blockID)
        // A placed pane the new view no longer lists is closed. A detached one
        // the list dropped may have been placed between the two reads (Rex
        // answers them in either order), so only `block_closed` closes it.
        let placed = state.layout?.panes.filter { $0.windowID != RexBlockList.detachedID }.map(\.blockID)
        if let placed { state.closedBlocks.formUnion(Set(placed).subtracting(layout.panes.map(\.blockID))) }
        state.layout = layout
        for pane in layout.panes {
            if let label = pane.label { state.labels[pane.blockID] = label }
        }
        Self.showCreated(in: &state)
        publish(state)
        for pane in layout.panes where state.titlesAsked.insert(pane.blockID).inserted {
            readDetails(of: pane.blockID)
        }
        guard !layout.contains(state.requested), let before, placed?.contains(state.requested) == true else { return nil }
        return (state.requested, before, Set(layout.panes.map(\.blockID)))
    }

    /// Reads a pane's title, the status its program reports, and how it ended,
    /// once. A read that fails (an older Rex) leaves its field out.
    private func readDetails(of block: String) {
        Task { [weak self] in
            guard let self else { return }
            async let titleAnswer = try? control.call("com.superlogical.terminal.title", blockCall([:], block: block))
            async let statusAnswer = try? control.call("com.superlogical.terminal.program_status", blockCall([:], block: block))
            async let processAnswer = try? control.call("com.superlogical.terminal.process", blockCall([:], block: block))
            struct Title: Decodable { let title: String? }
            struct Status: Decodable { let records: [SSHTerminalPaneRecord]? }
            struct Process: Decodable {
                struct Exit: Decodable {
                    let exitCode: Int
                    let error: String?
                    enum CodingKeys: String, CodingKey { case exitCode = "exit_code", error }
                }
                /// Null while the program runs, and for a pane that started none.
                let lastExit: Exit?
                enum CodingKeys: String, CodingKey { case lastExit = "last_exit" }
            }
            let title = await titleAnswer.flatMap { try? JSONDecoder().decode(Title.self, from: $0).title }
            let records = await statusAnswer.flatMap { try? JSONDecoder().decode(Status.self, from: $0).records }
            let ended = await processAnswer
                .flatMap { try? JSONDecoder().decode(Process.self, from: $0) }
                .flatMap(\.lastExit)
                .map { RexPaneExit(code: $0.exitCode, error: $0.error) }
            // An event that came first is newer.
            core.withLock { state in
                if let title, state.titles[block] == nil { state.titles[block] = title }
                if let records, !state.recordsTouched.contains(block) { state.records[block] = records }
                if let ended, !state.exitTouched.contains(block) { state.exit[block] = ended }
                publish(state)
            }
        }
    }

    private static func name(of block: String, in state: State) -> String {
        RexSnapshot.Pane(
            blockID: block, label: state.labels[block], title: state.titles[block], pwd: nil, records: [], command: nil
        ).displayName
    }

    /// What the pane's icon starts from while its program reports status
    /// (`RexSessionState.programName`); nil for a plain shell.
    private static func program(of block: String, in state: State) -> String? {
        RexSessionState.program(title: state.titles[block], records: state.records[block] ?? [], label: state.labels[block])
    }

    private static func snapshot(_ state: State) -> RexSessionState {
        // Until a view has been read, the pane that was asked for is the only one known.
        let panes: [RexSessionState.Pane] = state.layout?.panes.map {
            .init(
                blockID: $0.blockID, name: name(of: $0.blockID, in: state), windowID: $0.windowID, windowName: $0.windowName,
                program: program(of: $0.blockID, in: state), records: state.records[$0.blockID] ?? [],
                exit: state.exit[$0.blockID], theme: state.themes[$0.blockID] ?? .builtIn
            )
        } ?? [.init(
            blockID: state.requested, name: name(of: state.requested, in: state), program: program(of: state.requested, in: state),
            records: state.records[state.requested] ?? [], exit: state.exit[state.requested],
            theme: state.themes[state.requested] ?? .builtIn
        )]
        return RexSessionState(
            panes: panes,
            shown: state.requested,
            // The streams a lost connection carried come back with their screens.
            live: Set(state.lanes.keys).union(state.suspended.keys),
            minimap: state.layout?.minimap(around: state.requested) ?? [],
            reconnecting: state.reconnecting
        )
    }

    private func publish(_ state: State) {
        updateSink.yield(Self.snapshot(state))
    }

    /// Rex writes tickets as base64url without padding.
    static func base64URL(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }
}
