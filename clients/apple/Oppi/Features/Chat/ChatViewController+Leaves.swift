import UIKit

// The chat's Git and Files panels, the screens they present, and the
// session-copy page the Git panel opens (`SessionFilePages`). UIKit owns the screen
// (`ChatViewController`) and its footer, title, and jump hint
// (`ChatFooterViews`).

extension AppScenePhase {
    var isActive: Bool { phase == .active }
    /// The scene cannot present a frame: timeline publication pauses.
    var pausesTimelinePresentation: Bool {
        ChatViewController.shouldPauseTimelinePresentation(for: phase)
    }
}

/// The Git status and the counts the Git button and panel open with.
private struct GitGlance {
    let status: GitStatus
    let changedFiles: Int
    let added: Int
    let removed: Int
}

extension ChatViewController {
    static func shouldPauseTimelinePresentation(for phase: AppPhase) -> Bool {
        phase == .inactive || phase == .background
    }

    /// The Git panel (UIKit), as a sheet in compact width. Regular width
    /// builds it through `gitPanelController(hostedInPanel: true)` instead
    /// (`attachedLeafScreen`), so a commit or a review pushes inside the
    /// column's own navigation rather than a second sheet over it.
    func gitPanelScreen() -> RouterScreen {
        .controller(gitPanelController(hostedInPanel: false))
    }

    /// `hostedInPanel` matches how this screen itself is about to be shown:
    /// true only from the attached leaf's panel root (`attachedLeafScreen`),
    /// so a commit, a review, or a touched file's session copy pushes inside
    /// that column's own navigation, with a back button to this panel,
    /// instead of presenting as a sheet. A review staged for this session, or
    /// a comment started in a file review, closes the panel so it reaches the
    /// composer (a tab stays open, `showMessageField`); a session started from
    /// it closes the panel and pushes onto this chat's stack.
    func gitPanelController(hostedInPanel: Bool) -> () -> UIViewController {
        { [weak self] in
            guard let self else { preconditionFailure("The Git panel presents only while its chat is alive") }
            return GitPanelViewController(
                context: { [weak self] in self?.gitPanelContext },
                options: gitPanelOptions(hostedInPanel: hostedInPanel),
                connection: self.connection,
                navigation: self.appNavigation,
                onClose: { [weak self] in self?.closePanel(.git) }
            )
        }
    }

    func gitPanelOptions(hostedInPanel: Bool) -> WorkspaceContextBarView.Options {
        .init(
            onReviewInCurrentSession: { [weak self] prompt, files in
                self?.closeForComposer(.git)
                self?.stageInComposer(prompt: prompt, files: files)
            },
            fileDetailReviewCommentScope: SessionFilePages.closingPanelScope(
                .activeSession(reviewCommentSelectionRouter),
                closePanel: { [weak self] in self?.closeForComposer(.git) }
            ),
            // A session started from the panel, or from a commit or
            // review pushed in its column, opens on this chat's
            // stack, not inside the sheet or column.
            pushChat: { [weak self] chat in
                self?.closePanelThenPush(chat)
            },
            hostedInPanel: hostedInPanel
        )
    }

    /// Closes `panel` before something goes from it into the message field. A tab stays open: `showMessageField` takes
    /// it off the chat where it covers it.
    func closeForComposer(_ panel: ChatPanel) {
        if !usesTabs { closePanel(panel) }
    }

    /// Closes the Git panel, then pushes `chat` once the attached leaf has
    /// slid out. The leaf's close animates the pane host's layout; run
    /// under a push, it left this chat's view out of
    /// the window after Back, so the bar's buttons changed the model with no
    /// update pass to show a panel again. A sheet (compact width) has no
    /// leaf to wait for.
    func closePanelThenPush(_ chat: UIViewController) {
        if usesTabs {
            showTab(nil)
        } else {
            showPanel(nil)
        }
        updateAttachedLeaf()
        attachedLeaf.whenClosed { [weak self] in
            guard let self else { return }
            Router.push(chat, from: self)
        }
    }

