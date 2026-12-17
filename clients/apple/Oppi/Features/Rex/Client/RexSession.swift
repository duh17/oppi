import CoreGraphics
import Foundation
import Observation

/// Which way a new pane splits the one it comes in beside: to the right of it,
/// or below it. Rex's `session.new_split` takes the direction (side by side, or
/// one above the other) and the side (before, else after).
enum RexSplitDirection: Hashable, Sendable {
    case right
    case down

    /// Rex's word for the split: `horizontal` puts the new pane beside the
    /// anchor, `vertical` under it.
    var direction: String { self == .right ? "horizontal" : "vertical" }
}

/// A Rex session's terminal panes as the pane switcher and the minimap show them,
/// derived from `session.view`: the strip's order (windows in view order,
/// then each window's panes in layout order) and, per window, where each pane
/// sits in the tiled layer. Terminals detached from every window
/// (`session.list_blocks`) come last, as a group of their own
/// (`RexBlockList.detachedID`), with no minimap.
///
/// Only terminal blocks count: another kind of block (Rex's walkthrough) has
/// no stream this client can show.
struct RexSessionLayout: Equatable, Sendable {
    struct Pane: Equatable, Sendable {
        let blockID: String
        let windowID: String
        /// Rex's label for the window, else `Window N` in view order.
        let windowName: String
        /// Rex's label for the block.
        let label: String?
    }

    /// A pane's place in its window; `rect` is a fraction of the window.
    struct Cell: Equatable, Sendable {
        let blockID: String
        let rect: CGRect
    }

    private(set) var panes: [Pane]
    /// The tiled layer's places per window.
    private let cells: [String: [Cell]]
    /// The detached terminals it was made with, kept for a view read that
    /// comes without a block list.
    private(set) var detached: [RexBlockList.Block]

    init(view: RexView, detached: [RexBlockList.Block] = []) {
        var panes: [Pane] = []
        var cells: [String: [Cell]] = [:]
        for (windowIndex, window) in (view.windows ?? []).enumerated() {
            let layers = window.layers ?? []
            var labels: [String: String] = [:]
            var listed: [String] = []
            for block in layers.flatMap({ $0.blocks ?? [] }) {
                guard let id = block.blockID, block.creatorName == RexEvent.terminalCreator, !listed.contains(id) else { continue }
                labels[id] = block.label
                listed.append(id)
            }
            // The tiled layer first, then floating layers back to front, each
            // in layout order; a block no layout names (a tree this build
            // could not read) follows in the order the layer lists it.
            var ordered: [String] = []
            func place(_ id: String) {
                if listed.contains(id), !ordered.contains(id) { ordered.append(id) }
            }
            for layer in layers { layer.layout?.leaves.forEach { place($0.id) } }
            listed.forEach(place)
            let windowName = window.label ?? "Window \(windowIndex + 1)"
            panes += ordered.map { Pane(blockID: $0, windowID: window.windowID, windowName: windowName, label: labels[$0]) }
            let tiled = layers.first { $0.kind == "tiled" } ?? layers.first
            cells[window.windowID] = (tiled?.layout?.leaves ?? []).compactMap { leaf in
                guard listed.contains(leaf.id), leaf.rect.count == 4 else { return nil }
                return Cell(blockID: leaf.id, rect: CGRect(x: leaf.rect[0], y: leaf.rect[1], width: leaf.rect[2], height: leaf.rect[3]))
            }
        }
        // A block a view lists is placed, whatever a list read a moment apart says.
        let placed = Set(panes.map(\.blockID))
        let kept = detached.filter { $0.blockID.map { !placed.contains($0) } ?? false }
        panes += kept.compactMap { block in
            block.blockID.map {
                Pane(blockID: $0, windowID: RexBlockList.detachedID, windowName: RexBlockList.detachedName, label: block.label)
            }
        }
        self.panes = panes
        self.cells = cells
        self.detached = kept
    }

    func contains(_ blockID: String) -> Bool { panes.contains { $0.blockID == blockID } }

    /// The block is in no window: Rex cannot split beside it.
    func isDetached(_ blockID: String) -> Bool {
        panes.contains { $0.blockID == blockID && $0.windowID == RexBlockList.detachedID }
    }

