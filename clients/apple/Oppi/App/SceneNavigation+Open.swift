import Foundation

// The one way to show something in the window. Every sidebar row, list row,
// button, link, notification and key calls `SceneNavigation.open(_:from:)`,
// and `PanePlacement` is the one table that says where it lands: the main
// pane's route, or a pane beside for side content (a file, a folder, a web
// page, a session list, Git, a terminal, a game).

/// What an open shows.
enum NavigationDestination: Equatable {
    /// A sidebar row: All Sessions, a workspace's sessions, a utility.
    case place(NavigationPlace)
    /// A session's chat.
    case chat(WorkspaceSessionNavTarget)
    /// A screen that belongs to what it was opened from: a file, a folder, a
    /// reader, Workspace Settings, a server page, a linked entry's leaf state.
    case page(WorkspaceStackRouteElement)
    /// One of the host switcher's jobs on a server.
    case serverJob(HostSwitcherDestination, serverId: String)

    /// The screen the open puts in the stack; nil for All Sessions, which is
    /// the stack's bottom, and for the host switcher's list.
    var screen: WorkspaceStackRouteElement? {
        switch self {
        case .place(let place): place.screen
        case .chat(let chat): .session(chat)
        case .page(let page): page
        case .serverJob(let job, let serverId):
            switch job {
            case .inbox: nil
            case .view(let entry): .utility(.serverMenuView(entry))
            case .serverSettings: .serverDetails(ServerDetailsNavTarget(serverId: serverId))
            case .modelProviders: .modelProviders(ModelProvidersNavTarget(serverId: serverId))
            }
        }
    }

    /// The scoped lock that must allow the open: the workspace a list,
    /// folder or Workspace Settings belongs to, the session of a chat, a file's.
    @MainActor var lockTarget: ScopedLockTarget? {
        switch screen {
        case .workspace(let workspace)?, .workspaceConfiguration(let workspace)?:
            .workspace(serverId: workspace.serverId, workspaceId: workspace.workspace.id)
        case .session(let chat)?:
            ScopedLockService.shared.sessionTarget(
                serverId: chat.serverId,
                sessionId: chat.sessionId,
                workspaceId: chat.workspaceId
            )
        case .linkedFile(let file)?:
            WorkspaceLinkedFileViewController.lockTarget(for: file)
        case .utility(.serverPlace(let place))?:
            place.lockTarget
        case .modelProviders(let target)?:
            target.placeId.map { .workspace(serverId: target.serverId, workspaceId: $0) }
        case .fileBrowser(let folder)?:
            if case .workspace(let workspaceId, _) = folder.scope {
                .workspace(serverId: folder.serverId, workspaceId: workspaceId)
            } else {
                nil
            }
        default:
            nil
        }
    }
}

extension NavigationPlace {
    /// The place's screen in the stack: nil for All Sessions, the stack's bottom.
    var screen: WorkspaceStackRouteElement? {
        switch self {
        case .sessions(let workspace): workspace.map { .workspace($0) }
        case .utility(let utility): .utility(utility)
        }
    }

    var workspace: WorkspaceNavTarget? {
        if case .sessions(let workspace) = self { return workspace }
        return nil
    }
}