    /// The Git panel's status and session, read in its `updateProperties()`,
    /// so it follows the Git status store and the session.
    var gitPanelContext: WorkspaceContextBarView.Context {
        let session = session
        let store = connection.gitStatusStore
        return WorkspaceContextBarView.Context(
            gitStatus: loadedGitStatus,
            // No session or workspace yet reads as loading, as it always has;
            // the Git button is not offered without a workspace (`mayHaveGit`).
            isLoading: session?.workspaceId.map {
                store.isAwaitingStatus(
                    workspaceId: $0, worktreeId: session?.worktreeId, sessionId: connection.gitSession(sessionId)
                )
            } ?? true,
            workspaceId: session?.workspaceId,
            sessionId: sessionId,
            worktreeId: session?.worktreeId,
            serverId: serverIdHint ?? connection.currentServerId,
            sessionTouchedFiles: sessionTouchedPaths,
            sessionFilesChanged: session?.changeStats?.filesChanged ?? 0
        )
    }

    /// The touched paths this chat's Git button and Git panel both count.
    private var sessionTouchedPaths: [String]? {
        SessionTouchedList.paths(
            model.sessionTouchedList,
            workspaceId: session?.workspaceId,
            sessionId: sessionId,
            stats: session?.changeStats
        )
    }

    /// Loads the session's full touched list once per count it reports,
    /// while a This session count can show: the main checkout's Git button
    /// and panel open on it; a worktree session's panel can switch to it. A
    /// failure keeps the capped list and asks again after a delay.
    func loadSessionTouchedListIfNeeded() {
        guard let session, let workspaceId = session.workspaceId, let api = apiClient else { return }
        // No Git button or panel to count for: not a repository, or Git status off.
        guard mayHaveGit else { return }
        let needed = !ContextBarScoping.isOwnWorktree(session.worktreeId) || model.panel == .git
        guard needed, (session.changeStats?.filesChanged ?? 0) > 0 else { return }
        let filesChanged = session.changeStats?.filesChanged ?? 0
        if let current = model.sessionTouchedList, current.workspaceId == workspaceId,
           current.sessionId == sessionId, current.filesChanged == filesChanged {
            if current.paths != nil || model.sessionTouchedListTask != nil { return }
            if let failedAt = current.failedAt, Date().timeIntervalSince(failedAt) < Self.touchedListRetryDelay { return }
        }
        let sessionId = sessionId
        model.sessionTouchedList = SessionTouchedList(workspaceId: workspaceId, sessionId: sessionId, filesChanged: filesChanged)
        model.sessionTouchedListTask?.cancel()
        model.sessionTouchedListTask = Task { [weak self] in
            let paths: [String]?
            do {
                paths = try await api.listSessionChanges(workspaceId: workspaceId, sessionId: sessionId).files.map(\.path)
            } catch {
                paths = nil
            }
            guard !Task.isCancelled,
                  self?.applySessionTouchedList(paths, sessionId: sessionId, filesChanged: filesChanged) == false
            else { return }
            // Failed: ask again after the delay, even if nothing else
            // re-renders. The chat is not held while the task waits.
            try? await Task.sleep(for: .seconds(Self.touchedListRetryDelay))
            guard !Task.isCancelled else { return }
            self?.setNeedsUpdateProperties()
        }
    }

    /// Records a load's result; false when it failed.
    private func applySessionTouchedList(_ paths: [String]?, sessionId: String, filesChanged: Int) -> Bool {
        model.sessionTouchedListTask = nil
        guard model.sessionTouchedList?.sessionId == sessionId,
              model.sessionTouchedList?.filesChanged == filesChanged else { return true }
        if let paths {
            model.sessionTouchedList?.paths = paths
            return true
        }
        model.sessionTouchedList?.failedAt = Date()
        return false
    }

    /// The chat left: its touched-list load or retry stops; the next
    /// appearance loads again.
    func cancelSessionTouchedListLoad() {
        model.sessionTouchedListTask?.cancel()
        model.sessionTouchedListTask = nil
    }

    private static let touchedListRetryDelay: TimeInterval = 10

