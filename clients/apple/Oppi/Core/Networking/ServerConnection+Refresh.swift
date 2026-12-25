import Foundation
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "Connection")

// MARK: - Session & Workspace Refresh + Foreground Reconnect

/// Per-connection state for background lock-ancestor link loading (beside list refresh).
struct LockAncestorRefreshState {
    var task: Task<Void, Never>?
    var taskId: UInt64 = 0
    var missingIds: Set<String> = []
    var rootIds: Set<String> = []
    /// Ancestors the server returned, roots included.
    var foundIds: Set<String> = []

    /// A connection set up again asks anew.
    mutating func forgetAnswers() {
        missingIds.removeAll()
        rootIds.removeAll()
        foundIds.removeAll()
    }
}

extension ServerConnection {

    private static let globalSessionRefreshRecentDays = 3

    static func elapsedMs(since startedAt: Date) -> Int {
        max(0, Int((Date().timeIntervalSince(startedAt) * 1_000.0).rounded()))
    }

    /// Refresh breadcrumbs use the workspace catalog's failure vocabulary (url, http,
    /// invalid_response, other), not the coarse command-metric error_kind, so
    /// session_list.end and workspace_catalog.end classify the same error alike.
    static func refreshErrorMetadata(_ error: Error) -> [String: String] {
        var metadata = WorkspaceCatalogLoadFailure(error: error).telemetryMetadata
        if error is URLError {
            metadata.merge(ClientLog.networkErrorMetadata(error)) { current, _ in current }
        }
        return metadata
    }

    private static let refreshTelemetryKeys: Set<String> = [
        "force",
        "cachedSessionCount",
        "cachedWorkspaceCount",
        "isLoaded",
        "durationMs",
        "result",
        "sessionCount",
        "workspaceCount",
        "skillCount",
        "source",
        "errorKind",
        "errorDomain",
        "errorCode",
        "urlErrorCode",
        "statusCode",
    ]

    private static func boundedRefreshMetadata(_ metadata: [String: String]) -> [String: String] {
        metadata.reduce(into: [:]) { result, entry in
            guard refreshTelemetryKeys.contains(entry.key) else { return }
            result[entry.key] = entry.value
        }
    }

    func recordRefreshEvent(
        _ message: String,
        level: ClientLogLevel = .info,
        metadata: [String: String] = [:]
    ) {
        let safeMetadata = Self.boundedRefreshMetadata(metadata)
        // Lifecycle tracing stays local; only outcome ends should upload.
        let uploadLevel: ClientLogLevel = message.hasSuffix(".end") ? level : .debug
        ClientLog.record(
            uploadLevel,
            category: "Network",
            message: message,
            metadata: safeMetadata
        )
        _onRefreshEventForTesting?(message, safeMetadata, level)
    }

    private struct ListRefreshOwnership {
        let apiClient: APIClient
        let generation: UInt64
    }

    private func ownsListRefresh(_ ownership: ListRefreshOwnership) -> Bool {
        apiClient === ownership.apiClient
            && listRefreshGeneration == ownership.generation
    }

    private func noteExternalListFailureForAppEventRepair(origin: ServerListRefreshOrigin) {
        guard origin == .external else { return }
        guard appEventStreamTransportState == .connected else { return }

        // An active owner consumes at most one late external failure after the
        // current pass. Repair-originated failures never enter this path.
        guard appEventListRepair.noteExternalFailure() == .startRepair else { return }
        let connectedAt = appEventStreamConnectedAt
        Task { @MainActor [weak self] in
            // Let the failed list task unwind its defer before the owner starts.
            await Task.yield()
            guard let self,
                  self.appEventStreamTransportState == .connected,
                  self.appEventStreamConnectedAt == connectedAt else {
                return
            }
            _ = await self.reconcileListSnapshotsAfterAppEventConnection(snapshotRequired: true)
        }
    }