extension SceneNavigation {
    /// Shows `destination` where the table puts it, once its scoped lock
    /// allows: a locked destination asks for device authentication and opens
    /// after success; cancel leaves the window as it was. The destination's screen gates again, which covers an unlock that
    /// expires under an open screen. Anything but an outside open is the
    /// person's own navigation, so it ends an AVKit full screen's hold on the stack.
    ///
    /// `origin` is what the open acted in; nil is the main pane's own screens.
    /// `beside` names what kind of side content the destination is: a pane
    /// already showing that kind (or a launcher) takes it in place of what it
    /// showed, else a new pane opens beside the pane `origin` names, else the
    /// content falls back to its opener's pane or the main pane.
    /// `beforeMain` runs just before that main-pane open (a chat freezes its
    /// viewport before a file covers it), and `opensInMainPane` is false for a
    /// caller that shows its own fallback and only reads where it landed.
    @discardableResult
    func open(
        _ destination: NavigationDestination,
        from origin: OpenOrigin? = nil,
        beside kind: PaneContentKind? = nil,
        opensInMainPane: Bool = true,
        beforeMain: @escaping () -> Void = {}
    ) -> PanePlacement {
        let origin = origin ?? .row(panes.mainLeafID)
        var destination = destination
        if case .chat(let chat) = destination, let workspace = origin.workspace {
            destination = .chat(chat.withWorkspaceIdIfMissing(workspace.workspace.id))
        }
        if let lock = destination.lockTarget, !ScopedLockService.shared.gate(lock, onUnlock: { [weak self, destination, origin, kind, opensInMainPane, beforeMain] in
            self?.open(destination, from: origin, beside: kind, opensInMainPane: opensInMainPane, beforeMain: beforeMain)
        }) {
            return .stay
        }
        if origin != .external { mediaOverlayYieldsToUserNavigation() }
        // One session shows in one leaf (D7): an open for a chat a leaf already
        // shows — a row, a link, a notification — focuses that leaf, over the
        // pages opened from it, and pushes no second copy.
        if case .chat(let chat) = destination, focusShownChat(chat.sessionId, serverId: chat.serverId) {
            return .stay
        }
        if let kind, let route = destination.screen,
           let beside = paneArea?.sidePlacement(of: kind, showing: route, from: origin),
           let pane = paneArea, pane.showBeside(route, kind: kind, beside) {
            return beside
        }
        let placement = fallback(of: destination, from: origin)
        // One chat per server (Stage 4a): a server's one connection, claim and
        // stream show one chat, so a chat for a server that already shows one
        // takes that leaf, in place of the chat there — whichever origin the
        // open came from (a row, a link, a notification, QuickSession, the
        // context inspector, a key). A chat already in the destination's own
        // leaf follows the placement, which is how a chat takes the place of
        // the one above it there.
        if case .chat(let chat) = destination,
           let leaf = panes.otherChatLeaf(
               ofServer: chat.serverId, not: chat.sessionId, excluding: Self.leaf(of: placement)
           ) {
            guard opensInMainPane else { return .reuse(leaf) }
            if leaf == panes.mainLeafID { beforeMain() }
            return showChat(chat, inServerLeaf: leaf)
        }
        // A caller that shows its own fallback (Safari's sheet for a web link)
        // reads the placement instead of opening anything.
        guard opensInMainPane else { return placement }
        if Self.leaf(of: placement) == panes.mainLeafID { beforeMain() }
        apply(placement, destination)
        return placement
    }

    /// The leaf a placement shows its screen in; nil for a new pane or a stay.
    private static func leaf(of placement: PanePlacement) -> PaneID? {
        switch placement {
        case .root(let pane, _), .onPlace(let pane, _), .push(let pane),
             .replacingServerPages(let pane), .reuse(let pane):
            return pane
        case .split, .stay:
            return nil
        }
    }

    /// Where the open lands when no pane beside takes it: over the pane that
    /// opened it (a screen's own row), else where the main pane's rule puts it.
    /// A chat is the exception among screens: a row of a side pane's list
    /// opens its chat in that pane (Stage 4a), which is where that server's
    /// stream lives. One chat per server is `open(_:from:)`'s rule above, which
    /// has already sent a chat for a server that shows one to that leaf.
    private func fallback(of destination: NavigationDestination, from origin: OpenOrigin) -> PanePlacement {
        let main = panes.mainLeafID
        if case .row(let pane, _) = origin, pane != main, let route = panes.stack(of: pane) {
            switch destination {
            case .page(let page) where !page.isChat:
                return .push(pane)
            case .chat:
                return route.placement(
                    of: destination, from: origin, in: pane, split: isSplit, mainLeaf: pane == main
                )
            default:
                break
            }
        }
        guard let route = panes.stack(of: main) else { return .push(main) }
        return route.placement(of: destination, from: origin, in: main, split: isSplit, mainLeaf: true)
    }

    /// `isSplit` reads the window's shell.
    private var isSplit: Bool { workspaceNavigationPresentation == .split }

    /// Shows a main-pane placement. A pane beside is the host's arm, already
    /// taken before this (`PaneHostController.showBeside`).
    private func apply(_ placement: PanePlacement, _ destination: NavigationDestination) {
        switch placement {
        case .root(let pane, let place):
            setRoute(PaneStack(place: place), in: pane)
        case .onPlace(let pane, let place):
            setRoute(PaneStack(place: place, stack: [destination.screen].compactMap { $0 }), in: pane)
        case .push(let pane):
            guard let screen = destination.screen else { return }
            var route = panes.stack(of: pane) ?? PaneStack()
            route.stack.append(screen)
            setRoute(route, in: pane)
        case .replacingServerPages(let pane):
            var route = panes.stack(of: pane) ?? PaneStack()
            while Self.hostSwitcherDestination(from: route.stack.last) != nil { route.stack.removeLast() }
            // A server page at the root (Usage, kept from the split shell) goes too.
            if route.stack.isEmpty, Self.hostSwitcherDestination(from: route.place?.screen) != nil {
                route.place = NavigationPlace.allSessions
            }
            // All Sessions is the stack's bottom, so its job adds no screen.
            route.stack += [destination.screen].compactMap { $0 }
            setRoute(route, in: pane)
        case .reuse, .split, .stay:
            break
        }
    }
}
