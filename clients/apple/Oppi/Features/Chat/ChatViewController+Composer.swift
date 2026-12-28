import UIKit

// The chat's composer: the draft modes (message, Ask answer, review comment),
// voice and Live Voice, review comments, and the send path.

extension ChatViewController {
    static func resolvedComposerMode(
        hasReviewComment: Bool,
        hasAskRequest: Bool
    ) -> ChatComposerDraftController.Mode {
        if hasReviewComment { return .reviewComment }
        if hasAskRequest { return .ask }
        return .message
    }

    /// Shared by the viewer destination and composer callback.
    /// Accept only if the message-mode draft actually stored the attachment.
    @discardableResult
    static func deliverCanvasToComposer(
        attachment: PendingAttachment,
        recognizedText _: String,
        draftController: ChatComposerDraftController
    ) -> Bool {
        var nextAttachments = draftController.pendingAttachments
        if !nextAttachments.contains(where: { $0.id == attachment.id }) {
            nextAttachments.append(attachment)
        }
        return draftController.setPendingAttachments(nextAttachments)
            && draftController.pendingAttachments.contains(where: { $0.id == attachment.id })
    }

    static func resolvedComposerAskRequest(
        _ askRequest: AskRequest?,
        hasReviewComment: Bool
    ) -> AskRequest? {
        hasReviewComment ? nil : askRequest
    }

    /// Whether the host runs session command `type`; if not, says so for the typed `command`
    /// and keeps the draft, sending nothing (`capabilities.sessionCommands`).
    private func hostRuns(_ type: String, typed command: String) -> Bool {
        guard connection.runsSessionCommand(type) else {
            reducer.process(.error(sessionId: sessionId, message: "\(command) is not available on this server."))
            return false
        }
        return true
    }

    static func localSlashCommand(for text: String) -> LocalSlashCommand? {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let compact = compactSlashCommand(in: normalized) {
            return compact
        }
        let commands: [(String, LocalSlashCommand)] = [
            ("/reload", .reload), ("/share", .share), ("/review-comments", .reviewComments),
        ]
        return commands.first { normalized.caseInsensitiveCompare($0.0) == .orderedSame }?.1
    }

    /// `/compact` alone, or `/compact <instructions>`: the rest of the first word must be
    /// whitespace or the end, so `/compaction` and `/compact` mid-text stay messages.
    private static func compactSlashCommand(in normalized: String) -> LocalSlashCommand? {
        let name = "/compact"
        guard normalized.count >= name.count,
              String(normalized.prefix(name.count)).caseInsensitiveCompare(name) == .orderedSame else {
            return nil
        }
        let rest = normalized.dropFirst(name.count)
        guard rest.isEmpty || rest.first?.isWhitespace == true else { return nil }
        let instructions = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        return .compact(customInstructions: instructions.isEmpty ? nil : instructions)
    }

    /// The server's commands, and the built-in `/compact` while the host compacts (`hostCompacts`).
    static func availableSlashCommands(from serverCommands: [SlashCommand], hostCompacts: Bool = true) -> [SlashCommand] {
        guard hostCompacts, !serverCommands.contains(where: {
            $0.name.caseInsensitiveCompare("compact") == .orderedSame
        }) else {
            return serverCommands
        }

        return serverCommands + [SlashCommand(
            name: "compact",
            description: "Compact context",
            source: .builtin
        )]
    }

    /// The composer writes its text here; the mode decides which draft it edits.
    func setComposerText(_ newText: String) {
        let mode = Self.resolvedComposerMode(
            hasReviewComment: model.activeReviewCommentRequest != nil,
            hasAskRequest: activeComposerAskRequest != nil
        )
        let before = composerDraftController.text
        composerDraftController.updateVisibleText(newText, for: mode)
        // The list `connected` fetched may have failed or come back empty; opening the
        // slash panel on an empty list asks again instead of offering only `/compact`.
        if Self.opensSlashPanel(from: before, to: composerDraftController.text),
           chatState.slashCommands.isEmpty,
           let session {
            connection.scheduleSlashCommandsRefresh(for: session, force: false)
        }
    }

    /// Puts `words` a view offers (MCP Apps' `ui/message`) into the message field, after what is there, for the person
    /// to read, change and send. False while the field is another's, or a message is on its way.
    func takeDraft(_ words: String) -> Bool {
        let mode = Self.resolvedComposerMode(
            hasReviewComment: model.activeReviewCommentRequest != nil,
            hasAskRequest: activeComposerAskRequest != nil
        )
        guard mode == .message, !composerDraftController.isSubmissionInFlight, model.composerTextBeforeRecording == nil else { return false }
        let before = composerDraftController.text
        setComposerText(before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? words : before + "\n\n" + words)
        return true
    }

    private static func opensSlashPanel(from before: String, to after: String) -> Bool {
        guard case .slash = ComposerAutocomplete.context(for: after) else { return false }
        if case .slash = ComposerAutocomplete.context(for: before) { return false }
        return true
    }

    /// Message mode stores an attachment-bar update; a refused non-message
    /// update discards any unreferenced draft files.
    func setComposerPendingAttachments(_ newAttachments: [PendingAttachment]) {
        composerDraftController.setPendingAttachments(newAttachments)
    }

    /// The bar shows the message draft's attachments; an Ask answer or a
    /// review comment carries none.
    var composerVisibleAttachments: [PendingAttachment] {
        composerDraftController.mode == .message ? composerDraftController.pendingAttachments : []
    }

    var availableSlashCommands: [SlashCommand] {
        Self.availableSlashCommands(
            from: chatState.slashCommands,
            hostCompacts: connection.runsSessionCommand("compact")
        )
    }

    private var messageQueueState: MessageQueueState {
        connection.messageQueueStore.queue(for: sessionId)
    }

    var hasQueuedMessages: Bool {
        !messageQueueState.steering.isEmpty || !messageQueueState.followUp.isEmpty
    }

    var showsMessageQueue: Bool {
        hasQueuedMessages || model.messageQueueError != nil
    }

    /// What this chat's server calls the busy send modes.
    var busySendWords: BusySendWords { BusySendWords(hasPlaces: connection.hasPlaces) }

    var messageQueueSurfaceConfiguration: MessageQueueSurfaceConfiguration {
        let canTakeQueue = connection.runsSessionCommand("take_queue")
        let canRemoveQueued = connection.runsSessionCommand("remove_queued_message")
        return MessageQueueSurfaceConfiguration(
            queue: messageQueueState,
            onRemove: canRemoveQueued ? { [weak self] itemId in
                guard let self else { return }
                self.model.messageQueueError = nil
                try await self.connection.removeQueuedMessage(itemId: itemId, sessionIdOverride: self.sessionId)
                // It may be the message whose draft came back: sent again, that is wanted anew.
                self.composerDraftController.forgetUnconfirmedTurn()
            } : nil,
            onEditInComposer: canTakeQueue
                ? { [weak self] in try await self?.restoreQueuedMessagesToComposer() }
                : nil,
            words: busySendWords,
            onEditItem: (!canTakeQueue && canRemoveQueued)
                ? { [weak self] item in try await self?.editQueuedMessageInComposer(item) }
                : nil,
            error: model.messageQueueError,
            onDismissError: { [weak self] in self?.model.messageQueueError = nil }
        )
    }

    /// The session's extension surfaces without the working text. The working
    /// row observes that text itself; reading it here would rerun this screen's
    /// `updateProperties()` on every elapsed-time tick.

