import Foundation
import Observation
import os.log

private let log = Logger(subsystem: AppIdentifiers.subsystem, category: "Action")

/// What one `/reload` reports back: it ran, or the line the timeline shows for why
/// it did not. A surface that cannot raise the toast prints the same words.
enum ReloadOutcome: Equatable {
    case reloaded
    case failed(String)
}

/// Handles user actions in the chat: sending prompts, stopping the agent,
/// model/thinking changes, and session management.
///
/// Extracted from the chat screen to keep it focused on composition.
/// Owns the stop state and action dispatch.
@MainActor @Observable
final class ChatActionHandler {
    // MARK: - Stop State

    private(set) var isStopping = false
    private(set) var isSending = false
    private(set) var reconnectFailureMessage: String?
    /// The last send was refused with a code the app answers itself (`TurnRefusalNotice`):
    /// shown above the composer, where the refused message is back, until the next send.
    private(set) var turnRefusal: TurnRefusalNotice?
    /// Set when the chat leaves (`cleanup()`), cleared by the next send. Leaving
    /// closes the chat's stream, which fails a just-sent turn's ack wait.
    private(set) var hasLeftChat = false

    /// Test seam: override async task launch to simulate scheduling races.
    var _launchTaskForTesting: (((@escaping @MainActor () async -> Void)) -> Void)?

    /// Test seam: override stop-turn transport.
    var _sendStopForTesting: ((ServerConnection) async throws -> Void)?

    private static let sessionNameMaxLength = 48

    /// True while a send waits for the focused stream to (re)bind before dispatch.
    private(set) var isAwaitingSendReadiness = false

    /// Turn-ack never uses the composer caption; the optimistic user bubble is
    /// dispatch confirmation. Only the pre-dispatch reconnect wait is shown, so
    /// the kept draft reads as "connecting" rather than stuck.
    var sendProgressText: String? {
        isAwaitingSendReadiness ? "Connecting…" : nil
    }

    /// Last turn whose frame was sent but never acknowledged. An identical resend
    /// (same session, text, attachments, context) from this chat screen reuses
    /// its clientTurnId (`turn(for:)`), so the server's existing turn dedupe can recognize it.
    /// Bounded guarantee: held only by this handler (lost when the screen goes
    /// away) and only effective while the server still caches that turn id for
    /// the live session. User copy therefore promises nothing about duplicates.
    private struct UnconfirmedTurn: Equatable {
        let sessionId: String
        /// As its frame said it; nil for one sent while the agent rested.
        let behavior: StreamingBehavior?
        let message: String
        let attachments: [ChatAttachmentRef]?
        let context: [PromptContextItem]?
        let clientTurnId: String
    }

    private var unconfirmedTurn: UnconfirmedTurn?

    // MARK: - Prompt / Steer

    /// Send a user prompt or steer the running agent.
    ///
    /// Returns the input text to restore on failure, or empty string on success.
    func sendPrompt(
        text: String,
        attachments: [ChatAttachmentRef],
        context: [PromptContextItem] = [],
        optimisticDisplayText: String? = nil,
        optimisticImages: [ImageAttachment] = [],
        isBusy: Bool,
        busyStreamingBehavior: StreamingBehavior = .steer,
        connection: ServerConnection,
        reducer: TimelineReducer,
        sessionId: String,
        sessionStore: SessionStore? = nil,
        sessionManager: ChatSessionManager? = nil,
        onDispatchStarted: (() -> Void)? = nil,
        onSendSucceeded: (() -> Void)? = nil,
        onAsyncFailure: ((_ text: String, _ attachments: [ChatAttachmentRef], _ error: Error) -> Void)? = nil,
        onNeedsReconnect: (() -> Void)? = nil
    ) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty || !context.isEmpty else { return text }
        guard !isSending else { return text }

