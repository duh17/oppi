import Foundation

/// Every session on the host's Rex server, its windows, and each terminal's
/// title, folder, and OSC 7501 records, in the shape of Rex's own API objects
/// (`session.view` and the `com.superlogical.terminal.*` block methods), which
/// `RexMirror` assembles from the subscription. Rex owns the state; Oppi only
/// reads it.
struct RexSnapshot: Equatable, Sendable {
    struct Pane: Equatable, Sendable {
        let blockID: String
        let label: String?
        let title: String?
        /// The folder the terminal last reported (OSC 7), as Rex keeps it: a
        /// `file://host/path` URL.
        let pwd: String?
        let records: [SSHTerminalPaneRecord]
        /// What Rex's `process` last said runs in the pane; nil until it has
        /// said, and from a Rex that did not.
        let foreground: RexPaneForeground?
        /// The coding-agent harness running in the pane. Once Rex has said what
        /// runs there, its processes decide, since Rex keeps a program's status
        /// record after the program exits; until then, the `app` its status names.
        let harness: RexHarness?

        init(
            blockID: String, label: String?, title: String?, pwd: String?,
            records: [SSHTerminalPaneRecord], foreground: RexPaneForeground? = nil
        ) {
            self.blockID = blockID
            self.label = label
            self.title = title
            self.pwd = pwd
            self.records = records
            self.foreground = foreground
            harness = if let foreground { foreground.harness } else { RexHarness(word: Self.app(of: records)) }
        }

        /// The program running in front of the pane's own shell, as Rex's
        /// `process` reports it (`name`, `argv0`, or the script it runs). Nil
        /// for an idle shell, and for a Rex that did not say.
        var command: String? { foreground?.command }

        /// The `app` the pane's status names: its root record's, else the first's.
        static func app(of records: [SSHTerminalPaneRecord]) -> String? {
            records.first { $0.id.isEmpty }?.app ?? records.first?.app
        }

        var status: SessionStatusKind? { status(seenAt: nil) }

        func status(seenAt: Date?) -> SessionStatusKind? {
            SSHTerminalPaneRecord.headline(of: records, seenAt: seenAt)
        }

        /// The newest time any of its records reports: when the pane's program last
        /// changed something Rex passed on. Nil for a pane that reports nothing.
        var lastActivity: Date? { records.compactMap(\.updatedAt).max() }

        /// The program that reported, else the terminal's title, else Rex's label.
        var displayName: String {
            [Self.app(of: records), title, label].compactMap { $0 }.first { !$0.isEmpty } ?? "Terminal"
        }
    }

    struct Window: Equatable, Sendable {
        let windowID: String
        let label: String?
        let focusedBlockID: String?
        let panes: [Pane]
    }

    struct Session: Equatable, Sendable {
        let sessionID: String
        let label: String?
        let activeWindowID: String?
        let windows: [Window]
        /// Terminals that run in no window (`session.list_blocks`).
        var detached: [Pane] = []

        /// Every pane: the windows' in order, then the detached ones.
        var allPanes: [Pane] { windows.flatMap(\.panes) + detached }

        /// The windows a Rex list draws, the detached panes last as a group of
        /// their own (`RexBlockList.detachedID`).
        var listedWindows: [Window] {
            guard !detached.isEmpty else { return windows }
            return windows + [Window(
                windowID: RexBlockList.detachedID, label: RexBlockList.detachedName, focusedBlockID: nil, panes: detached
            )]
        }

        /// The pane Rex sends typing to: the focused pane of the active window.
        func isFocused(_ pane: Pane, in window: Window) -> Bool {
            window.windowID == activeWindowID && window.focusedBlockID == pane.blockID
        }

        /// What every Rex list calls the session: Rex's label, or "Session"
        /// when it has none or a blank one.
        var displayName: String {
            label.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                ?? String(localized: "Session")
        }

        /// The pane a tap on the session opens on every Rex list: the active
        /// window's focused pane, else the first window's focused pane, else
        /// the first pane in window order.
        var openingPane: Pane? {
            let active = windows.first { $0.windowID == activeWindowID }
            for window in [active, windows.first].compactMap({ $0 }) {
                if let id = window.focusedBlockID, let pane = window.panes.first(where: { $0.blockID == id }) {
                    return pane
                }
            }
            return allPanes.first
        }

