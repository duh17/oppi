import Foundation
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "Connection")

// MARK: - Message Router

extension ServerConnection {

    /// Handle active-session UI concerns for the focused session.
    ///
    /// Processes connection-level effects (silence watchdog, extension dialogs,
    /// message queue, connected/state handling) that only apply to the session
    /// currently focused by the user.
    ///
    /// Timeline mutations (coalescer/reducer) are handled by the per-session
    /// ChatSessionManager.routeToTimeline() instead.
    func handleActiveSessionUI(
        _ message: ServerMessage,
        sessionId: String,
        storeResult: StoreUpdateResult = .notHandled
    ) {
        guard isFocusedSession(sessionId) else { return }

        switch message {
        case .connected(let session):
            handleConnected(session)

        case .state(let session):
            handleState(session, previousWorkspaceId: storeResult.previousWorkspaceId)
            applyCleanupEffects(for: message, sessionId: sessionId, isFocusedSession: true)

        case .sessionSummary(let summary):
            handleState(summary.session, previousWorkspaceId: storeResult.previousWorkspaceId)
            applyCleanupEffects(for: message, sessionId: sessionId, isFocusedSession: true)

        case .queueState, .queueItemStarted:
            applyQueueEffects(ServerMessageEffects.queueEffects(for: message), sessionId: sessionId)

        case .extensionUIRequest, .extensionUINotification:
            applyUIEffects(ServerMessageEffects.uiEffects(for: message, isFocusedSession: true), sessionId: sessionId)

        case .turnAck(let command, let clientTurnId, let stage, let requestId, _):
            _ = commands.resolveTurnAck(command: command, clientTurnId: clientTurnId, stage: stage, requestId: requestId, requiredStage: MessageSender.turnSendRequiredStage)

        case .gitStatus(let workspaceId, let worktreeId, let status):
            gitStatusStore.handleGitStatusPush(workspaceId: workspaceId, worktreeId: worktreeId, status: status)
            fileIndexStore.invalidate()
            Self.postWorkspaceFilesChanged(
                serverId: currentServerId,
                workspaceId: workspaceId,
                worktreeId: worktreeId
            )

        case .reviewComments(let comments):
            keptReview(sessionId).take(comments)

        case .agentStart:
            silenceWatchdog.start()

        case .agentEnd:
            // Keep monitoring through possible retries until settled.
            break

        case .agentSettled:
            silenceWatchdog.stop()

        case .textDelta, .thinkingDelta, .toolStart, .toolOutput, .toolEnd, .customCard, .conversationStream:
            silenceWatchdog.recordEvent()

        case .error:
            break

        case .extensionUISettled, .sessionEnded, .sessionDeleted, .stopConfirmed:
            applyCleanupEffects(for: message, sessionId: sessionId, isFocusedSession: true)

        default:
            break
        }
    }

    /// Handle connection-level UI concerns for non-focused sessions.
    ///
    /// Keeps ask state coherent for sessions that still receive messages via
    /// notification-level subscription or a non-active per-session continuation.
    func handleInactiveSessionUI(
        _ message: ServerMessage,
        sessionId: String
    ) {
        switch message {
        case .extensionUIRequest, .extensionUINotification:
            applyUIEffects(ServerMessageEffects.uiEffects(for: message, isFocusedSession: false), sessionId: sessionId)

        case .extensionUISettled, .state, .sessionSummary, .sessionEnded, .stopConfirmed, .sessionDeleted:
            applyCleanupEffects(for: message, sessionId: sessionId, isFocusedSession: false)

        default:
            break
        }
    }

    func applyUIEffects(_ effects: ServerMessageUIEffects, sessionId: String) {
        if let request = effects.extensionRequest {
            if let ask = request.askRequest {
                storeAskRequest(ask, for: sessionId, isFocusedSession: effects.isFocusedSession)
            } else {
                storeExtensionDialog(
                    request,
                    for: sessionId,
                    isFocusedSession: effects.isFocusedSession
                )
            }
        }

        if let notification = effects.extensionNotification {
            applyExtensionUINotification(
                notification,
                sessionId: sessionId,
                isActiveSession: effects.isFocusedSession
            )
        }
    }

