import Foundation

// MARK: - Global App Event Routing

extension ServerConnection {
    /// Route a global app event directly to app/store surfaces.
    ///
    /// This path is intentionally separate from focused-session timeline routing.
    /// Do not convert these events into `ServerMessage` or feed them to
    /// `ChatSessionManager.routeToTimeline(...)` / `TimelineReducer`.
    func handleAppEvent(_ event: AppEventMessage, isReplay: Bool = false) {
        switch event {
        case .connected(_, let snapshotRequired):
            replayedAskIds.removeAll()
            // A resumed handshake replays every request and settlement it missed, so the
            // approvals are read again only when their last read is out or failed.
            if snapshotRequired || !pairingApprovals.isCurrent {
                Task { await refreshPairingApprovals() }
            }
            // Read again on every handshake: a pin's status (a file or folder gone or back, a
            // workspace deleted) and a stream's viewer count change with no event. Session rows,
            // panes, and the chat menu say Pin or Unpin, so the list is read now.
            if pinsAvailable, let apiClient {
                ThingNames.shared.refresh()
                Task { await pins.refresh(api: apiClient) }
            }
            liveStreams.noteChanged(api: apiClient)
            // A new socket has declared nothing yet: the server asks only an app that did.
            if let currentServerId {
                ThingHomes.shared.connected(to: currentServerId)
                RenderPreviewController.shared.streamConnected(serverId: currentServerId)
                PhoneToolsRelay.shared.streamConnected(serverId: currentServerId)
            }

        case .sessionCreated(let sessionId, let workspaceId, _, let summary):
            sessionStore.forgetDeletion(of: sessionId)
            applyAppEventSummary(summary, workspaceId: workspaceId)

        case .sessionImported(_, let workspaceId, _, let summary),
             .sessionDiscovered(_, let workspaceId, _, let summary),
             .sessionSummary(_, let workspaceId, _, let summary):
            applyAppEventSummary(summary, workspaceId: workspaceId)

        case .sessionDeleted(let sessionId, let workspaceId, _):
            removeSessionFromAppEvent(event, sessionId: sessionId, workspaceId: workspaceId)
            // A pinned session's pin reads Not found now; the server says so on the next read.
            if pins.pins.contains(where: { $0.target.sessionId == sessionId }), let apiClient {
                Task { await pins.refresh(api: apiClient) }
            }

        case .sessionEnded(let sessionId, _, _, _):
            // Its stopped `session_summary` came first and carries the status.
            clearSessionScopedAppEventState(for: event, sessionId: sessionId)

        case .stopRequested:
            // The server's session_summary carries the authoritative status.
            break

        case .stopConfirmed(let sessionId, _, _, _, _):
            clearSessionScopedAppEventState(for: event, sessionId: sessionId)

        case .stopFailed:
            break

        case .sessionError(let sessionId, _, _, _, _, let fatal):
            if fatal {
                clearSessionScopedAppEventState(for: event, sessionId: sessionId)
            }

        case .extensionUIRequest(let request, let workspaceId, _):
            var routedRequest = request
            if routedRequest.workspaceId == nil {
                routedRequest.workspaceId = workspaceId
            }
            if let ask = routedRequest.askRequest {
                storeAskRequest(
                    ask,
                    for: routedRequest.sessionId,
                    isFocusedSession: isFocusedSession(routedRequest.sessionId),
                    isReplay: isReplay
                )
            } else {
                storeExtensionDialog(
                    routedRequest,
                    for: routedRequest.sessionId,
                    isFocusedSession: isFocusedSession(routedRequest.sessionId)
                )
            }

        case .extensionUISettled(_, let sessionId, let workspaceId, _):
            applyCleanupEffects(ServerMessageEffects.cleanupEffects(for: event), isReplay: isReplay)
            if let workspaceId {
                syncWorkspaceSummary(workspaceId: workspaceId)
            } else if let resolvedWorkspaceId = sessionStore.workspaceId(for: sessionId) {
                syncWorkspaceSummary(workspaceId: resolvedWorkspaceId)
            }

        case .extensionUINotification(let notification, let sessionId, _, _):
            applyAppEventExtensionNotification(notification, sessionId: sessionId)

        case .requestWaiting(let request):
            guard !isReplay else { break }
            AttentionNotificationService.shared.notifyRequestIfNeeded(
                request, serverId: currentServerId, activeSessionId: focusedSessionId,
                hidesText: alertTextIsLocked(
                    sessionId: request.sessionId, workspaceId: request.workspaceId, parentSessionIds: request.parentSessionIds ?? []
                )
            )

        case .requestSettled(let id):
            AttentionNotificationService.shared.cancelRequestNotification(id: id)

        case .workspaceGitChanged(let workspaceId, let worktreeId, _, _, _):
            invalidateWorkspaceCaches(workspaceId: workspaceId, worktreeId: worktreeId)
            refreshWorkspaceSidebarGitSummary(workspaceId: workspaceId, worktreeId: worktreeId)

        case .workspacesChanged:
            // A workspace made or changed elsewhere (another device, the CLI, a
            // mirrored terminal) is named in panes, pins and session rows at once.
            Task { await refreshWorkspaceCatalog(force: true) }

        case .pinsChanged(let revision, _):
            pins.noteChanged(revision: revision, api: apiClient)

        case .featuresChanged:
            // Every surface that reads `offers(_:)` follows the new capabilities.
            Task { await refreshStreamCapabilities() }
            // Live Streams on or off changes what the stream list answers.
            liveStreams.noteChanged(api: apiClient)

        case .liveStreamsChanged:
            liveStreams.noteChanged(api: apiClient)

        case .pairingApprovalRequested(_, let approval):
            pairingApprovals.upsert(approval)

        case .pairingApprovalSettled(_, let approvalId, _):
            pairingApprovals.remove(id: approvalId)

        case .renderRequested(let requestId, _):
            if let currentServerId {
                RenderPreviewController.shared.requested(serverId: currentServerId, requestId: requestId)
            }

        case .renderSettled(let requestId, _, _):
            if let currentServerId {
                RenderPreviewController.shared.settled(serverId: currentServerId, requestId: requestId)
            }

        case .phoneMCP(let message, _):
            // One JSON-RPC message for this socket's phone tools MCP session.
            if let currentServerId {
                PhoneToolsRelay.shared.received(serverId: currentServerId, message: message)
            }

        case .ignored:
            break
        }
    }

