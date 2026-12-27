import UIKit

// The chat's timeline and the values only it reads: chrome style, extension
// surfaces, the reader, and the destinations a row opens.

extension ChatViewController {
    /// The Agent's own chat style when it states one, else Settings → Chat →
    /// Style, at every width. Until this app run has read the server's Agents the
    /// Settings style draws the chat (`AgentChatStyleDirectory`).
    var chatDisplayStyle: AppPreferences.ChatDisplay.Style {
        _ = model.chatDisplayRefresh
        guard let serverId = resolvedServerId,
              let agentId = session?.launch?.agentId,
              let agentStyle = AgentChatStyleDirectory.style(serverId: serverId, agentId: agentId)
        else { return AppPreferences.ChatDisplay.style }
        return agentStyle
    }

    var timelineChromeStyle: ChatTimelineChromeStyle {
        .for(chatDisplayStyle)
    }

    /// The session's extension surfaces without the working text. The working
    /// row observes that text itself; reading it here would rerun this screen's
    /// `updateProperties()` on every elapsed-time tick.
    var extensionSurfaceState: ExtensionSurfaceState {
        extensionSurface.layout
    }

    var extensionSurface: SessionExtensionSurface {
        connection.extensionSurfaces.surface(for: sessionId)
    }

    var contextUsageSnapshot: ContextUsageSnapshot {
        let fallbackWindow: Int?
        if let model = session?.model {
            fallbackWindow = inferContextWindow(from: model)
        } else {
            fallbackWindow = nil
        }

        return ContextUsageSnapshot(
            tokens: session?.contextTokens,
            window: session?.contextWindow ?? fallbackWindow
        )
    }

    /// Commit and path-pill destinations are built here, not by the timeline, so the timeline
    /// holds no app services.
    private var timelineDestinationAction: ChatTimelineOpenDestination {
        let presenter = ChatTimelineDestinationPresenter(connection: connection)
        // Regular width opens it beside the chat, like the reader; narrow
        // width keeps the modal.
        return { [weak self] request in
            if request.placement != .here {
                let content = presenter.paneContent(for: request)
                PaneOpenMenu.place(request.placement, from: request.sourceView) { content }
            } else if let self, opensPanelsBeside {
                showPanel(.timeline(request.panelTarget))
            } else {
                presenter.open(request)
            }
        }
    }

    /// Older history pages load through this chat's own session runtime, rebound to the
    /// connection it already uses. The timeline only decides when to call it.
    private var olderTimelinePageAction: @MainActor () async -> Bool {
        let sessionManager = sessionManager
        let connection = connection
        return {
            let loaded = await sessionManager.loadOlderTracePage(
                connection: connection,
                sessionStore: connection.sessionStore
            )
            Self.reportOlderHistoryFailure(loaded: loaded, sessionManager: sessionManager, connection: connection)
            return loaded
        }
    }

    /// An older page the user asked for (Show Earlier, an outline jump) that the server did
    /// not deliver says so, instead of leaving the tap with no visible result.
    static func reportOlderHistoryFailure(
        loaded: Bool,
        sessionManager: ChatSessionManager,
        connection: ServerConnection
    ) {
        guard !loaded, sessionManager.olderHistoryLoadFailed else { return }
        connection.extensionToast = Self.olderHistoryFailureMessage
    }

    /// An outline jump that could not reach its row says why, so a tap never does nothing.
    static func reportOlderHistoryJump(_ outcome: ChatSessionManager.OlderHistoryJump, connection: ServerConnection) {
        switch outcome {
        case .reached: return
        case .failed: connection.extensionToast = olderHistoryFailureMessage
        case .notInHistory: connection.extensionToast = "That entry is no longer in this chat's history."
        }
    }

    private static let olderHistoryFailureMessage = "Couldn't load earlier messages from the server. Try again."

    static func currentToolFileTarget(
        serverId: String?,
        routeScope: SessionRouteScope?,
        sessionId: String,
        path: String
    ) -> WorkspaceLinkedFileNavTarget? {
        guard let serverId, !serverId.isEmpty else { return nil }
        switch routeScope {
        case .workspace(let workspaceId) where !workspaceId.isEmpty:
            return .sessionFile(
                serverId: serverId,
                workspaceId: workspaceId,
                sessionId: sessionId,
                path: path,
                sourceSessionId: sessionId
            )
        case .workspace, nil:
            return nil
        }
    }

    /// Origin stamp applied by ``openTimelineReader``.
    /// Uses the live composer destination when it belongs to this chat;
    /// otherwise the source-chat composer destination. When `composerDestination`
    /// is nil (for example, on a host without uploads), always stamps nil.
    /// Always overwrites any incoming payload stamp, including nil.
    static func stampedTimelineReaderPayload(
        _ payload: ChatReaderPayload,
        sessionId: String,
        composerDestination: ComposerCanvasDestination?,
        lockOrigin: ScopedLockTarget? = nil
    ) -> ChatReaderPayload {
        guard let composerDestination else {
            return payload.stamped(with: nil, lockOrigin: lockOrigin)
        }
        let destination = ComposerCanvasActiveDestination.current.flatMap { current in
            current.sessionId == sessionId ? current : nil
        } ?? composerDestination
        return payload.stamped(with: destination, lockOrigin: lockOrigin)
    }