        /// Its panes waiting at an approval, question, or sign-in.
        var needsYou: Int {
            allPanes.filter { $0.status?.isBlocked == true }.count
        }
    }

    /// "1 needs you", "2 need you": how a Rex list words panes that wait.
    static func needsYouText(_ count: Int) -> String {
        count == 1 ? String(localized: "1 needs you") : String(localized: "\(count) need you")
    }

    /// A session's counts on a Rex list: "3 panes" or "1 pane", then
    /// "· 2 need you" while any wait.
    static func paneSummary(panes: Int, needsYou: Int) -> String {
        let count = panes == 1 ? String(localized: "1 pane") : String(localized: "\(panes) panes")
        return needsYou > 0 ? count + " \u{00B7} " + needsYouText(needsYou) : count
    }

    let sessions: [Session]

    func session(_ sessionID: String) -> Session? {
        sessions.first { $0.sessionID == sessionID }
    }

    func pane(session sessionID: String, block blockID: String) -> Pane? {
        session(sessionID)?.allPanes.first { $0.blockID == blockID }
    }

    /// Panes waiting at an approval, question, or sign-in.
    var needsAttention: Int {
        sessions.reduce(0) { $0 + $1.needsYou }
    }
}

/// A server event the overview follows, parsed on the SSH event loop from the
/// frame Rex sent (`{"type":"event","seq":…,"payload":{"type":…,"payload":…}}`).
/// Session events nest one level deeper (`session_event`), and a terminal's own
/// events (`title_changed`, …) one more (`block_event`). Everything else Rex
/// sends — clients joining, output sizes, bells, progress, and any event or
/// block creator newer than this build — is not parsed.
enum RexEvent: Sendable, Equatable {
    case sessionCreated(session: String)
    case sessionDestroyed(session: String)
    /// The session's view changed; Rex sends only the new revision.
    case viewChanged(session: String, revision: Int)
    case blockCreated(session: String, block: String)
    case blockClosed(session: String, block: String)
    case title(session: String, block: String, String)
    case pwd(session: String, block: String, String)
    case status(session: String, block: String, SSHTerminalPaneRecord)
    case statusRemoved(session: String, block: String, ids: [String])
    case childExited(session: String, block: String)
    /// The program in front of a terminal's own shell changed
    /// and the harness among its processes (`RexPaneProcess.paneForeground`).
    case process(session: String, block: String, RexPaneForeground)
    /// A block's owner, the client whose size its terminal uses, changed:
    /// `owner` is the new one, nil when the block has none.
    case ownerChanged(session: String, block: String, owner: String?)
    /// Rex dropped an event too large to send (`event_dropped`): whatever it
    /// changed in `session`, or anywhere when nil, is to be read again.
    case dropped(session: String?)

    static let terminalCreator = "com.superlogical.terminal"

    /// The session the event is about; nil for a drop about the whole server.
    var session: String? {
        switch self {
        case .sessionCreated(let session), .sessionDestroyed(let session), .viewChanged(let session, _),
             .blockCreated(let session, _), .blockClosed(let session, _), .title(let session, _, _),
             .pwd(let session, _, _), .status(let session, _, _), .statusRemoved(let session, _, _),
             .childExited(let session, _), .process(let session, _, _), .ownerChanged(let session, _, _):
            session
        case .dropped(let session):
            session
        }
    }

    init?(frame: [String: Any]) {
        guard let event = frame["payload"] as? [String: Any], let type = event["type"] as? String,
              let body = event["payload"] as? [String: Any] else { return nil }
        switch type {
        case "session_created":
            guard let id = (body["session"] as? [String: Any])?["session_id"] as? String else { return nil }
            self = .sessionCreated(session: id)
        case "session_destroyed":
            guard let id = body["session_id"] as? String else { return nil }
            self = .sessionDestroyed(session: id)
        case "event_dropped":
            self = .dropped(session: body["session_id"] as? String)
        case "session_event":
            guard let session = body["session_id"] as? String, let inner = body["event"] as? [String: Any],
                  let name = inner["type"] as? String, let payload = inner["payload"] as? [String: Any],
                  let event = Self(session: session, name: name, payload: payload) else { return nil }
            self = event
        default:
            return nil
        }
    }