    func refreshPairingApprovals() async {
        guard offersPairingApprovals else { return }
        let fetch: (() async throws -> [PendingPairingApproval])?
        if let testFetch = _listPairingApprovalsForTesting {
            fetch = testFetch
        } else if let apiClient {
            fetch = { try await apiClient.listPairingApprovals() }
        } else {
            fetch = nil
        }
        await pairingApprovals.refresh(using: fetch)
    }

    func approvePairingApproval(_ approval: PendingPairingApproval) async throws {
        guard let apiClient else { throw APIError.invalidResponse }
        let signature = try PairingApprovalSigning.signatureBase64URL(
            key: try loadDeviceKey(),
            approvalId: approval.id,
            keyThumbprint: approval.keyThumbprint
        )
        try await apiClient.approvePairingApproval(id: approval.id, signature: signature)
        pairingApprovals.remove(id: approval.id)
    }

    func respondToExtensionUI(
        routeScope: SessionRouteScope,
        sessionId: String,
        id: String,
        payload: ExtensionUIResponsePayload
    ) async throws {
        guard let apiClient else { throw APIError.invalidResponse }
        try await apiClient.sendExtensionUIResponse(
            scope: routeScope,
            sessionId: sessionId,
            id: id,
            payload: payload
        )
        clearExtensionDialog(id: id)
        clearAskRequest(id: id)
    }

    private func applyAppEventSummary(_ summary: SessionSummary, workspaceId: String?) {
        var normalized = summary
        if normalized.workspaceId == nil,
           let workspaceId,
           !workspaceId.isEmpty {
            normalized.workspaceId = workspaceId
        }
        let previous = sessionStore.session(id: normalized.id)
        let previousWorkspaceId = previous?.workspaceId
        sessionStore.applySummary(normalized)
        rememberSessionParent(normalized.session)
        // A background session that stops running reaches here, not the focused stream.
        if previous?.status.isRunning == true, normalized.session.status.isTerminal {
            notePushDiscoveryMoment()
        }
        syncScreenAwake()
        if let previousWorkspaceId, previousWorkspaceId != normalized.workspaceId {
            syncWorkspaceSummary(workspaceId: previousWorkspaceId)
        }
        if let workspaceId = normalized.workspaceId {
            syncWorkspaceSummary(workspaceId: workspaceId)
        }
        syncLiveActivityState()
    }

    private func removeSessionFromAppEvent(
        _ event: AppEventMessage,
        sessionId: String,
        workspaceId: String?
    ) {
        let deletedSession = sessionStore.session(id: sessionId)
        let resolvedWorkspaceId = workspaceId ?? deletedSession?.workspaceId
        removeSession(sessionId)
        if let currentServerId {
            forgetDeletedSession(sessionId, record: deletedSession, serverId: currentServerId)
        }
        clearSessionScopedAppEventState(for: event, sessionId: sessionId)
        syncScreenAwake()
        if let resolvedWorkspaceId {
            syncWorkspaceSummary(workspaceId: resolvedWorkspaceId)
        }
        syncLiveActivityState()
    }

