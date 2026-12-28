import UIKit

// Open Here, Open in New Pane (to the right or below) and Open in Pane ▸ on
// every file, folder and web link and file row (build plan §1.6 rule 4).
// Each surface keeps its own open (a tap, its menu's Open) as Open Here and
// says what the item is (`PaneOpenContent`);
// `PaneOpenMenu` builds the items, their accessibility actions and the opens
// from the pane the item sits in. A compact window, or a screen outside the
// panes (a sheet), offers none of them: the window has one pane there
// (§1.5).

/// Where an item menu opens its item.
enum PaneOpenPlacement: Hashable {
    /// The surface's own open, as a tap does.
    case here
    /// A new pane at this edge of the item's pane: `.right` or `.bottom`.
    case newPane(PaneEdge)
    /// Another pane of the window, in place of what it shows.
    case pane(PaneID)
}

/// What an item opens as in a pane: the route its leaf shows, and the server
/// holding a screen whose route cannot name it, for its scoped lock.
struct PaneOpenContent {
    let route: WorkspaceStackRouteElement
    /// The server a terminal its opener made, or a utility place, belongs to.
    private let screenServerId: String?

    init(entry: PaneStackEntry) {
        route = .entry(entry)
        screenServerId = nil
    }

    /// The same, opened from `screen`: a web page goes under its lock.
    @MainActor
    func opened(from screen: UIViewController) -> Self {
        guard case .entry(let entry) = route, case .browser = entry.route else { return self }
        return Self(entry: entry.opened(from: screen))
    }

    /// A session row's chat: its pane shows the chat itself, not a leaf state
    /// that would wait for the session's store to resolve it.
    init(session: WorkspaceSessionNavTarget) {
        route = .session(session)
        screenServerId = nil
    }

    init(file target: WorkspaceLinkedFileNavTarget) {
        route = .linkedFile(target)
        screenServerId = nil
    }

    init(folder target: FileBrowserNavTarget) {
        route = .fileBrowser(target)
        screenServerId = nil
    }

    /// A place a sidebar row opens: a workspace's list and All Sessions as the
    /// list entry a leaf restores from, as the launcher's Sessions choice opens
    /// them. A utility (Agents, a terminal's host list, Settings) has no link —
    /// `PaneEntries.entry(for:)` names which screens a saved pane can hold — so
    /// its pane is a surface of its own, like the launcher, and a relaunch's
    /// restore drops it.
    init(place: NavigationPlace, serverId: String) {
        switch place {
        case .sessions(let workspace):
            route = .entry(PaneStackEntry(
                serverId: workspace?.serverId ?? serverId,
                route: .sessions(workspace: workspace?.workspace.id)
            ))
        case .utility(let utility):
            route = .utility(utility)
        }
        screenServerId = serverId
    }

    /// A terminal its opener made (a folder terminal, Rex).
    init(terminal: TerminalNavTarget, serverId: String) {
        route = .terminal(terminal)
        screenServerId = serverId
    }

    /// What the item shows as in the main pane: a workspace's sessions, or a
    /// project's page, is that place, a file, folder or terminal its page,
    /// anything else the entry's leaf state, which turns into the content when
    /// it can.
    @MainActor
    func mainPaneDestination(coordinator: ConnectionCoordinator) -> NavigationDestination {
        if case .session(let chat) = route { return .chat(chat) }
        guard case .entry(let entry) = route else { return .page(route) }
        return switch PaneEntries.element(for: entry, coordinator: coordinator) {
        case .workspace(let target)?: .place(.sessions(target))
        case .utility(.serverPlace(let target))?: .place(.utility(.serverPlace(target)))
        case .linkedFile(let target)?: .page(.linkedFile(target))
        case .fileBrowser(let target)?: .page(.fileBrowser(target))
        default: .page(.entry(entry))
        }
    }

