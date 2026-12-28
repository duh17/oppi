import UIKit

// The chat's session and turn actions: model and thinking, resume, rename,
// sharing, tree navigation, and forks.

extension ChatViewController {
    var hasShareSlashCommand: Bool {
        chatState.slashCommands.contains { command in
            command.name.caseInsensitiveCompare("share") == .orderedSame
        }
    }

    func handleModelSelection(_ model: ModelInfo) {
        // A card's Switch model runs on the server, which switches and retries: picking
        // the current model retries too.
        if let cardAction = self.model.modelPickerCardAction {
            self.model.modelPickerCardAction = nil
            let modelId = ModelSwitchPolicy.fullModelID(for: model)
            AppPreferences.RecentModels.record(modelId)
            Task {
                // The retry gives the whole conversation to the picked model's provider.
                guard await AISharingConsentPrompt.requestModelSharing(
                    modelId: modelId, serverId: resolvedServerId, connection: connection, from: self
                ) else { return }
                actionHandler.runCardAction(
                    entry: cardAction.entry,
                    action: cardAction.action,
                    model: modelId,
                    connection: connection,
                    reducer: reducer,
                    sessionStore: sessionStore,
                    sessionManager: sessionManager,
                    sessionId: sessionId
                )
            }
            return
        }
        switch ModelSwitchPolicy.decision(
            currentModel: session?.model,
            selectedModel: model,
            messageCount: session?.messageCount ?? 0
        ) {
        case .unchanged:
            return
        case .applyImmediately:
            applyModelSelection(model)
        }
    }

    func applyModelSelection(_ model: ModelInfo) {
        AppPreferences.RecentModels.record(ModelSwitchPolicy.fullModelID(for: model))
        actionHandler.setModel(
            model,
            connection: connection,
            reducer: reducer,
            sessionStore: sessionStore,
            sessionId: sessionId
        )
    }

    /// A card's action, by kind: `pickModel` opens the model picker at the button, and
    /// the choice goes to the server's `run_card_action` for that card's entry;
    /// `reviewRequest` opens the page of the request it names, as the Inbox does.
    func runCardAction(itemID: String, action: TraceEventPresentation.Action, from source: UIView) {
        switch action.kind {
        case TraceEventPresentation.Action.pickModel:
            guard let entry = Int(itemID) else { return }
            model.openModelPicker(from: source, cardAction: (entry, action.id))
        case TraceEventPresentation.Action.reviewRequest:
            review(request: action.id)
        default: break
        }
    }

    private func review(request: String) {
        let (connection, sessionId) = (connection, sessionId)
        let about = connection.currentServerId.map {
            connection.scopedLocks.contentTarget(serverId: $0, sessionId: sessionId, workspaceId: session?.workspaceId)
        }
        let send = {
            _ = Task {
                do {
                    try await connection.respondToExtensionUI(id: request, sessionId: sessionId, payload: .cancelled)
                } catch {
                    connection.extensionToast = String(localized: "Couldn\u{2019}t decline: \(error.localizedDescription)")
                }
            }
        }
        // Asked first: a chat has no Undo for it, as the Inbox does.
        let decline = PageButton(title: String(localized: "Decline"), meaning: .careful, identifier: "requestApproval.decline") { [weak self] in
            guard let self else { return }
            Confirmation(
                title: String(localized: "Decline this request?"), actionTitle: String(localized: "Decline"), style: .alert,
                actionIdentifier: "requestApproval.decline.confirm"
            ).present(from: self, anchor: nil, onConfirm: send)
        }
        Router.push(RequestApprovalViewController(
            request: request, connection: connection, about: about, locks: connection.scopedLocks, others: [decline]
        ), from: self)
    }

    func setThinking(_ level: ThinkingLevel) {
        actionHandler.setThinking(
            level,
            connection: connection,
            reducer: reducer,
            sessionId: sessionId
        )
    }

    func saveThinkingAsDefault() {
        actionHandler.setThinking(
            chatState.thinkingLevel,
            connection: connection,
            reducer: reducer,
            sessionId: sessionId,
            persist: true
        )
    }

    func resumeSession() {
        actionHandler.resumeSession(
            connection: connection,
            reducer: reducer,
            sessionStore: sessionStore,
            sessionManager: sessionManager,
            sessionId: sessionId
        )
    }

    func rename(to name: String) {
        actionHandler.rename(
            name,
            connection: connection,
            reducer: reducer,
            sessionStore: sessionStore,
            sessionId: sessionId
        )
    }

    /// The title menu's Copy Session ID: this session's id, for a command line
    /// or another device.
    func copySessionID() {
        UIPasteboard.general.string = sessionId
    }

    /// The title menu's Edit Agent opens the Agent this session launched with, on
    /// the same page the Agents list pushes, and Pi's page for a session launched
    /// without one.
    func openSessionAgentPage() {
        guard let root else { return }
        switch assistantIdentityPresentation {
        case .agent:
            guard let agentId = session?.launch?.agentId, !agentId.isEmpty else { return }
            Router.push(AgentPages.page(root: root, agentId: agentId) { _ in }, from: screen)
        case .globalAvatar:
            Router.push(PiAgentDetailViewController(root: root), from: screen)
        }
    }

    func shareSessionFromTitleMenu() {
        guard hasShareSlashCommand else {
            reducer.process(
                .error(sessionId: sessionId, message: "Share command is not enabled for this workspace.")
            )
            return
        }

        shareReview.reset()
        showPanel(.share)
    }