    /// This chat's lock scope; a reader opened from it follows the same lock.
    private var readerLockOrigin: ScopedLockTarget? {
        guard let serverId = resolvedServerId else { return nil }
        return ScopedLockService.shared.sessionTarget(
            serverId: serverId,
            sessionId: sessionId,
            workspaceId: session?.workspaceId ?? workspaceIdHint
        )
    }

    func openTimelineReader(_ payload: ChatReaderPayload) {
        guard let store = root?.chatReaderPayloadStore else { return }
        scrollController.suspendForNavigation()
        // The row may show a tool's output; the document it names is the live
        // file the pencil edits, read from this chat's own checkout.
        var readerPayload = Self.stampedTimelineReaderPayload(
            payload,
            sessionId: sessionId,
            composerDestination: activeCanvasDestination,
            lockOrigin: readerLockOrigin
        )
        if case .document(let content, _) = readerPayload.kind {
            readerPayload.editSubject = liveFileSubject(for: content)
        }
        // Regular width shows every top-bar destination in the attached
        // leaf beside this chat, the reader included; narrow width keeps
        // the pushed `.chatReader` route.
        // The store keeps only what the shell's stack still names, or a chat
        // still holds open as a reader tab; a panel reader holds its payload
        // once it resolves it.
        let target = store.store(readerPayload, retaining: { target in
            appNavigation.containsChatReader(target) || appNavigation.panes.anyChatHoldsReader(target)
        })
        if opensPanelsBeside {
            showPanel(.reader(target))
        } else {
            appNavigation.open(.page(.chatReader(target)), from: .row(paneLeaf ?? appNavigation.panes.mainLeafID))
        }
    }

    /// The live file a reader's bytes name, when this chat can resolve one. The
    /// row may show a tool's output; the pencil edits the file on disk now. A
    /// path in this chat's checkout reads as that workspace file; any other path
    /// the tool reported reads through this session, and the server names the
    /// origin that edits it (a sandbox session's path stays in its sandbox).
    private func liveFileSubject(for content: FullScreenCodeContent) -> DocumentEditSubject? {
        guard let path = content.filePath,
              let serverId = resolvedServerId,
              let workspaceId = timelineWorkspaceId,
              let workspace = connection.workspaceStore.workspaces.first(where: { $0.id == workspaceId }) else {
            return nil
        }
        guard let workspacePath = WorkspaceFileEditPath.reportedPath(
            path,
            runtime: workspace.runtime,
            hostMount: workspace.hostMount,
            worktreeId: session?.worktreeId
        ) else {
            return .file(
                serverId: serverId,
                source: .sessionFile(sessionId: sessionId),
                workspaceId: workspaceId,
                worktreeId: nil,
                path: path,
                skillFile: nil,
                fileKind: FileKind.detect(from: path),
                context: FileEditReadContext(sessionId: sessionId)
            )
        }
        return .file(
            serverId: serverId,
            source: .workspaceFile,
            workspaceId: workspaceId,
            worktreeId: session?.worktreeId,
            path: workspacePath,
            skillFile: nil,
            fileKind: FileKind.detect(from: workspacePath)
        )
    }

    /// The file a tool row changed, over the chat as a tap opens it, or in a
    /// pane from the row's menu.
    private func openCurrentToolFile(path: String, placement: PaneOpenPlacement) {
        let serverId = resolvedServerId
        guard let target = Self.currentToolFileTarget(
            serverId: serverId,
            routeScope: focusedRouteScope,
            sessionId: sessionId,
            path: path
        ), let serverId else {
            connection.extensionToast = "Could not open the current file"
            return
        }
        guard placement == .here else {
            PaneOpenMenu.place(placement, from: view) { PaneOpenContent(file: target) }
            return
        }

        NotificationCenter.default.post(
            name: .workspaceLinkedFileWillOpen,
            object: sessionId,
            userInfo: [Notification.Name.workspaceLinkedFileSourceServerIDKey: serverId]
        )
        appNavigation.open(.page(.linkedFile(target)), from: .row(paneLeaf ?? appNavigation.panes.mainLeafID))
    }

    // MARK: - Timeline