    func applyQueueEffects(_ effects: ServerMessageQueueEffects, sessionId: String) {
        if let queue = effects.applyQueueState {
            messageQueueStore.apply(queue, for: sessionId)
        }
        if let started = effects.queueItemStarted {
            messageQueueStore.applyQueueItemStarted(
                for: sessionId,
                kind: started.kind,
                item: started.item,
                queueVersion: started.queueVersion
            )
        }
    }

    func applyCleanupEffects(
        for message: ServerMessage,
        sessionId: String,
        isFocusedSession: Bool
    ) {
        applyCleanupEffects(
            ServerMessageEffects.cleanupEffects(
                for: message,
                routedSessionId: sessionId,
                isFocusedSession: isFocusedSession
            )
        )
    }

    func applyCleanupEffects(_ effects: ServerMessageCleanupEffects, isReplay: Bool = false) {
        if effects.stopSilenceWatchdog {
            silenceWatchdog.stop()
        }
        for sessionId in effects.clearAskSessionIds {
            clearAskState(for: sessionId)
        }
        for requestId in effects.clearAskRequestIds {
            clearAskRequest(id: requestId, isReplay: isReplay)
        }
        for sessionId in effects.clearExtensionDialogSessionIds {
            clearExtensionDialog(for: sessionId)
        }
        for requestId in effects.clearExtensionDialogRequestIds {
            clearExtensionDialog(id: requestId)
        }
        for sessionId in effects.clearExtensionSurfaceSessionIds {
            clearExtensionSurface(for: sessionId)
        }
        for sessionId in effects.clearExtensionNotifyChipSessionIds {
            extensionNotifyChipStore.dismiss(sessionId: sessionId)
        }
        for sessionId in effects.clearMessageQueueSessionIds {
            messageQueueStore.clear(sessionId: sessionId)
        }
    }

    // MARK: - Extension Surface

    /// Session-stream frames own editor text and persistent surfaces; the server
    /// replays the surfaces on subscribe. Notify chips come only from app events.
    func applyExtensionUINotification(
        _ notification: ExtensionUINotification,
        sessionId: String,
        isActiveSession: Bool
    ) {
        switch notification.method {
        case "set_editor_text":
            guard isActiveSession, let text = notification.text else { return }
            chatState.stageExtensionEditorText(text: text, sessionId: sessionId)

        case "setStatus",
             "setWidget",
             "setTitle",
             "setWorkingMessage",
             "setWorkingVisible",
             "setWorkingIndicator",
             "setHiddenThinkingLabel",
             "setToolsExpanded":
            extensionSurfaces.apply(notification, sessionId: sessionId)

        default:
            return
        }
    }

    /// App-event notifications are notify chips for any session. The server
    /// keeps surface and editor methods on the session stream, so an older
    /// server's copies here are ignored rather than applied twice.
    func applyAppEventExtensionNotification(_ notification: ExtensionUINotification, sessionId: String) {
        switch notification.method {
        case "set_editor_text",
             "setStatus",
             "setWidget",
             "setTitle",
             "setWorkingMessage",
             "setWorkingVisible",
             "setWorkingIndicator",
             "setHiddenThinkingLabel",
             "setToolsExpanded":
            return

        case "notify":
            applyNotifyChip(
                message: notification.message,
                notifyType: notification.notifyType,
                displayName: notification.extensionDisplayName,
                sessionId: sessionId
            )

        default:
            applyNotifyChip(
                message: notification.message ?? notification.notifyType,
                notifyType: notification.notifyType,
                displayName: notification.extensionDisplayName,
                sessionId: sessionId
            )
        }
    }

    private func applyNotifyChip(
        message: String?,
        notifyType: String?,
        displayName: String?,
        sessionId: String
    ) {
        extensionNotifyChipStore.apply(
            message: message,
            notifyType: notifyType,
            displayName: displayName,
            sessionId: sessionId
        )
    }

    func clearExtensionSurface(for sessionId: String) {
        extensionSurfaces.clear(sessionId: sessionId)
        clearExtensionDialog(for: sessionId)
    }