    var activeComposerAskRequest: AskRequest? {
        connection.askRequestStore.pending(for: sessionId)
    }

    var composerAskRequest: AskRequest? {
        Self.resolvedComposerAskRequest(
            activeComposerAskRequest,
            hasReviewComment: model.activeReviewCommentRequest != nil
        )
    }

    var hasBlockingExtensionInput: Bool {
        activeComposerAskRequest != nil || connection.extensionDialogs.hasPending(for: sessionId)
    }

    /// Minimum free vertical space above the composer (in points) required to show the chat views
    /// strip above an open (unfolded) inline Ask card. Folded questions always show the strip.
    static let chatViewsMinSpaceAboveOpenAsk: CGFloat = 60

    /// Whether chat view pills stay visible while an inline Ask card is open: only when an inline
    /// Ask card (and no blocking extension dialog) is active — always when the question is folded,
    /// and above an open one whenever the viewport above the composer still has room for the strip.
    var showsChatViewsWithActiveAsk: Bool {
        guard activeComposerAskRequest != nil,
              !connection.extensionDialogs.hasPending(for: sessionId) else { return false }
        if composer.isAskCollapsed { return true }
        guard isViewLoaded, view.bounds.height > 1 else { return true }
        let availableTop = max(view.safeAreaLayoutGuide.layoutFrame.minY, timelineTopOverlap)
        let availableBottom = contentBottomGuide.layoutFrame.maxY > 0
            ? contentBottomGuide.layoutFrame.maxY
            : view.safeAreaLayoutGuide.layoutFrame.maxY
        let availableHeight = availableBottom - availableTop
        let composerHeight = composer.viewIfLoaded?.bounds.height ?? 0
        return availableHeight - composerHeight >= Self.chatViewsMinSpaceAboveOpenAsk
    }

    /// The router review-comment selections reach this chat through. Rebuilt
    /// only when the quick-comment templates change, so the canvas anchor and
    /// the panels keep one router.
    var reviewCommentSelectionRouter: ReviewCommentSelectionRouter {
        let templates = QuickCommentTemplate.quickCommentTemplates(root?.quickCommentTemplateStore.templates ?? [])
        let ids = templates.map(\.id)
        if let cached = cachedReviewCommentRouter, cached.templates == ids {
            return cached.router
        }
        let router = ReviewCommentSelectionRouter(
            dispatchWithPresentation: { [weak self] request, _ in
                self?.handleReviewCommentSelection(request)
            },
            inlineSave: { [weak self] body, request in
                self?.saveReviewComment(body: body, request: request) ?? false
            },
            inlineQuickComments: templates,
            voiceInputManager: voiceInputManager,
            stash: reviewComments
        )
        cachedReviewCommentRouter = (ids, router)
        return router
    }

    // MARK: - Composer actions

    func updateFileSuggestions(query: String?) {
        if let query {
            connection.fetchFileSuggestions(query: query)
        } else {
            connection.clearFileSuggestions()
        }
    }

    private func handleReviewCommentSelection(_ request: ReviewCommentSelectionRequest) {
        model.activeReviewCommentRequest = request
        composerDraftController.setMode(.reviewComment, resetTransientInput: true)
        model.composerTextBeforeRecording = nil
        showMessageField()
        if request.startsDictation { composer.requestDictation(owner: .reviewCommentMenu) }
    }

