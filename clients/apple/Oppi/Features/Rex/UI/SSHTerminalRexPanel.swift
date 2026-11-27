import Foundation
import Observation

/// The one Rex panel of a Rex pane: what the pane switcher's pill opens. It
/// replaces three controls the bar used to draw for a Rex terminal (the
/// program-status symbol and its popover, the Rex Sessions button, and the pane
/// menu as the only way to see the panes) with one list in the multiplexer
/// overview's shape (`SSHTerminalOverviewViewController`):
///
/// 1. **This pane**: the program status records of the pane on screen, and
///    what runs there when its program reports nothing.
/// 2. **Panes in this session**: each with its program, where it works, and
///    its place in the strip, the pane on screen checked; one tap shows it, and
///    its swipe, menu, and VoiceOver actions interrupt its program, split it,
///    close the others, or close it.
/// 3. **Other sessions**: each with its pane count and the panes that need
///    you, one tap opens it, New Session makes one, and a row's swipe or menu
///    renames or closes it.
///
/// Every row's actions run through `perform`, which asks a `close` first where
/// a program would stop (`SSHTerminalRexPanelClose`). `SSHTerminalRexPanelSettings`
/// says which sections show. Nothing here knows a program or a multiplexer's
/// names: status and needs-you come from the OSC 7501 records Rex passes on,
/// and the program in front of a shell from Rex's own `process`.
@MainActor @Observable
final class SSHTerminalRexPanelContent: SSHTerminalOverviewContent {
    nonisolated static let identifierPrefix = "sshTerminal.rexPanel"
    static let newPaneID = "sshTerminal.rexPanel.newPane"
    static let newSessionID = "sshTerminal.rexPanel.newSession"
    /// The focus a New Pane row carries: the pane it makes arrives shown.
    static let newPaneFocus = SSHTerminalOverviewFocus(scope: nil, id: "new-pane", isGroup: false)
    /// The focus a New Session row carries: the session it makes opens on its
    /// shell, in a terminal of its own.
    static let newSessionFocus = SSHTerminalOverviewFocus(scope: nil, id: "new-session", isGroup: false)

    let title = "Rex"
    var identifierPrefix: String { Self.identifierPrefix }

    /// Why the last action could not run, under the rows it failed on. The next
    /// action replaces it, as a tap's own failure does.
    private(set) var failure: String?

    private let monitor: RexMonitor
    private let settings: SSHTerminalRexPanelSettings
    private let sessionState: () -> RexSessionState?
    private let sessionID: String?
    private let statusRows: () -> [SSHTerminalStatusRow]
    /// What a row's action does, by the terminal that shows this session: it
    /// owns the confirmation (which is an alert over this panel) and Rex's own
    /// calls. True closes the panel; it stays up while Rex reports the change
    /// itself, so the rows follow Rex and not the tap.
    private let performAction: (SSHTerminalRexPanelAction, SSHTerminalRexPanelTarget) async throws -> Bool

    init(
        monitor: RexMonitor,
        settings: SSHTerminalRexPanelSettings,
        sessionID: String?,
        sessionState: @escaping () -> RexSessionState?,
        statusRows: @escaping () -> [SSHTerminalStatusRow],
        perform: @escaping (SSHTerminalRexPanelAction, SSHTerminalRexPanelTarget) async throws -> Bool
    ) {
        self.monitor = monitor
        self.settings = settings
        self.sessionID = sessionID
        self.sessionState = sessionState
        self.statusRows = statusRows
        performAction = perform
    }

    var focusFailure: String? { failure ?? monitor.focusFailure }

    /// Why an action that started somewhere else (New Session, which is a tap)
    /// could not run: the list shows it under the rows, as a swipe's failure.
    func report(_ failure: String?) {
        self.failure = failure
    }

    var watching: Bool {
        get { monitor.watching }
        set { monitor.watching = newValue }
    }

    var sections: [SSHTerminalOverviewSection] {
        Self.sections(
            settings: settings, sessionID: sessionID, state: sessionState(),
            snapshot: monitor.snapshot, statusRows: statusRows()
        )
    }

    // MARK: - Acting on a row