    /// Whether this chat's workspace may be a Git repository, so the bar offers
    /// Git (`ChatBarItems.mayOfferGit`), from the status loaded for this
    /// workspace only.
    var mayHaveGit: Bool {
        guard connection.offersGit || connection.gitSession(sessionId) != nil, let workspaceId = session?.workspaceId else { return false }
        let workspace = connection.workspaceStore.workspaces.first { $0.id == workspaceId }
        return ChatBarItems.mayOfferGit(gitStatusEnabled: workspace?.gitStatusEnabled, loadedStatus: loadedGitStatus)
    }

    /// The Git status of this chat's workspace and worktree, or nil while the
    /// shared store holds another checkout's (`GitStatusStore.status`). The
    /// bar's availability, badge, accessibility value, menu glance, and the
    /// Git panel all read this one.
    var loadedGitStatus: GitStatus? {
        guard let workspaceId = session?.workspaceId else { return nil }
        return connection.gitStatusStore.status(
            workspaceId: workspaceId, worktreeId: session?.worktreeId, sessionId: connection.gitSession(sessionId)
        )
    }

    /// Asks for this chat's Git status, and tracks it from here on.
    func loadGitStatus() {
        guard let workspaceId = session?.workspaceId, let api = connection.apiClient else { return }
        let workspace = connection.workspaceStore.workspaces.first { $0.id == workspaceId }
        connection.gitStatusStore.loadInitial(
            workspaceId: workspaceId,
            worktreeId: session?.worktreeId,
            sessionId: connection.gitSession(sessionId),
            apiClient: api,
            gitStatusEnabled: workspace?.gitStatusEnabled ?? true
        )
    }

    /// What makes this chat ask for its Git status again on a server that goes by session, which
    /// pushes none; nil on every other server.
    var sessionGitWork: ChatObservedValues.SessionGitWork? {
        guard connection.gitSession(sessionId) != nil, let session else { return nil }
        return .init(
            edits: session.changeStats?.mutatingToolCalls ?? 0,
            isRunning: session.status == .busy || session.status == .stopping
        )
    }

    /// The server said that Git goes by session, or the chat edited files or ended a run, whose
    /// shell commands may have changed some.
    func followSessionGit(from previous: ChatObservedValues.SessionGitWork?, to next: ChatObservedValues.SessionGitWork?) {
        guard previous != next, let next, let workspaceId = session?.workspaceId else { return }
        guard let previous else { return loadGitStatus() }
        guard previous.edits != next.edits || !next.isRunning else { return }
        connection.gitStatusStore.invalidate(
            workspaceId: workspaceId, worktreeId: session?.worktreeId, sessionId: sessionId, apiClient: apiClient
        )
    }

    /// What the Git button says at a glance: the branch, and how many changed
    /// files the panel lists when it opens (the session's own in the main
    /// checkout, every change in the session's worktree). Nil outside Git.
    var gitBarSummary: (branch: String?, changedFiles: Int)? {
        gitGlance.map { ($0.status.branch, $0.changedFiles) }
    }

    /// The Git item's details in the menu, after its label: the changed-file
    /// count the button shows, the lines those files changed, and the commits
    /// the branch is ahead of and behind its upstream. Nil outside Git.
    var gitMenuDetail: String? {
        guard let glance = gitGlance else { return nil }
        return ChatBarItems.gitMenuDetail(
            changedFiles: glance.changedFiles,
            added: glance.added,
            removed: glance.removed,
            ahead: glance.status.ahead,
            behind: glance.status.behind
        )
    }

    /// The Git status and the counts the panel opens with, scoped the way the
    /// panel scopes them (`ContextBarScoping`, This session).
    private var gitGlance: GitGlance? {
        guard let gitStatus = loadedGitStatus, gitStatus.isGitRepo else { return nil }
        let session = session
        let changes = ContextBarScoping.displayedChanges(
            gitStatus: gitStatus,
            sessionId: sessionId,
            worktreeId: session?.worktreeId,
            fileScope: ContextBarScoping.defaultFileScope(sessionId: sessionId, worktreeId: session?.worktreeId),
            touchedPaths: sessionTouchedPaths,
            reportedTouchedCount: session?.changeStats?.filesChanged ?? 0
        )
        return GitGlance(status: gitStatus, changedFiles: changes.fileCount, added: changes.addedLines, removed: changes.removedLines)
    }

