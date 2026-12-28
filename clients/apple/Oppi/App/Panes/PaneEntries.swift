import Foundation

/// The app's side of `PaneRoute`: which shell screens have a link, which
/// screen a linked entry opens as, and what the app knows of an entry's
/// server and content now, for `PaneLeafState.resolve`.
@MainActor
enum PaneEntries {
    // MARK: Shell routes to entries

    /// A leaf's stack as it is saved: the place's session list first (All
    /// Sessions when the place names no workspace), then each screen, with
    /// `.local` for a screen that has no link. A side leaf (no place) saves its
    /// screens alone.
    static func entries(of stack: PaneStack, rootServerId: String) -> [PaneStackEntry] {
        let local = PaneStackEntry(serverId: rootServerId, route: .local(PaneLocalToken(raw: "screen")))
        let above = stack.stack.map { entry(for: $0) ?? local }
        switch stack.place {
        case nil: return above
        case .sessions(let ws):
            return [PaneStackEntry(serverId: ws?.serverId ?? rootServerId, route: .sessions(workspace: ws?.workspace.id))] + above
        case .utility:
            return [PaneStackEntry(serverId: rootServerId, route: .sessions(workspace: nil)), local] + above
        }
    }

    /// The entry a screen shows; nil for a screen with no link (settings,
    /// readers, a worktree's file browser, which links do not name yet), and
    /// for a file whose lock or path comes from where it was
    /// opened: a host file, or a file opened from a chat other than its own
    /// session's copy. A link cannot carry that origin yet, and restoring
    /// without it would show the file under a weaker lock.
    static func entry(for element: WorkspaceStackRouteElement) -> PaneStackEntry? {
        switch element {
        case .workspace(let target):
            return PaneStackEntry(serverId: target.serverId, route: .sessions(workspace: target.workspace.id))
        case .session(let target):
            return PaneStackEntry(serverId: target.serverId, route: .session(target.sessionId))
        case .utility(.serverPlace(let place)):
            return PaneStackEntry(serverId: place.serverId, route: .sessions(workspace: place.placeId))
        case .fileBrowser(let target):
            switch target.scope {
            case .workspace(let workspaceId, nil):
                // The browser names a folder `a/b/`; a link names it without the
                // slash, so the two forms are inverses and a saved tree keeps its
                // bytes (see `element(for:)`).
                let path = target.path.count > 1 && target.path.hasSuffix("/") ? String(target.path.dropLast()) : target.path
                return PaneStackEntry(
                    serverId: target.serverId,
                    route: .files(workspace: workspaceId, path: path.isEmpty ? nil : path)
                )
            case .hostHome:
                let path = FileBrowserHostHomePath.rawPath(relativePath: target.path)
                return PaneStackEntry(serverId: target.serverId, route: .hostFiles(path: path == "~" ? nil : path))
            case .workspace, .session:
                return nil
            }
        case .linkedFile(let target):
            let line = target.lineAnchor?.range.lowerBound
            switch target.kind {
            case .workspaceFile(let path, _):
                guard target.sourceSessionId == nil else { return nil }
                return PaneStackEntry(
                    serverId: target.serverId,
                    route: .file(.workspace(id: target.workspaceId, worktree: target.worktreeId), path: path, line: line)
                )
            case .sessionFile(let path, _, let sessionId):
                guard target.sourceSessionId == nil || target.sourceSessionId == sessionId else { return nil }
                return PaneStackEntry(serverId: target.serverId, route: .file(.session(sessionId), path: path, line: line))
            case .hostFile:
                return nil
            }
        case .entry(let entry):
            return entry
        case .allSessions, .chatReader, .workspaceConfiguration, .utility, .serverDetails, .modelProviders,
             .serverResourceDetail, .terminal:
            return nil
        }
    }

    // MARK: Entries to shell routes

    /// The connection an entry reads: its own server's, never the window's.
    static func connection(_ serverId: String, _ coordinator: ConnectionCoordinator) -> ServerConnection? {
        coordinator.connection(for: serverId)
    }