    /// One of a row's actions: the swipe, the long press, and VoiceOver's
    /// action all reach here, and each says what it wants to act on.
    func perform(_ action: SSHTerminalOverviewRowAction, on row: SSHTerminalOverviewRow) async -> Bool {
        guard let kind = SSHTerminalRexPanelAction(actionID: action.id) else { return false }
        failure = nil
        do {
            return try await performAction(kind, SSHTerminalRexPanelTarget(row: row))
        } catch {
            failure = kind.failure(localizedDescription: error.localizedDescription)
            return false
        }
    }

    // MARK: - Rows

    /// The rows for these inputs. Pure, so what the panel shows is checked
    /// without a terminal.
    static func sections(
        settings: SSHTerminalRexPanelSettings,
        sessionID: String?,
        state: RexSessionState?,
        snapshot: RexSnapshot?,
        statusRows: [SSHTerminalStatusRow]
    ) -> [SSHTerminalOverviewSection] {
        var sections: [SSHTerminalOverviewSection] = []
        func heading(_ id: String, _ title: String, symbol: String) -> SSHTerminalOverviewRow {
            .init(id: "\(id).heading", title: title, kind: .section(symbol: symbol), focus: nil, accessibilityID: "\(identifierPrefix).\(id)")
        }
        let current = sessionID.flatMap { id in snapshot?.sessions.first { $0.sessionID == id } }

        if settings.showsThisPane {
            var rows = [heading("thisPane", String(localized: "This pane"), symbol: "terminal")]
            if statusRows.isEmpty {
                // Nothing reports status here: say what does run, where, rather
                // than only that Rex has no record of it.
                let shown = state.flatMap { state in state.panes.first { $0.blockID == state.shown } }
                let pane = shown.flatMap { pane in current?.windows.lazy.flatMap(\.panes).first { $0.blockID == pane.blockID } }
                let runs = Self.fact(pane?.command, folder: pane?.folderPath)
                rows.append(.init(
                    id: "thisPane.none",
                    title: String(localized: "No program status reported."),
                    kind: runs.map { .item(subtitle: $0, focused: false, status: .none) } ?? .placeholder,
                    focus: nil,
                    accessibilityID: "\(identifierPrefix).thisPane.none"
                ))
            }
            for row in statusRows {
                rows.append(.init(
                    id: "thisPane|\(row.id)", title: row.title,
                    kind: .item(subtitle: row.message.isEmpty ? nil : row.message, focused: false, status: .known(row.status)),
                    focus: nil,
                    accessibilityID: "\(identifierPrefix).thisPane.\(row.id)"
                ))
            }
            sections.append(.init(id: "thisPane", rows: rows))
        }

        if settings.showsPanes, let state {
            var rows = [heading("panes", String(localized: "Panes in this session"), symbol: "rectangle.split.2x1")]
            for (index, pane) in state.panes.enumerated() {
                // Rex's own report for the pane first (it is live), else the host snapshot.
                let reported = current?.windows.lazy.flatMap(\.panes).first { $0.blockID == pane.blockID }
                let status = pane.status ?? reported?.status
                let identifier = "\(identifierPrefix).pane.\(pane.blockID)"
                rows.append(.init(
                    id: "pane|\(pane.blockID)", title: pane.name,
                    kind: .item(
                        subtitle: Self.paneDetail(
                            index: index, of: state.panes.count, name: pane.name, reported: reported,
                            windowName: state.namesWindows ? pane.windowName : nil
                        ),
                        focused: pane.blockID == state.shown,
                        status: status.map { .known($0) } ?? .none
                    ),
                    focus: .init(scope: sessionID, id: pane.blockID, isGroup: false),
                    accessibilityID: identifier,
                    isCurrent: pane.blockID == state.shown,
                    actions: SSHTerminalRexPanelAction.paneActions(identifier: identifier)
                ))
            }
            rows.append(.init(
                id: "newPane", title: String(localized: "New Pane"), kind: .action(symbol: "plus"),
                focus: newPaneFocus, accessibilityID: newPaneID
            ))
            sections.append(.init(id: "panes", rows: rows))
        }

        if settings.showsOtherSessions {
            var rows = [heading("otherSessions", String(localized: "Other sessions"), symbol: "square.stack")]
            if let snapshot {
                let others = snapshot.sessions.filter { $0.sessionID != sessionID }
                for session in others {
                    rows.append(sessionRow(session))
                }
                if others.isEmpty {
                    rows.append(.init(
                        id: "otherSessions.none", title: String(localized: "No other sessions."), kind: .placeholder, focus: nil
                    ))
                }
                rows.append(.init(
                    id: "newSession", title: String(localized: "New Session"), kind: .action(symbol: "plus"),
                    focus: newSessionFocus, accessibilityID: newSessionID
                ))
            } else {
                rows.append(.init(id: "otherSessions.loading", title: String(localized: "Loading\u{2026}"), kind: .placeholder, focus: nil))
            }
            sections.append(.init(id: "otherSessions", rows: rows))
        }
        return sections
    }