    /// The Files panel (UIKit), as a sheet or in the attached leaf. It
    /// reads this chat's session, server stores, and tab live; once the chat
    /// is gone it shows what it last read.
    func filePanelScreen() -> RouterScreen {
        .controller(filePanelController())
    }

    func filePanelController() -> () -> UIViewController {
        { [weak self] in
            guard let self, let root = self.root else {
                preconditionFailure("The Files panel presents only while its chat is alive")
            }
            return ChatFilePanelViewController(
                root: root,
                inputs: { [weak self] in self?.filePanelInputs },
                onClose: { [weak self] in self?.closePanel(.files) }
            )
        }
    }

    /// The Files panel's values: the session's checkout, this chat's server
    /// stores, and its review-comment scope.
    private var filePanelInputs: ChatFilePanelInputs {
        let session = session
        return ChatFilePanelInputs(
            sessionId: sessionId,
            workspaceId: session?.workspaceId,
            serverId: serverIdHint ?? connection.currentServerId,
            worktreeId: session?.worktreeId,
            reviewCommentSelectionScope: .activeSession(reviewCommentSelectionRouter),
            connection: connection,
            fileIndexStore: connection.fileIndexStore,
            navigation: appNavigation
        )
    }

    func reviewCommentStashScreen(_ presentation: ReviewCommentStripChrome.StashPresentation) -> RouterScreen {
        let comments = reviewComments
        return .controller({ [weak self] in
            ReviewCommentStashViewController(
                stash: comments,
                editing: presentation.initialEditingComment,
                onClose: { [weak self] in self?.model.reviewCommentStashPresentation = nil }
            )
        })
    }

    /// Share with redaction review, as a sheet in compact width or the
    /// attached leaf in regular width (`attachedLeafScreen`). The sheet
    /// reads `shareReview` itself, so the preview updates while it is up.
    func shareRedactionScreen() -> RouterScreen {
        .controller(shareRedactionController())
    }

    func shareRedactionController() -> () -> UIViewController {
        { [weak self] in
            guard let self else { preconditionFailure("Share presents only while its chat is alive") }
            return ShareSessionRedactionViewController(
                review: self.shareReview,
                isSharing: { [weak self] in self?.actionHandler.isSending ?? false },
                onRefresh: { [weak self] in self?.scheduleSharePreflight() },
                onShare: { [weak self] in self?.publishSessionWithCurrentRedactionPolicy() },
                onCancel: { [weak self] in
                    self?.cancelSharePreflight()
                    self?.closePanel(.share)
                }
            )
        }
    }

    /// The session title's widest size, from the chat's own width (the
    /// timeline column), not the screen: a split column or a resized window
    /// leaves less.
    func updateTitleMaxWidth() {
        let accessibilitySize = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        let reservedChromeWidth: CGFloat = accessibilitySize ? 220 : 178
        let upperBound: CGFloat = accessibilitySize ? 260 : 320
        let next = max(132, min(upperBound, timelineWidth - reservedChromeWidth))
        if model.titleMaxWidth != next { model.titleMaxWidth = next }
    }
}

// MARK: - Composer source

extension ChatViewController: ChatComposerSource {
    private var composerTheme: (colors: ComposerThemeColors, theme: AppTheme) {
        let themeStore = root?.themeStore
        let themeID = themeStore?.activeThemeID ?? ThemeRuntimeState.currentThemeID()
        return (ComposerThemeColors(palette: themeID.palette), themeStore?.appTheme ?? themeID.appTheme)
    }

