import Foundation

/// iOS compatibility surface for the shared `ChatSessionManager` runtime.
///
/// Existing callers keep the same type name and connection/store arguments;
/// this layer only binds those app services to the three OppiCore ports.
extension ChatSessionManager {
    /// `historyPort` nil reads history through the bound connection and the timeline cache.
    convenience init(
        sessionId: String,
        workspaceIdHint: String? = nil,
        routeScope: SessionRouteScope? = nil,
        historyPort: (any ChatSessionHistoryPort)? = nil
    ) {
        let adapter = IOSChatSessionRuntimeAdapter()
        NamedPaths.shared.opened(sessionID: sessionId)
        self.init(
            sessionId: sessionId,
            workspaceIdHint: workspaceIdHint,
            routeScope: routeScope,
            historyPort: historyPort ?? adapter,
            focusedStreamPort: adapter,
            effectsStatePort: adapter,
            reducer: TimelineReducer(environment: .app { [weak adapter] in adapter?.answersLoaded($0, sessionId: sessionId) }),
            coalescer: DeltaCoalescer(telemetry: .appMetrics)
        )
        adapter.onFocusRegained = { [weak self] in
            self?.focusClaimRegained()
        }
    }

    /// Bind the runtime to the app's store without claiming focus or connecting. The
    /// chat reads this session's status (busy) on its first layout — before any
    /// appearance, connect, or first stream frame — and the read must already reach
    /// the store so Observation registers it as a dependency.
    func bindRuntime(
        connection: ServerConnection,
        sessionStore: SessionStore
    ) {
        bindIOSRuntime(connection: connection, sessionStore: sessionStore)
    }

    func connect(
        connection: ServerConnection,
        sessionStore: SessionStore
    ) async {
        bindIOSRuntime(connection: connection, sessionStore: sessionStore)
        await connect()
    }

    func ensureConnected(
        connection: ServerConnection,
        sessionStore: SessionStore
    ) {
        bindIOSRuntime(connection: connection, sessionStore: sessionStore)
        ensureConnected()
    }

    /// Own the focused stream from the moment the chat appears, so its
    /// teardown is released by this runtime's claim rather than by session id.
    func claimFocusOnAppear(
        connection: ServerConnection,
        sessionStore: SessionStore
    ) {
        bindIOSRuntime(connection: connection, sessionStore: sessionStore)
        acquireFocusClaim()
    }

    func ensureReadyForSend(
        connection: ServerConnection,
        sessionStore: SessionStore,
        timeout: Duration = ChatSessionManager.focusedStreamBindTimeout
    ) async throws {
        bindIOSRuntime(connection: connection, sessionStore: sessionStore)
        try await ensureReadyForSend(timeout: timeout)
    }

    func reloadTimelineAfterPresentationOverflow(
        connection: ServerConnection,
        sessionStore: SessionStore
    ) {
        bindIOSRuntime(connection: connection, sessionStore: sessionStore)
        reloadTimelineAfterPresentationOverflow()
    }

    func reconcileAfterStop(
        connection: ServerConnection,
        sessionStore: SessionStore
    ) {
        bindIOSRuntime(connection: connection, sessionStore: sessionStore)
        reconcileAfterStop()
    }

    func flushSnapshotIfNeeded(
        connection: ServerConnection,
        force: Bool = false
    ) async {
        bindIOSRuntime(
            connection: connection,
            sessionStore: connection.sessionStore
        )
        await flushSnapshotIfNeeded(force: force)
    }

    @discardableResult
    func loadOlderTracePage(
        connection: ServerConnection,
        sessionStore: SessionStore
    ) async -> Bool {
        bindIOSRuntime(connection: connection, sessionStore: sessionStore)
        return await loadOlderTracePage()
    }

    @discardableResult
    func loadOlderHistory(
        through entryId: String,
        connection: ServerConnection,
        sessionStore: SessionStore
    ) async -> OlderHistoryJump {
        bindIOSRuntime(connection: connection, sessionStore: sessionStore)
        return await loadOlderHistory(through: entryId)
    }

    @discardableResult
    func forceHistoryReload(
        connection: ServerConnection,
        sessionStore: SessionStore
    ) async -> Bool {
        bindIOSRuntime(connection: connection, sessionStore: sessionStore)
        return await forceHistoryReload()
    }

    private func bindIOSRuntime(
        connection: ServerConnection,
        sessionStore: SessionStore
    ) {
        guard let adapter = effectsStatePort as? IOSChatSessionRuntimeAdapter else {
            preconditionFailure("ChatSessionManager was not constructed with the iOS runtime adapter")
        }
        adapter.bind(connection: connection, sessionStore: sessionStore)
    }
}