    /// Drops a detached block Rex closed. Its close changes no view revision
    /// (it is in no view), so no view read would drop it.
    mutating func removeDetached(_ blockID: String) {
        guard isDetached(blockID) else { return }
        panes.removeAll { $0.blockID == blockID }
        detached.removeAll { $0.blockID == blockID }
    }

    /// The last pane in a window, in strip order: where a new pane goes when
    /// the pane it is split from is detached.
    var lastPlaced: String? { panes.last { $0.windowID != RexBlockList.detachedID }?.blockID }

    /// Where the panes of `blockID`'s window sit, for the minimap. Empty when
    /// the window has no tiled layout this build could read.
    func minimap(around blockID: String) -> [Cell] {
        guard let window = panes.first(where: { $0.blockID == blockID })?.windowID else { return [] }
        return cells[window] ?? []
    }

    /// Where the person lands when `blockID` goes away: the pane after it in
    /// strip order, else the one before, among `surviving`.
    static func neighbour(of blockID: String, in order: [String], surviving: Set<String>) -> String? {
        guard let index = order.firstIndex(of: blockID) else { return nil }
        let after = order[(index + 1)...]
        let before = order[..<index].reversed()
        return (Array(after) + Array(before)).first { surviving.contains($0) }
    }
}

/// How a Rex pane's program ended, as Rex reports it (`child_exited`, and
/// `process` for a pane read after it ended). Rex closes a pane whose program
/// exits; a pane made to stay open (`rex run --keep-open`) keeps its screen,
/// so the screen says how the program ended and offers to close the pane.
struct RexPaneExit: Equatable, Sendable {
    /// The program's exit code, or -1 when it has none (a signal ended it).
    let code: Int
    /// Rex's own words for a failed exit ("exit status 1"); nil when it exited a success.
    let error: String?

    /// What the screen says its pane's program ended with.
    var label: String {
        code < 0 ? String(localized: "Finished") : String(localized: "Finished · exit \(code)")
    }
}

/// A Rex pane's default colors, as its stream reports them (`theme`). Rex's
/// terminal answers a program's color queries from these: OSC 10 and 11 with
/// the foreground and background, and the light/dark report with `isDark`.
/// The pane's owner sets them; a client that sets none, as this one, leaves
/// the last owner's in place when it takes the pane.
struct RexPaneTheme: Equatable, Sendable {
    /// Colors left out are Rex's built-in ones; with none, Rex answers no
    /// OSC 10 or 11 query at all.
    var colors = SSHTerminalColorTheme()
    /// Rex's `scheme`; nil when Rex decides it from the background.
    var dark: Bool?

    /// Every color built in: no `theme` came, or the last one set none.
    static let builtIn = Self()

    /// What Rex tells a program that asks whether the terminal is dark: its
    /// scheme, else how bright the background is, and dark with no background.
    var isDark: Bool {
        dark ?? SSHTerminalColorTheme.isDark(background: colors.background, fallback: true)
    }
}

/// What a Rex session terminal shows of its session: the pane switcher, the
/// minimap, and which pane is on screen.
struct RexSessionState: Equatable, Sendable {
    struct Pane: Equatable, Sendable {
        let blockID: String
        /// What the pane switcher and the terminal switcher call the pane.
        let name: String
        /// The pane's window, once the session's view has been read.
        var windowID: String? = nil
        var windowName: String? = nil
        /// What the pane's program puts first, while it reports OSC 7501 status
        /// (`programName`); nil for a plain shell. The switcher's icon is drawn from it.
        var program: String? = nil
        /// The OSC 7501 records Rex reports for the pane's program: what the Rex
        /// pill and panel say about its status, whatever the pane's own byte
        /// stream carried.
        var records: [SSHTerminalPaneRecord] = []
        /// How the pane's program ended, when it has: the pane stayed after it
        /// (`--keep-open`), so its screen says so and can close it.
        var exit: RexPaneExit? = nil
        /// The pane's default colors, as its stream last reported them.
        var theme = RexPaneTheme.builtIn

        /// The pane's program status, rolled up from `records`.
        var status: SessionStatusKind? { status(seenAt: nil) }

        func status(seenAt: Date?) -> SessionStatusKind? {
            SSHTerminalPaneRecord.headline(of: records, seenAt: seenAt)
        }