    func shouldRefreshSessionList(now: Date = Date(), force: Bool) -> Bool {
        if force { return true }
        if sessionStore.sessions.isEmpty { return true }
        if sessionStore.lastSyncFailed { return true }
        guard let sessionSyncAt = sessionStore.lastSuccessfulSyncAt else { return true }
        return now.timeIntervalSince(sessionSyncAt) >= Self.listRefreshMinimumInterval
    }

    func shouldRefreshWorkspaceCatalog(now: Date = Date(), force: Bool) -> Bool {
        if force { return true }
        if !workspaceStore.isLoaded { return true }
        if workspaceStore.lastSyncFailed { return true }
        guard let workspaceSyncAt = workspaceStore.lastSuccessfulSyncAt else { return true }
        return now.timeIntervalSince(workspaceSyncAt) >= Self.listRefreshMinimumInterval
    }

    /// Refresh the recent workspace-scoped session projection used by cold UI.
    /// Uses single-flight coalescing so overlapping callers share one request.
    ///
    /// `retryAfterJoinedFailure` is only for route recovery: after joining a
    /// pre-recovery pass that left `lastSyncFailed`, run exactly one fresh pass
    /// on the post-recovery client. Ordinary callers join once and return.
    func refreshSessionList(
        force: Bool = false,
        retryAfterJoinedFailure: Bool = false,
        origin: ServerListRefreshOrigin = .external
    ) async {
        guard !Task.isCancelled else { return }

        let callStartedAt = Date()
        let callMetadata: [String: String] = [
            "force": force ? "1" : "0",
            "cachedSessionCount": String(sessionStore.sessions.count),
            "cachedWorkspaceCount": String(workspaceStore.workspaces.count),
        ]

        if let inFlight = sessionListRefreshTask {
            recordRefreshEvent(
                "session_list.coalesced",
                metadata: callMetadata.merging([
                    "durationMs": String(Self.elapsedMs(since: callStartedAt)),
                ]) { _, new in new }
            )
            await inFlight.value
            guard !Task.isCancelled else { return }
            guard retryAfterJoinedFailure, sessionStore.lastSyncFailed else { return }
            // A peer may have installed a replacement while we were suspended.
            // Join it; do not overwrite (its defer would clear our follow-up).
            if let replacement = sessionListRefreshTask {
                await replacement.value
                return
            }
        }

        guard !Task.isCancelled, let apiClient else { return }
        guard shouldRefreshSessionList(force: force) else {
            logger.debug("Skipping session list refresh (recent successful sync)")
            recordRefreshEvent(
                "session_list.skip",
                metadata: callMetadata.merging([
                    "durationMs": String(Self.elapsedMs(since: callStartedAt)),
                ]) { _, new in new }
            )
            return
        }

        recordRefreshEvent("session_list.start", metadata: callMetadata)
        let ownership = ListRefreshOwnership(
            apiClient: apiClient,
            generation: listRefreshGeneration
        )

        let task = Task { @MainActor [weak self, apiClient] in
            guard let self else { return }
            let requestStartedAt = Date()
            let cache = self.timelineCache
            var syncToken: SessionStoreSyncToken?
            defer {
                if let syncToken {
                    self.sessionStore.finishSyncIfOwned(syncToken)
                }
                // A cancelled refresh unwinds after its replacement took the slot.
                if self.ownsListRefresh(ownership) { self.sessionListRefreshTask = nil }
            }

            // Ownership is the commit fence. Cancellation is cooperative after
            // installAPIClient cancels the in-flight list task.
            guard !Task.isCancelled, self.ownsListRefresh(ownership) else { return }
            if self.sessionStore.sessions.isEmpty,
               let serverId = self.currentServerId,
               let cached = await cache.loadSessionList(serverId: serverId) {
                guard !Task.isCancelled, self.ownsListRefresh(ownership) else { return }
                self.applyCachedSessions(cached, serverId: serverId)
            }

            guard !Task.isCancelled, self.ownsListRefresh(ownership) else { return }
            syncToken = self.sessionStore.beginSync()
            do {
                // An authoritative empty catalog is still loaded. Retry only when
                // no catalog has ever succeeded, and stay on the shared single-flight path.
                if !self.workspaceStore.isLoaded {
                    await self.refreshWorkspaceCatalog(force: true, origin: origin)
                    guard !Task.isCancelled, self.ownsListRefresh(ownership) else { return }
                }

                let workspaces = self.workspaceStore.workspaces
                let sessionSummaries = try await apiClient.listRecentWorkspaceSessionSummaries(
                    recentDays: Self.globalSessionRefreshRecentDays
                )
                guard !Task.isCancelled, self.ownsListRefresh(ownership) else { return }
                self.sessionStore.applyRecentWorkspaceSummaryProjection(
                    workspaceIds: Set(workspaces.map(\.id)),
                    summaries: sessionSummaries,
                    requestStartedAt: requestStartedAt
                )
                self.syncAllWorkspaceSummariesFromLocalState()
                guard let syncToken,
                      self.sessionStore.markSyncSucceeded(ifOwned: syncToken) else { return }
                self.route.wake.serverAnswered()
                self.contact.serverAnswered()
                self.syncScreenAwake()
                self.syncLiveActivityState()
                let cachedSessions = self.sessionStore.listProjectionSessions
                if let serverId = self.currentServerId {
                    await cache.saveSessionList(cachedSessions, serverId: serverId)
                    self.scopedLocks.rememberParents(serverId: serverId, sessions: self.sessionStore.sessions)
                    if self.deletesSessionsPermanently {
                        self.scopedLocks.pruneParentLinks(
                            serverId: serverId,
                            presentSessionIds: Set(self.sessionStore.sessions.map(\.id))
                        )
                    }
                    if self.scopedLocks.hasSessionLock(on: serverId) || self.scopedLocks.hasDeletedRecord(on: serverId) {
                        self.startLoadingMissingLockAncestors(serverId: serverId, ownership: ownership)
                    }
                }

                self.recordRefreshEvent(
                    "session_list.end",
                    metadata: [
                        "force": force ? "1" : "0",
                        "result": "success",
                        "durationMs": String(Self.elapsedMs(since: requestStartedAt)),
                        "sessionCount": String(sessionSummaries.count),
                        "workspaceCount": String(workspaces.count),
                        "source": "sessions_recent",
                    ]
                )
            } catch {
                guard !Task.isCancelled,
                      self.ownsListRefresh(ownership),
                      let syncToken,
                      self.sessionStore.markSyncFailed(ifOwned: syncToken) else { return }
                let errorMetadata = Self.refreshErrorMetadata(error)
                let errorKind = errorMetadata["errorKind"] ?? "other"
                logger.error("Failed to refresh sessions (\(errorKind, privacy: .public))")

                self.recordRefreshEvent(
                    "session_list.end",
                    level: .warning,
                    metadata: [
                        "force": force ? "1" : "0",
                        "result": "failure",
                        "durationMs": String(Self.elapsedMs(since: requestStartedAt)),
                        "sessionCount": String(self.sessionStore.sessions.count),
                        "workspaceCount": String(self.workspaceStore.workspaces.count),
                    ].merging(errorMetadata) { current, _ in current }
                )
                self.noteExternalListFailureForAppEventRepair(origin: origin)
            }
        }

        sessionListRefreshTask = task
        await task.value
    }