    /// The scoped lock that holds the item.
    @MainActor
    var lockTarget: ScopedLockTarget {
        switch route {
        case .session(let chat):
            ScopedLockService.shared.sessionTarget(
                serverId: chat.serverId, sessionId: chat.sessionId, workspaceId: chat.workspaceId
            )
        case .linkedFile(let target):
            WorkspaceLinkedFileViewController.lockTarget(for: target)
        case .fileBrowser(let target):
            if case .workspace(let workspaceId, _) = target.scope {
                .workspace(serverId: target.serverId, workspaceId: workspaceId)
            } else {
                .server(target.serverId)
            }
        case .entry(let entry):
            PaneEntries.lockTarget(entry)
        case .utility(.serverPlace(let place)):
            place.lockTarget
        default:
            .server(screenServerId ?? "")
        }
    }
}

/// What an item menu offers from one pane: whether Open in New Pane can make
/// a pane to the right or below, and whether that pane opens full by the fit
/// rule (build plan §1.3), and the panes Open in Pane ▸ lists. Nil on a
/// compact window.
struct PaneOpenChoices: Equatable {
    struct Target: Equatable {
        let id: PaneID
        let title: String
    }

    enum NewPane: Equatable {
        /// It sits beside the item's pane.
        case beside
        /// Beside the item's pane both would be under their minimums: it
        /// fills the window, and the pane under it comes back with Restore.
        case full
    }

    /// A new pane to the item's pane's right; nil when the window already
    /// holds its most panes.
    var right: NewPane?
    /// A new pane below the item's pane; nil as `right` is.
    var below: NewPane?
    /// The other panes that take a file, in tree order: a split leaf shows
    /// it in place of its screen, the routed leaf pushes it.
    var targets: [Target]

    /// Whether a pane showing `route` takes a file in place of what it shows.
    /// A web page, a live stream, a server's thing, a terminal, Rex or a game is a
    /// surface of its own, not somewhere a file goes.
    static func takesFile(_ route: WorkspaceStackRouteElement?) -> Bool {
        switch route {
        case .terminal?: false
        case .entry(let entry)?:
            switch entry.route {
            case .browser, .stream, .thing: false
            case .local(let token):
                switch PaneLocalScreen(token) {
                case .terminal?, .rex?, .browser?: false
                case .launcher?, nil: true
                }
            default: true
            }
        default: true
        }
    }

    /// - Parameters:
    ///   - cells: the window's cells (`ScenePanes.cellLayout`).
    ///   - source: the cell the item sits in.
    ///   - takesFile: whether a cell takes a file in place of what it shows.
    ///   - presentation: where a tree of cells sits in the window now.
    static func resolve(
        isWide: Bool,
        canAddPane: Bool,
        cells: PaneLayout,
        source: PaneID,
        title: (PaneID) -> String,
        takesFile: (PaneID) -> Bool,
        presentation: (PaneLayout) -> PanePresentation
    ) -> Self? {
        guard isWide, cells.leaf(source) != nil else { return nil }
        let targets = cells.leaves.filter { $0.id != source && takesFile($0.id) }.map { Target(id: $0.id, title: title($0.id)) }
        guard canAddPane else { return Self(right: nil, below: nil, targets: targets) }
        func newPane(_ edge: PaneEdge) -> NewPane {
            fits(edge, of: source, in: cells, presentation: presentation) ? .beside : .full
        }
        return Self(right: newPane(.right), below: newPane(.bottom), targets: targets)
    }

    /// Whether `route` opened at `edge` of `source` (`.right` or `.bottom`),
    /// focused as Open in New Pane leaves it, keeps every pane shown now on
    /// screen.
    static func fits(
        _ edge: PaneEdge,
        of source: PaneID,
        in cells: PaneLayout,
        showing route: PaneRoute = .file(.host, path: "", line: nil),
        presentation: (PaneLayout) -> PanePresentation
    ) -> Bool {
        guard let probeID = (1...PaneLayout.maximumLeaves + 1).lazy.compactMap({ PaneID("open-\($0)") })
            .first(where: { cells.leaf($0) == nil }) else { return false }
        let probe = PaneLeaf(
            id: probeID, name: nil,
            stack: [PaneStackEntry(serverId: "", route: route)],
            attachedTo: nil, origin: .split
        )
        guard let opened = try? cells.split(source, axis: edge.axis, inserting: probe).focusing(probeID) else { return false }
        let before = presentation(cells)
        let after = presentation(opened)
        let shownBefore = Set(before.frames.keys)
        return after.frames[probeID] != nil && shownBefore.allSatisfy { after.frames[$0] != nil }
    }
}