    func sendShareSlashCommand(
        clearComposer: Bool,
        draftClearance: ChatComposerDraftController.SubmissionDraftClearance
    ) {
        guard hasShareSlashCommand else {
            reducer.process(
                .error(sessionId: sessionId, message: "Share command is not enabled for this workspace.")
            )
            return
        }

        let policy = AppPreferences.Share.redactionPolicy
        let submission: ChatComposerDraftController.SubmissionSnapshot?
        if clearComposer {
            guard let startedSubmission = beginComposerSubmission(
                draftClearance: draftClearance
            ) else { return }
            submission = startedSubmission
        } else {
            submission = nil
        }

        shareSession(redactionPolicy: policy, submission: submission)
    }

    func scheduleSharePreflight() {
        let connection = connection
        shareReview.schedulePreflight { policy in
            try await connection.prepareShareSession(redactionPolicy: policy)
        }
    }

    func cancelSharePreflight() {
        shareReview.cancelPreflight()
    }

    func publishSessionWithCurrentRedactionPolicy() {
        let policy = shareReview.policy.normalized

        AppPreferences.Share.setRedactionPolicy(policy)
        cancelSharePreflight()
        closePanel(.share)

        shareSession(redactionPolicy: policy, submission: nil)
    }

    /// Shares through the title menu's sheet or the `/share` command. Only the
    /// command has a composer submission to settle.
    private func shareSession(
        redactionPolicy: ShareSessionRedactionPolicy,
        submission: ChatComposerDraftController.SubmissionSnapshot?
    ) {
        let sessionManagerRef = sessionManager
        actionHandler.shareSession(
            connection: connection,
            reducer: reducer,
            sessionId: sessionId,
            redactionPolicy: redactionPolicy,
            onSendSucceeded: { [weak self] in
                guard let submission else { return }
                ChatComposerDraftController.completeSubmission(submission, on: self?.composerDraftController)
                self?.dismissKeyboardAfterSuccessfulComposerSubmissionIfIdle()
            },
            onAsyncFailure: { [weak self] in
                guard let submission else { return }
                self?.composerDraftController.failSubmission(submission)
            },
            onNeedsReconnect: {
                sessionManagerRef.reconnect()
            }
        )
    }

    // MARK: - Tree navigation and forks

    enum TreeNavigationError: LocalizedError {
        case sessionNotReady
        case navigationCancelled
        case navigationAborted
        case historyReloadFailed

        var errorDescription: String? {
            switch self {
            case .sessionNotReady:
                return "Wait for the current turn to finish before navigating the tree."
            case .navigationCancelled:
                return "Tree navigation was cancelled before switching branches."
            case .navigationAborted:
                return "Tree navigation was aborted before switching branches."
            case .historyReloadFailed:
                return "Switched branches, but failed to reload timeline history."
            }
        }
    }

    /// Shared by the outline callback and mounted navigation regression tests.
    /// Loading stays in the chat; the timeline receives only the selected ID.
    /// `loadTarget` reports whether history now holds the target. A target that never
    /// loaded gets no scroll: its jump could never land, and while pending it kept the
    /// timeline from following the live tail.
    static func selectOutlineTimelineEntry(
        _ targetID: String,
        items: [ChatItem],
        scrollController: ChatScrollController,
        loadTarget: @escaping @MainActor () async -> Bool
    ) {
        if items.contains(where: { $0.id == targetID }) {
            scrollController.scrollTargetID = targetID
            return
        }
        Task { @MainActor in
            guard await loadTarget() else { return }
            scrollController.scrollTargetID = targetID
        }
    }

    func navigateFromTree(_ request: SessionTreeNavigationRequest) async throws {
        guard session?.status == .ready else {
            throw TreeNavigationError.sessionNotReady
        }

        let result = try await connection.navigateTree(
            targetId: request.targetId,
            summarize: request.summarize,
            customInstructions: request.customInstructions,
            replaceInstructions: request.replaceInstructions,
            label: request.label
        )

        if result.cancelled {
            throw TreeNavigationError.navigationCancelled
        }

        if result.aborted == true {
            throw TreeNavigationError.navigationAborted
        }

        let historyReloaded = await sessionManager.forceHistoryReload(
            connection: connection,
            sessionStore: sessionStore
        )

        guard historyReloaded else {
            throw TreeNavigationError.historyReloadFailed
        }

        let viewUpdate = TreeNavigationViewUpdate.from(
            targetId: request.targetId,
            editorText: result.editorText,
            showComposer: model.showComposer
        )

        scrollController.scrollTargetID = viewUpdate.scrollTargetID
        composerDraftController.replaceMessage(
            text: viewUpdate.inputText,
            repoPointers: [],
            pendingAttachments: []
        )

        if viewUpdate.shouldFocusComposer {
            composer.requestFocus()
        }
    }

    func forkFromMessage(_ entryId: String) {
        guard let workspaceId = session?.workspaceId, !workspaceId.isEmpty else {
            reducer.process(.error(sessionId: sessionId, message: "Missing workspace context for fork."))
            return
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                let forked = try await self.connection.forkIntoNewSessionFromTimelineEntry(
                    entryId,
                    sourceSessionId: self.sessionId,
                    workspaceId: workspaceId
                )

                let title = forked.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                let displayName = title.flatMap { $0.isEmpty ? nil : $0 } ?? "Session \(forked.id.prefix(8))"
                self.reducer.appendSystemEvent("Fork created as new session: \(displayName)")

                self.pushChat(sessionId: forked.id, workspaceId: forked.workspaceId ?? workspaceId)
            } catch {
                self.reducer.process(.error(sessionId: self.sessionId, message: "Fork failed: \(error.localizedDescription)"))
            }
        }
    }
}