    // MARK: - Connected / State

    func handleConnected(_ session: Session) {
        // Display versions are scoped to the backend instance. A fresh
        // stream bootstrap may follow a server/backend restart at version 1.
        messageQueueStore.clear(sessionId: session.id)
        sessionStore.upsert(session)
        sessionUsageMetrics.reportIfNeeded(session)
        syncThinkingLevel(from: session)
        scheduleSlashCommandsRefresh(for: session, force: true)
        syncLiveActivityState()
        prefetchModelsIfNeeded()
    }

    /// Handle active-session UI state updates from `.state` messages.
    ///
    /// `previousWorkspaceId` must come from pre-update session context captured
    /// before `applySharedStoreUpdate` upserts the session into the store.
    func handleState(_ session: Session, previousWorkspaceId: String? = nil) {
        // Active-session-only: thinking level, slash commands.
        guard isFocusedSession(session.id) else { return }

        syncThinkingLevel(from: session)
        if previousWorkspaceId != session.workspaceId {
            scheduleSlashCommandsRefresh(for: session, force: true)
        }
    }

    // MARK: - Command Result Routing

    /// Handle command result: resolve waiters, sync UI state, and return
    /// whether the event should be forwarded to the per-session timeline.
    ///
    /// Returns `true` if the command was consumed internally (not a timeline event).
    func handleCommandResult(
        command: String,
        requestId: String?,
        success: Bool,
        data: JSONValue?,
        error: String?,
        sessionId: String
    ) -> Bool {
        // Prompt/steer/follow-up acceptance acks are local send-path control
        // messages, not timeline events. Their waiters resolve at the stream
        // boundary before this semantic handler runs.
        if command == "prompt" || command == "steer" || command == "follow_up" {
            return true
        }

        // Whoever sent the answer hears how it went (`respondToExtensionUI`); one sent without
        // waiting for the result still says why it failed, in the server's own words.
        if command == "extension_ui_response" {
            if !success, requestId == nil, let error { extensionToast = error }
            return true
        }

        if command == "get_queue" || command == "remove_queued_message" {
            let effects = ServerMessageEffects.queueEffectsForCommandResult(
                command: command,
                success: success,
                data: data
            )
            if success, !effects.isEmpty {
                applyQueueEffects(effects, sessionId: sessionId)
            } else if success, data != nil {
                logger.warning("Failed to decode queue command_result for \(command, privacy: .public)")
            }
            return true
        }

        if command == "get_commands" {
            handleSlashCommandsResult(
                requestId: requestId,
                success: success,
                data: data,
                error: error,
                sessionId: sessionId
            )
            return true
        }

        syncThinkingLevelFromCommand(command: command, success: success, data: data)

        // Boundary-correlated command results are control-plane responses. They
        // have already resolved their waiter; keep them out of the timeline.
        if requestId != nil {
            return true
        }

        // Uncorrelated command results may still be useful as timeline/debug
        // events, so let the caller forward them to the per-session coalescer.
        return false
    }

    func syncThinkingLevelFromCommand(command: String, success: Bool, data: JSONValue?) {
        guard success, command == "set_thinking_level" else {
            return
        }

        if let levelStr = data?.objectValue?["level"]?.stringValue,
           let level = ThinkingLevel(rawValue: levelStr) {
            chatState.thinkingLevel = level
        }
    }

    // MARK: - Live Activity Sync

    func syncLiveActivityState() {
        guard let currentServerId else { return }
        LiveActivityManager.shared.sync(connectionId: currentServerId, sessions: sessionStore.sessions)
    }

    // MARK: - Model Cache

    func prefetchModelsIfNeeded() {
        guard !chatState.modelsCacheReady else { return }
        chatState.modelPrefetchTask?.cancel()
        chatState.modelPrefetchTask = Task { @MainActor [weak self] in
            guard let self, let api = self.apiClient else { return }
            do {
                self.chatState.apply(try await api.modelCatalog())
            } catch {
                logger.warning("Model prefetch failed: \(error.localizedDescription)")
            }
        }
    }
}