    private init?(session: String, name: String, payload: [String: Any]) {
        switch name {
        case "session_view_changed":
            guard let revision = payload["revision"] as? Int else { return nil }
            self = .viewChanged(session: session, revision: revision)
        case "block_created":
            guard let block = payload["block_id"] as? String else { return nil }
            self = .blockCreated(session: session, block: block)
        case "block_closed":
            guard let block = payload["block_id"] as? String else { return nil }
            self = .blockClosed(session: session, block: block)
        case "block_owner_changed":
            guard let block = payload["block_id"] as? String else { return nil }
            self = .ownerChanged(session: session, block: block, owner: payload["owner"] as? String)
        case "block_event":
            guard payload["creator_name"] as? String == Self.terminalCreator,
                  let block = payload["block_id"] as? String, let kind = payload["name"] as? String,
                  let body = payload["payload"] as? [String: Any] else { return nil }
            switch kind {
            case "title_changed":
                guard let title = body["title"] as? String else { return nil }
                self = .title(session: session, block: block, title)
            case "pwd_changed":
                guard let pwd = body["pwd"] as? String else { return nil }
                self = .pwd(session: session, block: block, pwd)
            case "program_status_changed":
                guard let record = body["record"], JSONSerialization.isValidJSONObject(record),
                      let data = try? JSONSerialization.data(withJSONObject: record),
                      let record = try? JSONDecoder().decode(SSHTerminalPaneRecord.self, from: data) else { return nil }
                self = .status(session: session, block: block, record)
            case "program_status_removed":
                guard let ids = body["ids"] as? [String] else { return nil }
                self = .statusRemoved(session: session, block: block, ids: ids)
            case "child_exited":
                self = .childExited(session: session, block: block)
            case "process_changed":
                guard let data = try? JSONSerialization.data(withJSONObject: body),
                      let process = try? JSONDecoder().decode(RexPaneProcess.self, from: data) else { return nil }
                self = .process(session: session, block: block, process.paneForeground)
            default:
                return nil
            }
        default:
            return nil
        }
    }
}

/// What the overview knows of Rex between two reads: the sessions, their
/// views, and each terminal block's title, folder, and status. Pure state:
/// the monitor feeds it the bootstrap, view and block replies, and events, and
/// asks `needsWork` what is still to be read.
struct RexMirror {
    struct Block: Equatable {
        let id: String
        let label: String?
        let isTerminal: Bool
    }

    struct Window: Equatable {
        let id: String
        let label: String?
        let focusedBlockID: String?
        let blocks: [Block]
    }

    /// The three block calls' answers for one terminal block, kept apart from
    /// the view so a new view does not drop them.
    struct Details: Equatable {
        enum Field { case title, pwd, records, foreground }
        var title: String?
        var pwd: String?
        var records: [SSHTerminalPaneRecord] = []
        /// What Rex said runs in the pane (`process`, then `process_changed`).
        var foreground: RexPaneForeground?
        /// The three block calls have answered once, whatever they said.
        var loaded = false
        /// Fields an event set since the calls were sent; their answers are older.
        var touched: Set<Field> = []
    }

    struct SessionState {
        var label: String?
        /// The newest view applied; nil until one has been.
        var revision: Int?
        var activeWindowID: String?
        var windows: [Window] = []
        /// The detached terminals, read with each view (`session.list_blocks`).
        var detached: [Block] = []
        var viewed = false
        var details: [String: Details] = [:]
        /// The highest revision a `session_view_changed` announced.
        var wanted = -1
        var needsView = true
        /// A resync asked every terminal block to be read again.
        var reloadDetails = false
    }

    private(set) var order: [String] = []
    private(set) var sessions: [String: SessionState] = [:]

    /// The bootstrap's session list. Views already read stay on screen, but
    /// everything is read again: Rex has no event replay, and a restarted Rex
    /// numbers its revisions from zero.
    mutating func reset(listed: [(id: String, label: String?)]) {
        var next: [String: SessionState] = [:]
        for item in listed {
            var session = sessions[item.id] ?? SessionState(label: item.label)
            session.revision = nil
            session.wanted = -1
            session.needsView = true
            session.reloadDetails = true
            next[item.id] = session
        }
        order = listed.map(\.id)
        sessions = next
    }