        isSending = true
        hasLeftChat = false
        // Dispatch needs this chat's own live focused socket, re-checked inside
        // the task right before sending. Otherwise the stream is (re)bound first
        // and nothing is dispatched or shown as sent until it is ready.
        let readinessStore = sessionStore ?? connection.sessionStore
        let isReadyAtTap = sessionManager?.isReadyForTurnDispatch ?? true
        let sendAttachments = attachments.isEmpty ? nil : attachments
        let sendContext = context.isEmpty ? nil : context

        if isBusy {
            AppHaptics.impact(style: .soft)

            let queuedAttachments = sendAttachments
            let queuedKind: MessageQueueKind = busyStreamingBehavior == .steer ? .steer : .followUp
            let commandName = busyStreamingBehavior == .steer ? "steer" : "follow_up"
            let firstTurn = turn(
                sessionId: sessionId,
                behavior: busyStreamingBehavior,
                message: trimmed,
                attachments: queuedAttachments,
                context: sendContext,
                connection: connection
            )
            let queueTurnId = firstTurn.id
            let enqueueOptimisticItem = {
                connection.messageQueueStore.enqueueOptimisticItem(
                    for: sessionId,
                    kind: queuedKind,
                    message: trimmed,
                    attachments: queuedAttachments,
                    context: sendContext,
                    optimisticImages: optimisticImages.isEmpty ? nil : optimisticImages,
                    id: queueTurnId
                )
            }
            let preDispatchQueueItem = isReadyAtTap ? enqueueOptimisticItem() : nil

            launchTask { @MainActor in
                self.beginSendTracking()
                defer { self.isSending = false }
                if let readinessError = await self.awaitSendReadiness(
                    sessionManager,
                    connection: connection,
                    sessionStore: readinessStore
                ) {
                    if let preDispatchQueueItem {
                        connection.messageQueueStore.removeQueuedItem(
                            for: sessionId,
                            kind: queuedKind,
                            id: preDispatchQueueItem.id,
                            messageFallback: trimmed
                        )
                    }
                    self.failNotDispatched(
                        command: commandName,
                        error: readinessError,
                        sessionId: sessionId,
                        reducer: reducer
                    )
                    onAsyncFailure?(text, attachments, readinessError)
                    return
                }
                let optimisticQueueItem = preDispatchQueueItem ?? enqueueOptimisticItem()
                onDispatchStarted?()

                var turn = firstTurn

                do {
                    // `isBusy` is this chat's cached status, so the turn may end
                    // before the server sees this send. A prompt with a streaming
                    // behavior is steered or queued while the turn streams and
                    // prompted normally once it ended, where a bare steer or
                    // follow_up would be refused. Either way the queue update below replaces
                    // the optimistic item with the server's queue, which holds it
                    // only when queued, and the server paints the user row (classic:
                    // `queue_item_started` when queued, `message_end` when prompted;
                    // durable: the replica's committed user entry).
                    func send(_ turn: (id: String, behavior: StreamingBehavior?)) async throws {
                        try await connection.sendPrompt(trimmed, attachments: queuedAttachments, context: sendContext, streamingBehavior: turn.behavior, clientTurnId: turn.id, sessionIdOverride: sessionId)
                    }
                    do {
                        try await send(turn)
                    } catch SendAckError.rejected where turn.behavior == nil {
                        // The first never got there, and a server takes no bare prompt while its agent works.
                        self.clearUnconfirmedTurn(clientTurnId: turn.id)
                        turn = (UUID().uuidString, busyStreamingBehavior)
                        try await send(turn)
                    }
                    self.clearUnconfirmedTurn(clientTurnId: turn.id)
                    onSendSucceeded?()
                    let queueStore = connection.messageQueueStore
                    if queueStore.isConversationQueue(sessionId) {
                        // The replica's `pi.inbox` shows the input; no `get_queue` needed.
                        queueStore.optimisticItemDelivered(
                            optimisticQueueItem.id, kind: queuedKind, message: trimmed, for: sessionId
                        )
                    } else {
                        Task { @MainActor in
                            try? await connection.requestMessageQueue(sessionIdOverride: sessionId)
                        }
                    }
                } catch {
                    if self.wasDeliveredBeforeChatLeft(error) {
                        onSendSucceeded?()
                        return
                    }
                    connection.messageQueueStore.removeQueuedItem(
                        for: sessionId,
                        kind: queuedKind,
                        id: optimisticQueueItem.id,
                        messageFallback: trimmed
                    )
                    self.recordUnconfirmedTurnIfNeeded(
                        error,
                        sessionId: sessionId,
                        behavior: turn.behavior,
                        message: trimmed,
                        attachments: queuedAttachments,
                        context: sendContext,
                        clientTurnId: turn.id
                    )
                    let errorPrefix = BusySendWords(hasPlaces: connection.hasPlaces).action(busyStreamingBehavior)
                    log.error("SEND \(commandName, privacy: .public) FAILED: \(error.localizedDescription, privacy: .public)")
                    ClientLog.error(
                        "Action",
                        "SEND \(commandName) FAILED",
                        metadata: ["sessionId": sessionId, "error": error.localizedDescription]
                    )
                    if Self.isReconnectableSendError(error) {
                        onNeedsReconnect?()
                    }
                    onAsyncFailure?(text, attachments, error)
                    self.showSendFailure(error, prefix: "\(errorPrefix) failed", sessionId: sessionId, reducer: reducer)
                }
            }
        } else {
            AppHaptics.impact(style: .light)
            let turn = turn(
                sessionId: sessionId,
                behavior: nil,
                message: trimmed,
                attachments: sendAttachments,
                context: sendContext,
                connection: connection
            )

            launchTask { @MainActor in
                self.beginSendTracking()
                if let readinessError = await self.awaitSendReadiness(
                    sessionManager,
                    connection: connection,
                    sessionStore: readinessStore
                ) {
                    self.failNotDispatched(
                        command: "prompt",
                        error: readinessError,
                        sessionId: sessionId,
                        reducer: reducer
                    )
                    onAsyncFailure?(text, attachments, readinessError)
                    self.isSending = false
                    return
                }

                let optimisticText = optimisticDisplayText ?? trimmed
                let messageId: ChatItem.ID? = if !optimisticText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !attachments.isEmpty || !context.isEmpty {
                    reducer.appendUserMessage(optimisticText, images: optimisticImages, context: context)
                } else {
                    nil
                }
                // Same turn as the optimistic row. Deferring this left the
                // sent draft in the composer until the ack, which can take
                // seconds after the message is already visible.
                onDispatchStarted?()
                do {
                    try await connection.sendPrompt(trimmed, attachments: sendAttachments, context: sendContext, streamingBehavior: turn.behavior, clientTurnId: turn.id, sessionIdOverride: sessionId)
                    self.clearUnconfirmedTurn(clientTurnId: turn.id)
                    onSendSucceeded?()
                } catch {
                    if self.wasDeliveredBeforeChatLeft(error) {
                        onSendSucceeded?()
                        self.isSending = false
                        return
                    }
                    self.recordUnconfirmedTurnIfNeeded(
                        error,
                        sessionId: sessionId,
                        behavior: turn.behavior,
                        message: trimmed,
                        attachments: sendAttachments,
                        context: sendContext,
                        clientTurnId: turn.id
                    )
                    log.error("SEND prompt FAILED: \(error.localizedDescription, privacy: .public)")
                    ClientLog.error(
                        "Action",
                        "SEND prompt FAILED",
                        metadata: ["sessionId": sessionId, "error": error.localizedDescription]
                    )
                    if Self.isReconnectableSendError(error) {
                        onNeedsReconnect?()
                    }
                    onAsyncFailure?(text, attachments, error)
                    if let messageId {
                        reducer.removeItem(id: messageId)
                    }
                    self.showSendFailure(error, prefix: "Failed to send", sessionId: sessionId, reducer: reducer)
                }

                self.isSending = false
            }
        }

