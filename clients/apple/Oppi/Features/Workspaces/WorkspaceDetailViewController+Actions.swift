import UIKit

/// What the list's controls do: worktree selection, creating, stopping,
/// resuming, deleting, importing, and opening sessions, and the bar actions.
extension WorkspaceDetailViewController {
    func selectWorktree(_ worktree: WorkspaceWorktree) {
        guard state.selectedWorktreeId != worktree.id else { return }
        state.selectedWorktreeId = worktree.id
        resetWorktreeScopedState()
        refreshGitStatus()
        Task { await refreshWorkspaceData() }
    }

    func loadWorktrees() async {
        guard let api = connection?.apiClient else { return }
        state.isLoadingWorktrees = state.worktrees.isEmpty
        defer { state.isLoadingWorktrees = false }

        do {
            let fetched = try await api.listWorkspaceWorktrees(workspaceId: workspaceId)
            state.worktrees = fetched
            if !fetched.contains(where: { $0.id == state.selectedWorktreeId }) {
                state.selectedWorktreeId = fetched.first?.id ?? WorkspaceWorktree.mainId
                resetWorktreeScopedState()
            }
        } catch {
            // Worktree discovery is best-effort: sandbox workspaces answer 409. Keep the main
            // checkout visible.
            if state.worktrees.isEmpty, let connection {
                state.worktrees = visibleWorktrees(currentWorkspace(connection))
            }
        }
    }

    func visibleWorktrees(_ workspace: Workspace) -> [WorkspaceWorktree] {
        guard state.worktrees.isEmpty else { return state.worktrees }
        return [
            WorkspaceWorktree(
                id: WorkspaceWorktree.mainId,
                name: "Main checkout",
                path: workspace.hostMount ?? "",
                branch: nil,
                headSha: nil,
                isMain: true,
                isGitRepo: false,
                sessionCount: nil
            ),
        ]
    }

    private func resetWorktreeScopedState() {
        state.workspaceRefreshGeneration &+= 1
        state.localSessions = []
        state.recentRangeStart = nil
        state.archiveBuckets = []
        state.archiveStoppedSessionsByBucketID = [:]
        state.archiveLocalSessionsByBucketID = [:]
        state.loadingArchiveBucketIDs = []
        state.expandedStoppedGroupIDs = []
        state.collapsedStoppedGroupIDs = []
        state.expandedThreadRoots = []
        state.threadStoppedFolds = [:]
        state.isRefreshingWorkspaceData = false
        state.workspaceLoad = nil
    }

    func autoOpenE2ESessionIfRequested() {
        guard !state.hasAutoOpenedE2ESession,
              let connection,
              let sessionId = ProcessInfo.processInfo.environment["OPPI_E2E_AUTO_OPEN_SESSION_ID"],
              !sessionId.isEmpty,
              routeWorkspace.name == ProcessInfo.processInfo.environment["OPPI_E2E_AUTO_OPEN_WORKSPACE"]
        else { return }

        state.hasAutoOpenedE2ESession = true
        if let session = workspaceSessions(connection).first(where: { $0.id == sessionId }) {
            openSession(session)
        } else {
            routeToSession(WorkspaceSessionNavTarget(
                serverId: serverId, sessionId: sessionId, workspaceId: routeWorkspace.id
            ))
        }
    }

    /// Once per process. A change of shell can rebuild this screen, so a
    /// screen-local flag cannot remember the launch hint.
    @MainActor
    private enum E2EWorkspaceLaunchHintGate {
        static var didCreateSession = false
    }

    func autoCreateE2ESessionIfRequested() async {
        // A rebuilt screen with a screen-local flag would create and open
        // another session, and the chat would look like it never left.
        guard !E2EWorkspaceLaunchHintGate.didCreateSession,
              !state.hasAutoCreatedE2ESession,
              (ProcessInfo.processInfo.environment["OPPI_E2E_AUTO_OPEN_SESSION_ID"] ?? "").isEmpty,
              ProcessInfo.processInfo.environment["OPPI_E2E_AUTO_CREATE_SESSION"] == "1",
              routeWorkspace.name == ProcessInfo.processInfo.environment["OPPI_E2E_AUTO_OPEN_WORKSPACE"]
        else { return }

        E2EWorkspaceLaunchHintGate.didCreateSession = true
        state.hasAutoCreatedE2ESession = true
        await createSession()
    }

    /// Creates a session in this workspace and worktree. Sandbox VM errors
    /// (QEMU unavailable, VM start failure) arrive as standard API errors and
    /// show in the error alert.
    private func createSession() async {
        guard let connection, let api = connection.apiClient else {
            showError("Server is offline — reconnecting in background")
            return
        }
        state.isCreating = true
        clearError()

        do {
            let response = try await api.createWorkspaceSession(
                workspaceId: workspaceId,
                worktreeId: state.selectedWorktreeId
            )
            connection.sessionStore.upsert(response.session)
            state.isCreating = false
            routeToSession(response.session)
        } catch {
            showError(error.localizedDescription)
            state.isCreating = false
        }
    }

