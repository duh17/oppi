import Foundation

/// The server did not take an answer, and says why in words for the person.
struct AskAnswerRefused: LocalizedError {
    let words: String
    var errorDescription: String? { words }
}

// MARK: - Ask lifecycle helpers

extension ServerConnection {

    func storeAskRequest(
        _ ask: AskRequest,
        for sessionId: String,
        isFocusedSession: Bool,
        isReplay: Bool = false
    ) {
        let inserted = askRequestStore.set(ask, for: sessionId)
        if inserted, isReplay {
            replayedAskIds.insert(ask.id)
        }
        if let workspaceId = attentionWorkspaceId(
            explicitWorkspaceId: ask.workspaceId,
            sessionId: sessionId
        ) {
            syncWorkspaceSummary(workspaceId: workspaceId)
        }
        if inserted {
            notePushDiscoveryMoment()
            if !isReplay {
                notifyAskIfNeeded(ask, for: sessionId)
            }
        }
        if isFocusedSession {
            // The agent is blocked waiting for user input, so silence is expected.
            silenceWatchdog.stop()
        }
    }

    func notifyAskIfNeeded(_ ask: AskRequest, for sessionId: String) {
        let requestId = ask.id
        AttentionNotificationService.shared.notifyAskIfNeeded(
            ask,
            serverId: currentServerId,
            activeSessionId: focusedSessionId,
            hidesQuestionText: askTextIsLocked(ask),
            isStillPending: { [weak self] in
                self?.askRequestStore.contains(id: requestId, for: sessionId) ?? false
            }
        )
    }

    /// A locked session, workspace, or server never puts question text in
    /// Oppi's notification, unlocked or not: the banner outlives the unlock. Nor
    /// does one this device can't place while something of its server is locked.
    func askTextIsLocked(_ ask: AskRequest) -> @MainActor () -> Bool {
        alertTextIsLocked(sessionId: ask.sessionId, workspaceId: ask.workspaceId)
    }

    /// The same for any local alert about a session.
    func alertTextIsLocked(sessionId: String, workspaceId: String?, parentSessionIds: [String] = []) -> @MainActor () -> Bool {
        let locks = scopedLocks
        guard let serverId = currentServerId else { return { locks.mayLockUnknownScope } }
        let known = sessionStore.session(id: sessionId)
        var target = ScopedLockTarget.session(
            serverId: serverId,
            workspaceId: known?.workspaceId ?? workspaceId,
            sessionId: sessionId,
            parentSessionIds: known?.parentSessionId.map { [$0] } ?? parentSessionIds,
            isIncognito: known?.ephemeral == true
        )
        target.unplacedIn = known == nil ? "alert" : nil
        return { [target] in locks.hidesContentOutsideApp(target) }
    }

    func syncActiveAskWorkspaceSummary() {
        guard let focusedSessionId,
              let restored = askRequestStore.pending(for: focusedSessionId) else { return }
        if let workspaceId = attentionWorkspaceId(
            explicitWorkspaceId: restored.workspaceId,
            sessionId: focusedSessionId
        ) {
            syncWorkspaceSummary(workspaceId: workspaceId)
        }
    }

    func clearAskState(for sessionId: String?) {
        guard let sessionId else {
            if let focusedSessionId {
                clearAskState(for: focusedSessionId)
            }
            return
        }

        let explicitWorkspaceId = askRequestStore.pending(for: sessionId)?.workspaceId
        let removedWorkspaceId = attentionWorkspaceId(
            explicitWorkspaceId: explicitWorkspaceId,
            sessionId: sessionId
        )
        askRequestStore.remove(for: sessionId)
        AttentionNotificationService.shared.cancelAskNotification(sessionId: sessionId)

        if let removedWorkspaceId {
            syncWorkspaceSummary(workspaceId: removedWorkspaceId)
        }
    }

    /// Apply an authoritative session-scoped `/dialogs` snapshot.
    ///
    /// A successful response replaces pending ask cards for this session only.
    /// It does not schedule a new local notification: the caller just opened
    /// this session, and a failure path must not have cleared in-memory asks.
    func applySessionDialogsSnapshot(
        sessionId: String,
        workspaceId: String?,
        dialogs: [ExtensionUIRequest.DialogSnapshot]
    ) {
        let requests = dialogs.map { snapshot in
            ExtensionUIRequest.fromDialogSnapshot(
                snapshot,
                sessionId: sessionId,
                workspaceId: workspaceId
            )
        }
        let asks = requests.compactMap(\.askRequest)

        askRequestStore.remove(for: sessionId)
        for ask in asks {
            _ = askRequestStore.set(ask, for: sessionId)
        }

        AttentionNotificationService.shared.cancelAskNotification(sessionId: sessionId)

        if let workspaceId = attentionWorkspaceId(
            explicitWorkspaceId: workspaceId ?? asks.first?.workspaceId,
            sessionId: sessionId
        ) {
            syncWorkspaceSummary(workspaceId: workspaceId)
        }
    }