    /// What tells one pane of a session from another: its place in the strip,
    /// the program running in it, where that program works, and its window for
    /// a session with several. Only the place is always there.
    static func paneDetail(index: Int, of count: Int, name: String, reported: RexSnapshot.Pane?, windowName: String?) -> String? {
        let place = String(localized: "Pane \(index + 1) of \(count)")
        // The program, unless it is what the row already says.
        let runs = reported?.command.flatMap { $0.caseInsensitiveCompare(name) == .orderedSame ? nil : $0 }
        return [place, runs, reported?.folderPath, windowName].compactMap { $0 }.joined(separator: " \u{00B7} ")
    }

    /// What runs where, for a pane whose program reports no status: "zsh in
    /// ~/.c/dotfiles". Nil when Rex said neither, which leaves the plain line.
    static func fact(_ command: String?, folder: String?) -> String? {
        switch (command, folder) {
        case (nil, nil): nil
        case (let command?, nil): command
        case (nil, let folder?): String(localized: "Working in \(folder)")
        case (let command?, let folder?): String(localized: "\(command) in \(folder)")
        }
    }

    /// A session as one row: its name, how many panes it has and how many of
    /// them need you, and its headline status. A tap opens its opening pane
    /// (`RexSnapshot.Session.openingPane`).
    private static func sessionRow(_ session: RexSnapshot.Session) -> SSHTerminalOverviewRow {
        let panes = session.windows.flatMap(\.panes)
        let identifier = "\(identifierPrefix).session.\(session.sessionID)"
        return .init(
            id: "session|\(session.sessionID)", title: session.displayName,
            kind: .item(
                subtitle: RexSnapshot.paneSummary(panes: panes.count, needsYou: session.needsYou), focused: false,
                status: SessionStatusRollup(root: nil, others: panes.compactMap(\.status)).headline.map { .known($0) } ?? .none
            ),
            focus: session.openingPane.map { .init(scope: session.sessionID, id: $0.blockID, isGroup: false) },
            accessibilityID: identifier,
            actions: SSHTerminalRexPanelAction.sessionActions(identifier: identifier)
        )
    }
}

// MARK: - What a row's action acts on

/// What one row of the panel stands for, as its action reads it: the session
/// the row is in, the pane (a pane row's own, a session row's opening pane,
/// which it does not act on), and the row's id.
struct SSHTerminalRexPanelTarget: Equatable, Sendable {
    let sessionID: String?
    let blockID: String?
    let row: String

    init(sessionID: String?, blockID: String?, row: String) {
        self.sessionID = sessionID
        self.blockID = blockID
        self.row = row
    }

    /// The target a row names. A session row's focus is the pane a tap opens
    /// there, so every action on it reads the session, not that pane.
    init(row: SSHTerminalOverviewRow) {
        self.init(sessionID: row.focus?.scope, blockID: row.focus?.id, row: row.id)
    }
}

// MARK: - The panel's actions