    /// Takes a workspace this device deleted, with its sessions, out of the lists and off the disk, then
    /// forgets its lock. In that order: a chat still listed, or stored for a start without the server,
    /// must not stand there without it. `drafts` names older chats no list holds any more. A chat that
    /// moved to another workspace keeps everything.
    func forgetDeletedWorkspace(
        _ workspaceId: String,
        serverId: String,
        drafts: ComposerDraftStore,
        locks: ScopedLockService
    ) async {
        let sessions = sessionStore.sessions
        // The locks read these from the lists, which are about to lose them.
        locks.rememberParents(serverId: serverId, sessions: sessions)
        let hadIncognito = sessions.contains { $0.workspaceId == workspaceId && $0.ephemeral == true }
        let moved = Set(sessions.lazy.filter { ($0.workspaceId ?? workspaceId) != workspaceId }.map(\.id))
        let sessionIds = sessionStore.removeSessions(inWorkspaceIds: [workspaceId])
            .union(drafts.clearDrafts(serverID: serverId, workspaceID: workspaceId, except: moved))
            .union(locks.lockedSessionIds(serverId: serverId, workspaceId: workspaceId))
        await timelineCache.dropSessions(sessionIds, inWorkspace: workspaceId, except: moved, serverId: serverId)
        locks.forgetWorkspace(
            serverId: serverId, workspaceId: workspaceId, sessionIds: Array(sessionIds), hadIncognito: hadIncognito
        )
    }

    /// Whether a search hit is of a chat or workspace deleted since the server was asked: its lock is
    /// gone, so the hit would show what it hid. An archived chat keeps its lock, and stays a hit.
    func isDeleted(_ hit: SessionSearchResult, askedAt: Date) -> Bool {
        sessionStore.wasDeleted(hit.workspaceId, after: askedAt)
            || (deletesSessionsPermanently && sessionStore.wasDeleted(hit.sessionId, after: askedAt))
    }

    /// Takes a session its server no longer lists off this device's disk, then forgets its lock and hands
    /// it to the session's direct children. In that order: what is still stored of it when the app dies
    /// or starts without its server must come back locked. Only where gone means deleted: an archived
    /// session keeps its lock and its trace, and only leaves the stored list.
    /// `record` is what this device had loaded of it.
    @discardableResult
    func forgetDeletedSession(_ sessionId: String, record: Session?, serverId: String) -> Task<Void, Never> {
        let isDeleted = deletesSessionsPermanently
        let children = isDeleted ? sessionStore.sessions.filter { $0.parentSessionId == sessionId } : []
        let cache = timelineCache
        let locks = scopedLocks
        let deletedAt = Date()
        return Task {
            await cache.dropSessions([sessionId], serverId: serverId, keepsTraces: !isDeleted, at: deletedAt)
            guard isDeleted else { return }
            locks.forgetSession(
                serverId: serverId,
                sessionId: sessionId,
                parentSessionId: record?.parentSessionId,
                directChildren: children
            )
        }
    }

    /// Drops a session this device knows is gone (the server deleted it, or
    /// this device did), and tells the window, which takes its routes off
    /// every pane (`SceneNavigation.removeSessionRoute`). A list refresh that
    /// no longer holds a session does not count: the list is a window of
    /// recent sessions, so an older one falls out of it without being
    /// deleted, and a pane still showing it looks it up on its own server.
    func removeSession(_ sessionId: String) {
        sessionStore.remove(id: sessionId)
        guard let currentServerId else { return }
        Self.postSessionDeleted(serverId: currentServerId, sessionId: sessionId)
    }

    /// Tells the windows `sessionId` on `serverId` is gone, for an owner that
    /// dropped it from its store itself (an Incognito chat's end).
    static func postSessionDeleted(serverId: String, sessionId: String) {
        NotificationCenter.default.post(
            name: sessionDeletedNotification,
            object: nil,
            userInfo: ["serverId": serverId, "sessionId": sessionId]
        )
    }

    static let sessionDeletedNotification = Notification.Name("ServerConnection.sessionDeleted")