        /// The newest time any of its records reports.
        var lastActivity: Date? { records.compactMap(\.updatedAt).max() }
    }

    /// The name a reporting pane's icon starts from: the terminal's title (a
    /// program puts its own mark first in it: `π - …`), else the `app` its
    /// status names, else Rex's label. Nil when none has anything in it.
    static func programName(title: String?, app: String?, label: String?) -> String? {
        [title, app, label].compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// What a pane's icon starts from: nil for a pane whose program never
    /// reported status (a plain shell), else `programName` of its title, the
    /// `app` its status names (the root record's, else the first's), and Rex's
    /// label. The one rule behind the bar's switcher's icon, and the Rex
    /// screen's for a pane whose harness has no mark.
    static func program(title: String?, records: [SSHTerminalPaneRecord], label: String?) -> String? {
        guard !records.isEmpty else { return nil }
        let app = records.first { $0.id.isEmpty }?.app ?? records.first?.app
        return programName(title: title, app: app, label: label)
    }

    var panes: [Pane]
    /// The pane on screen, or the one just asked for.
    var shown: String
    /// The panes whose data connection is open: the ones a swipe can slide in
    /// with their own screen. A pane whose lane closed is not here, and its
    /// screen is frozen where it stopped.
    var live: Set<String> = []
    /// The shown pane's window, one cell per pane.
    var minimap: [RexSessionLayout.Cell]
    /// The connection to Rex was lost and is opening again by itself.
    var reconnecting = false

    /// The pane on screen, once Rex has listed it.
    var shownPane: Pane? { panes.first { $0.blockID == shown } }
    var shownName: String { shownPane?.name ?? "Terminal" }
    /// How the shown pane's program ended, when it has and the pane stayed.
    var shownExit: RexPaneExit? { shownPane?.exit }
    /// The shown pane's default colors: what its program is told it draws on.
    var shownTheme: RexPaneTheme { shownPane?.theme ?? .builtIn }

    var showsMinimap: Bool { minimap.count > 1 }
    /// Where the shown pane is in strip order.
    var shownIndex: Int? { panes.firstIndex { $0.blockID == shown } }
    /// The session has more than one window, so the switcher's menu sections them.
    var namesWindows: Bool { Set(panes.compactMap(\.windowID)).count > 1 }

    /// The pane `delta` places from the shown one in strip order, or nil past
    /// either end: past the last pane a swipe opens a new one (`RexSessionModel.newPane`).
    func neighbour(offsetBy delta: Int) -> Pane? {
        guard let index = shownIndex else { return nil }
        let target = index + delta
        return panes.indices.contains(target) ? panes[target] : nil
    }

    func pane(offsetBy delta: Int) -> String? { neighbour(offsetBy: delta)?.blockID }
}

/// The main-actor face of a Rex session terminal: what the bar's pane
/// switcher, the minimap, and the swipe read and ask for. The connection
/// (`RexSessionConnection`) owns the work, so a gesture, a menu choice, a
/// minimap cell, and VoiceOver's custom action all reach `show` the same way.
@MainActor @Observable
final class RexSessionModel {
    let sessionID: String
    private(set) var state: RexSessionState
    @ObservationIgnored private let connection: RexSessionConnection
    @ObservationIgnored private var reader: Task<Void, Never>?

    init(connection: RexSessionConnection) {
        sessionID = connection.sessionID
        state = connection.state
        self.connection = connection
        let updates = connection.updates
        reader = Task { [weak self] in
            for await next in updates {
                guard let self else { return }
                let changed = next != state
                if changed { state = next }
                // A pane list that moved (a pane opened, one closed, a window
                // reordered) moves the live window with it.
                if isWarming { keepLivePanes() }
                if changed { onShown?(next.shown) }
            }
        }
    }

    isolated deinit { reader?.cancel() }

    /// The session as of this moment. `state` follows it a main-actor turn
    /// later, so two swipes in a row read this to go two panes.
    var latest: RexSessionState { connection.state }

