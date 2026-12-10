import Foundation
import Observation
import Synchronization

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

    func pane(session sessionID: String, block blockID: String) -> Pane? {
        sessions.first { $0.sessionID == sessionID }?.allPanes.first { $0.blockID == blockID }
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

/// Where the SSH event loop leaves parsed events for the main actor: they pile
/// up here and one wake-up drains them all, so a burst costs one hop, not one
/// per event.
private final class RexEventInbox: Sendable {
    private struct State {
        var events: [RexEvent] = []
        var ended: (any Error)?
    }

    /// Signalled (coalesced) when events are waiting or the connection ended.
    let wake: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let state = Mutex(State())

    init() {
        (wake, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    func push(_ event: RexEvent) {
        state.withLock { $0.events.append(event) }
        continuation.yield()
    }

    func end(_ error: any Error) {
        state.withLock { if $0.ended == nil { $0.ended = error } }
        continuation.yield()
    }

    func nudge() { continuation.yield() }

    var ended: (any Error)? { state.withLock { $0.ended } }

    func drain() -> [RexEvent] {
        state.withLock { state in
            defer { state.events = [] }
            return state.events
        }
    }
}

/// A connection `RexMonitor` can follow Rex on: it opens the bridge to Rex's
/// socket as a stream, runs Rex's CLI, and says whether it is still up. A
/// terminal's channel and a Rex host's own sessions connection
/// (`SSHConnection`) are both one.
@MainActor
protocol RexStreamHost {
    var isConnected: Bool { get }
    /// A stream or command here would sign in to SSH first, which may ask for
    /// Face ID: a saved host's Rex terminal reached over Tailscale with no SSH
    /// connection yet (`RexHostTransport.sideCommandsSignInPending`).
    var sideCommandsSignInPending: Bool { get }
    func openStream(command: String, sink: @escaping SSHPTYByteSink) async throws -> SSHExecStream
    func run(_ command: String, input: Data) async throws -> SSHExecResult
}

extension SSHTerminalChannel: RexStreamHost {
    var isConnected: Bool { connected }
}

extension RexStreamHost {
    var sideCommandsSignInPending: Bool { false }
}

extension SSHConnection: RexStreamHost {
    var isConnected: Bool { channel.isActive }

    func openStream(command: String, sink: @escaping SSHPTYByteSink) async throws -> SSHExecStream {
        try await openStream(command: command, inboundFlow: nil, sink: sink)
    }

    func run(_ command: String, input: Data) async throws -> SSHExecResult {
        try await run(command, input: input, maximumOutputBytes: 64 * 1024, timeout: .seconds(10))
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

/// Follows a host's Rex server while a terminal is connected, or while a Rex
/// list shows (the Rex panel, a Rex host's sessions screen, the Terminal tab's
/// Rex sections), so they can list its sessions and panes, Back's dot can count
/// the panes that need you, and a tapped pane opens on this device.
///
/// It subscribes instead of polling: one control connection, over Tailscale
/// when its `RexRoutePlan` allows, else an `nc -U` stream (`RexBridge.command`)
/// on the SSH connection, speaks Rex's control protocol, reads the
/// whole server once (`session.attach_all`, then `session.view` and the three
/// block calls per terminal), and from then on patches that picture from Rex's
/// events. `session.attach` is not used: the overview needs events and
/// views, and attaching would put this client in every session's client list.
///
/// Rex replays no events, so whatever the stream missed is caught up by
/// reading everything again: after a dropped stream, and when the Rex panel or a
/// Rex host's screen opens (`watching`).
/// Backgrounding needs nothing of its own: the connection closes (the terminal
/// registry after its grace period, the sessions screen at once), the stream
/// ends with it, and the screen restarts `run` when it is back.
///
/// A host without `nc` or without Rex is detected once and not asked again
/// until a pull to refresh (`retry()`); a Rex that is not running, or a stream
/// that drops, is retried with backoff, since Rex may start or the network
/// return.
@MainActor @Observable
final class RexMonitor {
    /// Why a subscription ended, for the delay before the next one.
    enum Retry: Equatable {
        /// Rex is not running (bridge exit 4); it may be started, so ask
        /// again, but not as often as for a dropped stream.
        case notRunning
        case dropped

        /// 15 s, doubling to 60 s, for a Rex that is not running; 1 s,
        /// doubling to 30 s, otherwise. `failures` counts the consecutive
        /// subscriptions that ended without reading Rex.
        static func delay(_ retry: Self, failures: Int) -> Duration {
            let (first, cap) = retry == .notRunning ? (15, 60) : (1, 30)
            return .seconds(min(cap, first << min(max(failures - 1, 0), 6)))
        }
    }

    /// Which way the stream that last read Rex reached it.
    private(set) var route: RexRoute?
    /// The Rex this reads, by its own `host_id` (`server.status`), once a
    /// stream has read it: the same Rex reached two ways has one id
    /// (`RexListDedupe`). Read only when `readsHostID`.
    private(set) var hostID: String?
    /// Each stream reads Rex's `host_id` once after its first full read: the
    /// Rex screen's monitors, which list one Rex once.
    @ObservationIgnored var readsHostID = false
    /// The last snapshot read. A stream that fails keeps it on screen, as what
    /// Rex last reported, and reports `failure`.
    private(set) var snapshot: RexSnapshot?
    private(set) var failure: String?
    /// Why Rex could not be read, until it is read again.
    private(set) var absence: RexAbsence?
    private(set) var focusFailure: String?
    /// The Rex panel or a Rex host's screen is on screen. Opening one reads Rex
    /// once more, as a safety net for anything the stream missed; the stream
    /// itself stays as quick as it is.
    var watching = false {
        didSet {
            if !watching {
                focusFailure = nil
            } else if !oldValue {
                requestResync()
            }
        }
    }
    /// Opens a tapped pane on this device: the terminal screen shows it in a
    /// terminal of its own (`SSHTerminalConnectSession.openRexPane`).
    @ObservationIgnored var openPane: ((RexPaneTarget) -> Void)?
    /// What the host answered, for whoever remembers which hosts have Rex
    /// (`SSHTerminalRexHostStore`): called on each subscription that reached
    /// Rex, and each one that found out why it could not.
    @ObservationIgnored var onFinding: (@MainActor (Finding) -> Void)?

    enum Finding: Equatable {
        /// The first full read of a subscription succeeded: Rex is there.
        case reached
        case absent(RexAbsence)
    }

    /// The saved host this follows, whose Rex may be reached over Tailscale
    /// (`RexRoutePlan`); nil reads it over the SSH bridge only.
    @ObservationIgnored private let directHost: RexDirectHost?
    /// A Rex reached over Tailscale alone (`RexTailnetHost`): every stream goes
    /// straight to it, with no SSH to fall back on.
    @ObservationIgnored private let tailnet: RexTailnetHost?
    @ObservationIgnored private let openDirect: RexLink.OpenDirect
    /// How long a burst of changes waits before it reaches `snapshot`, so a
    /// busy pane is one UI update, not one per event.
    @ObservationIgnored private let publishDelay: Duration
    @ObservationIgnored private let retryDelay: @MainActor (Retry, Int) -> Duration
    @ObservationIgnored private var mirror = RexMirror()
    /// One read in flight per session that needs one (`fetch`).
    @ObservationIgnored private var fetchers: [String: Task<Void, Never>] = [:]
    /// Which subscription the fetchers belong to: a cancelled one finishes
    /// late and must not touch the next one's state.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var inbox: RexEventInbox?
    @ObservationIgnored private var publishTask: Task<Void, Never>?
    /// False until the subscription's first full read: a half-read picture is
    /// never published over the last complete one.
    @ObservationIgnored private var publishing = false
    @ObservationIgnored private var resyncRequested = false
    @ObservationIgnored private var resyncWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var backoff: Task<Void, Never>?
    /// The open stream's control connection once it has read the server,
    /// which the calls the person makes (`createSession`, `setLabel`,
    /// `destroy`) go over: it is attached to every session (`session.attach_all`),
    /// which Rex needs of a caller that destroys one.
    @ObservationIgnored private var control: RexControl?
    /// Reading never starts the host's Rex: a list or a status check reports
    /// it not running (`--autostart=false`). Only `startRex()`, the person
    /// asking on that host, lets the next stream start it; a pane opened on
    /// the host starts it on its own connection (`RexHostTransport.open`).
    @ObservationIgnored private var startsRex = false
    /// Who waits on the answer to a start (`startRexAndWait`): Rex read, or not.
    @ObservationIgnored private var startWaiters: [CheckedContinuation<Bool, Never>] = []
    /// The stream being opened is the one that may start Rex: only its
    /// failure answers a start (a read already under way when the person
    /// asked does not).
    @ObservationIgnored private var startingRead = false

    var available: Bool { snapshot != nil }
    /// `run` has stopped for good (no `nc`, no Rex), until `retry()`.
    var gaveUp: Bool { absence?.givesUp == true }
    /// Rex can be asked to change things: it has been read, and the stream
    /// has not failed since.
    var canManage: Bool { snapshot != nil && failure == nil }
    /// Waiting panes that are still known to wait: a Rex that stopped answering
    /// does not keep the badge lit with its last report.
    var needsAttention: Int { failure == nil ? snapshot?.needsAttention ?? 0 : 0 }

    init(
        directHost: RexDirectHost? = nil,
        tailnet: RexTailnetHost? = nil,
        openDirect: @escaping RexLink.OpenDirect = RexTLSStream.open,
        publishDelay: Duration = .milliseconds(150),
        retryDelay: @escaping @MainActor (Retry, Int) -> Duration = { Retry.delay($0, failures: $1) }
    ) {
        self.directHost = directHost
        self.tailnet = tailnet
        self.openDirect = openDirect
        self.publishDelay = publishDelay
        self.retryDelay = retryDelay
    }

    /// The monitor a terminal of `profile` follows its Rex with: straight over
    /// Tailscale for a Rex reached that way alone, else through the host.
    static func forTerminal(of profile: SSHTerminalProfile?) -> RexMonitor {
        if let host = profile?.rexTailnet.flatMap({ RexTailnetHost(url: $0) }) {
            return RexMonitor(tailnet: host)
        }
        return RexMonitor(directHost: profile.map(RexDirectHost.init))
    }

    /// The terminal's Rex reader: `run(over:)` on its channel, or straight
    /// to a Rex reached over Tailscale alone while the terminal is connected.
    func run(on channel: SSHTerminalChannel) async {
        if tailnet != nil {
            await runTailnet(while: { channel.connected })
        } else {
            await run(over: channel)
        }
    }

    /// Subscribes until the task is cancelled, the connection goes, or the
    /// host turns out to have no `nc` or no Rex.
    ///
    /// While `host` would have to sign in to SSH first (a Rex terminal reached
    /// over Tailscale with no sign-in), Rex is read over Tailscale only
    /// (`RexRoutePlan.tailscaleOnly`): a background read never asks for Face ID.
    func run(over host: any RexStreamHost) async {
        // One open: a direct route that fails is not tried again by this run.
        let plan = directHost.map { RexRoutePlan(host: $0) }
        let tailscaleOnly = directHost.map { RexRoutePlan(host: $0, tailscaleOnly: true) }
        await follow(while: { host.isConnected }, connect: { [self] in
            if host.sideCommandsSignInPending {
                guard let direct = try await tailscaleOnly?.attemptDirect(openStream: RexTailnetTransport.noBridge, onWritable: nil) else {
                    throw RexClientError.timedOut
                }
                return direct
            }
            // One stream starts Rex per ask; the ones after it only read.
            let autostart = startsRex
            startsRex = false
            if autostart { startingRead = true }
            return try await RexLink.connect(
                plan: plan,
                openStream: { @MainActor command, _, sink in try await host.openStream(command: command, sink: sink) },
                run: { @MainActor command in try await host.run(command, input: Data()) },
                autostart: autostart
            )
        })
    }

    /// The person asked to start Rex on this host (a list's Start Rex): the
    /// next stream over SSH starts it, as Rex's own client does, unless the
    /// host sets `REX_AUTOSTART=0`. It goes now, not after the retry delay.
    @discardableResult
    func startRex() -> Bool {
        guard absence == .notRunning else { return false }
        startsRex = true
        absence = nil
        failure = nil
        backoff?.cancel()
        return true
    }

    /// `startRex()`, then the starting read's answer: true once Rex has been
    /// read (so it can be asked to change things), false when it still could
    /// not be, or the reading stopped.
    func startRexAndWait() async -> Bool {
        guard startRex() else { return false }
        return await withCheckedContinuation { startWaiters.append($0) }
    }

    private func finishStart(_ started: Bool) {
        startingRead = false
        let waiters = startWaiters
        startWaiters = []
        for waiter in waiters { waiter.resume(returning: started) }
    }

    /// Subscribes to a saved host's Rex over Tailscale with no SSH connection,
    /// by `plan`, until the task is cancelled or the route stops answering.
    /// False when Rex never answered there, so the caller signs in over SSH.
    func runOverTailnet(_ plan: RexRoutePlan) async -> Bool {
        var unanswered = false
        var answered = false
        await follow(while: { !unanswered }, connect: {
            guard let direct = try await plan.attemptDirect(openStream: RexTailnetTransport.noBridge, onWritable: nil) else {
                unanswered = true
                throw RexClientError.timedOut
            }
            answered = true
            return direct
        })
        return answered && !unanswered
    }

    /// Subscribes to a Rex reached over Tailscale alone until the task is
    /// cancelled, `alive` says stop, or Rex refuses this device's Tailscale
    /// identity (until `retry()`).
    func runTailnet(while alive: @escaping @MainActor () -> Bool = { true }) async {
        guard let tailnet else { return }
        let openDirect = openDirect
        await follow(while: alive, connect: {
            let link = RexLink(route: .tailscale(tailnet.url), openStream: RexTailnetTransport.noBridge, openDirect: openDirect)
            return (link, try await link.connect(timeout: RexTailnetHost.connectTimeout))
        })
    }

    /// One stream after another, by `connect`, with the backoff and the
    /// reasons to stop that `Retry` and `RexAbsence` describe.
    private func follow(
        while alive: @MainActor () -> Bool,
        connect: @MainActor () async throws -> (RexLink, RexControl)
    ) async {
        // A start nobody can answer any more does not leave its asker waiting.
        defer { finishStart(false) }
        var failures = 0
        while !Task.isCancelled, alive() {
            var synced = false
            let retry: Retry
            do {
                try await subscribe(connect: connect, synced: &synced)
                return
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                switch error as? RexClientError {
                case .bridgeMissing?: absence = .noNc
                case .notInstalled?: absence = .notInstalled
                case .notRunning?: absence = .notRunning
                default: absence = tailnet.flatMap { RexTailnetAccess.refusal(error, host: $0) }.map { .refused($0) }
                }
                if let absence { onFinding?(.absent(absence)) }
                if startingRead { finishStart(false) }
                if let absence, absence.givesUp {
                    snapshot = nil
                    failure = nil
                    return
                }
                retry = absence == .notRunning ? .notRunning : .dropped
                failure = error.localizedDescription
            }
            failures = synced ? 1 : failures + 1
            // A start asked for while this read was under way goes now.
            if !startsRex { await pause(retryDelay(retry, failures)) }
        }
    }

    /// The `host_id` Rex's `server.status` names, or nil when it does not say.
    private static func hostID(over control: RexControl) async -> String? {
        struct Status: Decodable {
            let hostID: String?
            enum CodingKeys: String, CodingKey { case hostID = "host_id" }
        }
        guard let answer = try? await control.call("server.status", [:]) else { return nil }
        return (try? JSONDecoder().decode(Status.self, from: answer))?.hostID.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Reads Rex once more; a pull-to-refresh waits for it. With no stream
    /// open, it does not wait out the retry delay.
    func resync() async {
        guard inbox != nil else {
            backoff?.cancel()
            return
        }
        requestResync()
        await withCheckedContinuation { resyncWaiters.append($0) }
    }

    /// Forgets that the host had no `nc` or no Rex, so `run` may be started
    /// again (a pull to refresh, after the user fixed the host).
    func retry() {
        guard gaveUp else { return }
        absence = nil
    }

    private func requestResync() {
        guard let inbox else {
            backoff?.cancel()
            return
        }
        resyncRequested = true
        inbox.nudge()
    }

    /// Sleeps out a retry delay; `resync` and `watching` turning on cut it short.
    private func pause(_ delay: Duration) async {
        let sleeper = Task<Void, Never> { _ = try? await Task.sleep(for: delay) }
        backoff = sleeper
        await withTaskCancellationHandler { await sleeper.value } onCancel: { sleeper.cancel() }
        backoff = nil
    }

    /// One stream: open, read everything, then apply events until it ends.
    /// Throws the reason it ended; returns only when the task is cancelled.
    private func subscribe(connect: @MainActor () async throws -> (RexLink, RexControl), synced: inout Bool) async throws {
        let inbox = RexEventInbox()
        let (link, control) = try await connect()
        route = link.route
        control.onEvent { frame in
            if let event = RexEvent(frame: frame) { inbox.push(event) }
        }
        control.onEnd { inbox.end($0) }
        generation += 1
        let mine = generation
        // A cancelled subscription's reads can outlive it (its calls end when
        // the host's close comes back), and they no longer clean up after
        // themselves: whatever it left is this subscription's to drop.
        fetchers.values.forEach { $0.cancel() }
        fetchers = [:]
        publishTask?.cancel()
        publishTask = nil
        self.inbox = inbox
        publishing = false
        defer {
            control.close()
            if generation == mine {
                self.inbox = nil
                self.control = nil
                publishing = false
                publishTask?.cancel()
                publishTask = nil
                fetchers.values.forEach { $0.cancel() }
                fetchers = [:]
                finishResync()
            }
        }
        try await withTaskCancellationHandler {
            try await bootstrap(control, inbox, generation: mine)
            synced = true
            self.control = control
            onFinding?(.reached)
            finishStart(true)
            if readsHostID, let id = await Self.hostID(over: control), id != hostID { hostID = id }
            for await _ in inbox.wake {
                let events = inbox.drain()
                for event in events {
                    // Rex dropped an event about the whole server: read it all again.
                    if case .dropped(nil) = event { resyncRequested = true }
                    mirror.apply(event)
                }
                startFetchers(control)
                if !events.isEmpty { schedulePublish() }
                if let ended = inbox.ended { throw ended }
                if resyncRequested {
                    try await bootstrap(control, inbox, generation: mine)
                }
            }
        } onCancel: {
            control.close()
        }
    }

    /// Reads the whole server: the session list (which also starts the events),
    /// then every session's view and terminal blocks. Publishes the result at
    /// once, since it is the first complete picture.
    private func bootstrap(_ control: RexControl, _ inbox: RexEventInbox, generation mine: Int) async throws {
        resyncRequested = false
        // Only a refresh that asked before this read started is answered by it.
        let serving = resyncWaiters
        resyncWaiters = []
        defer { for waiter in serving { waiter.resume() } }
        let answer = try await control.call("session.attach_all", ["event_scope": "all"])
        // A newer subscription owns the mirror now; this one only winds down.
        guard generation == mine else { throw CancellationError() }
        struct Listed: Decodable {
            struct Item: Decodable {
                let sessionID: String
                let label: String?
                enum CodingKeys: String, CodingKey { case sessionID = "session_id", label }
            }
            let sessions: [Item]?
        }
        guard let listed = try? JSONDecoder().decode(Listed.self, from: answer) else {
            throw RexClientError.unreadable("the session list")
        }
        mirror.reset(listed: (listed.sessions ?? []).map { ($0.sessionID, $0.label) })
        startFetchers(control)
        while generation == mine, let fetcher = fetchers.values.first { await fetcher.value }
        guard generation == mine else { throw CancellationError() }
        // A stream that ended while it was read leaves a picture with holes.
        if let ended = inbox.ended { throw ended }
        publishing = true
        publish()
    }

    private func finishResync() {
        let waiters = resyncWaiters
        resyncWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    private func startFetchers(_ control: RexControl) {
        let mine = generation
        for id in mirror.order where fetchers[id] == nil && mirror.needsWork(id) {
            fetchers[id] = Task { [weak self] in await self?.fetch(id, control, generation: mine) }
        }
    }

    /// Reads one session until nothing is missing: at most one `session.view`
    /// in flight, run again if an event announced a newer revision meanwhile,
    /// and the three block calls for each terminal block the view shows that
    /// has not been read.
    private func fetch(_ id: String, _ control: RexControl, generation mine: Int) async {
        defer {
            if generation == mine {
                fetchers[id] = nil
                schedulePublish()
            }
        }
        while generation == mine, !Task.isCancelled, mirror.needsWork(id) {
            if mirror.needsView(id) {
                mirror.beginView(id)
                do {
                    // The detached terminals, which no view lists, are read beside it.
                    async let detached = RexBlockList.detached(in: id, over: control)
                    let answer = try await control.call("session.view", ["session_id": id])
                    let listed = await detached
                    guard generation == mine else { return }
                    guard let view = try? JSONDecoder().decode(RexView.self, from: answer) else {
                        mirror.retryView(id)
                        return
                    }
                    mirror.apply(view: view, detached: listed, to: id)
                    schedulePublish()
                } catch RexClientError.refused(let code, _) where code == "session_not_found" {
                    guard generation == mine else { return }
                    mirror.remove(id)
                    return
                } catch {
                    guard generation == mine else { return }
                    mirror.retryView(id)
                    return
                }
            }
            let blocks = mirror.blocksNeedingDetails(id)
            guard !blocks.isEmpty else { continue }
            mirror.beginDetails(id, blocks: blocks)
            await withTaskGroup(of: (String, RexBlockDetails).self) { group in
                for block in blocks {
                    group.addTask { (block, await Self.details(of: block, in: id, control)) }
                }
                for await (block, details) in group where generation == mine {
                    mirror.apply(details: details, block: block, in: id)
                    schedulePublish()
                }
            }
        }
    }

    /// A terminal block's title, folder, status records, and the program in
    /// front of its shell. A call that fails (the block closed, an older Rex)
    /// leaves its field out.
    nonisolated private static func details(of block: String, in session: String, _ control: RexControl) async -> RexBlockDetails {
        func call(_ method: String) async -> Data? {
            try? await control.call(method, ["session_id": session, "block_id": block, "args": [String: Any]()])
        }
        async let title = call("com.superlogical.terminal.title"), pwd = call("com.superlogical.terminal.pwd")
        async let status = call("com.superlogical.terminal.program_status"), process = call("com.superlogical.terminal.process")
        struct Title: Decodable { let title: String? }
        struct Pwd: Decodable { let pwd: String? }
        struct Status: Decodable {
            let records: [SSHTerminalPaneRecord]?
        }
        let decoder = JSONDecoder()
        return RexBlockDetails(
            title: await title.flatMap { try? decoder.decode(Title.self, from: $0).title },
            pwd: await pwd.flatMap { try? decoder.decode(Pwd.self, from: $0).pwd },
            records: await status.flatMap { try? decoder.decode(Status.self, from: $0).records } ?? [],
            foreground: await process.flatMap { try? decoder.decode(RexPaneProcess.self, from: $0).paneForeground }
        )
    }

    private func publish() {
        failure = nil
        absence = nil
        let next = mirror.snapshot()
        if next != snapshot { snapshot = next }
    }

    /// Publishes after `publishDelay`, however many changes land meanwhile.
    private func schedulePublish() {
        guard publishing, publishTask == nil else { return }
        publishTask = Task { [weak self, publishDelay] in
            try? await Task.sleep(for: publishDelay)
            guard !Task.isCancelled, let self else { return }
            publishTask = nil
            publish()
        }
    }

    // MARK: Changing Rex

    /// The calls below change Rex, and the monitor's own events show the
    /// result (`session_created`, `session_view_changed`, `session_destroyed`):
    /// nothing here edits the snapshot. A refusal (`RexClientError.refused`)
    /// reaches the caller as it came.
    private func openControl() throws -> RexControl {
        guard let control else { throw RexClientError.connectionClosed }
        return control
    }

    /// A new session with one window holding a shell. The server picks its
    /// name. Returns the shell's pane, to open it.
    func createSession() async throws -> RexPaneTarget {
        let control = try openControl()
        let answer = try await control.call("session.create", [
            "initial_windows": [["layout": ["block": ["flavor": RexSessionConnection.shellFlavor]]]],
        ])
        struct Created: Decodable {
            struct Window: Decodable {
                let blockIDs: [String]?
                enum CodingKeys: String, CodingKey { case blockIDs = "block_ids" }
            }
            let sessionID: String
            let initialWindows: [Window]?
            enum CodingKeys: String, CodingKey { case sessionID = "session_id", initialWindows = "initial_windows" }
        }
        guard let created = try? JSONDecoder().decode(Created.self, from: answer),
              let block = created.initialWindows?.first?.blockIDs?.first else {
            throw RexClientError.unreadable("the new session")
        }
        // The caller owns the blocks it creates; the terminal that opens the
        // pane takes it for itself, so this one gives its claim back.
        _ = try? await control.call("session.disown_block", ["session_id": created.sessionID, "block_ids": [block]])
        return RexPaneTarget(sessionID: created.sessionID, blockID: block, label: "Shell")
    }

    /// A new pane in an existing session: a shell split after the session's
    /// opening pane (`Session.openingPane`), focused on the host no further than Rex
    /// requires, and returned for the caller to open. A session with no pane (made
    /// empty, or whose last window closed) has nothing to split, and Rex refuses a
    /// split there (`conflict`, "session has no windows"), so its pane comes in a
    /// new window, which Rex makes the active one. The session's own view event
    /// lists it, as for a session made here.
    func createPane(in sessionID: String) async throws -> RexPaneTarget {
        let control = try openControl()
        guard let session = snapshot?.sessions.first(where: { $0.sessionID == sessionID }) else {
            throw RexClientError.unreadable("the session to add a pane to")
        }
        let layout = ["block": ["flavor": RexSessionConnection.shellFlavor]]
        let answer = if let anchor = session.openingPane {
            try await control.call("session.new_split", [
                "session_id": sessionID, "anchor_id": anchor.blockID, "direction": "horizontal", "side": "after",
                "focus": false, "layout": layout,
            ])
        } else {
            try await control.call("session.new_window", ["session_id": sessionID, "focus": false, "layout": layout])
        }
        struct Created: Decodable {
            let blockIDs: [String?]?
            enum CodingKeys: String, CodingKey { case blockIDs = "block_ids" }
        }
        guard let block = (try? JSONDecoder().decode(Created.self, from: answer))?.blockIDs?.compactMap({ $0 }).first else {
            throw RexClientError.unreadable("the new pane")
        }
        // The caller takes the pane it made; Rex holds it for its creator until then.
        _ = try? await control.call("session.disown_block", ["session_id": sessionID, "block_ids": [block]])
        return RexPaneTarget(sessionID: sessionID, blockID: block, label: "Shell")
    }

    /// Names a session. An empty label (or only white space) restores the name
    /// Rex chose when it made the session.
    func setLabel(_ label: String, ofSession id: String) async throws {
        _ = try await openControl().call("session.set_label", ["session_id": id, "label": label])
    }

    /// Destroys a session and closes every pane in it.
    func destroy(session id: String) async throws {
        _ = try await openControl().call("session.destroy", ["session_id": id])
    }

    /// Closes one pane and ends its program. The session keeps its other panes;
    /// Rex removes a window left empty, and a session whose last pane closed
    /// stays with no windows until it is destroyed (what the screen shows as
    /// "No panes").
    func closePane(_ blockID: String, in sessionID: String) async throws {
        try await openControl().closeBlock(blockID, in: sessionID)
    }

    /// A pane row opens that pane on this device (`openPane`). Session rows
    /// offer nothing.
    func open(_ focus: SSHTerminalOverviewFocus) -> Bool {
        guard let sessionID = focus.scope, !focus.isGroup else {
            focusFailure = "This pane is no longer in Rex."
            return false
        }
        return open(session: sessionID, block: focus.id)
    }

    /// Opens the pane Rex knows by these ids, or says it is gone.
    func open(session sessionID: String, block blockID: String) -> Bool {
        focusFailure = nil
        guard let pane = snapshot?.pane(session: sessionID, block: blockID), let openPane else {
            focusFailure = "This pane is no longer in Rex."
            return false
        }
        openPane(RexPaneTarget(sessionID: sessionID, blockID: pane.blockID, label: pane.displayName))
        return true
    }
}