    func makeTimelineConfiguration() -> ChatTimelineConfiguration {
        let extensionLayout = extensionSurfaceState
        // The empty chat's half holds closures back onto this screen, so it is
        // set once the value is built.
        var configuration = ChatTimelineConfiguration(
            items: [],
            hiddenCount: 0,
            renderWindowStep: TimelineRenderWindowPolicy.renderWindowStep,
            // Busy is not chrome: the timeline reads `sessionManager.isBusy` on
            // every apply so it lands with the rows.
            streamingAssistantID: nil,
            sessionId: sessionId,
            serverId: resolvedServerId,
            workspaceId: timelineWorkspaceId,
            agentId: session?.launch?.agentId,
            agentIcon: session?.launch?.agentIcon,
            // A message card names another session, so its header draws that
            // session's identity from its launch snapshot. An unknown sender
            // stays nil and reads as the global avatar.
            senderLaunch: { [sessionStore] sessionId in
                sessionStore.session(id: sessionId)?.launch
            },
            readAloudAvailable: connection.speechAvailable,
            routeScope: focusedRouteScope,
            onFork: { [weak self] in self?.forkFromMessage($0) },
            onOpenCurrentFile: { [weak self] in self?.openCurrentToolFile(path: $0, placement: $1) },
            onOpenSession: { [weak self] in self?.openChildSession($0) },
            onOpenChatReader: { [weak self] in self?.openTimelineReader($0) },
            onCardAction: { [weak self] in self?.runCardAction(itemID: $0, action: $1, from: $2) },
            onBackSwipe: { [weak self] in self?.navigateBackFromChat() },
            onShowEarlier: {},
            scrollController: scrollController,
            reducer: reducer,
            toolOutputStore: reducer.toolOutputStore,
            toolArgsStore: reducer.toolArgsStore,
            toolSegmentStore: reducer.toolSegmentStore,
            toolDetailsStore: reducer.toolDetailsStore,
            sessionContent: connection.sessionContent,
            iconAssetCache: connection.iconAssetCache,
            openDestination: timelineDestinationAction,
            loadOlderPage: olderTimelinePageAction,
            currentModel: session?.model,
            extensionSurface: extensionSurface,
            extensionHiddenThinkingLabel: extensionLayout.hiddenThinkingLabel,
            audioPlayer: audioPlayer,
            reviewCommentSelectionRouter: reviewCommentSelectionRouter,
            topOverlap: timelineTopOverlap,
            bottomOverlap: footerHeight,
            onVisibleAudioStripItemIDsChange: { [weak self] ids in
                guard let self, self.model.visibleAudioStripItemIDs != ids else { return }
                self.model.visibleAudioStripItemIDs = ids
            },
            ownsTimelineProjection: true,
            quietModeEnabled: chatDisplayStyle.foldsWork,
            chromeStyle: timelineChromeStyle,
            sessionManager: sessionManager,
            outlineAvailability: outlineAvailability
        )
        configuration.emptyChat = emptyChatHost
        configuration.usagePlan = usagePlan
        configuration.canReadFiles = connection.apiClient != nil
        configuration.mcpApps = connection.sessionContent.mcpAppAccess(
            connection.serverCapabilities?.mcpApps, serverID: resolvedServerId, sessionID: sessionId
        )
        configuration.onDraft = { [weak self] in self?.takeDraft($0) ?? false }
        configuration.onErrorRowShown = { [weak self] in self?.loadProviderPlansIfNeeded() }
        return configuration
    }

    /// Pushes chrome to the timeline when a value it shows changed. Streaming
    /// and busy are not this clock: the timeline observes the reducer and the
    /// session runtime itself, and this never reads `reducer.items`.
    func updateTimelineChrome() {
        guard let timelineView else { return }
        let extensionLayout = extensionSurfaceState
        let key = ChatTimelineChromeKey(
            workingVisible: extensionLayout.working?.visible,
            hiddenThinkingLabel: extensionLayout.hiddenThinkingLabel,
            serverId: resolvedServerId,
            workspaceId: timelineWorkspaceId,
            agentId: session?.launch?.agentId,
            agentIcon: session?.launch?.agentIcon,
            agentGreeting: model.agentGreeting,
            readAloudAvailable: connection.speechAvailable,
            givesMcpApps: connection.serverCapabilities?.mcpApps?.known != nil,
            routeScope: focusedRouteScope,
            model: session?.model,
            usagePlan: usagePlan,
            canReadFiles: connection.apiClient != nil,
            topOverlap: timelineTopOverlap,
            bottomOverlap: footerHeight,
            quietMode: chatDisplayStyle.foldsWork,
            chromeStyle: timelineChromeStyle,
            reviewTemplates: reviewCommentSelectionRouter.inlineQuickComments.map(\.id)
        )
        guard key != lastTimelineChrome else { return }
        lastTimelineChrome = key
        timeline.update(configuration: makeTimelineConfiguration(), collectionView: timelineView)
    }

}

struct ChatTimelineChromeKey: Equatable {
    let workingVisible: Bool?
    let hiddenThinkingLabel: String?
    let serverId: String?
    let workspaceId: String?
    let agentId: String?
    let agentIcon: IconChoice?
    /// The empty chat's Agent name and description, once read.
    let agentGreeting: ChatAgentGreeting?
    /// `capabilities.speech`: reloaded on foreground and after a failed read aloud.
    let readAloudAvailable: Bool
    /// The server gives views of MCP servers' tools.
    let givesMcpApps: Bool
    let routeScope: SessionRouteScope?
    let model: String?
    /// The plan paying for the session's model, once the server's plans are read.
    let usagePlan: ProviderSignInPresentation?
    /// There is a server to read the rows' files from; a launch shows the chat first.
    let canReadFiles: Bool
    let topOverlap: CGFloat
    let bottomOverlap: CGFloat
    let quietMode: Bool
    let chromeStyle: ChatTimelineChromeStyle
    let reviewTemplates: [UUID]
}