    /// The screen shows this session: its shown pane and the panes beside it in
    /// strip order stay live, so a swipe slides in a pane that already has its
    /// screen. Off screen, only the shown pane stays live — the terminal is
    /// still running, and nothing else may hold a stream. Only while it is set
    /// does the session take back a shown pane another client took
    /// (`RexSessionConnection.setOnScreen`).
    var isWarming = false {
        didSet {
            guard isWarming != oldValue else { return }
            connection.setOnScreen(isWarming)
            keepLivePanes()
        }
    }

    /// The panes to keep streaming: the shown one and its neighbours, at most
    /// `RexSessionConnection.maximumLivePanes` (the strip's order, nearest
    /// first).
    func keepLivePanes() {
        var blocks = Set([latest.shown])
        if isWarming {
            var delta = 1
            while blocks.count < RexSessionConnection.maximumLivePanes, delta <= 2 {
                for step in [delta, -delta] {
                    if let pane = latest.neighbour(offsetBy: step) { blocks.insert(pane.blockID) }
                }
                delta += 1
            }
        }
        connection.keepLive(blocks)
    }

    /// A drag named the neighbour `block`: it is taken and sized for this
    /// screen before the release (`RexSessionConnection.takeAhead`).
    func takeAhead(_ block: String) {
        connection.takeAhead(block)
    }

    /// A pane off screen whose stream cannot be read: its lane is dropped and
    /// the screen falls back to that pane's card if a swipe reaches it.
    func paneFailed(_ block: String) {
        connection.dropLane(block)
    }

    /// How the pane on screen's program ended, when it has and the pane stayed
    /// (`--keep-open`). Nil while it runs, so the screen offers to close a pane
    /// only once it says so.
    var shownExit: RexPaneExit? { state.shownExit }

    /// Closes a pane in Rex, as the Rex screen's Close does. The screen follows
    /// the events: the next pane, or its end for the pane that was the last.
    func closePane(_ block: String) async throws {
        try await connection.closePane(block)
    }

    /// Types Ctrl-C into a pane of the session, as its own keyboard would.
    func interrupt(_ block: String) async throws {
        try await connection.interrupt(block)
    }

    /// The session's state changed, with the pane it shows: the screen that shows
    /// this session puts that pane on the grid (`SSHTerminalGridView
    /// .presentShownPane`), so the pane that gets input is always the pane that is
    /// drawn. Every way of changing pane ends here — a swipe, a menu choice, a
    /// minimap cell, VoiceOver, a pane closing in Rex, a refusal recovering, a new
    /// pane — and so does a change that leaves the pane alone (a title, a status),
    /// which the grid ignores because the pane is already the one it paints.
    @ObservationIgnored var onShown: ((String) -> Void)?

    /// Which way Rex is reached: over Tailscale or the SSH bridge.
    var route: RexRoute { connection.route }

    /// The pane on screen, named: what a new connection reopens.
    var shownTarget: RexPaneTarget {
        RexPaneTarget(sessionID: sessionID, blockID: state.shown, label: state.shownName)
    }

    /// Shows `blockID`. Taking it for size and opening its stream is the
    /// connection's work, in order with every other request. False when the
    /// request was not taken: the pane is the one already asked for, or the
    /// session does not have it.
    @discardableResult
    func show(_ blockID: String) -> Bool {
        let accepted = connection.show(blockID)
        if accepted { keepLivePanes() }
        return accepted
    }

    /// Moves `delta` panes along the strip from the pane last asked for (so
    /// two quick swipes go two panes); false past either end.
    @discardableResult
    func step(_ delta: Int) -> Bool {
        let stepped = connection.step(delta)
        if stepped { keepLivePanes() }
        return stepped
    }

    /// Opens a new pane in a split of `anchor` (the shown pane by default) and
    /// shows it: the connection makes it the shown pane in the lock that applies
    /// the view listing it, as a switch would. Returns the new pane's name. It
    /// throws when Rex refuses or does not answer, and then the shown pane is
    /// unchanged.
    func newPane(direction: RexSplitDirection = .right, anchor: String? = nil) async throws -> String {
        // The connection shows it as the view lists it, so its stream opens
        // as the shown pane's; the window moves with it.
        let block = try await connection.newPane(direction: direction, anchor: anchor)
        guard latest.shown == block else {
            throw RexClientError.unreadable("a view without the new pane")
        }
        keepLivePanes()
        return latest.panes.first { $0.blockID == block }?.name ?? "Terminal"
    }
}