    mutating func apply(_ event: RexEvent) {
        switch event {
        case .sessionCreated(let id):
            guard sessions[id] == nil else { return }
            order.append(id)
            sessions[id] = SessionState()
        case .sessionDestroyed(let id):
            remove(id)
        case .viewChanged(let id, let revision):
            if let wanted = sessions[id]?.wanted { sessions[id]?.wanted = max(wanted, revision) }
        case .blockCreated(let id, _):
            // The event does not say what the block is, or where; the view and
            // the block list do.
            sessions[id]?.needsView = true
        case .blockClosed(let id, let block):
            guard var session = sessions[id] else { return }
            session.details[block] = nil
            session.windows = session.windows.map { window in
                Window(id: window.id, label: window.label, focusedBlockID: window.focusedBlockID,
                       blocks: window.blocks.filter { $0.id != block })
            }
            session.detached.removeAll { $0.id == block }
            sessions[id] = session
        case .process(let id, let block, let foreground):
            update(id, block, .foreground) { $0.foreground = foreground }
        case .dropped(let id):
            // What the dropped event changed is read again; a drop about the
            // whole server is the monitor's to read again (`RexMonitor`).
            guard let id else { return }
            sessions[id]?.needsView = true
            sessions[id]?.reloadDetails = true
        case .title(let id, let block, let title):
            update(id, block, .title) { $0.title = title }
        case .pwd(let id, let block, let pwd):
            update(id, block, .pwd) { $0.pwd = pwd }
        case .status(let id, let block, let record):
            update(id, block, .records) { details in
                if let index = details.records.firstIndex(where: { $0.id == record.id }) {
                    details.records[index] = record
                } else {
                    details.records.append(record)
                }
            }
        case .statusRemoved(let id, let block, let ids):
            update(id, block, .records) { $0.records.removeAll { ids.contains($0.id) } }
        case .childExited(let id, let block):
            // The program is gone; so is whatever it reported.
            update(id, block, .records) { $0.records = [] }
        case .ownerChanged:
            // Who sizes a pane is the terminal's business, not the overview's.
            break
        }
    }

    private mutating func update(_ id: String, _ block: String, _ field: Details.Field, _ change: (inout Details) -> Void) {
        guard sessions[id] != nil else { return }
        var details = sessions[id]?.details[block] ?? Details()
        change(&details)
        details.touched.insert(field)
        sessions[id]?.details[block] = details
    }

    mutating func remove(_ id: String) {
        sessions[id] = nil
        order.removeAll { $0 == id }
    }

    /// A view still to read: the first, one announced by an event, or one a
    /// block's arrival asked for.
    func needsView(_ id: String) -> Bool {
        guard let session = sessions[id] else { return false }
        return session.needsView || session.wanted > (session.revision ?? -1)
    }

    func needsWork(_ id: String) -> Bool {
        needsView(id) || !blocksNeedingDetails(id).isEmpty
    }

    mutating func beginView(_ id: String) { sessions[id]?.needsView = false }

    /// A view that could not be read; the next event or resync asks again.
    mutating func retryView(_ id: String) { sessions[id]?.needsView = true }

    /// Applies a view reply, unless a newer one already is: replies can
    /// overtake each other, and a revision only goes up. `detached`, read with
    /// it, replaces the detached terminals; nil (Rex did not answer) keeps them.
    mutating func apply(view: RexView, detached: [RexBlockList.Block]? = nil, to id: String) {
        guard var session = sessions[id] else { return }
        if let revision = view.revision, let applied = session.revision, revision < applied { return }
        // A view without a revision counts as at least the newest one announced,
        // so it is not asked for again until Rex announces a newer one.
        session.revision = view.revision ?? max(session.revision ?? -1, session.wanted)
        session.label = view.label ?? session.label
        session.activeWindowID = view.activeWindowID
        session.windows = (view.windows ?? []).map { window in
            Window(
                id: window.windowID, label: window.label, focusedBlockID: window.focusedBlockID,
                blocks: (window.layers ?? []).flatMap { $0.blocks ?? [] }.compactMap { block in
                    block.blockID.map { Block(id: $0, label: block.label, isTerminal: block.creatorName == RexEvent.terminalCreator) }
                }
            )
        }
        let placed = Set(session.windows.flatMap { $0.blocks.map(\.id) })
        if let detached {
            session.detached = detached.compactMap { block in
                block.blockID.map { Block(id: $0, label: block.label, isTerminal: true) }
            }
        }
        // A block a view lists is placed, whatever a list read a moment apart says.
        session.detached.removeAll { placed.contains($0.id) }
        let present = placed.union(session.detached.map(\.id))
        session.details = session.details.filter { present.contains($0.key) }
        session.viewed = true
        sessions[id] = session
    }