/// Every action the panel's rows offer, named by the end of each action's id
/// (`<the row's identifier>.<action>`, such as
/// `sshTerminal.rexPanel.pane.<block>.closePane`): the one place that says what
/// a swipe, a menu choice, or VoiceOver's action asks for. Rex does all of it.
enum SSHTerminalRexPanelAction: String, Hashable, Sendable {
    /// Ends one pane's program (`block.close`).
    case closePane
    /// Types Ctrl-C into one pane (`com.superlogical.terminal.write`).
    case interrupt
    /// A pane beside the row's pane, to the right (`session.new_split`).
    case splitRight
    /// A pane below the row's pane (`session.new_split`).
    case splitDown
    /// Every other pane of the session (`block.close` each).
    case closeOtherPanes
    /// Destroys one session and every pane in it (`session.destroy`).
    case closeSession
    /// Names one session (`session.set_label`).
    case renameSession
    /// Every other session on the host (`session.destroy` each).
    case closeOtherSessions

    /// The action a row action's id names: the identifier the panel built for
    /// the action ends in it.
    init?(actionID: String) {
        guard actionID.hasPrefix(SSHTerminalRexPanelContent.identifierPrefix + ".") else { return nil }
        self.init(rawValue: String(actionID.components(separatedBy: ".").last ?? ""))
    }

    /// This action's id on the row `identifier` names: stable, scoped, and
    /// unique on the screen.
    func id(row identifier: String) -> String {
        "\(identifier).\(rawValue)"
    }

    var title: String {
        switch self {
        case .closePane: String(localized: "Close Pane")
        case .renameSession: String(localized: "Rename")
        case .interrupt: String(localized: "Interrupt")
        case .splitRight: String(localized: "New Pane to the Right")
        case .splitDown: String(localized: "New Pane Below")
        case .closeOtherPanes: String(localized: "Close Other Panes")
        case .closeSession: String(localized: "Close Session")
        case .closeOtherSessions: String(localized: "Close Other Sessions")
        }
    }

    var symbol: String {
        switch self {
        case .closePane, .closeSession, .closeOtherPanes, .closeOtherSessions: "xmark.circle"
        case .renameSession: "textformat"
        case .interrupt: "stop.circle"
        case .splitRight: "rectangle.split.2x1"
        case .splitDown: "rectangle.split.1x2"
        }
    }

    /// Red in the swipe and the menu: what the person chose ends a program.
    var isDestructive: Bool {
        switch self {
        case .closePane, .closeSession, .closeOtherPanes, .closeOtherSessions: true
        case .renameSession, .interrupt, .splitRight, .splitDown: false
        }
    }

    /// What the panel says when the action could not run. Rex's own words
    /// follow it, since a refusal says which part it refused.
    func failure(localizedDescription: String) -> String {
        switch self {
        case .closePane: String(localized: "Could not close the pane. \(localizedDescription)")
        case .interrupt: String(localized: "Could not interrupt the pane. \(localizedDescription)")
        case .splitRight, .splitDown: String(localized: "Could not open a pane. \(localizedDescription)")
        case .closeOtherPanes: String(localized: "Could not close the other panes. \(localizedDescription)")
        case .closeSession: String(localized: "Could not close the session. \(localizedDescription)")
        case .renameSession: String(localized: "Could not rename the session. \(localizedDescription)")
        case .closeOtherSessions: String(localized: "Could not close the other sessions. \(localizedDescription)")
        }
    }

    /// The actions one pane row offers: interrupt and split it, close its
    /// siblings, and close it last. The swipe keeps the two a swipe is for, and
    /// a long swipe runs Close, which asks first when a program would stop.
    static func paneActions(identifier: String) -> [SSHTerminalOverviewRowAction] {
        [
            rowAction(.interrupt, identifier: identifier),
            rowAction(.splitRight, identifier: identifier),
            rowAction(.splitDown, identifier: identifier),
            rowAction(.closeOtherPanes, identifier: identifier),
            rowAction(.closePane, identifier: identifier, inSwipe: true, runsOnFullSwipe: true),
        ]
    }

    /// The actions one other-session row offers: rename, close every other
    /// session, and close this one last, as a pane row does.
    static func sessionActions(identifier: String) -> [SSHTerminalOverviewRowAction] {
        [
            rowAction(.renameSession, identifier: identifier, inSwipe: true),
            rowAction(.closeOtherSessions, identifier: identifier),
            rowAction(.closeSession, identifier: identifier, inSwipe: true, runsOnFullSwipe: true),
        ]
    }