/// The item menu's pane items and their accessibility actions, from the pane
/// a view sits in, and the opens they run.
@MainActor
enum PaneOpenMenu {
    /// Open Here, Open in New Pane and Open in Pane ▸ for an item in `view`.
    /// Empty on a compact window and outside the panes. `includesOpenHere`
    /// is false where the surface's own menu already has its Open, or where
    /// the item is already shown here (a reader's own file).
    /// `offersOtherPanes` is false for a web page, which no pane but a new
    /// one takes.
    static func items(
        near view: UIView,
        includesOpenHere: Bool = true,
        offersOtherPanes: Bool = true,
        open: @escaping @MainActor (PaneOpenPlacement) -> Void
    ) -> [PaneMenuItem] {
        guard let (host, cell) = locate(view) else { return [] }
        return items(in: host, from: cell, includesOpenHere: includesOpenHere, offersOtherPanes: offersOtherPanes, open: open)
    }

    /// The same items for an item that is not in a pane of its own (a sidebar
    /// row): `source` is the pane its opens act in.
    static func items(
        in host: PaneHostController,
        from source: PaneID,
        includesOpenHere: Bool = true,
        offersOtherPanes: Bool = true,
        open: @escaping @MainActor (PaneOpenPlacement) -> Void
    ) -> [PaneMenuItem] {
        guard let choices = host.openChoices(from: source) else { return [] }
        var items: [PaneMenuItem] = []
        if includesOpenHere {
            items.append(PaneMenuItem(
                title: String(localized: "Open Here"), symbol: "arrow.up.forward.square",
                actionName: String(localized: "Open Here"), identifier: "pane.open.here",
                run: { open(.here) }
            ))
        }
        if choices.right != nil {
            items.append(PaneMenuItem(
                title: String(localized: "Open in New Pane to the Right"), symbol: "rectangle.split.2x1",
                actionName: String(localized: "Open in New Pane to the Right"), identifier: "pane.open.newPane.right",
                run: { open(.newPane(.right)) }
            ))
        }
        if choices.below != nil {
            items.append(PaneMenuItem(
                title: String(localized: "Open in New Pane Below"), symbol: "rectangle.split.1x2",
                actionName: String(localized: "Open in New Pane Below"), identifier: "pane.open.newPane.below",
                run: { open(.newPane(.bottom)) }
            ))
        }
        if offersOtherPanes, !choices.targets.isEmpty {
            items.append(PaneMenuItem(
                title: String(localized: "Open in Pane"), symbol: "rectangle.on.rectangle",
                actionName: String(localized: "Open in Pane"), identifier: "pane.open.inPane",
                children: choices.targets.map { target in
                    PaneMenuItem(
                        title: target.title, symbol: "rectangle",
                        actionName: String(localized: "Open in \(target.title)"),
                        identifier: "pane.open.inPane.\(target.id.raw)",
                        run: { open(.pane(target.id)) }
                    )
                }
            ))
        }
        return items
    }

    /// The items as one inline section of a menu; nil when there are none.
    static func section(
        near view: UIView,
        includesOpenHere: Bool = true,
        offersOtherPanes: Bool = true,
        open: @escaping @MainActor (PaneOpenPlacement) -> Void
    ) -> UIMenu? {
        let items = items(near: view, includesOpenHere: includesOpenHere, offersOtherPanes: offersOtherPanes, open: open)
        return items.isEmpty ? nil : UIMenu(options: .displayInline, children: items.map(\.element))
    }

    /// The same items as accessibility actions, a submenu's panes one each.
    static func accessibilityActions(
        near view: UIView,
        includesOpenHere: Bool = true,
        offersOtherPanes: Bool = true,
        open: @escaping @MainActor (PaneOpenPlacement) -> Void
    ) -> [UIAccessibilityCustomAction] {
        accessibilityActions(of: items(near: view, includesOpenHere: includesOpenHere, offersOtherPanes: offersOtherPanes, open: open))
    }