    /// Terminal blocks of the view whose three calls have not answered, or all
    /// of them after a resync.
    func blocksNeedingDetails(_ id: String) -> [String] {
        guard let session = sessions[id], session.viewed else { return [] }
        return (session.windows.flatMap(\.blocks) + session.detached).filter { block in
            block.isTerminal && (session.reloadDetails || session.details[block.id]?.loaded != true)
        }.map(\.id)
    }

    /// The calls for these blocks are about to be sent: what an event sets
    /// from here on is newer than their answers.
    mutating func beginDetails(_ id: String, blocks: [String]) {
        sessions[id]?.reloadDetails = false
        for block in blocks { sessions[id]?.details[block, default: Details()].touched = [] }
    }

    mutating func apply(details reply: RexBlockDetails, block: String, in id: String) {
        guard var details = sessions[id]?.details[block] else { return }
        if !details.touched.contains(.title) { details.title = reply.title }
        if !details.touched.contains(.pwd) { details.pwd = reply.pwd }
        if !details.touched.contains(.records) { details.records = reply.records }
        if !details.touched.contains(.foreground) { details.foreground = reply.foreground }
        details.loaded = true
        sessions[id]?.details[block] = details
    }

    /// What the lists show. Only terminal blocks are panes: a block of another
    /// creator (Rex's walkthrough, one newer than this build) has no screen
    /// this client can open, so it is left out rather than offered.
    func snapshot() -> RexSnapshot {
        RexSnapshot(sessions: order.compactMap { id in
            guard let session = sessions[id], session.viewed else { return nil }
            func pane(_ block: Block) -> RexSnapshot.Pane {
                let details = session.details[block.id]
                return RexSnapshot.Pane(
                    blockID: block.id, label: block.label, title: details?.title,
                    pwd: details?.pwd, records: details?.records ?? [], foreground: details?.foreground
                )
            }
            return RexSnapshot.Session(
                sessionID: id, label: session.label, activeWindowID: session.activeWindowID,
                windows: session.windows.map { window in
                    RexSnapshot.Window(
                        windowID: window.id, label: window.label, focusedBlockID: window.focusedBlockID,
                        panes: window.blocks.filter(\.isTerminal).map(pane)
                    )
                },
                detached: session.detached.map(pane)
            )
        })
    }
}

/// `session.view`'s answer, reduced to what the overview reads.
struct RexView: Decodable, Sendable {
    struct Block: Decodable, Sendable {
        let blockID: String?
        let label: String?
        let creatorName: String?
        enum CodingKeys: String, CodingKey { case blockID = "block_id", label, creatorName = "creator_name" }
    }

    struct Layer: Decodable, Sendable {
        /// `tiled` for the layer that fills the window, else floating.
        let kind: String?
        let blocks: [Block]?
        /// Where each block sits. Nil for an empty layer, and for a tree this
        /// build cannot read: the blocks still list in layout order.
        let layout: RexLayout?

        enum CodingKeys: String, CodingKey { case kind, blocks, layout }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            kind = try container.decodeIfPresent(String.self, forKey: .kind)
            blocks = try container.decodeIfPresent([Block].self, forKey: .blocks)
            layout = try? container.decodeIfPresent(RexLayout.self, forKey: .layout)
        }
    }

    struct Window: Decodable, Sendable {
        let windowID: String
        let label: String?
        let focusedBlockID: String?
        let layers: [Layer]?
        enum CodingKeys: String, CodingKey {
            case windowID = "window_id", label, focusedBlockID = "focused_block_id", layers
        }
    }

    let revision: Int?
    let label: String?
    let activeWindowID: String?
    let windows: [Window]?

    enum CodingKeys: String, CodingKey {
        case revision, label, activeWindowID = "active_window_id", windows
    }
}

/// `session.list_blocks`' answer, read for the blocks no view lists: terminals
/// that keep running in no window (`rex block detach`, `session.new_block`).
struct RexBlockList: Decodable, Sendable {
    struct Block: Decodable, Equatable, Sendable {
        let blockID: String?
        let label: String?
        let creatorName: String?
        /// `placed` or `detached`.
        let placement: String?
        enum CodingKeys: String, CodingKey {
            case blockID = "block_id", label, creatorName = "creator_name", placement
        }
    }