    /// HTTP repair for pending ask cards after a notification or deep-link open.
    ///
    /// Network failures leave the in-memory ask queue untouched. An empty 200
    /// clears only this session, unless a newer store write superseded the fetch.
    func hydrateSessionDialogs(sessionId: String) async {
        let revision = askRequestStore.revision
        let workspaceId = sessionReentryWorkspaceId(for: sessionId)
        do {
            let response: APIClient.SessionDialogsResponse
            if let fetchHook = _getSessionDialogsForTesting {
                response = try await fetchHook(sessionId)
            } else if let apiClient {
                response = try await apiClient.getSessionDialogs(sessionId: sessionId)
            } else {
                return
            }
            // Live settlement/replacement, another snapshot, or a server switch
            // wins over this older HTTP read. Fence before any store/UI effects.
            guard askRequestStore.revision == revision else { return }
            applySessionDialogsSnapshot(
                sessionId: sessionId,
                workspaceId: workspaceId,
                dialogs: response.dialogs
            )
        } catch {
            recordRefreshEvent(
                "session_dialogs.hydrate_failed",
                level: .warning,
                metadata: Self.refreshErrorMetadata(error)
            )
        }
    }

    func clearAskRequest(id requestId: String, isReplay: Bool = false) {
        replayedAskIds.remove(requestId)
        let removals = askRequestStore.remove(id: requestId)
        guard !removals.isEmpty else { return }

        var removedWorkspaceIds = Set<String>()
        var changedSessionIds = Set<String>()

        for removal in removals {
            if let workspaceId = attentionWorkspaceId(
                explicitWorkspaceId: removal.request.workspaceId,
                sessionId: removal.sessionId
            ) {
                removedWorkspaceIds.insert(workspaceId)
            }
            changedSessionIds.insert(removal.sessionId)
        }

        for sessionId in changedSessionIds {
            AttentionNotificationService.shared.cancelAskNotification(sessionId: sessionId)
            if let nextAsk = askRequestStore.pending(for: sessionId),
               !isReplay || !replayedAskIds.contains(nextAsk.id) {
                notifyAskIfNeeded(nextAsk, for: sessionId)
            }
        }

        for workspaceId in removedWorkspaceIds {
            syncWorkspaceSummary(workspaceId: workspaceId)
        }
    }

    // MARK: - Sheet-backed extension request lifecycle helpers

    func storeExtensionDialog(
        _ request: ExtensionUIRequest,
        for sessionId: String,
        isFocusedSession: Bool
    ) {
        extensionDialogs.enqueue(request, for: sessionId)
        notePushDiscoveryMoment()
        syncExtensionDialogWorkspaceSummary(sessionId: sessionId, explicitWorkspaceId: request.workspaceId)
        if isFocusedSession {
            // Blocking extension dialogs wait for user input, so silence is expected.
            silenceWatchdog.stop()
        }
    }

    func clearExtensionDialog(for sessionId: String?) {
        guard let sessionId else {
            guard let focusedSessionId else { return }
            if let removed = extensionDialogs.removeQueue(for: focusedSessionId) {
                syncExtensionDialogWorkspaceSummary(sessionId: focusedSessionId, explicitWorkspaceId: removed.first?.workspaceId)
            }
            return
        }

        if let removed = extensionDialogs.removeQueue(for: sessionId) {
            syncExtensionDialogWorkspaceSummary(sessionId: sessionId, explicitWorkspaceId: removed.first?.workspaceId)
        }
    }

    func clearExtensionDialog(id requestId: String) {
        for changed in extensionDialogs.remove(id: requestId) {
            syncExtensionDialogWorkspaceSummary(sessionId: changed.sessionId, explicitWorkspaceId: changed.workspaceId)
        }
    }

    func replaceActiveExtensionDialog(_ request: ExtensionUIRequest, for sessionId: String) {
        extensionDialogs.replaceFirst(request, for: sessionId)
        syncExtensionDialogWorkspaceSummary(sessionId: sessionId, explicitWorkspaceId: request.workspaceId)
    }

    private func syncExtensionDialogWorkspaceSummary(sessionId: String, explicitWorkspaceId: String? = nil) {
        if let workspaceId = attentionWorkspaceId(explicitWorkspaceId: explicitWorkspaceId, sessionId: sessionId) {
            syncWorkspaceSummary(workspaceId: workspaceId)
        }
    }

}