    private static func rowAction(
        _ action: Self, identifier: String, inSwipe: Bool = false, runsOnFullSwipe: Bool = false
    ) -> SSHTerminalOverviewRowAction {
        .init(
            id: action.id(row: identifier), title: action.title, symbol: action.symbol,
            isDestructive: action.isDestructive, inSwipe: inSwipe, runsOnFullSwipe: runsOnFullSwipe
        )
    }
}

// MARK: - Asking before something stops

/// What the panel asks before an action that ends running work, and what it
/// says: the programs that stop, named. Every one of them is a question the
/// person answers, so nothing a program was doing ends on a swipe alone.
struct SSHTerminalRexPanelClose: Equatable, Sendable {
    let title: String
    let message: String

    /// Closing a pane asks when its program is more than an idle shell: what
    /// runs in front of the shell (`command`, Rex's `process`), or the program
    /// that reports status there when Rex did not say. The name and folder are
    /// the pane's, as the row shows them.
    static func pane(name: String, command: String?, reports: Bool, folder: String?) -> Self? {
        guard let program = command ?? (reports ? name : nil) else { return nil }
        return .init(
            title: String(localized: "Close Pane \u{201C}\(name)\u{201D}?"),
            message: folder.map { String(localized: "\(program) is running in \($0). Closing the pane ends it.") }
                ?? String(localized: "\(program) is running here. Closing the pane ends it.")
        )
    }

    /// Closing a session asks when it has more than one pane: a session with no
    /// pane, or one, has nothing it would end beyond the one program its own
    /// close already covers.
    static func session(name: String, panes: Int, programs: [String]) -> Self? {
        guard panes > 1 else { return nil }
        let list = programs.isEmpty ? String(localized: "every pane's program") : programs.joined(separator: ", ")
        return .init(
            title: String(localized: "Close Session \u{201C}\(name)\u{201D}?"),
            message: String(localized: "Programs that end: \(list).")
        )
    }

    /// Closing every other pane of a session always asks: it ends more than one.
    static func otherPanes(panes: Int) -> Self? {
        guard panes > 0 else { return nil }
        return .init(
            title: String(localized: "Close Other Panes?"),
            message: panes == 1
                ? String(localized: "The other pane's program ends.")
                : String(localized: "The programs of \(panes) other panes end.")
        )
    }

    /// Closing every other session always asks, and names them.
    static func otherSessions(_ names: [String]) -> Self? {
        guard !names.isEmpty else { return nil }
        return .init(
            title: String(localized: "Close Other Sessions?"),
            message: String(localized: "Every other session is destroyed: \(names.joined(separator: ", ")).")
        )
    }
}

extension SSHTerminalRexPanelContent {
    /// The status rows of a pane from the records Rex reports for it, root
    /// first, for when the terminal's own stream has carried none.
    static func statusRows(from records: [SSHTerminalPaneRecord]) -> [SSHTerminalStatusRow] {
        records.sorted { $0.id.isEmpty && !$1.id.isEmpty }.compactMap { record in
            guard let status = SSHTerminalPaneRecord.status(state: record.state, kind: record.kind) else { return nil }
            let app = SSHTerminalDisplayText.sanitized(record.app ?? "", limit: SSHTerminalDisplayText.titleLimit)
            return SSHTerminalStatusRow(
                id: record.id.isEmpty ? "root" : record.id,
                status: status,
                title: app.isEmpty ? String(localized: "Program") : app,
                message: SSHTerminalDisplayText.sanitized(record.message ?? "", limit: SSHTerminalDisplayText.titleLimit),
                depth: record.id.isEmpty ? 0 : record.id.split(separator: "/").count
            )
        }
    }

    /// Panes that need you besides the shown one: the session's other panes
    /// from Rex's own reports, and every pane of the host's other sessions
    /// from the snapshot.
    static func needsYou(state: RexSessionState?, snapshot: RexSnapshot?, sessionID: String?) -> Int {
        let own = state?.panes.filter { $0.blockID != state?.shown && $0.status?.isBlocked == true }.count ?? 0
        let others = snapshot?.sessions.filter { $0.sessionID != sessionID }.reduce(0) { $0 + $1.needsYou } ?? 0
        return own + others
    }
}