    var composerContent: ComposerBarContent {
        let (colors, theme) = composerTheme
        let reviewing = model.activeReviewCommentRequest != nil
        let ask = composerAskRequest
        let pickers = ComposerAction.Chrome.pickers(for: traitCollection)
        let attachments = composerVisibleAttachments
        let uploads = model.attachmentUploads.map { batch in
            var batch = batch
            batch.keep(only: Set(attachments.map(\.id)))
            return batch
        }
        return ComposerBarContent(
            text: composerDraftController.text,
            textBeforeRecording: model.composerTextBeforeRecording,
            pendingAttachments: attachments,
            pendingRepoPointers: composerDraftController.repoPointers,
            isBusy: sessionManager.isBusy,
            busyStreamingBehavior: model.busyStreamingBehavior,
            busyWords: busySendWords,
            isSending: composerIsSending,
            pendingReviewCommentCount: reviewing ? 0 : reviewComments.stagedCount,
            placeholderOverride: reviewing ? "Comment…" : greetingComposerPlaceholder,
            allowsEmptySubmit: false,
            sendProgressText: uploads?.statusLine ?? actionHandler.sendProgressText
                ?? model.openingOffer.map { String(localized: "Opening \($0.title)\u{2026}") },
            isStopping: isStopping,
            // `ChatComposerOwner` drops the mic while a call holds it (`ComposerShared.dictation`).
            voiceInputManager: voiceInputManager,
            onLiveVoiceSelected: liveVoiceEntry,
            // The input bar is the call surface while a call holds the composer.
            liveVoiceCall: liveVoiceCall?.composerCall,
            askRequest: ask,
            askMarkdownResourceAccess: ask.map {
                connection.sessionContent.markdownResourceAccess(
                    serverID: resolvedServerId,
                    workspaceID: $0.workspaceId ?? timelineWorkspaceId,
                    sessionID: $0.sessionId,
                    audioPlayer: audioPlayer,
                    includesInlineMedia: true
                )
            } ?? .empty,
            slashCommands: availableSlashCommands,
            fileSuggestions: chatState.fileSuggestions,
            modelCatalog: chatState.cachedModels,
            appliesOuterPadding: true,
            // The row ("+", model, thinking) shows with focus at every width, as on
            // iPhone; a chat at rest shows only the input. Quick Session keeps it up.
            alwaysShowActionRow: false,
            allowsExpansion: ask == nil,
            allowsAttachments: connection.uploadsAvailable,
            attachmentButtonPlacement: .leading,
            actionRowMinimumHeight: 0,
            showsAccessoryRow: true,
            autocorrectionEnabled: true,
            inputAccessibilityIdentifier: "chat.input",
            sendAccessibilityIdentifier: "chat.send",
            actionRow: composerActionRow(colors: colors, theme: theme, pickers: pickers),
            colors: colors,
            reduceMotion: UIAccessibility.isReduceMotionEnabled,
            suppressKeyboard: false,
            focusRequestID: 0,
            keyboardLanguage: nil,
            mediaImportEpoch: 0,
            attachmentUploads: uploads.map { batch in
                ComposerAttachmentUploads(
                    batch: batch,
                    onCancel: { [weak self] in self?.cancelAttachmentUploads() },
                    onRetry: { [weak self] in self?.retryAttachmentUploads() }
                )
            },
            offers: model.offers,
            onOffer: { [weak self] in self?.open($0) },
            isOpeningOffer: model.openingOffer != nil
        )
    }

    private func composerActionRow(
        colors: ComposerThemeColors,
        theme: AppTheme,
        pickers: ComposerAction.Chrome
    ) -> ComposerActionRow {
        if model.activeReviewCommentRequest != nil {
            let templates = QuickCommentTemplate.quickCommentTemplates(root?.quickCommentTemplateStore.templates ?? [])
            return ComposerActionRow(
                leading: templates.map { template in
                    .reviewChip(
                        id: "chat.reviewComment.\(template.id.uuidString)",
                        title: template.title,
                        systemImage: template.systemImage,
                        onTap: { [weak self] in self?.applyQuickCommentTemplate(template) }
                    )
                },
                trailing: [.reviewCancel { [weak self] in self?.cancelReviewCommentInput() }],
                leadingScrolls: true
            )
        }
        let resolvedModel = ModelCatalogLookup.model(matching: session?.model, in: chatState.cachedModels)
        let modelID = ModelCatalogLookup.canonicalID(session?.model, in: chatState.cachedModels)
        return .sessionToolbar(
            modelTitle: session?.model.map(shortModelName) ?? "Model",
            modelProvider: session?.model.flatMap(providerFromModel),
            modelID: modelID,
            modelProviderName: resolvedModel?.providerName,
            thinkingLevel: chatState.thinkingLevel,
            thinkingTint: theme.thinking.color(for: chatState.thinkingLevel),
            supportedThinkingLevels: ThinkingLevelMenuSource.levels(
                for: session?.model,
                in: chatState.cachedModels
            ),
            colors: colors,
            chrome: pickers,
            onModelTap: { [weak self] in self?.model.openModelPicker(from: $0) },
            onThinkingSelect: { [weak self] level in self?.setThinking(level) },
            onSaveThinkingAsDefault: canPersistSessionDefaults ? { [weak self] in
                self?.saveThinkingAsDefault()
            } : nil
        )
    }