    /// Stops or resumes; a resumed session leaves its older-history bucket.
    func setRunning(_ running: Bool, _ session: Session) async {
        guard let connection else { return }
        let succeeded = await SessionListLifecycle.setRunning(
            running, session, scope: routeScope(for: session), connection: connection
        ) { showError($0) }
        if running, succeeded {
            removeArchiveSession(session.id)
        }
    }

    func confirmDelete(_ session: Session) {
        let id = session.id
        let sourceView = list.cell(forFirstOf: [.pinnedSession(id), .session(id), .stoppedSession(id), .archiveSession(id)])
        Confirmation.deleteSession(session).present(from: self, anchor: sourceView) { [weak self] in
            Task { await self?.deleteSession(session) }
        }
    }

    func deleteSession(_ session: Session) async {
        guard let connection, connection.apiClient != nil else { return }
        guard await connection.scopedLocks.authorize(.session(session, serverId: serverId)) else { return }
        let deleted = await SessionListLifecycle.delete(
            session,
            scope: routeScope(for: session),
            serverId: serverId,
            connection: connection,
            drafts: root.composerDraftStore
        ) { showError($0) }
        if deleted { removeArchiveSession(session.id) }
    }

    /// A session of an open thread can run in another workspace; its routes follow its own.
    private func routeScope(for session: Session) -> SessionRouteScope {
        session.routeScope ?? .workspace(workspaceId)
    }

    func openSession(_ session: Session) {
        guard let connection else { return }
        let askedAt = searchStore.askedAt(for: session.id)
        applySearchNavigation(.willOpenDestination)
        defer { applySearchNavigation(.didOpenDestination) }
        if let scope = session.routeScope, scope != .workspace(workspaceId) {
            connection.sessionStore.cacheSessionForNavigation(session, askedAt: askedAt)
            navigation.open(
                .chat(WorkspaceSessionNavTarget(serverId: serverId, sessionId: session.id, routeScope: scope)),
                from: .link
            )
            return
        }
        guard let chat = chatTarget(session) else {
            showError(String(localized: "Session route is unavailable"))
            return
        }
        connection.sessionStore.cacheSessionForNavigation(normalized(session), askedAt: askedAt)
        routeToSession(chat)
    }

    /// The row's record with its workspace filled from this list's when it has
    /// none, so its lock and its list are its own.
    private func normalized(_ session: Session) -> Session {
        guard let connection else { return session }
        var session = session
        let workspace = currentWorkspace(connection)
        if session.workspaceId == nil || session.workspaceId?.isEmpty == true {
            session.workspaceId = workspace.id
        }
        if session.workspaceName == nil || session.workspaceName?.isEmpty == true {
            session.workspaceName = workspace.name
        }
        return session
    }

    /// The row's chat as the open names it; nil when its route cannot be
    /// scoped. Reading it caches nothing: a menu or a drag asks for it too.
    func chatTarget(_ session: Session) -> WorkspaceSessionNavTarget? {
        let session = normalized(session)
        guard let routeScope = SessionInboxSessionRouting.routeScope(for: session) else { return nil }
        return WorkspaceSessionNavTarget(
            serverId: serverId, sessionId: session.id,
            workspaceId: session.workspaceId, routeScope: routeScope
        )
    }

    func toggleThread(_ root: Session) {
        if state.expandedThreadRoots.remove(root.id) == nil {
            state.expandedThreadRoots.insert(root.id)
        }
    }

    /// Opens a session this screen just made or resumed; it caches the record
    /// the chat reads, as a row's open does.
    private func routeToSession(_ session: Session) {
        guard let chat = chatTarget(session) else {
            showError(String(localized: "Session route is unavailable"))
            return
        }
        if let connection { connection.sessionStore.cacheSessionForNavigation(normalized(session)) }
        routeToSession(chat)
    }

    /// Opens the session's chat through `SceneNavigation`. The screen always
    /// has its server, so the hosted screen's server-less push of a chat on
    /// the current connection is gone. A list in a side pane opens its rows
    /// there; the window's own pane is the main leaf.
    private func routeToSession(_ chat: WorkspaceSessionNavTarget) {
        navigation.open(
            .chat(chat),
            from: .row(
                paneLeaf ?? navigation.panes.mainLeafID,
                workspace: WorkspaceNavTarget(
                    serverId: serverId,
                    workspace: connection.map { currentWorkspace($0) } ?? routeWorkspace
                )
            )
        )
    }