    /// `items` as accessibility actions: the same `run` a touch runs.
    static func accessibilityActions(of items: [PaneMenuItem]) -> [UIAccessibilityCustomAction] {
        items.flatMap(\.leaves).map { item in
            let run = item.run
            return UIAccessibilityCustomAction(name: item.actionName) { _ in
                run()
                return true
            }
        }
    }

    /// The items on a plain view (a pill, a row button) whose tap is its
    /// Open Here: a long press shows them, and VoiceOver reads them as
    /// actions when it reaches the view, so both follow the window's width.
    static func attach(to view: UIView, open: @escaping @MainActor (PaneOpenPlacement) -> Void) {
        PaneOpenContextMenu.install(on: view, open: open)
        view.accessibilityCustomActionsBlock = { [weak view] in
            MainActor.assumeIsolated {
                view.map { accessibilityActions(near: $0, includesOpenHere: false, open: open) } ?? []
            }
        }
    }

    /// `attach(to:open:)` for an item whose content is known: `here` is its
    /// own open, and the pane items open `content`.
    static func attach(
        to view: UIView,
        here: @escaping @MainActor () -> Void,
        content: @escaping @MainActor () -> PaneOpenContent?
    ) {
        attach(to: view) { [weak view] placement in
            guard placement != .here else { return here() }
            guard let view else { return }
            place(placement, from: view) { content() }
        }
    }

    /// Places what `content` resolves to at `placement`, from the pane `view`
    /// sits in, once its scoped lock allows. `.here` is the surface's own.
    static func place(
        _ placement: PaneOpenPlacement,
        from view: UIView,
        content: @escaping @MainActor () async -> PaneOpenContent?
    ) {
        guard placement != .here else { return }
        Task { @MainActor [weak view] in
            await place(opener: view.flatMap { AppRootEnvironment.near($0) }?.opener, content: content) { content in
                guard let view, let (host, cell) = locate(view), let screen = view.nearestViewController else { return }
                host.place(content.opened(from: screen), at: placement, from: cell)
            }
        }
    }

    /// Places what `content` resolves to at `placement` in the pane `source` of
    /// `host`, once its scoped lock allows, for an item outside the panes (a
    /// sidebar row). `.here` is the surface's own open.
    static func place(
        _ placement: PaneOpenPlacement,
        in host: PaneHostController,
        from source: PaneID,
        content: @escaping @MainActor () async -> PaneOpenContent?
    ) {
        guard placement != .here else { return }
        Task { @MainActor in
            await place(opener: AppRootEnvironment.near(host)?.opener, content: content) { content in
                host.place(content, at: placement, from: source)
            }
        }
    }

    /// The steps both placements share: resolve the content, ask its lock, then
    /// place it. A content that cannot resolve says so instead.
    private static func place(
        opener: AppOpener?,
        content: @escaping @MainActor () async -> PaneOpenContent?,
        open: @escaping @MainActor (PaneOpenContent) -> Void
    ) async {
        guard let content = await content() else {
            opener?.toast(String(localized: "Oppi can\u{2019}t open this in a pane"))
            return
        }
        guard await ScopedLockService.shared.authorize(content.lockTarget) else { return }
        open(content)
    }

    /// The pane host `view` sits in and the cell that holds it.
    private static func locate(_ view: UIView) -> (PaneHostController, PaneID)? {
        guard let controller = view.nearestViewController,
              let host = controller as? PaneHostController ?? PaneHostController.containing(controller),
              let cell = host.cell(holding: controller) else { return nil }
        return (host, cell)
    }
}

/// A long press on a plain view (a pill, a row button) that shows the pane
/// items, and nothing where there are none.
@MainActor
final class PaneOpenContextMenu: NSObject, UIContextMenuInteractionDelegate {
    private let menuTitle: @MainActor () -> String
    private let menuItems: @MainActor () -> [PaneMenuItem]

    init(title: @escaping @MainActor () -> String, items: @escaping @MainActor () -> [PaneMenuItem]) {
        menuTitle = title
        menuItems = items
    }