    let blocks: [Block]?

    /// What Rex lists detached blocks under, where a window's ID would be: no
    /// Rex ID looks like it (they start with `window:`).
    static let detachedID = "detached"
    /// What every Rex list calls the detached blocks' group.
    static var detachedName: String { String(localized: "Detached") }

    /// The detached terminal blocks, in Rex's order. A placement this build does
    /// not know counts as detached, as Rex says to read it. Another creator's
    /// block (a file copy's, a port forward's) has no screen and is left out.
    var detachedTerminals: [Block] {
        (blocks ?? []).filter { block in
            block.blockID != nil && block.placement != "placed" && block.creatorName == RexEvent.terminalCreator
        }
    }

    /// The session's detached terminals, or nil when Rex did not answer: an
    /// older Rex without the method, or a read that failed. A caller keeps what
    /// it had then, so a failed read never closes a pane.
    static func detached(in session: String, over control: RexControl) async -> [Block]? {
        guard let answer = try? await control.call("session.list_blocks", ["session_id": session]) else { return nil }
        return (try? JSONDecoder().decode(Self.self, from: answer))?.detachedTerminals
    }
}

/// A layer's layout tree from `session.view`: a block at a place, or a split
/// of two such nodes. A rect is `[x, y, width, height]` in fractions of the
/// window.
indirect enum RexLayout: Decodable, Equatable, Sendable {
    enum Direction: Equatable, Sendable {
        /// Before on the left, after on the right.
        case horizontal
        /// Before above, after below.
        case vertical
    }

    case block(id: String, rect: [Double])
    case split(direction: Direction, ratio: Double, before: Self, after: Self, rect: [Double])

    private enum CodingKeys: String, CodingKey { case rect, blockID = "block_id", split }
    private enum SplitKeys: String, CodingKey { case direction, ratio, before, after }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rect = try container.decode([Double].self, forKey: .rect)
        guard rect.count == 4 else {
            throw DecodingError.dataCorruptedError(forKey: .rect, in: container, debugDescription: "a rect has four numbers")
        }
        if let split = try container.decodeIfPresent(SplitBody.self, forKey: .split) {
            self = .split(direction: split.direction, ratio: split.ratio, before: split.before, after: split.after, rect: rect)
        } else if let id = try container.decodeIfPresent(String.self, forKey: .blockID) {
            self = .block(id: id, rect: rect)
        } else {
            throw DecodingError.dataCorruptedError(forKey: .blockID, in: container, debugDescription: "a node with neither a block nor a split")
        }
    }

    private struct SplitBody: Decodable {
        let direction: Direction
        let ratio: Double
        let before: RexLayout
        let after: RexLayout

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: SplitKeys.self)
            // A direction this build does not know draws as horizontal, as Rex's API page says.
            direction = try container.decode(String.self, forKey: .direction) == "vertical" ? .vertical : .horizontal
            ratio = try container.decode(Double.self, forKey: .ratio)
            before = try container.decode(RexLayout.self, forKey: .before)
            after = try container.decode(RexLayout.self, forKey: .after)
        }
    }

    /// The blocks in layout order: an in-order walk, before then after.
    var leaves: [(id: String, rect: [Double])] {
        switch self {
        case .block(let id, let rect): [(id, rect)]
        case .split(_, _, let before, let after, _): before.leaves + after.leaves
        }
    }
}

/// A terminal block's title, folder, status records, and the program in front
/// of its shell, as the block calls answered; a call that failed leaves its
/// field out.
struct RexBlockDetails: Sendable {
    var title: String?
    var pwd: String?
    var records: [SSHTerminalPaneRecord] = []
    var foreground: RexPaneForeground?
}

/// What a pane row reads of Rex's process facts: the program in front of the
/// pane's shell, the coding-agent harness running in the pane, and the
/// folder its foreground process works in.
struct RexPaneForeground: Equatable, Sendable {
    /// `RexPaneProcess.foregroundProgram`: nil for an idle shell.
    var command: String?
    /// The harness among the foreground process and the programs above it
    /// (`RexHarness(processes:)`); nil when none of them is one.
    var harness: RexHarness?
    /// The foreground process's working folder, a plain path.
    var cwd: String?
}