    func importAndResumeLocal(_ local: LocalSession) async {
        guard let connection, let api = connection.apiClient, !state.isImportingLocal else { return }
        state.isImportingLocal = true
        clearError()

        do {
            let session = try await api.createWorkspaceSessionFromLocal(
                workspaceId: workspaceId,
                piSessionFile: local.path,
                worktreeId: state.selectedWorktreeId
            )
            connection.sessionStore.upsert(session)

            // Remove from local list immediately (server will also filter it on next fetch)
            state.localSessions.removeAll { $0.path == local.path }
            removeArchiveLocalSession(local.path)

            state.isImportingLocal = false
            applySearchNavigation(.willOpenDestination)
            routeToSession(session)
            applySearchNavigation(.didOpenDestination)
        } catch {
            showError("Resume failed: \(error.localizedDescription)")
            state.isImportingLocal = false
        }
    }

    func startQuickSession(dictate: Bool) {
        guard isFrontOfNavigationStack else { return }
        navigation.presentQuickSession(
            QuickSessionStart(
                context: QuickSessionLaunchContext(
                    serverId: serverId,
                    workspaceId: workspaceId,
                    worktreeId: state.selectedWorktreeId
                ),
                mode: dictate ? .dictation : .message
            ),
            from: .workspaceBar
        )
    }

    func openNowPlaying() {
        guard isFrontOfNavigationStack, let player = connection?.audioPlayer else { return }
        InAppNowPlayingChrome.presentPlayer(player, from: self)
    }

    func openWorkspaceFiles() {
        guard isFrontOfNavigationStack else { return }
        let target = FileBrowserNavTarget(
            serverId: serverId,
            workspaceId: workspaceId,
            worktreeId: state.selectedWorktreeId,
            path: ""
        )
        ClientLog.info("FileBrowser", "Workspace files toolbar tapped", metadata: [
            "workspaceId": workspaceId,
            "serverId": serverId,
            "presentation": navigation.workspaceNavigationPresentation == .stack ? "stack" : "split",
            "workspaceStackDepth": String(navigation.workspaceStackRouteElements.count),
        ])
        navigation.open(.page(.fileBrowser(target)))
    }

    /// The Git panel (the chat's, `GitPanelViewController`) as a sheet: the
    /// selected worktree's branch, changes, and commit graph. A session
    /// started from it closes the panel and pushes onto this screen's stack.
    func openWorkspaceGit() {
        guard gitPanel == nil, let connection else { return }
        let panel = GitPanelViewController(
            context: { [weak self] in self?.gitPanelContext },
            options: .init(
                pushChat: { [weak self] chat in
                    guard let self else { return }
                    if let gitPanel { Router.finish(gitPanel) }
                    Router.push(chat, from: self)
                }
            ),
            connection: connection,
            apiClient: connection.apiClient,
            navigation: navigation,
            onClose: { [weak self] in
                guard let gitPanel = self?.gitPanel else { return }
                Router.finish(gitPanel)
            }
        )
        gitPanel = panel
        Router.present(
            panel,
            presentation: .sheet.detents([.medium(), .large()], grabber: true, selected: .large).inNavigation(),
            from: self,
            theme: root.themeStore
        )
    }

    /// The Git panel's status, read in its `updateProperties()`, so it
    /// follows the Git status store and the selected worktree.
    private var gitPanelContext: WorkspaceContextBarView.Context? {
        guard let connection else { return nil }
        let store = connection.gitStatusStore
        let worktreeId = state.selectedWorktreeId
        return WorkspaceContextBarView.Context(
            gitStatus: store.status(workspaceId: workspaceId, worktreeId: worktreeId),
            isLoading: store.isAwaitingStatus(workspaceId: workspaceId, worktreeId: worktreeId),
            workspaceId: workspaceId,
            worktreeId: worktreeId,
            serverId: serverId
        )
    }

    func openWorkspaceConfiguration() {
        let workspace = connection.map { currentWorkspace($0) } ?? routeWorkspace
        navigation.open(.page(.workspaceConfiguration(WorkspaceNavTarget(serverId: serverId, workspace: workspace))))
    }

    /// "Open Terminal here" from the workspace bar: the workspace's root folder
    /// on the saved SSH host that serves this workspace's server — inside the
    /// host's multiplexer when its Run on Connect command starts one.
    func openWorkspaceTerminal() {
        guard let connection else { return }
        let workspace = currentWorkspace(connection)
        let host = connection.credentials?.host
            ?? root.coordinator.serverStore.servers.first { $0.id == serverId }?.host
            ?? ""
        ClientLog.info("SSHTerminal", "Workspace terminal tapped", metadata: [
            "workspaceId": workspaceId,
            "serverId": serverId,
            "hasHostMount": String(workspace.hostMount != nil),
        ])
        SSHTerminalFolderEntry.open(
            SSHTerminalFolderTarget(
                serverHost: host,
                folder: SSHTerminalFolderTarget.workspace(workspace) ?? "",
                label: workspace.name,
                lock: lockTarget
            ),
            from: self
        )
    }

    func pullToRefresh() {
        Task { [weak self] in
            guard let self else { return }
            await refreshWorkspaceData()
            list.refreshControl.endRefreshing()
        }
    }
}
