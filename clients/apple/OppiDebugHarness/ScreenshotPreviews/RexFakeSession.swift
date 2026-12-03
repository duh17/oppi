#if DEBUG
import Foundation
import GhosttyVt
import Synchronization

/// A stand-in for one pane's data connection (`/api/data`, `rex.data.terminal.v1`)
/// behind the byte pipe `RexBridge.command` opens: it upgrades the connection,
/// reads HELLO's ticket, answers WELCOME, and sends what the caller makes up
/// (`emitSnapshot`, `emit`, `closePane`), as Rex frames it. The client under
/// test speaks the real wire protocol to something that only decides the bytes.
/// As on Rex, the connection belongs to no pane until HELLO's ticket names one.
final class RexFakeDataHost: Sendable {
    private struct State {
        var sink: SSHPTYByteSink?
        var inbound = Data()
        var upgraded = false
        var ticket: Data?
        var block: String?
        var closed = false
        var snapshotted = false
        /// The reconnect token of the last WELCOME.
        var token: Data?
        /// Stream bytes sent after WELCOME, across every connection of the stream.
        var sent: UInt64 = 0
        /// The count a RESUME carried, when this connection resumed a stream.
        var resumedAt: UInt64?
        /// Half open (`silence`): nothing reaches the client.
        var silent = false
    }

    /// What a RESUME continues: the stream whose last WELCOME gave `token`, if
    /// it is still kept and its count matches, as its pane and the bytes it sent.
    typealias Resume = @Sendable (_ token: Data, _ received: UInt64) -> (block: String, sent: UInt64)?

    private let nonce: UInt64
    /// The pane a ticket was issued for, as `data.connect` recorded it.
    private let pane: @Sendable (Data) -> String?
    private let resume: Resume?
    private let state = Mutex(State())

    init(nonce: UInt64 = 42, pane: @escaping @Sendable (Data) -> String?, resume: Resume? = nil) {
        self.nonce = nonce
        self.pane = pane
        self.resume = resume
    }

    /// The token of this connection's last WELCOME, and the stream bytes sent so far.
    var resumePoint: (token: Data, sent: UInt64)? { state.withLock { state in state.token.map { ($0, state.sent) } } }
    /// The count a RESUME carried, when this connection resumed a stream.
    var resumedAt: UInt64? { state.withLock { $0.resumedAt } }

    /// The network went away under this stream: no close frame.
    func drop() {
        let sink = state.withLock { state -> SSHPTYByteSink? in
            guard !state.closed else { return nil }
            state.closed = true
            return state.sink
        }
        sink?(.exitSignal("the network went away"))
        sink?(.closed)
    }

    /// The far end went away without a word: nothing reaches the client.
    func silence() {
        state.withLock { $0.silent = true }
    }

    /// Rex closes the connection with `code` and `reason`, then the bridge
    /// ends behind the frame, as for `closePane`.
    func close(code: UInt16, reason: String) {
        deliver(Self.frame(0x08, Data([UInt8(code >> 8), UInt8(code & 0xFF)]) + Data(reason.utf8)))
        let sink = state.withLock { state -> SSHPTYByteSink? in
            state.closed = true
            return state.sink
        }
        sink?(.eof)
        sink?(.exitStatus(0))
        sink?(.closed)
    }

    /// The pane this connection serves: nil until HELLO's ticket names one.
    var block: String? { state.withLock { $0.block } }
    /// The client upgraded the connection to a WebSocket.
    var isUpgraded: Bool { state.withLock { $0.upgraded } }

    /// The client's end of the pipe. Its output reaches `sink`; closing it
    /// reports `.closed` there, as an SSH channel's close does.
    func open(sink: @escaping SSHPTYByteSink) -> SSHExecStream {
        state.withLock { $0.sink = sink }
        return SSHExecStream(
            send: { [self] in receive($0) },
            close: { [self] in
                let sink = state.withLock { state -> SSHPTYByteSink? in
                    guard !state.closed else { return nil }
                    state.closed = true
                    return state.sink
                }
                sink?(.closed)
            }
        )
    }

    /// The client closed its end of the pipe.
    var isClosed: Bool { state.withLock { $0.closed } }
    /// The data connection is open and welcomed: output can flow.
    var isWelcomed: Bool { state.withLock { $0.ticket != nil } }

    /// The pane's snapshot went out: its program's output can follow.
    var isStreaming: Bool { state.withLock { $0.snapshotted } }