    /// Tells the windows `workspaceId` on `serverId` is gone: a catalog read
    /// that succeeded no longer lists it (`WorkspaceStore.loadServer`). The
    /// window leaves it as it does after this device's own delete
    /// (`SceneNavigation.leaveDeletedWorkspace`).
    static func postWorkspaceDeleted(serverId: String, workspaceId: String) {
        NotificationCenter.default.post(
            name: workspaceDeletedNotification,
            object: nil,
            userInfo: ["serverId": serverId, "workspaceId": workspaceId]
        )
    }

    static let workspaceDeletedNotification = Notification.Name("ServerConnection.workspaceDeleted")

    /// Posted when a workspace's files changed on the server (`workspace_git_changed`
    /// or a `git_status` push), so open viewers can revalidate in place.
    static let workspaceFilesChangedNotification = Notification.Name("ServerConnection.workspaceFilesChanged")

    static func postWorkspaceFilesChanged(
        serverId: String?,
        workspaceId: String,
        worktreeId: String?
    ) {
        var userInfo: [AnyHashable: Any] = ["workspaceId": workspaceId]
        if let serverId { userInfo["serverId"] = serverId }
        if let worktreeId { userInfo["worktreeId"] = worktreeId }
        NotificationCenter.default.post(
            name: workspaceFilesChangedNotification,
            object: nil,
            userInfo: userInfo
        )
    }

    /// What a pane can offer while this connection's server is unreachable
    /// (`PaneConnectionStatus.unreachable`). A server can be tried
    /// again unless it refused this device's pairing.
    var unreachableRemedy: PaneConnectionRemedy { devicePairing == .rejected ? .pairAgain : .retry }

    private func clearSessionScopedAppEventState(for event: AppEventMessage, sessionId: String) {
        applyCleanupEffects(ServerMessageEffects.cleanupEffects(for: event))
        sessionUsageMetrics.forget(sessionId: sessionId)
    }

    private func refreshWorkspaceSidebarGitSummary(
        workspaceId: String,
        worktreeId: String?
    ) {
        let normalizedWorktreeId = worktreeId?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedWorktreeId == nil || normalizedWorktreeId == WorkspaceWorktree.mainId else {
            return
        }
        let testFetch = _getWorkspaceGitSummaryForTesting
        guard testFetch != nil || apiClient != nil else { return }

        let generation = (workspaceGitSummaryRefreshGeneration[workspaceId] ?? 0) &+ 1
        workspaceGitSummaryRefreshGeneration[workspaceId] = generation
        workspaceGitSummaryRefreshTasks[workspaceId]?.cancel()
        let debounce = workspaceGitSummaryRefreshDebounce

        workspaceGitSummaryRefreshTasks[workspaceId] = Task { @MainActor [weak self, apiClient, testFetch] in
            do {
                try await Task.sleep(for: debounce)
                guard let self,
                      !Task.isCancelled,
                      self.workspaceGitSummaryRefreshGeneration[workspaceId] == generation else {
                    return
                }
                let fetched: WorkspaceGitSummary
                if let testFetch {
                    fetched = try await testFetch(workspaceId)
                } else if let apiClient {
                    fetched = try await apiClient.getWorkspaceGitSummary(workspaceId: workspaceId)
                } else {
                    return
                }
                guard !Task.isCancelled,
                      self.workspaceGitSummaryRefreshGeneration[workspaceId] == generation else {
                    return
                }
                self.workspaceStore.updateGitSummary(
                    fetched.isGitRepo ? fetched : nil,
                    workspaceId: workspaceId
                )
                self.workspaceGitSummaryRefreshTasks.removeValue(forKey: workspaceId)
            } catch is CancellationError {
                // A newer invalidation owns the next compact refresh.
            } catch {
                guard let self,
                      self.workspaceGitSummaryRefreshGeneration[workspaceId] == generation else {
                    return
                }
                self.workspaceGitSummaryRefreshTasks.removeValue(forKey: workspaceId)
                self.recordRefreshEvent(
                    "workspace_git_summary.refresh_failed",
                    level: .warning,
                    metadata: Self.refreshErrorMetadata(error)
                )
            }
        }
    }

    private func invalidateWorkspaceCaches(workspaceId: String, worktreeId: String? = nil) {
        gitStatusStore.invalidate(workspaceId: workspaceId, worktreeId: worktreeId, apiClient: apiClient)
        fileIndexStore.invalidate(workspaceId: workspaceId)
        if let serverId = currentServerId {
            Task { await FileBrowserCache.shared.invalidateWorkspaceCaches(for: workspaceId, serverId: serverId) }
        }
        Self.postWorkspaceFilesChanged(
            serverId: currentServerId,
            workspaceId: workspaceId,
            worktreeId: worktreeId
        )
    }
}