    /// Shows the stored session list until the server answers.
    func applyCachedSessions(_ cached: [Session], serverId: String) {
        sessionStore.applyServerSnapshot(cached)
        syncAllWorkspaceSummariesFromLocalState()
        syncLiveActivityState()
        // Their marks are the first word that this server has projects (`hasPlaces`). Alerts written before it
        // took one inside a locked project for open.
        if cached.contains(where: { $0.standing != nil }), scopedLocks.hasWorkspaceLock(on: serverId) {
            scopedLocks.publishRedaction()
        }
    }

    func rememberSessionParent(_ session: Session) {
        guard let serverId = currentServerId ?? workspaceStore.activeServerId else { return }
        scopedLocks.rememberParent(
            serverId: serverId,
            childSessionId: session.id,
            parentSessionId: session.parentSessionId
        )
    }

    /// Runs apart from the list refresh (after `markSyncSucceeded`) to learn parent links of
    /// unloaded ancestors without inserting old sessions into the session lists. Collects missing
    /// parents in one pass, remembers 404s for this connection, and stops on the first network error.
    /// Also asks once about a locked parent whose own parent is known: one deleted while this device
    /// was away has no row to unlock, so its 404 hands the lock to its children (`forgetLock`).
    private func startLoadingMissingLockAncestors(serverId: String, ownership: ListRefreshOwnership) {
        let loaded = sessionStore.sessions
        let loadedIds = Set(loaded.map(\.id))
        var frontier: [String] = []
        var seen: Set<String> = []
        for session in loaded {
            var next = session.parentSessionId
            var visited: Set<String> = [session.id]
            while let parentId = next, !parentId.isEmpty, visited.insert(parentId).inserted {
                if loadedIds.contains(parentId)
                    || scopedLocks.isRecordedDeleted(serverId: serverId, sessionId: parentId) { break }
                let known = scopedLocks.knownParent(serverId: serverId, childSessionId: parentId)
                let asks = known == nil
                    ? !lockAncestorState.rootIds.contains(parentId)
                    : scopedLocks.isFlagged(.session(serverId: serverId, sessionId: parentId))
                        && !lockAncestorState.foundIds.contains(parentId)
                if asks, !lockAncestorState.missingIds.contains(parentId), seen.insert(parentId).inserted {
                    frontier.append(parentId)
                }
                next = known
            }
        }
        guard !frontier.isEmpty else { return }
        lockAncestorState.task?.cancel()
        lockAncestorState.taskId &+= 1
        let currentTaskId = lockAncestorState.taskId
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.lockAncestorState.taskId == currentTaskId {
                    self.lockAncestorState.task = nil
                }
            }
            var queue = frontier
            var asked = Set(frontier)
            var index = 0
            while index < queue.count {
                guard !Task.isCancelled, self.ownsListRefresh(ownership) else { return }
                let missingId = queue[index]
                index += 1
                do {
                    let record: Session
                    if let fetchHook = self._getSessionRecordForTesting {
                        record = try await fetchHook(missingId)
                    } else if let apiClient = self.apiClient {
                        record = try await apiClient.getSessionRecord(sessionId: missingId)
                    } else {
                        return
                    }
                    guard !Task.isCancelled, self.ownsListRefresh(ownership) else { return }
                    self.lockAncestorState.foundIds.insert(record.id)
                    if let parentId = record.parentSessionId, !parentId.isEmpty, parentId != record.id {
                        self.scopedLocks.rememberParent(
                            serverId: serverId,
                            childSessionId: record.id,
                            parentSessionId: parentId
                        )
                        if !loadedIds.contains(parentId),
                           self.scopedLocks.knownParent(serverId: serverId, childSessionId: parentId) == nil,
                           !self.lockAncestorState.missingIds.contains(parentId),
                           !self.lockAncestorState.rootIds.contains(parentId),
                           asked.insert(parentId).inserted {
                            queue.append(parentId)
                        }
                    } else {
                        self.lockAncestorState.rootIds.insert(record.id)
                    }
                } catch {
                    if Self.isNotFoundError(error) {
                        guard !Task.isCancelled, self.ownsListRefresh(ownership) else { return }
                        self.sessionStore.remove(id: missingId)
                        self.forgetDeletedSession(missingId, record: nil, serverId: serverId)
                        // A locked one is asked about again once the server says what gone means.
                        if self.serverCapabilities != nil
                            || !self.scopedLocks.isFlagged(.session(serverId: serverId, sessionId: missingId)) {
                            self.lockAncestorState.missingIds.insert(missingId)
                        }
                        continue
                    }
                    if Self.isServerError(error) {
                        continue
                    }
                    return
                }
            }
        }
        lockAncestorState.task = task
    }

    static func isNotFoundError(_ error: Error) -> Bool {
        if case APIError.server(let status, _) = error, status == 404 { return true }
        if case APIError.codedServer(let status, _, _) = error, status == 404 { return true }
        return false
    }

    private static func isServerError(_ error: Error) -> Bool {
        if case APIError.server = error { return true }
        if case APIError.codedServer = error { return true }
        return false
    }

    /// Refresh workspaces + skills catalog with single-flight coalescing.
    /// See `refreshSessionList` for `retryAfterJoinedFailure`.
    func refreshWorkspaceCatalog(
        force: Bool = false,
        retryAfterJoinedFailure: Bool = false,
        origin: ServerListRefreshOrigin = .external
    ) async {
        guard !Task.isCancelled else { return }

        let callStartedAt = Date()
        let callMetadata: [String: String] = [
            "force": force ? "1" : "0",
            "cachedWorkspaceCount": String(workspaceStore.workspaces.count),
            "cachedSessionCount": String(sessionStore.sessions.count),
            "isLoaded": workspaceStore.isLoaded ? "1" : "0",
        ]

        if let inFlight = workspaceCatalogRefreshTask {
            recordRefreshEvent(
                "workspace_catalog.coalesced",
                metadata: callMetadata.merging([
                    "durationMs": String(Self.elapsedMs(since: callStartedAt)),
                ]) { _, new in new }
            )
            await inFlight.value
            guard !Task.isCancelled else { return }
            guard retryAfterJoinedFailure, workspaceStore.lastSyncFailed else { return }
            if let replacement = workspaceCatalogRefreshTask {
                await replacement.value
                return
            }
        }

        guard !Task.isCancelled, let apiClient else { return }
        guard shouldRefreshWorkspaceCatalog(force: force) else {
            logger.debug("Skipping workspace catalog refresh (recent successful sync)")
            recordRefreshEvent(
                "workspace_catalog.skip",
                metadata: callMetadata.merging([
                    "durationMs": String(Self.elapsedMs(since: callStartedAt)),
                ]) { _, new in new }
            )
            return
        }

        recordRefreshEvent("workspace_catalog.start", metadata: callMetadata)
        let ownership = ListRefreshOwnership(
            apiClient: apiClient,
            generation: listRefreshGeneration
        )

        let task = Task { @MainActor [weak self, apiClient] in
            guard let self else { return }
            let requestStartedAt = Date()
            defer {
                if self.ownsListRefresh(ownership) { self.workspaceCatalogRefreshTask = nil }
            }

            guard !Task.isCancelled, self.ownsListRefresh(ownership) else { return }
            let outcome = await self.workspaceStore.load(api: apiClient) {
                !Task.isCancelled && self.ownsListRefresh(ownership)
            }
            guard !Task.isCancelled, self.ownsListRefresh(ownership) else { return }

            switch outcome {
            case .superseded:
                return

            case .success(_, _, let removedWorkspaceIds):
                // Deleted on another device or from the CLI: drop their sessions
                // so All Sessions never keeps orphans across resumed reconnects,
                // and tell the window to leave their screens. Only a successful
                // complete list says so; a failed read keeps the catalog as it was.
                if !removedWorkspaceIds.isEmpty {
                    let removedSessionIds = self.sessionStore.removeSessions(
                        inWorkspaceIds: Set(removedWorkspaceIds)
                    )
                    if !removedSessionIds.isEmpty {
                        self.syncScreenAwake()
                        self.syncLiveActivityState()
                    }
                    if let serverId = self.currentServerId {
                        for workspaceId in removedWorkspaceIds {
                            Self.postWorkspaceDeleted(serverId: serverId, workspaceId: workspaceId)
                        }
                    }
                }
                self.recordRefreshEvent(
                    "workspace_catalog.end",
                    metadata: [
                        "force": force ? "1" : "0",
                        "result": "success",
                        "durationMs": String(Self.elapsedMs(since: requestStartedAt)),
                        "workspaceCount": String(self.workspaceStore.workspaces.count),
                        "sessionCount": String(self.sessionStore.sessions.count),
                        "skillCount": String(self.workspaceStore.skills.count),
                    ]
                )

            case .failure(let failure):
                self.recordRefreshEvent(
                    "workspace_catalog.end",
                    level: .warning,
                    metadata: [
                        "force": force ? "1" : "0",
                        "result": "failure",
                        "durationMs": String(Self.elapsedMs(since: requestStartedAt)),
                        "workspaceCount": String(self.workspaceStore.workspaces.count),
                        "sessionCount": String(self.sessionStore.sessions.count),
                        "skillCount": String(self.workspaceStore.skills.count),
                    ].merging(failure.telemetryMetadata) { current, _ in current }
                )
                self.noteExternalListFailureForAppEventRepair(origin: origin)
            }
        }

        workspaceCatalogRefreshTask = task
        await task.value
    }

    /// Reads the catalog again for workspace `id`, which a route or a pin
    /// names and the catalog does not hold: one created while the app-event
    /// stream was down missed its `workspaces_changed`, and a reconnect reads
    /// the catalog only past its freshness window. Once per workspace while the connection lives, so one that is
    /// really gone is not read for again. Nil when no read starts: the
    /// catalog never loaded (its first load is coming), holds `id`, or was
    /// read for it already.
    @discardableResult
    func refreshCatalog(forUnknownWorkspace id: String) -> Task<Void, Never>? {
        guard workspaceStore.lastSuccessfulSyncAt != nil,
              !workspaceStore.workspaces.contains(where: { $0.id == id }),
              catalogRereadWorkspaceIds.insert(id).inserted else { return nil }
        return Task { await refreshWorkspaceCatalog(force: true) }
    }

    /// Refresh both global lists. Each branch has its own single-flight task,
    /// so overlapping callers don't trigger duplicate network fan-out.
    /// `forceCatalog` overrides `force` for the workspace catalog alone.
    func refreshWorkspaceAndSessionLists(
        force: Bool = false,
        forceCatalog: Bool? = nil,
        retryAfterJoinedFailure: Bool = false,
        origin: ServerListRefreshOrigin = .external
    ) async {
        await refreshWorkspaceCatalog(
            force: forceCatalog ?? force,
            retryAfterJoinedFailure: retryAfterJoinedFailure,
            origin: origin
        )
        guard !Task.isCancelled else { return }
        await refreshSessionList(
            force: force,
            retryAfterJoinedFailure: retryAfterJoinedFailure,
            origin: origin
        )
    }

    /// The stream drops events while it is down, and session rows ride on them, so the
    /// session list is read again after every handshake. The catalog (workspaces, skills,
    /// git summaries) costs the server a git summary per workspace, and a change while the
    /// stream is up arrives as `workspaces_changed`: it follows its freshness window (a
    /// longer absence reloads it), and still reloads at once when it never loaded or last
    /// failed. A workspace a route names that it lacks is read for at once
    /// (`refreshCatalog(forUnknownWorkspace:)`).
    private func refreshAfterAppEventConnection() async {
        await refreshWorkspaceAndSessionLists(
            force: true,
            forceCatalog: false,
            retryAfterJoinedFailure: true,
            origin: .appEventReconciliation
        )
    }

    /// Reconcile the REST projections after an app-event handshake.
    ///
    /// A healthy WebSocket is not a REST snapshot. Repair when the server asks
    /// for a snapshot or either list projection still reports a failure.
    /// Returns whether both list projections are healthy after repair when a
    /// snapshot was required; otherwise whether the stream may stay up.
    @discardableResult
    func reconcileListSnapshotsAfterAppEventConnection(snapshotRequired: Bool) async -> Bool {
        guard appEventListRepair.needsRepair(
            snapshotRequired: snapshotRequired,
            listsFailed: workspaceStore.lastSyncFailed || sessionStore.lastSyncFailed
        ) else {
            // A resumed stream replays every row and workspace change it missed. The catalog's
            // skills and Git summaries still follow its freshness window, as after a snapshot.
            await refreshWorkspaceCatalog(force: false, origin: .appEventReconciliation)
            return true
        }

        if let inFlight = appEventListRepair.task {
            let joinedConnectedAt = appEventStreamConnectedAt
            await inFlight.value
            guard !Task.isCancelled,
                  appEventStreamTransportState == .connected,
                  appEventStreamConnectedAt == joinedConnectedAt else {
                return false
            }
            if snapshotRequired {
                return !workspaceStore.lastSyncFailed && !sessionStore.lastSyncFailed
            }
            return true
        }

        let connectedAt = appEventStreamConnectedAt
        // Install the owner slot before the first await so a late external
        // failure during this pass can set the pending follow-up marker.
        appEventListRepair.installOwner { repairEpoch in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Owner cleanup and pending consumption happen in one MainActor
                // transition. No await may sit between the final level check and
                // clearing the owner slot. Epoch guards a cancelled owner from
                // clearing a newer repair installed after stream teardown.
                defer { self.appEventListRepair.ownerFinished(epoch: repairEpoch) }

                await self.refreshAfterAppEventConnection()
                guard !Task.isCancelled,
                      self.appEventStreamTransportState == .connected,
                      self.appEventStreamConnectedAt == connectedAt else {
                    return
                }

                // Consume the one-follow-up budget before awaiting. Failures
                // from this pass are repair-owned and cannot reschedule.
                if self.appEventListRepair.takeFollowUp() {
                    await self.refreshAfterAppEventConnection()
                }
            }
        }
        await appEventListRepair.task?.value

        guard !Task.isCancelled,
              appEventStreamTransportState == .connected,
              appEventStreamConnectedAt == connectedAt else {
            return false
        }
        if snapshotRequired {
            return !workspaceStore.lastSyncFailed && !sessionStore.lastSyncFailed
        }
        return true
    }

    /// Called when app returns to foreground.
    ///
    /// Refreshes session list, workspaces, and session metadata.
    /// Does NOT touch the timeline — `ChatSessionManager` owns trace loading,
    /// catch-up, and reconnect. Mixing both paths causes double-load races
    /// and visual flashes.
    func reconnectIfNeeded() async {
        // A foreground during a running recovery may follow a background that closed the
        // streams after this recovery reopened them: run it once more, never drop it.
        guard !foregroundRecoveryInFlight else {
            foregroundRecoveryRequestedAgain = true
            return
        }
        foregroundRecoveryInFlight = true
        defer { foregroundRecoveryInFlight = false }
        repeat {
            foregroundRecoveryRequestedAgain = false
            await recoverAtForeground()
        } while foregroundRecoveryRequestedAgain
    }

    /// A server asleep since the app left holds every request and stream for its
    /// full timeout (15–60 s) before anything fails. Ask it with the short
    /// unauthenticated probe first, without waiting: one that does not answer opens
    /// its wake window, so screens say it is waking, and the probe asks again every
    /// few seconds; its first answer reopens the streams and lists at once.
    private func noteSleepingServerAtForeground() {
        guard route.wake.sceneIsActive, let selection = endpointSelection, let credentials else { return }
        let route = route
        let probe: @MainActor () async -> Bool = {
            await route.automaticRouteReachabilityProbe(selection, credentials, route.configuredTunnelRoute)
        }
        Task { @MainActor [weak self] in
            guard await !probe() else { return }
            // A removal or a re-pair that landed while the probe was in flight owns the
            // route now: its answer must not reopen the wake window for the one replaced.
            guard let self, self.credentials == credentials else { return }
            route.wake.serverDidNotAnswer()
            route.wake.watch(probe: probe) { [weak self] in await self?.recoverAfterServerWoke() }
        }
    }

    /// The server answers again: requests and sockets that went out while it
    /// slept may still be waiting out their timeouts, so start fresh ones.
    private func recoverAfterServerWoke() async {
        guard apiClient != nil else { return }
        // The sleep may have outlived the snapshot: a foreground load against the
        // sleeping server timed out, so what decides the streams below is old or missing.
        // Read it now, as foreground recovery does: wait when nothing loaded, reload in
        // the background otherwise. A read still out went to the sleeping server and may
        // fail only at its timeout, so start a fresh one rather than join it.
        if serverCapabilities == nil {
            await restartStreamCapabilitiesRefresh()
        } else {
            Task { await restartStreamCapabilitiesRefresh() }
        }
        reopenFocusedStreamIfBound()
        if appEventStreamAvailable, appEventStreamTransportState != .connected {
            // A new socket reads the lists once its handshake lands.
            disconnectAppEventStream()
            startAppEventStreamIfAvailable()
        } else {
            await refreshWorkspaceAndSessionLists(force: true)
        }
    }

    /// A chat's bound stream waiting out a reconnect backoff, or stopped, opens again now.
    private func reopenFocusedStreamIfBound() {
        guard focusedSessionId != nil, focusedStreamBinder.isBound else { return }
        if case .reconnecting = wsClient?.status {
            wsClient?.cancelReconnectBackoff()
            streamConsumptionTask?.cancel()
            streamConsumptionTask = nil
        }
        if wsClient?.status == .disconnected || streamConsumptionTask == nil {
            connectStream()
        }
    }

    private func recoverAtForeground() async {
        await route.retryLANAtForegroundBoundary()
        if apiClient == nil {
            await route.reevaluateNetworkEndpointAtBoundary()
        }
        // A screen still watching reopens its stream whether or not a route exists yet. With
        // none, the stream logs "no route" and backs off; the route's commit
        // (`installAPIClient`) then calls `reconnect`, and a page's Retry works. Leaving it
        // suspended here would silently drop both until the next foreground.
        resumePluginScreenStream()
        guard let apiClient else { return }
        noteSleepingServerAtForeground()

        // 0. If a chat session owns a prepared bound stream, keep that focused transport alive.
        // Home/workspace-list refreshes and pre-stream session focus stay HTTP-only.
        reopenFocusedStreamIfBound()

        // 1. Make capability discovery part of foreground recovery so a cold
        // workspace/session list can start the global app-event stream without
        // first opening a focused chat stream. Reload loaded capabilities too, without
        // waiting: voice features follow whether their backend answers, which changes while
        // the app is away, but the list and session refreshes below need only the snapshot.
        if serverCapabilities == nil {
            await refreshStreamCapabilities()
        } else {
            Task { await refreshStreamCapabilities() }
        }

        // 2. Reopen the global app event stream when foreground recovery finds it stopped.
        let streamReopened = resumeAppEventStreamIfStopped()

        // 3. Refresh global lists and pairing approvals as needed (single-flight +
        // freshness-gated). A stream just reopened reads them itself once its handshake
        // lands, or replays what changed; reading them here as well fetches them twice
        // per return and can race the resumed handshake.
        if !streamReopened {
            await refreshWorkspaceAndSessionLists(force: false)
            await refreshPairingApprovals()
        }

        // 4. Refresh active session metadata (not timeline — ChatSessionManager owns that)
        guard let sessionId = focusedSessionId else { return }
        let streamAttached = sessionEventContinuations[sessionId] != nil

        // AskCard and sheet-backed extension dialogs already live in their
        // canonical pending stores and will restore when focus returns. Only the
        // session record is needed here, so skip the trace the workspace route would read.
        do {
            let session = try await apiClient.getSessionRecord(sessionId: sessionId)
            applyFetchedSessionState(session)
        } catch {
            logger.error("Failed to refresh session \(sessionId): \(error)")
        }

        // 4. Ask server for freshest state once the active stream is connected.
        if streamAttached, wsClient?.status == .connected {
            try? await requestState()
        }
    }
}