    /// The pane's screen as Ghostty's snapshot, then Rex's `resize` message,
    /// which ends it, and the `theme` that follows it when the pane's colors
    /// are not all built in (`theme`: the message's fields, as Rex's JSON).
    func emitSnapshot(_ snapshot: Data, columns: Int = 80, rows: Int = 24, theme: String? = nil) {
        state.withLock { $0.snapshotted = true }
        var bytes = snapshot + message(#"{"type":"resize","cols":\#(columns),"rows":\#(rows)}"#)
        if let theme { bytes += message(#"{"type":"theme",\#(theme)}"#) }
        stream(bytes)
    }

    /// The pane's default colors changed (another client took it, or set its own).
    func emitTheme(_ fields: String) {
        stream(message(#"{"type":"theme",\#(fields)}"#))
    }

    /// The program's output.
    func emit(_ text: String) {
        stream(Data(text.utf8))
    }

    /// The program exited.
    func emitChildExit(code: Int) {
        stream(message(#"{"type":"child_exited","exit_code":\#(code)}"#))
    }

    /// Stream bytes, counted as Rex counts them for a resume.
    private func stream(_ bytes: Data) {
        state.withLock { $0.sent += UInt64(bytes.count) }
        deliver(Self.frame(0x02, bytes))
    }

    /// Rex closed the pane: WebSocket close 4000. The bridge is `exec nc -U`,
    /// so `nc` exits when Rex closes the socket and the channel reports its
    /// end right behind the frame: EOF, exit status 0, closed.
    func closePane() {
        deliver(Self.frame(0x08, Data([0x0F, 0xA0])))
        let sink = state.withLock { state -> SSHPTYByteSink? in
            state.closed = true
            return state.sink
        }
        sink?(.eof)
        sink?(.exitStatus(0))
        sink?(.closed)
    }

    /// The command ended, as the bridge's exit does.
    func end(status: Int) {
        let sink = state.withLock { state -> SSHPTYByteSink? in
            state.closed = true
            return state.sink
        }
        sink?(.exitStatus(status))
        sink?(.closed)
    }

    private func message(_ json: String) -> Data { Data("\u{1B}_rex1;\(nonce);\(json)\u{1B}\\".utf8) }

    /// Bytes from the client: the upgrade request, then masked frames (HELLO).
    private func receive(_ bytes: Data) {
        var answers: [Data] = []
        state.withLock { state in
            guard !state.closed else { return }
            state.inbound.append(bytes)
            while true {
                if !state.upgraded {
                    guard let end = state.inbound.range(of: Data("\r\n\r\n".utf8)) else { return }
                    let head = String(decoding: state.inbound[..<end.lowerBound], as: UTF8.self)
                    state.inbound.removeSubrange(..<end.upperBound)
                    let key = head.split(separator: "\r\n")
                        .first { $0.lowercased().hasPrefix("sec-websocket-key:") }
                        .map { $0.dropFirst("sec-websocket-key:".count).trimmingCharacters(in: .whitespaces) } ?? ""
                    answers.append(Data("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nSec-Websocket-Accept: \(RexWebSocketCodec.accept(for: key))\r\nSec-Websocket-Protocol: rex.data.terminal.v1\r\nUpgrade: websocket\r\n\r\n".utf8))
                    state.upgraded = true
                    continue
                }
                let bytes = [UInt8](state.inbound)
                guard bytes.count >= 2 else { return }
                var length = Int(bytes[1] & 0x7F)
                var offset = 2
                if length == 126 {
                    guard bytes.count >= 4 else { return }
                    length = Int(bytes[2]) << 8 | Int(bytes[3])
                    offset = 4
                }
                guard bytes.count >= offset + 4 + length else { return }
                let mask = Array(bytes[offset..<(offset + 4)])
                let payload = bytes[(offset + 4)..<(offset + 4 + length)].enumerated().map { $0.element ^ mask[$0.offset % 4] }
                state.inbound.removeSubrange(..<(offset + 4 + length))
                // HELLO: 0x01, then the 16-byte ticket. RESUME: 0x02, the
                // last WELCOME's token, then the bytes received (64-bit, little
                // endian). WELCOME: 0x81, a reconnect token, 60 s of keep, and
                // the stream's nonce. REJECT: 0x82 and a reason.
                guard bytes[0] & 0x0F == 0x02 else { continue }
                let token: Data
                if payload.first == 0x01, payload.count == 17 {
                    state.ticket = Data(payload[1...])
                    state.block = pane(Data(payload[1...]))
                    token = Data(payload[1...])
                } else if payload.first == 0x02, payload.count == 25 {
                    let received = (0..<8).reduce(UInt64(0)) { $0 | UInt64(payload[17 + $1]) << ($1 * 8) }
                    state.resumedAt = received
                    guard let resumed = resume?(Data(payload[1..<17]), received) else {
                        answers.append(Self.frame(0x02, Data([0x82, 0x01])))
                        continue
                    }
                    state.ticket = Data(payload[1..<17])
                    state.block = resumed.block
                    state.sent = resumed.sent
                    state.snapshotted = true
                    token = Data(payload[1..<17].map { $0 ^ 0xFF })
                } else {
                    continue
                }
                state.token = token
                var welcome = Data([0x81]) + token + Data(repeating: 0, count: 3)
                welcome += Data([0x60, 0xEA, 0, 0])
                welcome += Data((0..<8).map { UInt8((nonce >> ($0 * 8)) & 0xFF) })
                answers.append(Self.frame(0x02, welcome))
            }
        }
        deliver(answers)
    }

    private func deliver(_ frame: Data) { deliver([frame]) }

    private func deliver(_ frames: [Data]) {
        let sink = state.withLock { $0.closed || $0.silent ? nil : $0.sink }
        for frame in frames { sink?(.data(frame)) }
    }

    /// An unmasked server frame with the final bit set.
    private static func frame(_ opcode: UInt8, _ payload: Data) -> Data {
        var frame = Data([0x80 | opcode])
        if payload.count < 126 {
            frame.append(UInt8(payload.count))
        } else if payload.count <= 0xFFFF {
            frame.append(126)
            frame.append(contentsOf: [UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        } else {
            frame.append(127)
            frame.append(contentsOf: (0..<8).reversed().map { UInt8((UInt64(payload.count) >> ($0 * 8)) & 0xFF) })
        }
        return frame + payload
    }
}

/// One Rex session on a fake host, for previews and tests of a session
/// terminal: panes tiled in one window in a row (or the view a test gives),
/// answering the control calls the terminal makes, and serving each pane's
/// data connection from a snapshot. It records every request, so a test can
/// say what the terminal asked of Rex (and what it never did).
final class RexFakeSession: Sendable {
    struct Pane: Sendable {
        let block: String
        let label: String
        let title: String
        /// What the pane's screen shows when its data connection opens.
        let screen: String
        /// The OSC 7501 records `program_status` answers, as Rex's JSON; none for a plain shell.
        var records = "[]"
        /// The folder `pwd` answers (a path or an OSC 7 `file://` URL); none until the shell reports.
        var pwd: String?
        /// How the program ended, for a pane that stays after it (`--keep-open`):
        /// what `process` answers, as Rex keeps it. None while it runs.
        var ended: Exit?
        /// In no window: the view leaves it out, and `session.list_blocks` lists
        /// it as detached.
        var detached = false
        /// The `theme` the pane's stream sends after its first `resize`, as the
        /// message's fields in Rex's JSON (`"background":"#1a1b26",…`); none
        /// while every color is built in.
        var theme: String?
        /// The pane's program: what it prints back for what the terminal
        /// writes to the pane (`terminal.write`'s `data`), or nil for nothing.
        /// Without one, writes reach nothing.
        var program: (@Sendable (String) -> String?)?

        struct Exit: Sendable {
            let code: Int
            let error: String?
        }
    }

    private struct State {
        var panes: [Pane]
        var view: String
        var revision = 1
        /// Each ticket `data.connect` issued, by its pane.
        var tickets: [Data: String] = [:]
        var issued = 0
        /// Panes `session.new_split` made, for their block ids.
        var created = 0
        var served: [RexFakeDataHost] = []
        var held: Set<String> = []
        var refusing: Set<String> = []
        /// Limits `refusing` to requests that name one of these panes.
        var refusingBlocks: Set<String>?
        var directURLs: [URL] = []
        /// Every control host, oldest first.
        var controlHosts: [RexFakeHost] = []
        /// The reconnect tokens the control welcomes gave, oldest first.
        var clientTokens: [String] = []
        /// A hello with the newest token continues the client.
        var resumesClients = true
        /// A RESUME of a kept stream continues it.
        var resumesStreams = true
        /// What `server.status` answers; none refuses it.
        var serverStatus: String?
        /// Each pane's terminal size, in cells, once something sized it.
        var sizes: [String: Size] = [:]
        /// Each pane's owner, the client whose size it uses: a resize from the
        /// terminal waits while another client owns the pane, as on Rex.
        var owners: [String: String] = [:]
        /// The size the terminal last asked for, per pane: Rex keeps it, and
        /// applies it when the terminal owns the pane again.
        var desired: [String: Size] = [:]
        /// Panes another client takes again, at this size, each time the
        /// terminal takes them (`fight`).
        var fighting: [String: Size] = [:]
        /// Panes another client takes once, at this size, the moment the
        /// terminal takes them, before Rex answers the take (`snatch`).
        var snatching: [String: Size] = [:]
    }

    struct Size: Equatable, Sendable {
        let columns: Int
        let rows: Int
    }

    let sessionID: String
    /// The pings of the terminal's control connections (`connect`).
    let keepalive: RexKeepalive
    private let state: Mutex<State>
    private let host = Mutex<RexFakeHost?>(nil)

    /// `panes` sit in one window, left to right, in the tiled layer.
    init(sessionID: String, panes: [Pane], keepalive: RexKeepalive = .standard) {
        self.sessionID = sessionID
        self.keepalive = keepalive
        state = Mutex(State(panes: panes, view: ""))
        let view = viewJSON(revision: 1)
        state.withLock { $0.view = view }
    }

    /// The panes, left to right: the ones the session started with and the
    /// ones `session.new_split` added, detached ones too.
    var panes: [Pane] { state.withLock { $0.panes } }

    /// The session's view as Rex answers `session.view`: one window, a tiled
    /// layer, `layout.rect [0,0,1,1]`, and a split per extra pane (horizontal,
    /// the first pane before, the rest after).
    func viewJSON(revision: Int? = nil) -> String {
        let revision = revision ?? state.withLock { $0.revision }
        let panes = panes.filter { !$0.detached }
        func block(_ pane: Pane) -> String {
            #"{"block_id":"\#(pane.block)","label":"\#(pane.label)","creator_name":"com.superlogical.terminal","flavor":"com.superlogical.terminal.shell"}"#
        }
        func layout(_ panes: ArraySlice<Pane>, x: Double, width: Double) -> String {
            guard let first = panes.first else { return "null" }
            if panes.count == 1 {
                return #"{"rect":[\#(x),0,\#(width),1],"block_id":"\#(first.block)"}"#
            }
            let ratio = 1 / Double(panes.count)
            let before = #"{"rect":[\#(x),0,\#(width * ratio),1],"block_id":"\#(first.block)"}"#
            let after = layout(panes.dropFirst(), x: x + width * ratio, width: width - width * ratio)
            return #"{"rect":[\#(x),0,\#(width),1],"split":{"split_id":"split:\#(first.block)","direction":"horizontal","ratio":\#(ratio),"before":\#(before),"after":\#(after)}}"#
        }
        let window = "window:\(sessionID)-1"
        return #"{"revision":\#(revision),"session_id":"\#(sessionID)","label":"preview","active_window_id":"\#(window)","windows":[{"window_id":"\#(window)","label":"Window 1","focused_block_id":"\#(panes.first?.block ?? "")","layers":[{"layer_id":"layer:1","kind":"tiled","bounds":[0,0,1,1],"layout":\#(layout(panes[...], x: 0, width: 1)),"blocks":[\#(panes.map(block).joined(separator: ","))]}]}]}"#
    }

    /// Replaces the view `session.view` and `session.attach` answer.
    func setView(_ json: String, revision: Int) {
        state.withLock {
            $0.view = json
            $0.revision = revision
        }
    }

    /// Puts a detached pane in the window. The view `session.view` answers
    /// stays as it was until `setView`, as a view read just before the move.
    func place(_ block: String) {
        state.withLock { state in
            guard let index = state.panes.firstIndex(where: { $0.block == block }) else { return }
            state.panes[index].detached = false
        }
    }

    /// `data.connect` for these panes is not answered until `release`.
    func hold(dataConnectFor blocks: Set<String>) { state.withLock { $0.held = blocks } }

    /// These methods answer `not_found`, as Rex does for a pane that closed:
    /// for every pane, or only a request that names one of `blocks`.
    func refuse(_ methods: Set<String>, for blocks: Set<String>? = nil) {
        state.withLock {
            $0.refusing = methods
            $0.refusingBlocks = blocks
        }
    }

    /// Answers the held `data.connect` for `block`.
    func release(dataConnectFor block: String) {
        guard let host = host.withLock({ $0 }),
              let request = host.requests.last(where: { $0.method == "data.connect" && $0.string("block_id") == block }) else { return }
        state.withLock { _ = $0.held.remove(block) }
        host.respond(to: request, issueTicket(for: block))
    }

    /// Answers the held `data.connect` for `block` with `not_found`: the pane closed meanwhile.
    func refuse(dataConnectFor block: String) {
        guard let host = host.withLock({ $0 }),
              let request = host.requests.last(where: { $0.method == "data.connect" && $0.string("block_id") == block }) else { return }
        state.withLock { _ = $0.held.remove(block) }
        host.refuse(request, code: "not_found", message: "no such block")
    }

    /// `block`'s terminal size now, or nil before anything sized it.
    func size(of block: String) -> Size? { state.withLock { $0.sizes[block] } }

    /// The client id `session.attach` gives the terminal; it owns what it takes.
    static let terminalClient = "client:preview"
    /// The other client of the session, such as the host's own Rex app.
    static let otherClient = "client:other"

    /// Another client of the session (the host's own Rex app) takes `block`
    /// and sizes it for its window, as the Mac app can when the session's
    /// layout changes. Rex announces the new owner (`block_owner_changed`).
    func takeAsAnotherClient(_ block: String, columns: Int, rows: Int) {
        let previous = state.withLock { $0.owners.updateValue(Self.otherClient, forKey: block) }
        ownerChanged(block, owner: Self.otherClient, previous: previous)
        apply(Size(columns: columns, rows: rows), to: block)
    }

    /// The next time the terminal takes `block`, another client takes it
    /// straight back, so both owner changes reach the terminal before the
    /// answer to its take does.
    func snatch(_ block: String, columns: Int, rows: Int) {
        state.withLock { $0.snatching[block] = Size(columns: columns, rows: rows) }
    }

    /// Another client takes `block` now, and again each time the terminal
    /// takes it back: two clients that each insist on their own size.
    func fight(for block: String, columns: Int, rows: Int) {
        state.withLock { $0.fighting[block] = Size(columns: columns, rows: rows) }
        takeAsAnotherClient(block, columns: columns, rows: rows)
    }

    private func ownerChanged(_ block: String, owner: String, previous: String?) {
        let before = previous.map { #","previous":"\#($0)""# } ?? ""
        sessionEvent("block_owner_changed", #"{"block_id":"\#(block)","owner":"\#(owner)"\#(before),"reason":"take"}"#)
    }

    /// Sizes `block`'s terminal.
    private func apply(_ size: Size, to block: String) {
        state.withLock { $0.sizes[block] = size }
    }

    /// `com.superlogical.terminal.resize`: at once for a pane no other client
    /// has taken, else when the terminal takes it back.
    /// Hands a write to the pane's program and streams what it prints back.
    private func write(_ request: RexFakeHost.Request, to block: String) {
        guard let program = panes.first(where: { $0.block == block })?.program,
              let object = try? JSONSerialization.jsonObject(with: Data(request.payload.utf8)) as? [String: Any],
              let data = (object["args"] as? [String: Any])?["data"] as? String,
              let output = program(data) else { return }
        dataHosts.last { $0.block == block && $0.isStreaming }?.emit(output)
    }

    private func resize(_ request: RexFakeHost.Request) {
        guard let block = request.string("block_id"),
              let object = try? JSONSerialization.jsonObject(with: Data(request.payload.utf8)) as? [String: Any],
              let args = object["args"] as? [String: Any],
              let columns = args["columns"] as? Int, let rows = args["rows"] as? Int else { return }
        let size = Size(columns: columns, rows: rows)
        let waits = state.withLock { state -> Bool in
            state.desired[block] = size
            return state.owners[block] == Self.otherClient
        }
        if !waits { apply(size, to: block) }
    }

    /// `session.own_block` with `take`: the panes are the terminal's, Rex
    /// announces each new owner, and the size the terminal last asked for
    /// applies. A pane another client fights for is taken again by that
    /// client; one it snatches, before Rex answers.
    private func take(_ request: RexFakeHost.Request) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(request.payload.utf8)) as? [String: Any],
              let blocks = object["block_ids"] as? [String] else { return }
        for block in blocks {
            let (previous, desired, fought, snatched) = state.withLock { state in
                (state.owners.updateValue(Self.terminalClient, forKey: block), state.desired[block],
                 state.fighting[block], state.snatching.removeValue(forKey: block))
            }
            guard previous != Self.terminalClient else { continue }
            ownerChanged(block, owner: Self.terminalClient, previous: previous)
            if let desired { apply(desired, to: block) }
            if let snatched { takeAsAnotherClient(block, columns: snatched.columns, rows: snatched.rows) }
            if let fought {
                Task { [weak self] in self?.takeAsAnotherClient(block, columns: fought.columns, rows: fought.rows) }
            }
        }
    }

    /// Every request the terminal made, in order, over every control connection.
    var requests: [RexFakeHost.Request] { state.withLock { $0.controlHosts }.flatMap(\.requests) }

    /// The requests of `method`.
    func requests(_ method: String) -> [RexFakeHost.Request] { requests.filter { $0.method == method } }

    /// The data connections the terminal opened, in order, including any it
    /// closed before its ticket came (`RexFakeDataHost.block` is nil for those).
    var dataHosts: [RexFakeDataHost] { state.withLock { $0.served } }

    /// A server event for this session, as the control connection delivers it.
    func sessionEvent(_ type: String, _ payload: String) {
        host.withLock { $0 }?.sessionEvent(sessionID, type, payload)
    }

    func viewChanged(revision: Int) {
        host.withLock { $0 }?.viewChanged(sessionID, revision: revision)
    }

    func blockClosed(_ block: String) {
        sessionEvent("block_closed", #"{"block_id":"\#(block)"}"#)
    }

    /// A terminal block event of this session, as Rex's JSON payload.
    func blockEvent(_ block: String, _ name: String, _ payload: String) {
        host.withLock { $0 }?.blockEvent(sessionID, block, name, payload)
    }

    /// The program in `block` reports (or updates) one status record, as Rex's JSON.
    func statusChanged(_ block: String, record: String) {
        host.withLock { $0 }?.blockEvent(sessionID, block, "program_status_changed", #"{"record":\#(record)}"#)
    }

    func statusRemoved(_ block: String, ids: [String]) {
        let list = ids.map { #""\#($0)""# }.joined(separator: ",")
        host.withLock { $0 }?.blockEvent(sessionID, block, "program_status_removed", #"{"ids":[\#(list)]}"#)
    }

    func titleChanged(_ block: String, _ title: String) {
        host.withLock { $0 }?.blockEvent(sessionID, block, "title_changed", #"{"title":"\#(title)"}"#)
    }

    /// A transport and a welcomed control connection for
    /// `RexSessionConnection.open` over this session, both over the bridge:
    /// the control connection speaks to the fake host, and each data socket
    /// the terminal opens is the next pane stream `data.connect` queued. A
    /// hello with `reconnectToken`, the newest one a welcome gave, continues
    /// the client (unless `resumesClients` is off), as Rex does.
    func connect(reconnectToken: String? = nil) async throws -> (RexFakeTransport, RexControl) {
        let fake = controlHost()
        let link = RexLink(openStream: { _, _, sink in fake.open(sink: sink) }, keepalive: keepalive)
        let control = try await link.connect(reconnectToken: reconnectToken)
        return (RexFakeTransport(control: control, session: self), control)
    }

    /// `server.status` says this Rex serves at `url` as `hostID`, as a host's
    /// own Rex does when Oppi checks who answered over Tailscale.
    func setStatus(url: URL, hostID: String) {
        state.withLock { $0.serverStatus = rexFakeStatus(url: url, hostID: hostID) }
    }

    /// The hellos' reconnect tokens, one per control connection, oldest first.
    var helloTokens: [String?] { state.withLock { $0.controlHosts.map(\.helloToken) } }

    /// Whether a hello with the newest token continues the client, and a
    /// RESUME of a kept stream continues the stream.
    func setResumes(clients: Bool, streams: Bool) {
        state.withLock {
            $0.resumesClients = clients
            $0.resumesStreams = streams
        }
    }

    /// The network goes away: the control connection and every pane stream
    /// end without a close frame. Rex keeps the client and the streams.
    func dropConnections() {
        let (controls, streams) = state.withLock { ($0.controlHosts, $0.served) }
        controls.last?.drop()
        streams.forEach { $0.drop() }
    }

    /// The network goes away without a word: the connections stay open on
    /// the client, but nothing comes back on them, not even a pong. Rex
    /// keeps the client and the streams.
    func silenceConnections() {
        let (controls, streams) = state.withLock { ($0.controlHosts, $0.served) }
        controls.last?.silence()
        streams.forEach { $0.silence() }
    }

    /// The latest control connection: the one the terminal reaches Rex over now.
    var latestControlHost: RexFakeHost? { state.withLock { $0.controlHosts.last } }

    private func welcomeClient(_ token: String?) -> String {
        state.withLock { state in
            let resumed = token != nil && token == state.clientTokens.last && state.resumesClients
            let next = "token-\(state.clientTokens.count + 1)"
            state.clientTokens.append(next)
            return #"{"id":"\#(Self.terminalClient)","reconnect_token":"\#(next)"\#(resumed ? #","resumed":true"# : "")}"#
        }
    }

    /// This session as a Rex reached over Tailscale is (`RexLink.OpenDirect`):
    /// a connection whose upgrade asks for `/api/control` reaches a control
    /// host for this session, and each `/api/data` the next pane stream, all
    /// over the client's own framing. `directURLs` records what was dialed.
    func openDirect() -> RexLink.OpenDirect {
        { [self] url, _, _, sink in
            state.withLock { $0.directURLs.append(url) }
            let target = Mutex<SSHExecStream?>(nil)
            return SSHExecStream(
                send: { [self] bytes in
                    if let stream = target.withLock({ $0 }) { return try await stream.send(bytes) }
                    let stream: SSHExecStream
                    if String(decoding: bytes.prefix(64), as: UTF8.self).hasPrefix("GET /api/data ") {
                        let data = nextDataHost()
                        stream = data.open(sink: sink)
                        serve(data)
                    } else {
                        stream = controlHost().open(sink: sink)
                    }
                    target.withLock { $0 = stream }
                    try await stream.send(bytes)
                },
                close: {
                    if let stream = target.withLock({ $0 }) { stream.close() } else { sink(.closed) }
                }
            )
        }
    }

    /// Every URL `openDirect` was asked to dial, in order.
    var directURLs: [URL] { state.withLock { $0.directURLs } }

    /// A control host answering for this session; requests are recorded on the latest.
    private func controlHost() -> RexFakeHost {
        let fake = RexFakeHost(
            welcomeClient: { [weak self] in self?.welcomeClient($0) },
            { [weak self] in self?.answer($0) ?? .refuse(code: "gone", message: "the fake session is gone") }
        )
        host.withLock { $0 = fake }
        state.withLock { $0.controlHosts.append(fake) }
        return fake
    }

    /// A Ghostty snapshot of a terminal that was written `text`.
    static func snapshot(of text: String) throws -> Data {
        var terminal: GhosttyTerminal?
        guard ghostty_terminal_new(nil, &terminal, 80, 24) == GHOSTTY_SUCCESS else { throw CocoaError(.coderInvalidValue) }
        defer { ghostty_terminal_free(terminal) }
        let bytes = Data(text.utf8)
        bytes.withUnsafeBytes { ghostty_terminal_vt_write(terminal, $0.bindMemory(to: UInt8.self).baseAddress, bytes.count) }
        var pointer: UnsafeMutablePointer<UInt8>?
        var length = 0
        guard ghostty_snapshot_encode_alloc(terminal, nil, &pointer, &length) == GHOSTTY_SUCCESS, let pointer else {
            throw CocoaError(.coderInvalidValue)
        }
        defer { ghostty_free(nil, pointer, length) }
        return Data(bytes: pointer, count: length)
    }

    /// Once HELLO names its pane, the connection shows that pane's screen.
    func serve(_ data: RexFakeDataHost) {
        Task { [weak self, weak data] in
            // Rex starts the stream after WELCOME, which answers HELLO.
            for _ in 0..<400 where data?.isWelcomed != true { try? await Task.sleep(for: .milliseconds(5)) }
            // A resumed stream goes on where it was: no second snapshot.
            guard let self, let data, data.resumedAt == nil, let block = data.block,
                  let pane = panes.first(where: { $0.block == block }),
                  let snapshot = try? Self.snapshot(of: pane.screen) else { return }
            // The `resize` after the snapshot is the pane's size now.
            let size = self.size(of: block) ?? Size(columns: 80, rows: 24)
            data.emitSnapshot(snapshot, columns: size.columns, rows: size.rows, theme: pane.theme)
        }
    }

    fileprivate func nextDataHost() -> RexFakeDataHost {
        let host = RexFakeDataHost(pane: { [weak self] ticket in self?.state.withLock { $0.tickets[ticket] } }, resume: { [weak self] token, received in
            guard let self else { return nil }
            let (resumes, served) = state.withLock { ($0.resumesStreams, $0.served) }
            guard resumes,
                  let old = served.first(where: { $0.resumePoint?.token == token && $0.resumePoint?.sent == received }),
                  let block = old.block else { return nil }
            return (block, received)
        })
        state.withLock { $0.served.append(host) }
        return host
    }

    /// Rex issues a ticket, 16 bytes written base64url without padding; the
    /// stream that says HELLO with it is this pane's.
    private func issueTicket(for block: String) -> String {
        let ticket = state.withLock { state -> Data in
            state.issued += 1
            let ticket = Data((0..<16).map { UInt8(truncatingIfNeeded: state.issued >> ($0 * 8)) })
            state.tickets[ticket] = block
            return ticket
        }
        let text = ticket.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return #"{"ticket":"\#(text)","expires_in_ms":60000}"#
    }

    /// `session.new_split` with one shell block after the anchor: the pane is
    /// added to the window's row and the view's revision moves, and the view
    /// event follows the answer, as Rex's does. The pane's folder, when the
    /// request names one, is kept as its `pwd`.
    private func newSplit(_ request: RexFakeHost.Request) -> RexFakeHost.Answer {
        guard let object = try? JSONSerialization.jsonObject(with: Data(request.payload.utf8)) as? [String: Any],
              let anchor = object["anchor_id"] as? String,
              let layout = object["layout"] as? [String: Any], let shell = layout["block"] as? [String: Any],
              shell["flavor"] as? String == "com.superlogical.terminal.shell" else {
            return .refuse(code: "bad_request", message: "unexpected new_split")
        }
        let cwd = (shell["options"] as? [String: Any])?["cwd"] as? String
        let made: (block: String, revision: Int)? = state.withLock { state in
            // Rex splits a placed block only.
            guard let index = state.panes.firstIndex(where: { $0.block == anchor && !$0.detached }) else { return nil }
            state.created += 1
            let block = "block:created-\(state.created)"
            state.panes.insert(
                Pane(block: block, label: "shell", title: "new shell", screen: "screen of new pane\r\n$ ", pwd: cwd),
                at: index + 1
            )
            state.revision += 1
            return (block, state.revision)
        }
        guard let made else { return .refuse(code: "not_found", message: "no such block") }
        let view = viewJSON(revision: made.revision)
        state.withLock { $0.view = view }
        Task { [weak self] in self?.viewChanged(revision: made.revision) }
        return .result(#"{"anchor_id":"\#(anchor)","block_ids":["\#(made.block)"],"split_ids":["split:created"],"revision":\#(made.revision)}"#)
    }

    /// `block.close`: the pane leaves its window, the window goes when it is
    /// empty, and the view event follows the answer, as Rex's does. A detached
    /// pane is in no view: only `block_closed` follows, and the revision stays.
    private func closeBlock(_ block: String) -> RexFakeHost.Answer {
        let closed = state.withLock { state -> (revision: Int, detached: Bool)? in
            guard let pane = state.panes.first(where: { $0.block == block }) else { return nil }
            state.panes.removeAll { $0.block == block }
            if !pane.detached { state.revision += 1 }
            return (state.revision, pane.detached)
        }
        guard let (revision, detached) = closed else { return .refuse(code: "not_found", message: "no such block") }
        if detached {
            Task { [weak self] in self?.blockClosed(block) }
            return .result(#"{"block_id":"\#(block)","revision":\#(revision)}"#)
        }
        // The view reads the panes, so it is built outside the lock that set them.
        let view = viewJSON(revision: revision)
        state.withLock { $0.view = view }
        Task { [weak self] in
            self?.blockClosed(block)
            self?.viewChanged(revision: revision)
        }
        return .result(#"{"block_id":"\#(block)","revision":\#(revision)}"#)
    }

    private func answer(_ request: RexFakeHost.Request) -> RexFakeHost.Answer {
        let block = request.string("block_id") ?? ""
        let refused = state.withLock { state in
            state.refusing.contains(request.method)
                && (state.refusingBlocks.map { blocks in blocks.contains { request.payload.contains($0) } } ?? true)
        }
        if refused {
            return .refuse(code: "not_found", message: "no such block")
        }
        switch request.method {
        case "server.status":
            guard let answer = state.withLock({ $0.serverStatus }) else { return .refuse(code: "bad_request", message: "no status") }
            return .result(answer)
        case "server.version":
            return .result(#"{"rex_version":"0.1.0-preview.21","api_revision":7}"#)
        case "session.attach":
            return .result(#"{"client_id":"\#(Self.terminalClient)","view":\#(state.withLock { $0.view })}"#)
        case "session.view":
            return .result(state.withLock { $0.view })
        case "session.list_blocks":
            let blocks = panes.map {
                #"{"block_id":"\#($0.block)","label":"\#($0.label)","creator_name":"com.superlogical.terminal","placement":"\#($0.detached ? "detached" : "placed")"}"#
            }
            return .result(#"{"blocks":[\#(blocks.joined(separator: ","))]}"#)
        case "session.own_block":
            take(request)
            return .result(#"{"blocks":[]}"#)
        case "session.disown_block":
            return .result(#"{"blocks":[]}"#)
        case "data.connect":
            return state.withLock({ $0.held.contains(block) }) ? .hold : .result(issueTicket(for: block))
        case "com.superlogical.terminal.title":
            return .result(#"{"title":"\#(panes.first { $0.block == block }?.title ?? "")"}"#)
        case "com.superlogical.terminal.program_status":
            return .result(#"{"records":\#(panes.first { $0.block == block }?.records ?? "[]")}"#)
        case "com.superlogical.terminal.pwd":
            guard let pwd = panes.first(where: { $0.block == block })?.pwd else { return .result("{}") }
            return .result(#"{"pwd":"\#(pwd)"}"#)
        case "com.superlogical.terminal.process":
            guard let ended = panes.first(where: { $0.block == block })?.ended else { return .result(#"{"last_exit":null}"#) }
            let error = ended.error.map { #","error":"\#($0)""# } ?? ""
            return .result(#"{"last_exit":{"exit_code":\#(ended.code)\#(error)}}"#)
        case "block.close":
            return closeBlock(block)
        case "session.new_split":
            return newSplit(request)
        case "com.superlogical.terminal.resize":
            resize(request)
            return .result("{}")
        case "com.superlogical.terminal.write":
            write(request, to: block)
            return .result("{}")
        default:
            return .refuse(code: "bad_request", message: "unexpected \(request.method)")
        }
    }
}

/// The host connection under a `RexFakeSession`'s terminal: the control
/// connection is the fake host's, and every data socket the terminal opens is
/// the next pane stream, over the bridge's framing.
final class RexFakeTransport: RexTransport {
    let route = RexRoute.ssh

    private struct State {
        var streams: [any RexSocket] = []
    }

    private let control: RexControl
    private let session: RexFakeSession
    private let state = Mutex(State())

    fileprivate init(control: RexControl, session: RexFakeSession) {
        self.control = control
        self.session = session
    }

    func openData(
        _ endpoint: RexEndpoint, inboundFlow: SSHPTYInboundFlow?, onEvent: @escaping @Sendable (RexSocketEvent) -> Void
    ) async throws -> any RexSocket {
        let data = session.nextDataHost()
        let socket = try await RexPipeSocket.open(endpoint, openStream: { data.open(sink: $0) }, onEvent: onEvent)
        state.withLock { $0.streams.append(socket) }
        session.serve(data)
        return socket
    }

    func openStream(command: String, inboundFlow: SSHPTYInboundFlow?, sink: @escaping SSHPTYByteSink) async throws -> SSHExecStream {
        throw SSHConnectionError.notConnected
    }

    func run(_ command: String, input: Data) async throws -> SSHExecResult { throw SSHConnectionError.commandRequestRejected }
    func checkAlive() async throws {}

    func close() {
        let streams = state.withLock { $0.streams }
        control.close()
        streams.forEach { $0.close() }
    }

    func cancel() async { close() }
}
/// `server.status` as Rex answers it with Tailscale HTTPS serving at `url`.
func rexFakeStatus(url: URL, hostID: String) -> String {
    #"{"pid":1,"host_id":"\#(hostID)","tailscale":{"state":"running","https":{"state":"available","url":"\#(url.absoluteString)"}}}"#
}
#endif