/// `com.superlogical.terminal.process`, and the `process_changed` event that
/// follows it, of which a pane row reads what runs in front of the shell the
/// terminal started, and which harness runs in the pane.
struct RexPaneProcess: Decodable, Sendable {
    struct Running: Decodable, Sendable {
        var pid: Int?
        var name: String?
        /// The executable, symlinks resolved.
        var path: String?
        /// The path it was started through, before symlinks were resolved.
        var invokedPath: String?
        var argv0: String?
        /// For an interpreter, the script it runs; Rex says to label a process
        /// with the first of these that is present.
        var script: String?
        var cwd: String?

        enum CodingKeys: String, CodingKey {
            case pid, name, path, invokedPath = "invoked_path", argv0, script, cwd
        }
    }

    let foreground: Running?
    /// The process the terminal started: its shell, or on macOS the `login`
    /// that runs it. The event leaves it out.
    let child: Running?
    /// The processes between `foreground` and the terminal's program, nearest
    /// first. Rex leaves it out when `foreground` is that program, and in the
    /// method's answer also past 16 of them or when one exited.
    let ancestors: [Running]?

    /// The program in front of the pane's own shell, labelled as Rex says to
    /// (its script, then `argv0`, then the executable's name). Nil while
    /// nothing is in front of the shell: the pane is an idle shell. That shell
    /// is the terminal's program, or on macOS the one `login` runs, so a
    /// foreground whose only ancestor is `login` is the idle shell too.
    func foregroundProgram() -> String? {
        guard let foreground, foreground.pid != child?.pid else { return nil }
        if let ancestors {
            if ancestors.isEmpty || (ancestors.count == 1 && ancestors[0].name == "login") { return nil }
        } else if child == nil {
            // The event: no ancestors means the foreground is the program itself.
            return nil
        }
        let label = foreground.script.map { ($0 as NSString).lastPathComponent }
            ?? foreground.argv0 ?? foreground.name
        let text = SSHTerminalDisplayText.sanitized(label ?? "", limit: SSHTerminalDisplayText.titleLimit)
        return text.isEmpty ? nil : text
    }

    /// What a pane row reads: the program in front of the shell, the harness
    /// among the foreground, its ancestors, and the terminal's own program
    /// (the event leaves the last two out when they are the foreground), and
    /// where the foreground works.
    var paneForeground: RexPaneForeground {
        RexPaneForeground(
            command: foregroundProgram(),
            harness: RexHarness(processes: [foreground].compactMap { $0 } + (ancestors ?? []) + [child].compactMap { $0 }),
            cwd: foreground?.cwd
        )
    }
}

/// Why Rex cannot be read on a host, which a Rex host's sessions screen (it
/// exists only to show Rex) answers with different advice. The bridge's own
/// exit status says which (`RexBridge`), at no cost beyond the one exec.
enum RexAbsence: Equatable, Sendable {
    /// The host's `rex` is too old for `dial-stdio`, and it has no `nc`, or
    /// one without Unix sockets (`-U`) (exit 126).
    case noNc
    /// `rex` is not on the host (exit 5).
    case notInstalled
    /// `rex` is installed, no Rex server is listening, and none was started
    /// (the host turns autostart off, or this read does not start one) (exit 4).
    case notRunning
    /// A Rex reached over Tailscale alone did not let this device in, with
    /// what to tell the person (`RexTailnetAccess.refusal`).
    case refused(String)

    /// Asking again cannot help until someone changes the host (or, for a
    /// refusal, the Tailscale sign-in), so the monitor stops until a pull to
    /// refresh. A Rex that is not running may be started, so it is asked
    /// again with backoff.
    var givesUp: Bool { self != .notRunning }

    var advice: String {
        switch self {
        case .noNc:
            "This host's rex is too old to bridge to Rex (rex __internal dial-stdio), and the host has no nc that supports Unix sockets (nc -U). Update Rex, then pull down to try again."
        case .notInstalled:
            "Oppi found no rex on this host: not in ~/.local/bin, on the PATH that SSH commands see, or in the Rex Mac app's server. Install Rex (on a Mac, the Rex app), then pull down to try again."
        case .notRunning:
            "Rex is not running on this host. Start Rex starts it, unless the host turns that off with REX_AUTOSTART=0."
        case .refused(let message):
            message
        }
    }
}