    /// Adds the menu to `view`, built by `items` at the press; the view keeps
    /// it through its interaction. `title` names what the menu is about where it covers its view.
    static func install(
        on view: UIView, title: @escaping @MainActor () -> String = { "" }, items: @escaping @MainActor () -> [PaneMenuItem]
    ) {
        view.addInteraction(Interaction(menu: PaneOpenContextMenu(title: title, items: items)))
    }

    /// Adds the pane items `open` runs to the item in `view`.
    static func install(on view: UIView, open: @escaping @MainActor (PaneOpenPlacement) -> Void) {
        install(on: view) { [weak view] in
            view.map { PaneOpenMenu.items(near: $0, open: open) } ?? []
        }
    }

    /// An interaction that keeps its delegate, which UIKit holds weakly.
    private final class Interaction: UIContextMenuInteraction {
        private let menu: PaneOpenContextMenu

        init(menu: PaneOpenContextMenu) {
            self.menu = menu
            super.init(delegate: menu)
        }
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        let items = menuItems()
        guard !items.isEmpty else { return nil }
        let title = menuTitle()
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(title: title, children: items.map(\.element))
        }
    }
}

extension PaneHostController {
    /// What an item menu in cell `id` offers now: nothing on a compact window.
    func openChoices(from id: PaneID) -> PaneOpenChoices? {
        PaneOpenChoices.resolve(
            isWide: AdaptiveWidth.isWide(traitCollection),
            canAddPane: panes.tree.leaves.count < PaneLayout.maximumLeaves,
            cells: panes.cellLayout,
            source: id,
            title: { [weak self] in self?.cellTitle($0) ?? "" },
            takesFile: { [weak self] in PaneOpenChoices.takesFile(self?.panes.stack(of: $0)?.top) },
            presentation: { [weak self] in
                self?.presentation(of: $0) ?? PanePresentation(frames: [:], overflow: [], zoomedForKeyboard: nil)
            }
        )
    }

    /// Places `content` from cell `source` where `placement` says, if the
    /// window still offers it there. A new pane takes focus and, when it
    /// cannot sit beside its pane, fills the window.
    /// A chat first follows the window's chat rules: the leaf that already
    /// shows its session takes the open (D7), and a chat of a server that
    /// already shows one takes that leaf, in place of the chat there (Stage
    /// 4a).
    func place(_ content: PaneOpenContent, at placement: PaneOpenPlacement, from source: PaneID) {
        guard let root = AppRootEnvironment.near(self) else { return }
        if case .session(let chat) = content.route, placement != .here {
            let navigation = root.navigation
            guard !navigation.focusShownChat(chat.sessionId, serverId: chat.serverId) else { return }
            // The leaf the chat lands in: the pane it replaces (which holds one
            // chat at a time), or none for a new pane, which counts every leaf.
            let destination: PaneID? = if case .pane(let id) = placement { id } else { nil }
            if let leaf = panes.otherChatLeaf(ofServer: chat.serverId, not: chat.sessionId, excluding: destination) {
                // One chat per server: the new chat takes the leaf that shows
                // that server's chat, in place of the chat there.
                navigation.showChat(chat, inServerLeaf: leaf)
                return
            }
        }
        guard let choices = openChoices(from: source) else { return }
        switch placement {
        case .here:
            return
        case .newPane(let edge):
            guard let newPane = edge == .bottom ? choices.below : choices.right,
                  panes.newPane(content.route, at: edge, ofCell: source, full: newPane == .full) != nil else { return }
            syncSplitLeaves()
        case .pane(let id):
            guard choices.targets.contains(where: { $0.id == id }) else { return }
            if id == panes.mainLeafID {
                // The main leaf is the shell's stack: the item opens there.
                root.navigation.open(content.mainPaneDestination(coordinator: root.coordinator))
                focus(cell: id)
                return
            }
            panes.replace(content.route, inCell: id)
            syncSplitLeaves()
        }
        relayoutCells()
        updateVisibility()
        announceLayoutChange()
    }
}