        return ""
    }

    func shareSession(
        connection: ServerConnection,
        reducer: TimelineReducer,
        sessionId: String,
        redactionPolicy: ShareSessionRedactionPolicy = .recommended,
        onDispatchStarted: (() -> Void)? = nil,
        onSendSucceeded: (() -> Void)? = nil,
        onAsyncFailure: (() -> Void)? = nil,
        onNeedsReconnect: (() -> Void)? = nil
    ) {
        guard !isSending else { return }
        isSending = true

        launchTask { @MainActor in
            self.beginSendTracking()
            defer { self.isSending = false }
            onDispatchStarted?()

            do {
                guard let published = try await connection.shareSession(
                    redactionPolicy: redactionPolicy.normalized
                ) else {
                    throw CommandRequestError.rejected(
                        command: "share_session",
                        reason: "server returned an empty response"
                    )
                }

                connection.extensionToast = Self.shareSessionToastMessage(
                    link: published.link,
                    redaction: published.redaction
                )
                onSendSucceeded?()
            } catch {
                log.error("SHARE session FAILED: \(error.localizedDescription, privacy: .public)")
                ClientLog.error(
                    "Action",
                    "SHARE session FAILED",
                    metadata: ["sessionId": sessionId, "error": error.localizedDescription]
                )
                if Self.isReconnectableSendError(error) {
                    onNeedsReconnect?()
                }
                onAsyncFailure?()
                reducer.process(
                    .error(sessionId: sessionId, message: "Share failed: \(error.localizedDescription)")
                )
            }
        }
    }

    private static func shareSessionToastMessage(
        link: SharedSessionLink,
        redaction: ShareSessionRedactionReport?
    ) -> String {
        var lines = [
            "Share URL: \(link.shareURL)",
            "Gist: \(link.gistURL)",
        ]

        guard let redaction, redaction.totalReplacements > 0 else {
            lines.append("Redaction: none")
            return lines.joined(separator: "\n")
        }

        lines.append("Redaction: \(redaction.totalReplacements) replacements")
        for finding in redaction.findings.prefix(5) {
            var detail = "• \(finding.kind)×\(finding.count) → \(finding.replacement)"
            if let sample = finding.samples.first, !sample.isEmpty {
                detail += " (\(sample))"
            }
            lines.append(detail)
        }

        if redaction.findings.count > 5 {
            lines.append("• … \(redaction.findings.count - 5) more")
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Bash

    // MARK: - Resume

    private(set) var isResuming = false

    /// Resume a stopped session via the REST endpoint, then reconnect the WS stream.
    func resumeSession(
        connection: ServerConnection,
        reducer: TimelineReducer,
        sessionStore: SessionStore,
        sessionManager: ChatSessionManager,
        sessionId: String
    ) {
        guard !isResuming else { return }
        isResuming = true

        Task { @MainActor in
            defer { isResuming = false }

            guard let api = connection.apiClient else {
                reducer.process(.error(sessionId: sessionId, message: "No connection available"))
                return
            }

            guard let routeScope = sessionStore.routeScope(for: sessionId) else {
                reducer.process(.error(sessionId: sessionId, message: "Missing session route context"))
                return
            }

            do {
                let updated = try await api.resumeSession(
                    scope: routeScope,
                    sessionId: sessionId
                )
                sessionStore.upsert(updated)

                // Trigger reconnect which will now open the WS since session is no longer stopped
                sessionManager.reconnect()
            } catch {
                reducer.process(.error(
                    sessionId: sessionId,
                    message: "Resume failed: \(error.localizedDescription)"
                ))
            }
        }
    }

    // MARK: - Stop

    func stop(
        connection: ServerConnection,
        reducer: TimelineReducer,
        sessionStore: SessionStore,
        sessionManager: ChatSessionManager,
        sessionId: String
    ) {
        Task { @MainActor in
            _ = await self.stopAndAwait(
                connection: connection,
                reducer: reducer,
                sessionStore: sessionStore,
                sessionManager: sessionManager,
                sessionId: sessionId
            )
        }
    }

    @discardableResult
    func stopAndAwait(
        connection: ServerConnection,
        reducer: TimelineReducer,
        sessionStore: SessionStore,
        sessionManager: ChatSessionManager,
        sessionId: String
    ) async -> Bool {
        guard connection.isFocusedSession(sessionId) else {
            reducer.process(
                .error(
                    sessionId: sessionId,
                    message: "Failed to stop: \(WebSocketError.notConnected.localizedDescription)"
                )
            )
            return false
        }

        isStopping = true

        do {
            if let sendStopHook = self._sendStopForTesting {
                try await sendStopHook(connection)
            } else {
                try await connection.sendStop(sessionIdOverride: sessionId)
            }
        } catch {
            isStopping = false
            reducer.process(.error(sessionId: sessionId, message: "Failed to stop: \(error.localizedDescription)"))
            return false
        }

        // Stop-turn must never escalate to stop-session automatically.
        // If graceful stop fails, server emits stop_failed and the session
        // remains alive for the next prompt.
        sessionManager.reconcileAfterStop(connection: connection, sessionStore: sessionStore)
        return true
    }

    /// Reset stop state when session leaves busy.
    func resetStopState() {
        isStopping = false
        reconnectFailureMessage = nil
    }

    // MARK: - Model / Thinking / Context

    func setThinking(
        _ level: ThinkingLevel,
        connection: ServerConnection,
        reducer: TimelineReducer,
        sessionId: String,
        persist: Bool = false
    ) {
        if persist, connection.sessionStore.sessions.first(where: { $0.id == sessionId })?.supportsPersistingDefaults == false {
            reducer.process(
                .error(sessionId: sessionId, message: SessionRuntimeKind.persistUnsupportedMessage)
            )
            return
        }
        Task {
            do {
                try await connection.setThinkingLevel(level, persist: persist)
                try? await connection.requestState()
            } catch {
                reducer.process(.error(sessionId: sessionId, message: "Failed to set thinking: \(error.localizedDescription)"))
            }
        }
    }

    func compact(
        connection: ServerConnection,
        reducer: TimelineReducer,
        sessionId: String,
        onSendSucceeded: (() -> Void)? = nil,
        onAsyncFailure: (() -> Void)? = nil
    ) {
        Task { @MainActor in
            // Show immediate "Compacting context..." indicator before the server responds.
            reducer.process(.compactionStart(sessionId: sessionId, reason: "manual"))
            do {
                try await connection.compact()
                onSendSucceeded?()
                try? await connection.requestState()
            } catch {
                onAsyncFailure?()
                // The row has no compaction to end, so drop it before the error.
                reducer.process(.compactionAbandoned(sessionId: sessionId))
                reducer.process(.error(sessionId: sessionId, message: "Compact failed: \(error.localizedDescription)"))
            }
        }
    }

    /// The composer's toast and the Context panel's status line say one thing.
    static let reloadSuccessMessage = "Reloaded tools, extensions, skills, and prompts."

    func reloadResources(
        connection: ServerConnection,
        reducer: TimelineReducer,
        sessionStore: SessionStore,
        sessionId: String,
        onSendSucceeded: (() -> Void)? = nil,
        onAsyncFailure: (() -> Void)? = nil
    ) {
        Task { @MainActor in
            _ = await performReload(
                connection: connection,
                reducer: reducer,
                sessionStore: sessionStore,
                sessionId: sessionId,
                onSendSucceeded: onSendSucceeded,
                onAsyncFailure: onAsyncFailure
            )
        }
    }

    /// The one `/reload` sequence: reload the runtime, refresh state and slash
    /// commands, announce it, and report a refusal on the timeline. The composer
    /// wraps it in a task for its submission; the Context panel awaits it to reload
    /// its own stats afterwards and prints the outcome itself.
    ///
    /// `announcesSuccess: false` leaves `extensionToast` alone: the toast is a sheet
    /// presented from the app root, which a surface that is already presenting (the
    /// Context panel) never sees, so that surface reports the success in its own list.
    /// A failure still reaches the timeline, which is the session's record.
    @discardableResult
    func performReload(
        connection: ServerConnection,
        reducer: TimelineReducer,
        sessionStore: SessionStore,
        sessionId: String,
        announcesSuccess: Bool = true,
        onSendSucceeded: (() -> Void)? = nil,
        onAsyncFailure: (() -> Void)? = nil
    ) async -> ReloadOutcome {
        do {
            try await connection.reloadResources()
            onSendSucceeded?()
            try? await connection.requestState()
            if let session = sessionStore.sessions.first(where: { $0.id == sessionId }) {
                await connection.refreshSlashCommands(for: session, force: true)
            }
            if announcesSuccess {
                connection.extensionToast = Self.reloadSuccessMessage
            }
            return .reloaded
        } catch {
            onAsyncFailure?()
            let message = "Reload failed: \(error.localizedDescription)"
            reducer.process(.error(sessionId: sessionId, message: message))
            return .failed(message)
        }
    }

    func setModel(
        _ model: ModelInfo,
        connection: ServerConnection,
        reducer: TimelineReducer,
        sessionStore: SessionStore,
        sessionId: String,
        persist: Bool = false
    ) {
        let session = sessionStore.sessions.first(where: { $0.id == sessionId })
        if persist, session?.supportsPersistingDefaults == false {
            reducer.process(
                .error(sessionId: sessionId, message: SessionRuntimeKind.persistUnsupportedMessage)
            )
            return
        }
        let previousModel = session?.model
        let fullModelId = model.id.hasPrefix("\(model.provider)/")
            ? model.id
            : "\(model.provider)/\(model.id)"

        // Optimistic update
        if var optimistic = session {
            optimistic.model = fullModelId
            sessionStore.upsert(optimistic)
        }

        Task { @MainActor in
            do {
                let modelId: String
                if model.id.hasPrefix("\(model.provider)/") {
                    modelId = String(model.id.dropFirst(model.provider.count + 1))
                } else {
                    modelId = model.id
                }

                try await connection.setModel(
                    provider: model.provider, modelId: modelId, sessionId: sessionId, persist: persist
                )
            } catch {
                // Another device can have switched while the AI sharing question was up.
                if var rollback = sessionStore.sessions.first(where: { $0.id == sessionId }),
                   rollback.model == fullModelId {
                    rollback.model = previousModel
                    sessionStore.upsert(rollback)
                }
                // Not Now: the person chose to stay on the old model.
                let declined = (error as? AISharingRequiredError).map { !$0.afterAllow } ?? false
                if !declined {
                    reducer.process(.error(sessionId: sessionId, message: "Failed to set model: \(error.localizedDescription)"))
                }
            }
            // After a failure too: the model rolled back to can be one an earlier switch only hoped for.
            try? await connection.requestState()
        }
    }

    /// Runs a card's action with the picked model (`run_card_action`); the server
    /// switches the session's model, says so in the chat, and retries the failed run.
    /// A failed run often leaves its session stopped: it resumes first, as Resume does.
    func runCardAction(
        entry: Int,
        action: String,
        model: String,
        connection: ServerConnection,
        reducer: TimelineReducer,
        sessionStore: SessionStore,
        sessionManager: ChatSessionManager,
        sessionId: String
    ) {
        Task { @MainActor in
            do {
                if sessionStore.session(id: sessionId)?.status == .stopped {
                    guard let api = connection.apiClient,
                          let routeScope = sessionStore.routeScope(for: sessionId) else {
                        throw WebSocketError.notConnected
                    }
                    sessionStore.upsert(try await api.resumeSession(scope: routeScope, sessionId: sessionId))
                    sessionManager.reconnect()
                }
                try await connection.runCardAction(entry: entry, action: action, model: model)
                try? await connection.requestState()
            } catch {
                reducer.process(.error(sessionId: sessionId, message: "Failed to switch model: \(error.localizedDescription)"))
            }
        }
    }

    func rename(
        _ name: String,
        connection: ServerConnection,
        reducer: TimelineReducer,
        sessionStore: SessionStore,
        sessionId: String
    ) {
        guard let normalized = Self.normalizeSessionName(name) else { return }

        let session = sessionStore.sessions.first(where: { $0.id == sessionId })
        let previousName = session?.name

        // Optimistic update
        if var optimistic = session {
            optimistic.name = normalized
            sessionStore.upsert(optimistic)
        }

        Task { @MainActor in
            do {
                try await connection.setSessionName(normalized, sessionId: sessionId)
            } catch {
                if var rollback = sessionStore.sessions.first(where: { $0.id == sessionId }) {
                    rollback.name = previousName
                    sessionStore.upsert(rollback)
                }
                reducer.process(.error(sessionId: sessionId, message: "Rename failed: \(error.localizedDescription)"))
            }
        }
    }

    // MARK: - Helpers

    /// Normalize a name the user typed: first line, strip wrapping quotes and trailing punctuation, cap length.
    static func normalizeSessionName(_ raw: String?) -> String? {
        guard var title = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }

        // Take first line only
        if let newline = title.firstIndex(of: "\n") {
            title = String(title[..<newline])
        }

        // Strip "Title:" prefix LLMs sometimes add
        title = title.replacingOccurrences(
            of: #"(?i)^title\s*:\s*"#, with: "", options: .regularExpression
        )

        // Strip wrapping quotes and trailing punctuation
        title = title.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`\u{201c}\u{201d}\u{2018}\u{2019}[]() "))
        title = title.trimmingCharacters(in: CharacterSet(charactersIn: ".,:;!?"))

        // Collapse whitespace
        title = title.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")

        // Cap length at word boundary
        if title.count > sessionNameMaxLength {
            let endIndex = title.index(title.startIndex, offsetBy: sessionNameMaxLength)
            title = String(title[..<endIndex])
            if let lastSpace = title.lastIndex(where: { $0.isWhitespace }) {
                title = String(title[..<lastSpace])
            }
            title = title.trimmingCharacters(in: CharacterSet(charactersIn: ".,:;!?- "))
        }

        return title.isEmpty ? nil : title
    }

    /// A new turn, or the last one again when nobody confirmed that same message: often the agent has begun on it by
    /// then, and it now goes to a busy one. A server with places knows a turn by its id alone. An Oppi server compares
    /// its whole frame and refuses the id with another `behavior`, so there the frame goes again as it was; only a
    /// change between the two busy ways is the person's own, and a new turn.
    private func turn(
        sessionId: String,
        behavior: StreamingBehavior?,
        message: String,
        attachments: [ChatAttachmentRef]?,
        context: [PromptContextItem]?,
        connection: ServerConnection
    ) -> (id: String, behavior: StreamingBehavior?) {
        guard let last = unconfirmedTurn, last.sessionId == sessionId, last.message == message,
              last.attachments == attachments, last.context == context else { return (UUID().uuidString, behavior) }
        if last.behavior == behavior || connection.hasPlaces { return (last.clientTurnId, behavior) }
        guard last.behavior == nil || behavior == nil else { return (UUID().uuidString, behavior) }
        return (last.clientTurnId, last.behavior)
    }

    private func recordUnconfirmedTurnIfNeeded(
        _ error: Error,
        sessionId: String,
        behavior: StreamingBehavior?,
        message: String,
        attachments: [ChatAttachmentRef]?,
        context: [PromptContextItem]?,
        clientTurnId: String
    ) {
        guard error is TurnSendUnconfirmedError else { return }
        unconfirmedTurn = UnconfirmedTurn(
            sessionId: sessionId,
            behavior: behavior,
            message: message,
            attachments: attachments,
            context: context,
            clientTurnId: clientTurnId
        )
    }

    /// The turn frame reached the socket and only this chat's own leave lost
    /// the ack (leaving closes its stream). Treat it as sent: failing it kept the
    /// delivered message as the chat's draft, and reopening the chat showed it
    /// again. A network failure while the chat is open still fails the send.
    private func wasDeliveredBeforeChatLeft(_ error: Error) -> Bool {
        hasLeftChat && error is TurnSendUnconfirmedError
    }

    private func clearUnconfirmedTurn(clientTurnId: String) {
        if unconfirmedTurn?.clientTurnId == clientTurnId {
            unconfirmedTurn = nil
        }
    }

    /// Validate this chat's focused stream immediately before dispatch, waiting
    /// for it when needed. Returns the error when it never became ready; nothing
    /// was sent in that case.
    ///
    /// `sessionManager` stayed optional: ChatViewController, the only production sender,
    /// always passes its runtime. With no runtime there is no focus claim to
    /// validate, so the send relies on the transport's own pre-dispatch checks
    /// (no focused session or socket fails fast as never dispatched). That keeps
    /// the dispatch/ack unit tests independent of a scripted chat runtime.
    private func awaitSendReadiness(
        _ sessionManager: ChatSessionManager?,
        connection: ServerConnection,
        sessionStore: SessionStore
    ) async -> Error? {
        guard let sessionManager, !sessionManager.isReadyForTurnDispatch else { return nil }
        isAwaitingSendReadiness = true
        defer { isAwaitingSendReadiness = false }
        do {
            try await sessionManager.ensureReadyForSend(
                connection: connection,
                sessionStore: sessionStore
            )
            return nil
        } catch {
            return error
        }
    }

    private func failNotDispatched(
        command: String,
        error: Error,
        sessionId: String,
        reducer: TimelineReducer
    ) {
        log.error("SEND \(command, privacy: .public) NOT DISPATCHED: \(error.localizedDescription, privacy: .public)")
        ClientLog.error(
            "Action",
            "SEND \(command) NOT DISPATCHED",
            metadata: ["sessionId": sessionId, "error": error.localizedDescription]
        )
        reducer.process(.error(
            sessionId: sessionId,
            message: "Not sent: \(error.localizedDescription) Your message is still in the composer."
        ))
    }

    private static func sendFailureMessage(_ error: Error, prefix: String) -> String {
        if error is TurnSendUnconfirmedError {
            return "Couldn't confirm your message was delivered. It's still in the composer; check the conversation before sending it again."
        }
        // The server's own words, without the command's name.
        if case SendAckError.rejected(_, let reason?, _) = error, !reason.isEmpty { return "\(prefix): \(reason)" }
        return "\(prefix): \(error.localizedDescription)"
    }

    /// A refusal the server names becomes the notice above the composer, in the app's words;
    /// any other failure is an error row with the reason.
    private func showSendFailure(_ error: Error, prefix: String, sessionId: String, reducer: TimelineReducer) {
        if let refusal = TurnRefusalNotice(sendError: error) {
            turnRefusal = refusal
            return
        }
        reducer.process(.error(sessionId: sessionId, message: Self.sendFailureMessage(error, prefix: prefix)))
    }

    private func beginSendTracking() {
        reconnectFailureMessage = nil
        turnRefusal = nil
        isSending = true
    }

    func clearReconnectFailure() {
        reconnectFailureMessage = nil
    }

    private func launchTask(_ operation: @escaping @MainActor () async -> Void) {
        if let launchHook = _launchTaskForTesting {
            launchHook(operation)
            return
        }

        Task { @MainActor in
            await operation()
        }
    }

    private static func isReconnectableSendError(_ error: Error) -> Bool {
        if let unconfirmed = error as? TurnSendUnconfirmedError {
            return isReconnectableSendError(unconfirmed.underlying)
        }
        if let wsError = error as? WebSocketError {
            switch wsError {
            case .notConnected, .sendTimeout:
                return true
            case .encodingFailed:
                return false
            }
        }

        if let ackError = error as? SendAckError {
            switch ackError {
            case .timeout(let command):
                return command != "prompt"
            case .rejected:
                return false
            }
        }

        return false
    }

    // MARK: - Cleanup

    func cleanup() {
        reconnectFailureMessage = nil
        turnRefusal = nil
        isSending = false
        isAwaitingSendReadiness = false
        hasLeftChat = true
    }
}