    func applyQuickCommentTemplate(_ template: QuickCommentTemplate) {
        let text = template.quickCommentText
        guard !text.isEmpty else { return }
        let trimmed = composerDraftController.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            composerDraftController.text = text
        } else if composerDraftController.text.hasSuffix("\n") {
            composerDraftController.text += text
        } else {
            composerDraftController.text += "\n" + text
        }
        showMessageField()
    }

    func cancelReviewCommentInput() {
        model.activeReviewCommentRequest = nil
        synchronizeComposerMode()
        model.composerTextBeforeRecording = nil
    }

    func sendComposerAction(
        draftClearance: ChatComposerDraftController.SubmissionDraftClearance = .afterSuccess
    ) {
        if model.activeReviewCommentRequest != nil {
            sendActiveReviewComment()
        } else {
            // The draft stays in the composer until the person allows the provider. A command
            // the composer runs itself and that sends nothing to a model needs no consent.
            let command = Self.localSlashCommand(for: composerDraftController.text)
            if command?.reachesModelProvider ?? true {
                guard aiSharingAllowed(then: { [weak self] in
                    self?.sendComposerAction(draftClearance: draftClearance)
                }) else { return }
            }
            sendPrompt(draftClearance: draftClearance)
        }
    }

    /// True when this device already allowed every AI service the next send reaches (and
    /// `liveVoice`'s backend for a call), so the send goes on now. Otherwise it asks, sends
    /// nothing, keeps the draft, and runs `retry` only after Allow, or `declined` after Not Now.
    func aiSharingAllowed(
        liveVoice: Bool = false,
        then retry: @escaping @MainActor () -> Void,
        otherwise declined: @escaping @MainActor () -> Void = {}
    ) -> Bool {
        guard let serverId = resolvedServerId else {
            declined()
            return false
        }
        if AISharingConsentPrompt.allowsModelSharing(
            modelId: session?.model, liveVoice: liveVoice, serverId: serverId, connection: connection
        ) {
            return true
        }
        Task { @MainActor [weak self] in
            guard let self, await requestAISharing(liveVoice: liveVoice) else {
                declined()
                return
            }
            retry()
        }
        return false
    }

    /// Asks, when this device has not allowed it yet, for the AI services a send on this
    /// session reaches: its model's provider (with no model yet, the server's default).
    /// `screen` is where the ask shows: the chat, or a sheet over a reader that covers it.
    func requestAISharing(liveVoice: Bool = false, from screen: UIViewController? = nil) async -> Bool {
        await AISharingConsentPrompt.requestModelSharing(
            modelId: session?.model,
            liveVoice: liveVoice,
            serverId: resolvedServerId,
            connection: connection,
            from: screen ?? self
        )
    }

    private static func userRowIDs(in items: [ChatItem]) -> Set<String> {
        Set(items.compactMap { if case .userMessage(let id, _, _, _, _) = $0 { id } else { nil } })
    }

    func stopTurn() {
        // What it stops may be the message whose draft came back: sent again, that is wanted anew.
        composerDraftController.forgetUnconfirmedTurn()
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Such a host keeps a stopped run's waiting messages itself: note which ones waited,
            // stop at once, then bring them back. Also after a Stop that timed out, which the
            // host may still have carried out.
            if self.connection.offersReturnedQueue {
                let draft = self.composerDraftController
                draft.returnedIDs.stopped += self.queuedMessageIDs.subtracting(draft.returnedIDs.stopped).sorted()
                if !draft.returnedIDs.isEmpty { draft.saveToDisk() }
                self.model.userRowsBeforeStop = Self.userRowIDs(in: self.reducer.items)
                await self.actionHandler.stopAndAwait(
                    connection: self.connection, reducer: self.reducer, sessionStore: self.sessionStore,
                    sessionManager: self.sessionManager, sessionId: self.sessionId
                )
                self.bringBackReturnedMessages()
                return
            }
            let abort: @MainActor () async -> Void = { [weak self] in
                guard let self, self.connection.isFocusedSession(self.sessionId) else { return }
                self.actionHandler.stop(
                    connection: self.connection, reducer: self.reducer, sessionStore: self.sessionStore,
                    sessionManager: self.sessionManager, sessionId: self.sessionId
                )
            }
            // Nothing queued, or a host that cannot hand the queue back
            // (`capabilities.sessionCommands`): send a plain Stop. take_queue only exists
            // on newer servers, so requiring it here would leave Stop dead on an older one.
            guard self.hasQueuedMessages, self.connection.runsSessionCommand("take_queue") else {
                await abort()
                return
            }
            await MessageQueueComposerRestore.stopAfterRestoring(
                restore: { [weak self] in try await self?.restoreQueuedMessagesToComposer() },
                abort: abort,
                onError: { [weak self] error in self?.model.messageQueueError = error.localizedDescription }
            )
        }
    }

    private func restoreQueuedMessagesToComposer() async throws {
        guard connection.isFocusedSession(sessionId) else { return }
        model.messageQueueError = nil
        let withdrawn = try await connection.takeMessageQueue(sessionIdOverride: sessionId)
        applyRestoredQueueToComposer(withdrawn)
    }

    private var queuedMessageIDs: Set<String> {
        Set((messageQueueState.steering + messageQueueState.followUp).map(\.id))
    }

    private var draftWords: [String] {
        [composerDraftController.messageText] + composerDraftController.pendingAttachments.map(\.id)
    }

    /// Nobody typed, dictated or sent since the draft read `words`.
    private func draftStillReads(_ words: [String]) -> Bool {
        draftWords == words && !composerDraftController.isSubmissionInFlight && model.composerTextBeforeRecording == nil
    }

    /// A message on its way still counts as the draft's until it settles; adding to the draft
    /// before that would put the sent words back into the field.
    private func composerSendSettled() async {
        let draft = composerDraftController
        for await isSending in Observations({ draft.isSubmissionInFlight }) where !isSending { return }
    }

    /// Edit: the message goes into the composer, and only once it is stored there does the host
    /// drop it from its queue.
    private func editQueuedMessageInComposer(_ item: MessageQueueItem) async throws {
        await composerSendSettled()
        guard sessionManager.ownsFocusClaim else { return }
        model.messageQueueError = nil
        let draft = composerDraftController
        let typed = (text: draft.messageText, attachments: draft.pendingAttachments)
        // An earlier Edit whose answer was lost: the host may have dropped it then.
        let askedBefore = draft.returnedIDs.inDraft.contains(item.id)
        if !askedBefore { draft.returnedIDs.inDraft.append(item.id) }
        if !askedBefore || !draftHolds(item) {
            applyRestoredQueueToComposer(MessageQueueState(version: 0, steering: [], followUp: [item]))
        }
        let edited = draftWords
        func forget() { draft.returnedIDs.inDraft.removeAll { $0 == item.id } }
        guard draft.saveToDisk() else {
            if !askedBefore { forget() }
            draft.replaceMessage(text: typed.text, pendingAttachments: typed.attachments)
            throw DraftNotStoredError()
        }
        // A chat that took over meanwhile holds the draft now, this id included.
        defer { if sessionManager.ownsFocusClaim { draft.saveToDisk() } }
        do {
            try await connection.removeQueuedMessage(itemId: item.id, sessionIdOverride: sessionId)
            forget()
        } catch {
            guard sessionManager.ownsFocusClaim else { throw error }
            // Only "already sent" settles it; after any other failure the message may be gone
            // from the queue, so the words stay.
            if case CommandRequestError.rejected(_, let reason?) = error,
               reason.localizedCaseInsensitiveContains("already sent") {
                forget()
                if !askedBefore, draftStillReads(edited) {
                    draft.replaceMessage(text: typed.text, pendingAttachments: typed.attachments)
                }
            }
            throw error
        }
    }

    private struct DraftNotStoredError: LocalizedError {
        var errorDescription: String? {
            String(localized: "The draft can't be saved right now, so the message stays in the queue.")
        }
    }

    private func draftHolds(_ item: MessageQueueItem) -> Bool {
        let attachmentIDs = Set(composerDraftController.pendingAttachments.map(\.id))
        return composerDraftController.messageText.contains(item.message)
            && (item.attachments ?? []).allSatisfy { attachmentIDs.contains($0.id) }
    }

    /// Finishes what this phone's Stop or Edit began on a host with `offersReturnedQueue`. Runs
    /// after Stop, on each new socket, and when a run ends; one pass at a time.
    func bringBackReturnedMessages() {
        guard connection.offersReturnedQueue, !composerDraftController.returnedIDs.isEmpty else { return }
        let previous = model.returnedMessagesTask
        model.returnedMessagesTask = Task { @MainActor [weak self] in
            await previous?.value
            await self?.moveReturnedMessagesIntoDraft()
        }
    }

    /// Into the draft, onto disk, and only then ticked off on the host: at every moment each
    /// message is in one of the two. Only while this chat owns the focus: a socket reaches one
    /// session, where the same item id may be another message, and a second controller of this
    /// session (a layout change swaps them) has a copy of the draft that this one's would replace.
    private func moveReturnedMessagesIntoDraft() async {
        let draft = composerDraftController
        var restored: [MessageQueueItem] = []
        var listedIDs: Set<String> = []
        var typed = (text: draft.messageText, attachments: draft.pendingAttachments)
        var takenElsewhere = 0
        if !draft.returnedIDs.stopped.isEmpty {
            guard sessionManager.ownsFocusClaim,
                  let listed = try? await connection.getReturnedMessages(sessionIdOverride: sessionId) else { return }
            await composerSendSettled()
            guard sessionManager.ownsFocusClaim else { return }
            // Others were returned by a Stop on the desktop, which takes them itself.
            let mine = listed.filter { draft.returnedIDs.stopped.contains($0.id) }
            listedIDs = Set(mine.map(\.id))
            let carried = mine.filter(\.isCarriable)
            // Neither returned nor waiting any more: it ran, or another device took it. Not while
            // the run goes on: a slow Stop has yet to return it.
            let gone = sessionManager.showsHostState && !sessionManager.isBusy
                ? Set(draft.returnedIDs.stopped).subtracting(listedIDs).subtracting(queuedMessageIDs) : []
            draft.returnedIDs.stopped.removeAll { listedIDs.contains($0) || gone.contains($0) }
            if let before = model.userRowsBeforeStop, !AppScenePhase.shared.pausesTimelinePresentation,
               Self.userRowIDs(in: reducer.items).isSubset(of: before) {
                takenElsewhere = gone.count
            }
            typed = (draft.messageText, draft.pendingAttachments)
            restored = carried.filter { !draft.returnedIDs.inDraft.contains($0.id) || !draftHolds($0) }
            applyRestoredQueueToComposer(MessageQueueState(version: 0, steering: [], followUp: restored))
            draft.returnedIDs.inDraft += carried.map(\.id).filter { !draft.returnedIDs.inDraft.contains($0) }
            showQueueNotice(count: mine.count - carried.count, one: "1 message with links waits in Pi Roam") {
                "\($0) messages with links wait in Pi Roam"
            }
        }
        guard draft.saveToDisk() else { return }
        var untouched = draftWords
        for id in draft.returnedIDs.inDraft {
            guard sessionManager.ownsFocusClaim,
                  let taken = try? await connection.takeReturnedMessage(itemId: id, sessionIdOverride: sessionId),
                  sessionManager.ownsFocusClaim else { break }
            // An Edit without its answer: the message still waits, and the next Edit finds the id.
            if !taken, !listedIDs.contains(id), queuedMessageIDs.contains(id) { continue }
            draft.returnedIDs.inDraft.removeAll { $0 == id }
            guard !taken, draftStillReads(untouched),
                  let index = restored.firstIndex(where: { $0.id == id }) else { continue }
            // The desktop was first, and the draft is as this pass left it: take it out again.
            restored.remove(at: index)
            let plan = MessageQueueComposerRestore.plan(
                queue: MessageQueueState(version: 0, steering: [], followUp: restored),
                currentText: typed.text,
                currentPendingAttachments: typed.attachments
            )
            draft.replaceMessage(
                text: plan?.text ?? typed.text,
                pendingAttachments: plan?.pendingAttachments ?? typed.attachments
            )
            untouched = draftWords
            takenElsewhere += 1
        }
        guard sessionManager.ownsFocusClaim else { return }
        draft.saveToDisk()
        showQueueNotice(count: takenElsewhere, one: "1 waiting message went back to Pi Roam on your computer") {
            "\($0) waiting messages went back to Pi Roam on your computer"
        }
    }

    private func showQueueNotice(count: Int, one: String, many: (Int) -> String) {
        guard count > 0 else { return }
        sessionManager.showConversationClientRow(.system(count == 1 ? one : many(count)))
    }

    private func applyRestoredQueueToComposer(_ withdrawn: MessageQueueState) {
        let typed = composerDraftController.messageText
        guard let plan = MessageQueueComposerRestore.plan(
            queue: withdrawn,
            currentText: typed,
            currentPendingAttachments: composerDraftController.pendingAttachments
        ) else { return }
        if composerDraftController.mode == .message, let before = model.composerTextBeforeRecording {
            // A take under way writes this text and its words over the draft: the restored
            // messages go in front of both.
            let isTypedBlank = typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let front = isTypedBlank && !plan.text.isEmpty ? plan.text + "\n\n" : String(plan.text.dropLast(typed.count))
            model.composerTextBeforeRecording = front + before
        }
        composerDraftController.replaceMessage(text: plan.text, pendingAttachments: plan.pendingAttachments)
        composerDraftController.add(plan.context.compactMap(\.thing))
        let places = plan.context.filter { $0.thing == nil }
        if !places.isEmpty,
           let error = reviewComments.restage(places, localScopeId: reviewCommentLocalScopeId, sessionId: sessionId) {
            connection.extensionToast = error
        }
        if !model.showComposer { showMessageField() }
    }

    private func sendActiveReviewComment() {
        guard let request = model.activeReviewCommentRequest else { return }
        let body = composerDraftController.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        let didSave = saveReviewComment(body: body, request: request)
        if didSave {
            model.activeReviewCommentRequest = nil
            synchronizeComposerMode()
            model.composerTextBeforeRecording = nil
            loadReviewCommentsIfPossible()
        }
    }

    func presentComposer() {
        // A stopped session's composer sends by resuming it, which its server may not do.
        guard activeComposerAskRequest == nil, !isStopped || resumesHere else { return }
        AppHaptics.toolbarExpansion()
        model.showComposer = true
    }

    /// Adds `prompt` after the draft, a blank line apart, with `files` as
    /// references, then shows the composer. Nothing is sent: the person adds
    /// words and sends. Used by a workspace review.
    func stageInComposer(prompt: String, files: [PendingFileReference] = []) {
        composerDraftController.mutateMessage { text, repoPointers in
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                text = prompt
            } else if text.hasSuffix("\n\n") {
                text += prompt
            } else if text.hasSuffix("\n") {
                text += "\n" + prompt
            } else {
                text += "\n\n" + prompt
            }

            for file in files where !repoPointers.contains(where: { $0.id == file.id }) {
                repoPointers.append(file)
            }
        }
        revealComposer()
    }

    /// Puts the things handed to this chat (`ScenePanes.hand`) into its message field, once its draft is there and
    /// nothing is on its way. On a phone or from a tab over the chat, where he came back for it, the field takes the cursor.
    func takeHandedThings() {
        guard !appNavigation.panes.handedThings(for: sessionId).isEmpty, observed.draftKey?.key != nil, session != nil,
              !composerDraftController.isSubmissionInFlight else { return }
        Task { @MainActor [weak self] in
            guard let self, viewIfLoaded?.window != nil, !composerDraftController.isSubmissionInFlight else { return }
            let things = appNavigation.panes.takeHandedThings(for: sessionId)
            guard !things.isEmpty else { return }
            composerDraftController.add(things)
            if isStopped || tabCoversChat || !AdaptiveWidth.windowIsWide(view) { revealComposer() }
        }
    }

    func applyExtensionEditorText(_ text: String) {
        composerDraftController.replaceMessage(text: text)
        revealComposer()
    }

    /// The chat's composer suggestions while they apply:
    /// - Request-scoped (`requestId != nil`): while that single-question ask/input card is active
    ///   in the composer, accepts a typed answer, has no submission in flight, no other dialog
    ///   blocks the composer, and the composer is empty.
    /// - Turn-scoped (`requestId == nil`): while the chat is idle, nothing waits on the person,
    ///   and the composer is empty.
    /// Typing or sending hides either kind.
    var shownComposerSuggestions: [String] {
        Self.resolvedComposerSuggestions(
            sessionManager.composerSuggestions,
            isStopped: isStopped,
            isBusy: sessionManager.isBusy,
            composerMode: composerDraftController.mode,
            activeAskRequest: composerAskRequest,
            hasPendingExtensionDialog: connection.extensionDialogs.hasPending(for: sessionId),
            draftTextIsEmpty: composerDraftController.text.isEmpty,
            hasPendingAttachments: !composerDraftController.pendingAttachments.isEmpty,
            hasRepoPointers: !composerDraftController.repoPointers.isEmpty,
            isSubmissionInFlight: composerDraftController.isSubmissionInFlight || composer.isCurrentAskSubmitted
        )
    }

    static func resolvedComposerSuggestions(
        _ suggestions: ComposerSuggestions,
        isStopped: Bool,
        isBusy: Bool,
        composerMode: ChatComposerDraftController.Mode,
        activeAskRequest: AskRequest?,
        hasPendingExtensionDialog: Bool,
        draftTextIsEmpty: Bool,
        hasPendingAttachments: Bool,
        hasRepoPointers: Bool,
        isSubmissionInFlight: Bool
    ) -> [String] {
        guard !isStopped, !suggestions.isEmpty, draftTextIsEmpty, !isSubmissionInFlight,
              !hasPendingExtensionDialog
        else { return [] }

        if let requestId = suggestions.requestId {
            guard composerMode == .ask,
                  let ask = activeAskRequest,
                  ask.id == requestId,
                  ask.questions.count == 1,
                  ask.allowCustom
            else { return [] }
            return suggestions.items
        }

        guard !isBusy, activeAskRequest == nil, composerMode == .message,
              !hasPendingAttachments, !hasRepoPointers
        else { return [] }
        return suggestions.items
    }

    /// A tapped suggestion becomes the composer's draft (message draft or active Ask typed answer),
    /// focused to edit; it is never sent.
    func applyComposerSuggestion(_ text: String) {
        if composerDraftController.mode == .ask, activeComposerAskRequest != nil {
            setComposerText(text)
        } else {
            composerDraftController.replaceMessage(text: text)
        }
        revealComposer()
    }

    /// The chat with its message field, once something was put in there: a tab over it steps back, still open.
    func showMessageField(focused: Bool = true) {
        if tabCoversChat { showTab(nil) }
        if focused { composer.requestFocus() }
    }

    /// Shows the expanded composer for a stopped session it can resume, else
    /// focuses the inline one.
    private func revealComposer() {
        if isStopped {
            guard resumesHere else { return }
            model.showComposer = true
            showMessageField(focused: false)
        } else if !model.showComposer {
            showMessageField()
        }
    }

    func loadReviewCommentsIfPossible() {
        reviewComments.load(localScopeId: reviewCommentLocalScopeId, sessionId: sessionId)
    }

    @discardableResult
    func saveReviewComment(body: String, request: ReviewCommentSelectionRequest) -> Bool {
        if let error = reviewComments.save(
            body: body,
            request: request,
            localScopeId: reviewCommentLocalScopeId,
            sessionId: sessionId
        ) {
            connection.extensionToast = error
            return false
        }
        AppHaptics.success()
        return true
    }

    func deleteReviewComment(_ comment: ReviewComment) {
        reviewComments.delete(comment)
    }

    func attachComposerDraftIfPossible() {
        guard let composerDraftStore = root?.composerDraftStore, let composerDraftKey else { return }
        composerDraftController.attach(
            store: composerDraftStore,
            key: composerDraftKey,
            isEphemeral: composerDraftIsMemoryOnly
        )
        // A chat that opens on its session's running call (one started before this chat
        // mounted) sets the stored draft aside, as the chat that started the call did.
        if liveVoiceCall?.holdsComposer == true {
            composerDraftController.setAsideMessage()
        }
        synchronizeComposerMode()
        if sessionManager.showsHostState { bringBackReturnedMessages() }
    }

    func synchronizeComposerMode() {
        let mode = Self.resolvedComposerMode(
            hasReviewComment: model.activeReviewCommentRequest != nil,
            hasAskRequest: activeComposerAskRequest != nil
        )
        if mode == .ask {
            model.showComposer = false
        }
        composerDraftController.setMode(mode)
    }

    private var chatDictationServerId: String? {
        if let id = connection.currentServerId, !id.isEmpty { return id }
        if let credentials = connection.credentials {
            return "\(credentials.host):\(credentials.port)"
        }
        return nil
    }

    func prepareChatVoiceInput(_ manager: VoiceInputManager) async throws {
        ComposerShared.prepareConversationVoiceInput(
            manager: manager,
            serverId: chatDictationServerId,
            sessionId: sessionId,
            credentials: connection.credentials,
            connection: connection,
            playbackInterrupter: audioPlayer,
            workspaceId: session?.workspaceId ?? workspaceIdHint
        )
    }

    func activateChatVoiceComposer(_ manager: VoiceInputManager) {
        guard let serverId = chatDictationServerId else { return }
        _ = manager.activateConversationComposer(
            serverId: serverId,
            sessionId: sessionId,
            credentials: connection.credentials,
            connection: connection,
            workspaceId: session?.workspaceId ?? workspaceIdHint
        )
        manager.setPlaybackInterrupter(audioPlayer)
    }

    /// The composer's Live Voice entry: none while the Live Voice experiment is off, while this
    /// session's own call is live (`LiveVoiceCallCenter.callStart`), for a terminal Pi mirror,
    /// which cannot answer out loud, or when the server's voice backend is not set up. While
    /// another session's call is live the entry stays and asks to end that call first.
    var liveVoiceEntry: (() -> Void)? {
        guard AppPreferences.Experiments.liveVoiceEnabled, connection.liveVoiceAvailable,
              let calls = root?.liveVoiceCalls, session?.runtime != .piTui,
              calls.callStart(serverId: resolvedServerId, sessionId: sessionId) != .onThisCall else {
            return nil
        }
        return { [weak self] in self?.requestLiveVoice() }
    }

    /// The entry's tap: start here, or first ask to end the call another session has. Decided
    /// on the tap, since that call may have ended since the composer drew the entry.
    func requestLiveVoice() {
        guard let calls = root?.liveVoiceCalls, let serverId = resolvedServerId,
              aiSharingAllowed(liveVoice: true, then: { [weak self] in self?.requestLiveVoice() }) else { return }
        switch calls.callStart(serverId: serverId, sessionId: sessionId) {
        case .available:
            startLiveVoice()
        case .onThisCall:
            break
        case .endsCall(let other):
            confirmEndingCall(other, calls: calls, serverId: serverId)
        }
    }

    /// "End the call in <A> and start one here?" End & Call ends that call, waits for it to
    /// finish, then starts this session's.
    private func confirmEndingCall(
        _ other: LiveVoiceCallCenter.CallKey,
        calls: LiveVoiceCallCenter,
        serverId: String
    ) {
        Confirmation(
            title: Self.endCallTitle(otherSessionTitle: otherCallSessionTitle(other)),
            actionTitle: "End & Call",
            style: .alert,
            prefersAction: true
        ).present(from: self, anchor: nil) { [weak self] in
            guard let self else { return }
            let sessionId = sessionId
            let connection = connection
            guard let routeScope = focusedRouteScope else { return }
            Task {
                guard await calls.replaceCall(
                    serverId: serverId,
                    sessionId: sessionId,
                    ending: other,
                    routeScope: routeScope,
                    using: connection
                ) != nil else {
                    // Another call took the microphone while the alert was up: ask about that
                    // one by name instead of ending a call the person never agreed to end.
                    if case .endsCall = calls.callStart(serverId: serverId, sessionId: sessionId) {
                        self.requestLiveVoice()
                    }
                    return
                }
                self.setDraftAsideForCall()
            }
        }
    }

    static func endCallTitle(otherSessionTitle: String?) -> String {
        guard let otherSessionTitle else { return "End the current Live Voice call and start one here?" }
        return "End the call in \u{201C}\(otherSessionTitle)\u{201D} and start one here?"
    }

    /// The other call's session title, or nil while a lock hides it (or it is unknown).
    private func otherCallSessionTitle(_ key: LiveVoiceCallCenter.CallKey) -> String? {
        guard let root else { return nil }
        let session = root.coordinator.connection(for: key.serverId)?.sessionStore.session(id: key.sessionId)
        guard let session, !ScopedLockService.shared.isLocked(.session(session, serverId: key.serverId)) else {
            return nil
        }
        let title = session.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title
    }

    /// Live Voice talks to this chat's session: its agent hears the caller and answers out loud.
    /// The app holds the call, so it keeps running when this chat leaves the screen
    /// (`LiveVoiceCallCenter.startCall`).
    func startLiveVoice() {
        // The call sends the caller's voice to the server's voice backend and their words to
        // the session's model provider.
        guard aiSharingAllowed(liveVoice: true, then: { [weak self] in self?.requestLiveVoice() }) else { return }
        guard let routeScope = focusedRouteScope, let serverId = resolvedServerId,
              root?.liveVoiceCalls.startCall(
                  serverId: serverId,
                  sessionId: sessionId,
                  routeScope: routeScope,
                  using: connection
              ) != nil else {
            return
        }
        setDraftAsideForCall()
    }

    private func setDraftAsideForCall() {
        // The call starts with an empty field, now rather than on the next pass, so a
        // message placed in the composer right after (a Quick Session's first) is the
        // call's own and sends, not a draft set aside.
        composerDraftController.setAsideMessage()
        model.composerTextBeforeRecording = nil
        synchronizeComposerMode()
    }

    func dismissKeyboardAfterSuccessfulComposerSubmissionIfIdle() {
        // A send that settles after the chat left must not dismiss another screen's keyboard.
        guard !actionHandler.hasLeftChat,
              composerDraftController.mode == .message,
              composerDraftController.text.isEmpty,
              composerDraftController.repoPointers.isEmpty,
              composerDraftController.pendingAttachments.isEmpty,
              model.composerTextBeforeRecording == nil else {
            return
        }
        dismissKeyboard()
    }

    private func uploadPendingLocalAttachments(
        _ sourceAttachments: [PendingAttachment]
    ) async throws -> [ChatAttachmentRef] {
        guard connection.apiClient != nil else {
            throw APIError.server(status: 503, message: "No server connection available")
        }
        guard let routeScope = focusedRouteScope else {
            throw TreeNavigationError.sessionNotReady
        }
        // A file that finished in a send that then stopped is not sent again.
        let uploadedRefs = model.uploadedAttachmentRefs
        let attachments = sourceAttachments.map { pending in
            uploadedRefs[pending.id].map { PendingAttachment.uploaded($0) } ?? pending
        }
        model.attachmentUploads = AttachmentUploadBatch(attachments.compactMap { pending in
            guard pending.source == .image || pending.source == .localFile else { return nil }
            return (pending.id, pending.displayName, Int64(pending.composerDraftMetadata.sizeBytes))
        })
        // Through the in-app Tailscale node an upload stops while Oppi is in the
        // background; say so instead of showing a transfer that is not moving.
        let pausesInBackground = !(connection.apiClient?.fileUploadsContinueInBackground ?? true)
        let lifecycle = pausesInBackground ? observeUploadPauses() : []
        defer { lifecycle.forEach(NotificationCenter.default.removeObserver) }

        // Each try takes the connection's current client: a retry after the route
        // changed (LAN to Tailscale) goes the new way.
        let connection = connection
        return try await PendingAttachmentUploader.upload(
            attachments,
            api: { connection.apiClient },
            scope: routeScope,
            sessionId: sessionId,
            onProgress: { [weak self] in self?.model.attachmentUploads?.apply($0) },
            onUploaded: { [weak self] id, reference in self?.model.uploadedAttachmentRefs[id] = reference }
        )
    }

    private func observeUploadPauses() -> [NSObjectProtocol] {
        let center = NotificationCenter.default
        return [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.attachmentUploads?.isPaused = true }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.attachmentUploads?.isPaused = false }
            },
        ]
    }

    /// Stops the send's uploads; the draft keeps its text and attachments, and Send
    /// picks up from the files that did not finish.
    func cancelAttachmentUploads() {
        model.uploadSendTask?.cancel()
    }

    /// Sends the draft again after an upload failed or was cancelled.
    func retryAttachmentUploads() {
        sendPrompt()
    }

    private func uploadPreparationErrorMessage(_ error: Error) -> String {
        if case let APIError.server(status, message) = error {
            if status == 404 {
                return "This server does not support attachment uploads yet."
            }
            return message
        }
        return error.localizedDescription
    }

    func handleComposerAskSubmit(
        _ ask: AskRequest,
        _ answers: [String: AskAnswer],
        completion: @escaping AskResponseSubmission.Completion
    ) {
        guard let payload = ask.responsePayload(from: answers, takesRemarks: connection.offersAskAnswers) else {
            connection.extensionToast = "Couldn't prepare this response. Try again."
            completion(.retryableFailure)
            return
        }
        // The answer (what the person typed or chose) reaches the session's model provider as
        // a tool result. Not Now sends nothing and hands the card back with the answer still
        // in it. A confirmation or a cancel carries only a yes or no, none of their content.
        if payload.value != nil {
            guard aiSharingAllowed(
                then: { [weak self] in self?.deliverComposerAskResponse(ask, payload: payload, completion: completion) },
                otherwise: { completion(.notSent) }
            ) else { return }
        }
        deliverComposerAskResponse(ask, payload: payload, completion: completion)
    }

    /// Ignoring sends only a cancel, none of the person's content, so it needs no AI sharing
    /// consent.
    func handleComposerAskIgnoreAll(
        _ ask: AskRequest,
        completion: @escaping AskResponseSubmission.Completion
    ) {
        deliverComposerAskResponse(ask, payload: .cancelled, completion: completion)
    }

    private func deliverComposerAskResponse(
        _ ask: AskRequest,
        payload: ExtensionUIResponsePayload,
        completion: @escaping AskResponseSubmission.Completion
    ) {
        guard activeComposerAskRequest?.id == ask.id else {
            completion(.completed)
            return
        }
        composerDraftController.clearSubmittedAskAnswer()
        let connection = connection
        Task {
            let result = await Self.deliverAskResponse(
                send: {
                    try await connection.respondToExtensionUI(
                        id: ask.id, sessionId: ask.sessionId, payload: payload
                    )
                },
                reconcile: { await connection.hydrateSessionDialogs(sessionId: ask.sessionId) },
                isPending: { connection.askRequestStore.pending(for: ask.sessionId)?.id == ask.id },
                showFailure: { error, isPending in
                    // The card says why while it is there; without it, a toast does.
                    if let refused = error as? AskAnswerRefused {
                        if !isPending { connection.extensionToast = refused.words }
                    } else {
                        connection.extensionToast = "Couldn't confirm response: \(error.localizedDescription). Try again."
                    }
                }
            )
            completion(result)
        }
    }

    /// A failed transport can have delivered before its acknowledgement was
    /// lost. Repair the existing dialog projection first. If still pending (or
    /// repair is unavailable), retry the same Ask ID: the server's first-wins
    /// response handling ignores IDs already settled, never answers twice.
    static func deliverAskResponse(
        send: () async throws -> Void,
        reconcile: () async -> Void,
        isPending: () -> Bool,
        showFailure: (_ error: Error, _ isPending: Bool) -> Void
    ) async -> AskResponseSubmission.Result {
        do {
            try await send()
            return .completed
        } catch is AISharingRequiredError {
            // Not Now, when asked about where the answer would go: nothing was taken.
            return .notSent
        } catch {
            let refusal = error as? AskAnswerRefused
            // Do not start a stale request's repair after live settlement or
            // replacement. Hydration also fences store writes during its await.
            if isPending() { await reconcile() }
            guard isPending() else {
                // Settled elsewhere: only a refusal says that this answer wasn't the one.
                if let refusal { showFailure(refusal, false) }
                return .completed
            }
            showFailure(error, true)
            guard let refusal else { return .retryableFailure }
            return .refused(refusal.words)
        }
    }

    var composerIsSending: Bool {
        Self.composerSendIsInFlight(
            isPreparingAttachments: model.isPreparingAttachments,
            actionIsSending: actionHandler.isSending,
            draftSubmissionIsInFlight: composerDraftController.isSubmissionInFlight
        )
    }

    static func composerSendIsInFlight(
        isPreparingAttachments: Bool,
        actionIsSending: Bool,
        draftSubmissionIsInFlight: Bool
    ) -> Bool {
        isPreparingAttachments || actionIsSending || draftSubmissionIsInFlight
    }

    static func beginComposerSubmission(
        draftController: ChatComposerDraftController,
        draftClearance: ChatComposerDraftController.SubmissionDraftClearance,
        isPreparingAttachments: Bool,
        actionIsSending: Bool
    ) -> ChatComposerDraftController.SubmissionSnapshot? {
        guard !composerSendIsInFlight(
            isPreparingAttachments: isPreparingAttachments,
            actionIsSending: actionIsSending,
            draftSubmissionIsInFlight: draftController.isSubmissionInFlight
        ) else { return nil }
        return draftController.beginSubmission(draftClearance: draftClearance)
    }

    enum ComposerPromptSendOutcome {
        case ignored
        case uploaded(
            submission: ChatComposerDraftController.SubmissionSnapshot,
            attachments: [ChatAttachmentRef],
            sourceAttachments: [PendingAttachment]
        )
        case failed(Error)
    }

    /// Production send path for inline and expanded composers. Uploads the
    /// captured submission's Class B draft files, then the caller dispatches.
    struct ComposerPromptSendState {
        var isPreparingAttachments: Bool
    }

    static func sendPrompt(
        draftController: ChatComposerDraftController,
        state: ComposerPromptSendState,
        draftClearance: ChatComposerDraftController.SubmissionDraftClearance,
        actionIsSending: Bool,
        upload: ([PendingAttachment]) async throws -> [ChatAttachmentRef]
    ) async -> (ComposerPromptSendOutcome, ComposerPromptSendState) {
        var state = state
        guard let submission = beginComposerSubmission(
            draftController: draftController,
            draftClearance: draftClearance,
            isPreparingAttachments: state.isPreparingAttachments,
            actionIsSending: actionIsSending
        ) else {
            return (.ignored, state)
        }

        let sourceAttachments = submission.pendingAttachments
        state.isPreparingAttachments = true
        do {
            let attachments = try await upload(sourceAttachments)
            state.isPreparingAttachments = false
            return (
                .uploaded(
                    submission: submission,
                    attachments: attachments,
                    sourceAttachments: sourceAttachments
                ),
                state
            )
        } catch {
            state.isPreparingAttachments = false
            draftController.failSubmission(submission)
            return (.failed(error), state)
        }
    }

    func beginComposerSubmission(
        draftClearance: ChatComposerDraftController.SubmissionDraftClearance
    ) -> ChatComposerDraftController.SubmissionSnapshot? {
        Self.beginComposerSubmission(
            draftController: composerDraftController,
            draftClearance: draftClearance,
            isPreparingAttachments: model.isPreparingAttachments,
            actionIsSending: actionHandler.isSending
        )
    }

    /// The staged comments as context items: they travel beside the message, and the
    /// server renders them for the model.
    private func stagedReviewCommentContext() -> [PromptContextItem] {
        let timelineItems = reducer.items
        return reviewComments.contextItems(
            currentSourceRevision: { comment in
                SemanticCommentFreshness.currentRevision(for: comment, timelineItems: timelineItems)
            }
        )
    }

    /// The Send of a reader's comments sheet: the staged comments go to this chat as a
    /// message of their own, as the composer sends them with no words typed, and steer or
    /// follow up as the composer would while the agent works. The composer's draft stays
    /// where it is, unsent. Nil once the server took them; otherwise why they stayed.
    func sendStagedReviewComments(from sheet: UIViewController) async -> String? {
        guard reviewComments.stagedCount > 0 else { return nil }
        // A composer send in flight already holds these comments.
        guard !composerIsSending else { return Self.stagedCommentsBusyMessage }
        guard await requestAISharing(from: sheet) else { return Self.stagedCommentsNotAllowedMessage }
        let failure = await Self.sendStagedReviewComments(
            reviewComments,
            context: stagedReviewCommentContext(),
            actionHandler: actionHandler,
            isBusy: sessionManager.isBusy,
            busyStreamingBehavior: model.busyStreamingBehavior,
            connection: connection,
            reducer: reducer,
            sessionId: sessionId,
            sessionStore: sessionStore,
            sessionManager: sessionManager,
            onDispatchStarted: { [scrollController = self.scrollController] in
                DispatchQueue.main.async { scrollController.requestScrollToBottom() }
            }
        )
        if failure == nil {
            composerDraftController.forgetUnconfirmedTurn()
            TransientConfirmationPill.show(String(localized: "Comments Sent"), in: sheet.view)
        }
        return failure
    }

    static let stagedCommentsBusyMessage = String(localized: "A message is still sending. Send the comments once it has gone.")
    static let stagedCommentsNotAllowedMessage = String(localized: "Not sent: this chat's AI service is not allowed on this device yet.")
    static let stagedCommentsFailedMessage = String(localized: "The comments were not sent. They are still staged.")

    /// Why a send failed, in the composer's words for its own failures (`ChatActionHandler`):
    /// the sheet over a reader hides the chat, where the composer shows them.
    static func stagedCommentsFailureMessage(_ error: Error) -> String {
        if let refusal = TurnRefusalNotice(sendError: error) { return refusal.message }
        if error is TurnSendUnconfirmedError {
            return String(localized: "Couldn't confirm the comments were delivered. They are still staged; check the conversation before sending them again.")
        }
        return String(localized: "Not sent: \(error.localizedDescription) The comments are still staged.")
    }

    /// Sends `context`, the staged comments of `comments`, to `sessionId` through the
    /// composer's dispatch with no text, and clears exactly those comments once the server
    /// acknowledges them. A refusal or a failed send keeps every comment staged.
    static func sendStagedReviewComments(
        _ comments: ChatReviewCommentsController,
        context: [PromptContextItem],
        actionHandler: ChatActionHandler,
        isBusy: Bool,
        busyStreamingBehavior: StreamingBehavior,
        connection: ServerConnection,
        reducer: TimelineReducer,
        sessionId: String,
        sessionStore: SessionStore? = nil,
        sessionManager: ChatSessionManager? = nil,
        onDispatchStarted: (() -> Void)? = nil
    ) async -> String? {
        guard !context.isEmpty else { return nil }
        if let refusal = connection.promptContextSendRefusal(context) { return refusal }
        guard !actionHandler.isSending else { return stagedCommentsBusyMessage }
        let ids = comments.stagedCommentIds
        return await withCheckedContinuation { continuation in
            // Taken: exactly one of the two answers runs.
            _ = actionHandler.sendPrompt(
                text: "",
                attachments: [],
                context: context,
                again: comments.unconfirmedTurn,
                isBusy: isBusy,
                busyStreamingBehavior: busyStreamingBehavior,
                connection: connection,
                reducer: reducer,
                sessionId: sessionId,
                sessionStore: sessionStore,
                sessionManager: sessionManager,
                onDispatchStarted: onDispatchStarted,
                onSendSucceeded: {
                    comments.clearSent(ids: ids)
                    comments.unconfirmedTurn = nil
                    continuation.resume(returning: nil)
                },
                onAsyncFailure: { _, _, error in continuation.resume(returning: stagedCommentsFailureMessage(error)) },
                onUnconfirmed: { comments.unconfirmedTurn = $0 },
                onNeedsReconnect: { sessionManager?.reconnect() }
            )
            // Refused: neither answer runs. The text to restore is empty either way for a send
            // with no words, so the refusal shows as a send that never started.
            if !actionHandler.isSending {
                continuation.resume(returning: stagedCommentsBusyMessage)
            }
        }
    }

    // swiftlint:disable:next function_body_length
    func sendPrompt(
        draftClearance: ChatComposerDraftController.SubmissionDraftClearance = .afterSuccess
    ) {
        guard !composerIsSending else { return }

        let rawTrimmedInput = composerDraftController.text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch Self.localSlashCommand(for: rawTrimmedInput) {
        case .compact(let customInstructions):
            guard hostRuns("compact", typed: "/compact") else { return }
            guard let submission = beginComposerSubmission(draftClearance: draftClearance) else { return }
            model.composerTextBeforeRecording = nil
            actionHandler.compact(
                customInstructions: customInstructions,
                connection: connection,
                reducer: reducer,
                sessionId: sessionId,
                onSendSucceeded: { [weak self] in
                    ChatComposerDraftController.completeSubmission(submission, on: self?.composerDraftController)
                    self?.dismissKeyboardAfterSuccessfulComposerSubmissionIfIdle()
                },
                onAsyncFailure: { [weak self] in
                    self?.composerDraftController.failSubmission(submission)
                }
            )
            return
        case .reload:
            guard hostRuns("reload", typed: "/reload") else { return }
            guard let submission = beginComposerSubmission(draftClearance: draftClearance) else { return }
            model.composerTextBeforeRecording = nil
            actionHandler.reloadResources(
                connection: connection,
                reducer: reducer,
                sessionStore: sessionStore,
                sessionId: sessionId,
                onSendSucceeded: { [weak self] in
                    ChatComposerDraftController.completeSubmission(submission, on: self?.composerDraftController)
                    self?.dismissKeyboardAfterSuccessfulComposerSubmissionIfIdle()
                },
                onAsyncFailure: { [weak self] in
                    self?.composerDraftController.failSubmission(submission)
                }
            )
            return
        case .share:
            sendShareSlashCommand(clearComposer: true, draftClearance: draftClearance)
            return
        case .reviewComments:
            composerDraftController.clearMessage()
            model.composerTextBeforeRecording = nil
            connection.extensionToast = "Review comments use compact inline selection now."
            dismissKeyboard()
            return
        case nil:
            break
        }

        let originalInputText = composerDraftController.text
        let originalPendingRepoPointers = composerDraftController.repoPointers
        let things = originalPendingRepoPointers.compactMap(\.thing).map(PromptContextItem.init(thing:))
        let context = stagedReviewCommentContext() + things
        // A server that takes no context items, or comments past its limits, stops the send
        // here: nothing is sent, and the draft and comments stay as they are.
        if let refusal = connection.promptContextSendRefusal(context) {
            connection.extensionToast = refusal
            return
        }
        let text = PendingFileReference.appendReferenceBlock(to: originalInputText, files: originalPendingRepoPointers)
        let again = composerDraftController.unconfirmedTurn.flatMap {
            $0.message == text.trimmingCharacters(in: .whitespacesAndNewlines) && ($0.context ?? []) == context ? $0 : nil
        }
        let stagedReviewCommentIds = reviewComments.stagedCommentIds
        // Held past this chat: the ack can land after it is gone.
        let sentReviewComments = reviewComments
        let sessionManagerRef = sessionManager
        let scrollRef = scrollController

        model.uploadSendTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let (outcome, nextState) = await Self.sendPrompt(
                draftController: self.composerDraftController,
                state: ComposerPromptSendState(isPreparingAttachments: self.model.isPreparingAttachments),
                draftClearance: draftClearance,
                actionIsSending: self.actionHandler.isSending,
                upload: { [weak self] sourceAttachments in
                    // The same turn has the same files; another one may not use up what the first may have.
                    if let again { return again.attachments ?? [] }
                    guard let self else { return [] }
                    return try await self.uploadPendingLocalAttachments(sourceAttachments)
                }
            )
            self.model.isPreparingAttachments = nextState.isPreparingAttachments
            self.model.uploadSendTask = nil
            switch outcome {
            case .ignored:
                return
            case .failed(let error):
                // The draft keeps its text and attachments; each attachment shows how far it got.
                if error is CancellationError {
                    self.model.attachmentUploads?.cancel()
                } else {
                    let message = self.uploadPreparationErrorMessage(error)
                    self.model.attachmentUploads?.fail(message)
                    self.reducer.process(.error(sessionId: self.sessionId, message: message))
                }
            case .uploaded(let submission, let attachments, let sourceAttachments):
                // Sent: the next message starts with no upload state.
                self.model.attachmentUploads = nil
                self.model.uploadedAttachmentRefs = [:]
                // Its words as the server gives them back, so that its entry takes the row's place.
                let cards = things.compactMap(\.thing)
                let words = cards.isEmpty ? originalInputText
                    : ThingMentions.withoutNamesAfter(ThingMentions.kept(rawTrimmedInput, with: cards), of: cards)
                let optimisticDisplayText = UserMessageAttachmentPresentation.makeDisplayText(
                    text: words,
                    pendingAttachments: sourceAttachments,
                    pendingRepoPointers: originalPendingRepoPointers,
                    uploadedAttachments: attachments
                )
                let optimisticImages = sourceAttachments.compactMap(\.imageAttachment)
                let dispatchIsBusy = self.sessionManager.isBusy
                let sendBehavior = ComposerAutocomplete.streamingBehavior(
                    for: rawTrimmedInput,
                    isBusy: dispatchIsBusy,
                    selected: self.model.busyStreamingBehavior,
                    commands: self.availableSlashCommands
                )
                let restored = self.actionHandler.sendPrompt(
                    text: text,
                    attachments: attachments,
                    context: context,
                    again: again,
                    optimisticDisplayText: optimisticDisplayText,
                    optimisticImages: optimisticImages,
                    isBusy: dispatchIsBusy,
                    busyStreamingBehavior: sendBehavior,
                    connection: self.connection,
                    reducer: self.reducer,
                    sessionId: self.sessionId,
                    sessionStore: self.sessionStore,
                    sessionManager: self.sessionManager,
                    onDispatchStarted: { [weak self] in
                        guard let self else { return }
                        // The timeline row or queue item is the send confirmation.
                        // Waiting for ack left this draft in the field while the
                        // agent was already working on it.
                        self.composerDraftController.clearVisibleDraftForDispatchedSubmission(submission)
                        self.model.composerTextBeforeRecording = nil

                        // Scroll after the optimistic row is in the collection.
                        // The draft clear above must not wait for that turn.
                        DispatchQueue.main.async {
                            scrollRef.requestScrollToBottom()
                        }
                    },
                    onSendSucceeded: { [weak self] in
                        // The ack can land after this chat is gone (left mid-send).
                        ChatComposerDraftController.completeSubmission(submission, on: self?.composerDraftController)
                        self?.composerDraftController.forgetUnconfirmedTurn()
                        sentReviewComments.clearSent(ids: stagedReviewCommentIds)
                        self?.dismissKeyboardAfterSuccessfulComposerSubmissionIfIdle()
                    },
                    onAsyncFailure: { [weak self] _, _, error in
                        self?.composerDraftController.failSubmission(submission)
                        if case SendAckError.rejected = error { self?.composerDraftController.forgetUnconfirmedTurn() }
                    },
                    onUnconfirmed: { [weak self] in self?.composerDraftController.keep($0, of: submission) },
                    onNeedsReconnect: {
                        sessionManagerRef.reconnect()
                    }
                )
                if !restored.isEmpty {
                    self.composerDraftController.failSubmission(submission)
                }
            }
        }
    }
}