    var composerDraftStore: ComposerDraftStore? { root?.composerDraftStore }
    var composerMediaImportGate: ComposerMediaImportGate? { composerDraftController.mediaImportGate }

    func composerSetText(_ text: String) { setComposerText(text) }
    var composerFilePicksAsWords: Bool { composerDraftController.mode != .message }
    func composerSetTextBeforeRecording(_ value: String?) { model.composerTextBeforeRecording = value }
    func composerSetPendingAttachments(_ value: [PendingAttachment]) { setComposerPendingAttachments(value) }
    func composerSetPendingRepoPointers(_ value: [PendingFileReference]) {
        composerDraftController.repoPointers = value
    }
    func composerSetBusyStreamingBehavior(_ value: StreamingBehavior) { model.busyStreamingBehavior = value }

    func composerInputFocusDidChange(_ focused: Bool) {
        footerAbove?.setNeedsUpdateProperties()
    }

    func composerAskCollapsedDidChange(_ collapsed: Bool) {
        footerAbove?.setNeedsUpdateProperties()
    }

    func composerAskDraftDidChange(_ draft: AskDraft?, for requestID: String) {
        connection.askRequestStore.setDraft(draft, for: requestID)
    }

    func composerAskDraft(for requestID: String) -> AskDraft? {
        connection.askRequestStore.draft(for: requestID)
    }

    /// From under the bar to the keyboard or the screen's bottom. The strip over the composer
    /// steps aside for a tall question (`showsChatViewsWithActiveAsk`), so it takes nothing.
    var composerRoom: CGFloat? {
        guard isViewLoaded, contentBottomGuide.layoutFrame.height > 1 else { return nil }
        return contentBottomGuide.layoutFrame.maxY - view.safeAreaInsets.top - 8
    }

    func composerSend() { sendComposerAction(draftClearance: .afterSuccess) }
    func composerStop() { stopTurn() }
    func composerExpand() { presentComposer() }

    func composerSubmitAsk(
        _ request: AskRequest,
        answers: [String: AskAnswer],
        completion: @escaping AskResponseSubmission.Completion
    ) {
        handleComposerAskSubmit(request, answers, completion: completion)
    }

    func composerIgnoreAsk(_ request: AskRequest, completion: @escaping AskResponseSubmission.Completion) {
        handleComposerAskIgnoreAll(request, completion: completion)
    }

    func composerFileSuggestionQuery(_ query: String?) { updateFileSuggestions(query: query) }

    func composerPrepareVoiceInput(_ manager: VoiceInputManager) async throws {
        try await prepareChatVoiceInput(manager)
    }

    var isComposerExpanded: Bool { model.showComposer }
    func composerExpandedDidClose() { model.showComposer = false }