    /// The pins of `serverId` and the client that changes them; nil until that
    /// server is connected, or when it keeps no pins (the launcher's Pinned group).
    static func pins(_ serverId: String, coordinator: ConnectionCoordinator) -> (store: PinStore, api: APIClient)? {
        guard let connection = connection(serverId, coordinator), connection.pinsAvailable,
              let api = connection.apiClient else { return nil }
        return (connection.pins, api)
    }

    /// The same for a Pin or Unpin of `route`: nil too where that server doesn't pin its kind.
    static func pins(
        for route: PaneRoute, on serverId: String, coordinator: ConnectionCoordinator
    ) -> (store: PinStore, api: APIClient)? {
        guard connection(serverId, coordinator)?.takesPin(route) == true else { return nil }
        return pins(serverId, coordinator: coordinator)
    }

    /// Reads `serverId`'s workspace catalog again for workspace `id`, which it
    /// did not hold (`ServerConnection.refreshCatalog(forUnknownWorkspace:)`);
    /// nil when no read starts.
    @discardableResult
    static func refreshCatalog(
        forUnknownWorkspace id: String, serverId: String, coordinator: ConnectionCoordinator
    ) -> Task<Void, Never>? {
        connection(serverId, coordinator)?.refreshCatalog(forUnknownWorkspace: id)
    }

    /// Workspace `id` on `serverId`, and the host that server is reached at
    /// (a terminal leaf's SSH host).
    static func workspace(
        _ id: String, serverId: String, coordinator: ConnectionCoordinator
    ) -> (workspace: Workspace, host: String)? {
        guard let connection = connection(serverId, coordinator),
              let workspace = connection.workspaceStore.workspaces.first(where: { $0.id == id }) else { return nil }
        return (workspace, connection.credentials?.host ?? coordinator.serverStore.server(for: serverId)?.host ?? "")
    }

    /// The screen `entry` opens as when its content is known; nil while it
    /// is not (or for a route the primary leaf has no screen for yet).
    static func element(for entry: PaneStackEntry, coordinator: ConnectionCoordinator) -> WorkspaceStackRouteElement? {
        guard let connection = connection(entry.serverId, coordinator) else { return nil }
        let serverId = entry.serverId
        func workspace(_ id: String) -> Workspace? {
            connection.workspaceStore.workspaces.first { $0.id == id }
        }
        func anchor(_ line: Int?) -> SourceLineAnchor? {
            line.flatMap { SourceLineAnchor(startLine: $0, endLine: $0) }
        }
        switch entry.route {
        case .sessions(let workspaceId?) where connection.hasPlaces:
            // A place has a page of its own, which says itself when there is none.
            return .utility(.serverPlace(ServerPlaceNavTarget(serverId: serverId, placeId: workspaceId)))
        case .sessions(let workspaceId?):
            return workspace(workspaceId).map { .workspace(WorkspaceNavTarget(serverId: serverId, workspace: $0)) }
        case .session(let id):
            guard let session = connection.sessionStore.session(id: id) else { return nil }
            return .session(WorkspaceSessionNavTarget(serverId: serverId, sessionId: id, workspaceId: session.workspaceId))
        case .file(.workspace(let workspaceId, let worktree), let path, let line):
            guard workspace(workspaceId) != nil else { return nil }
            return .linkedFile(.workspaceFile(
                serverId: serverId, workspaceId: workspaceId, worktreeId: worktree, path: path, lineAnchor: anchor(line)
            ))
        case .file(.session(let sessionId), let path, let line):
            guard let workspaceId = connection.sessionStore.session(id: sessionId)?.workspaceId else { return nil }
            return .linkedFile(.sessionFile(
                serverId: serverId, workspaceId: workspaceId, sessionId: sessionId, path: path,
                lineAnchor: anchor(line), sourceSessionId: sessionId
            ))
        case .file(.host, let path, let line):
            // A host file has no workspace; the linked file reads it on its server.
            return .linkedFile(.hostFile(serverId: serverId, workspaceId: "", path: path, lineAnchor: anchor(line)))
        case .files(let workspaceId, let path):
            guard workspace(workspaceId) != nil else { return nil }
            // The browser names a folder `a/b/` (it joins child names onto it); a link may omit the slash.
            let folder = path.map { $0.isEmpty || $0.hasSuffix("/") ? $0 : $0 + "/" } ?? ""
            return .fileBrowser(FileBrowserNavTarget(
                serverId: serverId,
                scope: .workspace(workspaceId: workspaceId, worktreeId: nil),
                path: folder
            ))
        case .hostFiles(let path):
            return .fileBrowser(FileBrowserNavTarget(
                serverId: serverId, scope: .hostHome,
                path: FileBrowserHostHomePath.directoryPath(rawPath: path ?? "~")
            ))
        case .sessions(nil), .thread, .git, .commit, .panel, .read, .browser, .stream, .thing, .local, .unsupported:
            return nil
        }
    }

