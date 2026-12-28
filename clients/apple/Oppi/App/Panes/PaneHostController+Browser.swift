import UIKit

// Browser leaves (build plan Stage 9): a web page opened in-app on a wide
// window opens in a pane beside the pane it came from (§1.6 rule 1 and 2),
// and a browser leaf's own navigation is written into the leaf's route without
// rebuilding the leaf.
extension PaneHostController {
    /// The window's pane host in front of `window`'s focus, when that focus
    /// is in a pane (not in a sheet over the window).
    static func focused(in window: UIWindow) -> PaneHostController? {
        guard let screen = Router.focusedScreen(in: window) else { return nil }
        return containing(screen)
    }

    /// Opens `url` in a pane beside the focused one, where a web page goes
    /// (`PanePlacement.sideContent`): a web page pane already open loads it in
    /// place. Says which pane took it, by what that pane was before the tap.
    /// Nil when it belongs in Safari's sheet: on a compact window, or with no
    /// room for a pane. The page goes under the lock of the page its link is on.
    @discardableResult
    func openBrowser(_ url: URL) -> WebLinkBranch? {
        let serverId = panes.context(of: focusedCell).serverId
        guard let root = AppRootEnvironment.near(self) else { return nil }
        var entry = PaneStackEntry(serverId: serverId, route: .browser(url))
        if let focusedScreen { entry = entry.opened(from: focusedScreen) }
        let destination = NavigationDestination.page(.entry(entry))
        let before = panes.cellLayout
        let framesBefore = cellPresentation?.frames ?? [:]
        let placement = root.navigation.open(destination, from: .row(focusedCell), beside: .webPage, opensInMainPane: false)
        guard placement.showsBeside else { return nil }
        // The open focuses the pane that shows the page.
        let page = focusedCell
        guard before.leaf(page) != nil else { return .newPane }
        if before.collapsed[page] != nil { return .reuseFolded }
        return framesBefore[page] == nil ? .reuseHidden : .reuse
    }

    /// The panes as a web link finds them, for its log line: what the
    /// focused pane shows, and how many panes are on screen, folded to a
    /// strip, or hidden (in Hidden Panes or behind a zoom).
    var webLinkLogFields: [String: String] {
        let cells = panes.cellLayout
        let frames = cellPresentation?.frames ?? [:]
        let folded = cells.leaves.count { cells.collapsed[$0.id] != nil && frames[$0.id] != nil }
        let visible = cells.leaves.count { cells.collapsed[$0.id] == nil && frames[$0.id] != nil }
        let focusedKind: String
        if focusedCell == panes.mainLeafID {
            focusedKind = "main"
        } else {
            switch cells.leaf(focusedCell).map(shown) {
            case .kind(let kind)?: focusedKind = "\(kind)"
            case .launcher?: focusedKind = "launcher"
            case .other?, nil: focusedKind = "other"
            }
        }
        return [
            "focusedPane": focusedKind,
            "visiblePanes": "\(visible)",
            "foldedPanes": "\(folded)",
            "hiddenPanes": "\(cells.leaves.count - visible - folded)",
            "canSplit": "\(canSplit)",
        ]
    }

    /// Whether the focused pane is open on screen: neither hidden nor
    /// folded to its strip.
    var focusedCellIsShown: Bool {
        cellFrame(focusedCell) != nil && panes.cellLayout.collapsed[focusedCell] == nil
    }
}

extension PaneStackEntry {
    /// The same, opened from `screen`: a web page goes under its lock.
    @MainActor
    func opened(from screen: UIViewController) -> Self {
        guard case .browser = route else { return self }
        var entry = self
        entry.openedIn = PaneLinkSource.pages(around: screen)
        return entry
    }
}

extension PaneLinkSource {
    private init(_ target: ScopedLockTarget) {
        self.init(serverId: target.serverId, workspaceId: target.workspaceId, sessionId: target.sessionId)
    }

    /// The pages a link on `screen` is opened from: those `screen` is in, and the chat it was opened over.
    @MainActor
    static func pages(around screen: UIViewController) -> [Self] {
        let screen = (screen as? ChatRouteViewController)?.chat ?? screen
        let locks = Router.pages(around: screen).map(\.lock) + [ChatBelow(openerOf: screen)?.lock].compactMap(\.self)
        return locks.flatMap { [$0] + $0.others }.map(Self.init).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    @MainActor
    func lockTarget(_ locks: ScopedLockService = .shared) -> ScopedLockTarget {
        if let sessionId {
            return locks.sessionTarget(
                serverId: serverId, sessionId: sessionId,
                workspaceId: locks.sessionLookup(serverId, sessionId)?.workspaceId ?? workspaceId
            )
        }
        return workspaceId.map { .workspace(serverId: serverId, workspaceId: $0) } ?? .server(serverId)
    }
}