    func makeExpandedComposer() -> ExpandedComposerViewController {
        let configuration = ExpandedComposerConfiguration(
            voiceInputManager: voiceInputManager,
            onPrepareVoiceInput: { [weak self] in try await self?.prepareChatVoiceInput($0) },
            onLiveVoiceSelected: liveVoiceEntry,
            onSend: { [weak self] in self?.sendComposerAction(draftClearance: .afterSuccess) },
            onModelTap: { [weak self] in self?.model.openModelPicker(from: $0) },
            onThinkingSelect: { [weak self] level in self?.setThinking(level) },
            onSaveThinkingAsDefault: canPersistSessionDefaults ? { [weak self] in
                self?.saveThinkingAsDefault()
            } : nil,
            onFileSuggestionQuery: { [weak self] query in self?.updateFileSuggestions(query: query) },
            onTextChange: { [weak self] in self?.setComposerText($0) },
            onTextBeforeRecordingChange: { [weak self] in self?.model.composerTextBeforeRecording = $0 },
            onAttachmentsChange: { [weak self] in self?.setComposerPendingAttachments($0) },
            onRepoPointersChange: { [weak self] in self?.composerDraftController.repoPointers = $0 },
            composerDraftStore: root?.composerDraftStore,
            mediaImportGate: composerDraftController.mediaImportGate,
            offers: model.offers,
            onOffer: { [weak self] in self?.open($0) },
            offersAttach: connection.uploadsAvailable,
            preservesVoiceInputOnDismiss: true
        )
        return ExpandedComposerViewController(configuration: configuration, live: expandedComposerLiveState)
    }

    /// The chat's current draft and session values for the open expanded composer.
    var expandedComposerLiveState: ExpandedComposerLiveState {
        let (colors, theme) = composerTheme
        return ExpandedComposerLiveState(
            text: composerDraftController.text,
            textBeforeRecording: model.composerTextBeforeRecording,
            pendingAttachments: composerVisibleAttachments,
            pendingRepoPointers: composerDraftController.repoPointers,
            filePicksAsWords: composerDraftController.mode != .message,
            isBusy: sessionManager.isBusy,
            busyStreamingBehavior: model.busyStreamingBehavior,
            busyWords: busySendWords,
            slashCommands: availableSlashCommands,
            fileSuggestions: chatState.fileSuggestions,
            modelCatalog: chatState.cachedModels,
            session: session,
            thinkingLevel: chatState.thinkingLevel,
            supportedThinkingLevels: ThinkingLevelMenuSource.levels(
                for: session?.model,
                in: chatState.cachedModels
            ),
            isSubmitInFlight: composerIsSending,
            colors: colors,
            thinkingTint: theme.thinking.color(for: chatState.thinkingLevel)
        )
    }
}

/// The page the Git panel opens for a file the session touched that Git
/// cannot diff (committed and clean, outside the repository, or in a
/// worktree that is gone): the session's copy of it. It runs in its own
/// screen, so the panel's server connection goes on explicitly.
@MainActor
enum SessionFilePages {
    static func sessionTouchedFileViewer(
        workspaceId: String,
        worktreeId: String?,
        sessionId: String,
        serverId: String?,
        path: String,
        navigationContext: FileBrowserNavigationContext,
        reviewCommentSelectionScope: ReviewCommentSelectionScope?,
        connection: ServerConnection
    ) -> FileViewerViewController {
        let store = connection.workspaceStore
        let workspace = store.activeServerId
            .flatMap { store.workspacesByServer[$0]?.first { $0.id == workspaceId } }
            ?? store.workspaces.first { $0.id == workspaceId }
        let configuration = FileViewerViewController.Configuration(
            workspaceId: workspaceId,
            worktreeId: worktreeId,
            serverId: serverId,
            filePath: path,
            fileName: path.lastPathComponentForDisplay,
            source: .sessionTouched(SessionTouchedFileOrigin(
                sessionId: sessionId,
                workspaceRuntime: workspace?.runtime,
                hostMount: workspace?.hostMount
            )),
            sessionId: sessionId,
            workspaceRuntime: workspace?.runtime,
            navigationContext: navigationContext,
            reviewCommentSelectionScope: reviewCommentSelectionScope
        )
        return FileViewerViewController(
            configuration: configuration,
            services: .init(connection: connection)
        )
    }

    /// A comment started on a pushed file closes the panel first, so it
    /// reaches the chat's composer.
    static func closingPanelScope(
        _ scope: ReviewCommentSelectionScope?,
        closePanel: @escaping () -> Void
    ) -> ReviewCommentSelectionScope? {
        guard case .activeSession(let router) = scope else { return scope }
        return .activeSession(router.retargetingDispatch { request in
            closePanel()
            router.dispatch(request)
        })
    }
}