    // MARK: What the app knows

    /// The entry's server as its connection reports it.
    static func connectionStatus(serverId: String, coordinator: ConnectionCoordinator) -> PaneConnectionStatus {
        guard let server = coordinator.serverStore.server(for: serverId) else { return .removed }
        // The badge the server switcher shows, so a pane and the switcher agree.
        switch HostSwitcherBadgeState.make(for: server, coordinator: coordinator) {
        case .connected: return .connected
        case .connecting, .recovering: return .connecting
        case .unpaired:
            return .unreachable(.pairAgain)
        case .disconnected, .syncFailed:
            return .unreachable(connection(serverId, coordinator)?.unreachableRemedy ?? .retry)
        }
    }

    /// Whether the entry's content exists, from the local stores and, for a
    /// session the stores do not hold, the server's answer to a lookup
    /// (`lookedUp`). A workspace is absent only once its server's list came
    /// back without it.
    static func presence(
        of entry: PaneStackEntry,
        coordinator: ConnectionCoordinator,
        lookedUp: PaneContentPresence
    ) -> PaneContentPresence {
        if element(for: entry, coordinator: coordinator) != nil { return .present }
        guard let connection = connection(entry.serverId, coordinator) else { return .unknown }
        switch entry.route {
        case .panel(let sessionId?, _, _, _), .read(let sessionId, _):
            // A panel opens beside its chat, so it is there when its session is.
            return connection.sessionStore.session(id: sessionId) != nil ? .present : lookedUp
        case .panel(nil, _, _, _):
            // A view beside no chat is its page, which says itself when the server has none. A host that serves no
            // plugin screens (`PluginViewScreens`) has no such page: a link to one of its views finds nothing.
            return connection.offersPluginScreens ? .present : .absent
        case .session, .file(.session, _, _):
            return lookedUp
        case .sessions(let workspaceId?), .files(let workspaceId, _), .file(.workspace(let workspaceId, _), _, _):
            let synced = connection.workspaceStore.lastSuccessfulSyncAt != nil
            let known = connection.workspaceStore.workspaces.contains { $0.id == workspaceId }
            return synced && !known ? .absent : .unknown
        default:
            return .unknown
        }
    }

    static func state(
        of entry: PaneStackEntry,
        coordinator: ConnectionCoordinator,
        lookedUp: PaneContentPresence = .unknown
    ) -> PaneLeafState {
        PaneLeafState.resolve(
            route: entry.route,
            connection: connectionStatus(serverId: entry.serverId, coordinator: coordinator),
            presence: presence(of: entry, coordinator: coordinator, lookedUp: lookedUp),
            isLocked: ScopedLockService.shared.isLocked(lockTarget(entry))
        )
    }

    /// The scoped lock that holds the entry's content; Unlock asks for it.
    static func lockTarget(_ entry: PaneStackEntry, locks: ScopedLockService = .shared) -> ScopedLockTarget {
        switch entry.route {
        case .session(let id), .file(.session(let id), _, _), .panel(let id?, _, _, _), .read(let id, _):
            return locks.sessionTarget(serverId: entry.serverId, sessionId: id)
        case .thing(let id):
            return ThingHomes.shared.lockTarget(id, on: entry.serverId, locks: locks)
        case .browser where !entry.openedIn.isEmpty:
            return .joined(entry.openedIn.map { $0.lockTarget(locks) }) ?? .server(entry.serverId)
        default:
            return entry.route.workspaceId.map { .workspace(serverId: entry.serverId, workspaceId: $0) }
                ?? .server(entry.serverId)
        }
    }
}
