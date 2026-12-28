import UIKit

/// The chat's router modals, one presentation slot each. The chat sets each
/// slot's request in `updateProperties()` from its model; the slot presents,
/// replaces, and dismisses like a SwiftUI `.sheet(item:)`, and clears the
/// model flag after a swipe-down or the modal's own `finish()`.
@MainActor
final class ChatModalSlots {
    let outline = RouterModalPresenter()
    let files = RouterModalPresenter()
    let git = RouterModalPresenter()
    let context = RouterModalPresenter()
    let share = RouterModalPresenter()
    let modelPicker = RouterModalPresenter()
    let reviewCommentStash = RouterModalPresenter()

    private var all: [RouterModalPresenter] {
        [outline, files, git, context, share, modelPicker, reviewCommentStash]
    }

    weak var anchor: UIViewController? {
        didSet {
            for slot in all { slot.anchor = anchor }
        }
    }

    /// Presents requests made while the chat was off screen.
    func sync() {
        for slot in all { slot.sync() }
    }
}

extension ChatViewController: PaneKeyboardFollowing {}

extension ChatViewController {
    /// A chat panel modal, in a router navigation controller for its bar and
    /// its pushes, at the one width where it presents as a modal at all:
    /// Files and Context push with `Router.push`; the outline is a UIKit
    /// screen that owns its bar and search; Git presents its reviews over
    /// itself. Every slot uses this same id, so a size-class change that
    /// opens or replaces one never races the id of another.
    private var chatAuxiliaryModalID: AnyHashable { AnyHashable("chat.auxiliary") }

    /// Outline, Files, Git, Context, and Share all sit in this one sheet style
    /// at compact width; regular width mounts every one of them in the
    /// attached leaf instead (`updateAttachedLeaf`), Share included, so none
    /// of them needs a second, full-screen presentation of its own.
    private var auxiliaryPresentation: ModalPresentation {
        .sheet.detents([.medium(), .large()], grabber: true, selected: .large).inNavigation()
    }

    /// Every chat modal is a router modal.
    func updateModals() {
        guard let root else { return }
        let auxiliary = auxiliaryPresentation
        // The panel's slot presents it where panels are sheets.
        let sheet = opensPanelsBeside ? nil : model.panel
        let id = { (panel: ChatPanel) in sheet == panel ? self.chatAuxiliaryModalID : nil }

        modals.outline.update(
            id: id(.outline),
            presentation: auxiliary,
            root: root,
            clear: { [weak self] in self?.closePanel(.outline) },
            screen: outlineScreen
        )
        modals.files.update(
            id: id(.files),
            presentation: auxiliary,
            root: root,
            clear: { [weak self] in self?.closePanel(.files) },
            screen: filePanelScreen
        )
        modals.git.update(
            id: id(.git),
            presentation: auxiliary,
            root: root,
            clear: { [weak self] in self?.closePanel(.git) },
            screen: gitPanelScreen
        )
        modals.context.update(
            id: id(.context),
            presentation: auxiliary,
            root: root,
            clear: { [weak self] in self?.closePanel(.context) },
            screen: contextScreen
        )
        modals.share.update(
            id: id(.share),
            presentation: auxiliary,
            root: root,
            onDismiss: { [weak self] in self?.cancelSharePreflight() },
            clear: { [weak self] in self?.closePanel(.share) },
            screen: shareRedactionScreen
        )
        modals.modelPicker.update(
            id: model.showModelPicker ? AnyHashable("model-picker") : nil,
            presentation: .popoverOrSheet(selected: .large).inNavigation(),
            source: model.modelPickerSource,
            root: root,
            clear: { [weak self] in
                self?.model.showModelPicker = false
                self?.model.modelPickerCardAction = nil
            },
            screen: modelPickerScreen
        )
        let stash = model.reviewCommentStashPresentation
        modals.reviewCommentStash.update(
            id: stash.map { AnyHashable($0.id) },
            presentation: .sheet.inNavigation(),
            root: root,
            clear: { [weak self] in self?.model.reviewCommentStashPresentation = nil },
            screen: {
                guard let stash else { preconditionFailure("The stash sheet presents only with its presentation") }
                return reviewCommentStashScreen(stash)
            }
        )
    }

    /// The model picker (UIKit), given the chat's server explicitly; its
    /// current model follows the session while it is up.
    func modelPickerScreen() -> RouterScreen {
        let current = session?.model
        let agentId = session?.launch?.agentId
        let chatState = chatState
        let hostDisplayName = connection.shownServerName
        let canEditModelList = connection.keepsModelList
        let onSetDefault: ((ModelInfo) async throws -> Void)? = canPersistSessionDefaults ? { [weak self] model in
            guard let self else { return }
            guard let api = self.connection.apiClient else { throw QuickSessionError.noConnection }
            try await ModelDefaultPersistence.save(model, agentId: self.session?.launch?.agentId, api: api)
            if self.session?.launch?.agentId == nil, let models = try? await api.listModels() {
                self.chatState.cachedModels = models
            }
            // Last: the picker closes after this, and would take the switch's AI sharing question
            // with it.
            self.applyModelSelection(model)
        } : nil
        return .liveController({ [weak self] in
            ModelPickerViewController(
                currentModel: current,
                chatState: chatState,
                apiClient: { [weak self] in self?.connection.apiClient },
                hostDisplayName: hostDisplayName,
                defaultAgentId: agentId,
                onSelect: { self?.handleModelSelection($0) },
                onSetDefault: onSetDefault,
                canEditModelList: canEditModelList
            )
        }, update: { $0.currentModel = current })
    }

    /// The panel the attached leaf shows, or nil where panels present as
    /// sheets or when none is open.
    var panelBeside: ChatPanel? {
        opensPanelsBeside ? model.panel : nil
    }

    /// Panels slide in as the chat's attached leaf, beside it in its pane
    /// host, in regular width (iPad, the Duo's inner display) and are sheets
    /// in compact width. A size-class change while a panel is open moves it
    /// between the leaf and the sheet; its pushed pages close. A reader moves
    /// to the pushed reader route, a timeline file or commit to the modal it
    /// opens as there, and an extension panel to its full-screen page.
    func updateAttachedLeaf() {
        guard let root else { return }
        // Taken off the screen by a lock, or out of its stack by a back swipe that can still be called off, the chat
        // gets a pass with no pane host around it: closing the panel there would lose what is written in it.
        guard parent != nil || view.window != nil, !isLeavingStack else { return }
        if !AdaptiveWidth.isWide(traitCollection), !attachedLeaf.coversBelowBar {
            // Cleared on the model, not through `showPanel`: the route the
            // reader moves to still names its payload.
            switch model.panel {
            case .reader(let target)?:
                model.panel = nil
                appNavigation.open(.page(.chatReader(target)), from: .row(paneLeaf ?? appNavigation.panes.mainLeafID))
            case .timeline(let target)?:
                model.panel = nil
                ChatTimelineDestinationPresenter(connection: connection)
                    .open(target.request(sourceView: view, presenter: self))
            case .linkedFile(let target)?:
                model.panel = nil
                openLinkedFileOverChat(target)
            case .panel(let id, let page)?:
                model.panel = nil
                Router.push(makePanelScreen(id, page: page, closes: false), from: self)
            case .read(let url)?:
                model.panel = nil
                Router.push(makeInternalURLViewer(url, closes: false), from: self)
            case .thing(let id)?:
                model.panel = nil
                Router.push(makeThingScreen(id), from: self)
            default:
                break
            }
        }
        let panel = panelBeside
        attachedLeaf.show(
            panel.map { panel in
                AttachedLeafController.Panel(
                    id: AnyHashable(panel),
                    pairing: PanePairing(panelRole(panel), beside: .chat),
                    route: paneEntry(for: panel),
                    makeScreen: attachedLeafScreen(panel)
                )
            },
            root: panel == nil ? nil : root
        )
    }

    /// Whether a pop, or a back swipe still held, has taken the chat's screen out of its stack.
    private var isLeavingStack: Bool {
        screen.parent == nil && screen.presentingViewController == nil && view.window?.rootViewController !== screen
    }

    /// A panel's link, so the window restores it beside this chat: Files and
    /// Git name the chat's workspace, an extension panel its session and
    /// surface; Outline, Context, Share and readers have none.
    private func paneEntry(for panel: ChatPanel) -> PaneStackEntry? {
        guard let serverId = connection.currentServerId ?? serverIdHint else { return nil }
        if case .panel(let id, let page) = panel {
            return PaneStackEntry(serverId: serverId, route: .panel(session: sessionId, id: id, page: page))
        }
        if case .read(let url) = panel {
            return PaneStackEntry(serverId: serverId, route: .read(session: sessionId, url: url))
        }
        guard let workspaceId = session?.workspaceId ?? workspaceIdHint else { return nil }
        switch panel {
        case .files:
            return PaneStackEntry(serverId: serverId, route: .files(workspace: workspaceId, path: nil))
        case .git:
            return PaneStackEntry(serverId: serverId, route: .git(workspace: workspaceId, worktree: session?.worktreeId))
        case .outline, .context, .share, .reader, .timeline, .linkedFile, .panel, .read, .thing:
            return nil
        }
    }

    /// A relaunch starts at the saved reading position.
    func takeRestoredPaneState() {
        if let scroll = appNavigation.panes.takeRestoredScroll(for: sessionId) {
            scrollController.adoptReentryIntent(
                ChatScrollReentryIntent(savedItemID: scroll.itemId, relativeY: CGFloat(scroll.relativeY))
            )
        }
    }

    /// Opens the panel waiting for this chat (`ScenePanes.pendingPanel`): the
    /// one it had beside it before a relaunch, or a panel link. Read in the
    /// update pass, so a chat already on screen opens it too. Where panels
    /// open beside, it opens there; a narrower window keeps a restored Files
    /// or Git closed rather than raising a sheet, and shows an extension
    /// panel full screen. It waits for what the server says of itself, which a
    /// launch reads after the chat shows: only that tells a plugin's view from
    /// an extension's surface.
    func openPendingPanel() {
        // Read in the pass, so handing this chat a panel runs the pass again;
        // opened after it, since opening changes what the pass reads.
        guard appNavigation.panes.pendingPanel(for: sessionId) != nil, connection.serverCapabilities != nil else { return }
        Task { @MainActor [weak self] in
            guard let self, viewIfLoaded?.window != nil,
                  let route = appNavigation.panes.takePendingPanel(for: sessionId) else { return }
            switch route {
            case .files where opensPanelsBeside: showPanel(.files)
            case .git where opensPanelsBeside: showPanel(.git)
            case .panel(_, let id, _, let page): openExtensionPanel(id, page: page)
            case .read(_, let url): openInternalURL(url)
            default: break
            }
        }
    }

    /// The pane hints of one of this session's widgets, as it holds them now.
    private func panelHints(_ surfaceId: String) -> ExtensionPanelHints? {
        connection.extensionSurfaces.surface(for: sessionId).layout
            .nativeSurfaces[surfaceId]?.surface.presentation.panelHints
    }

    /// Opens a surface's panel pane, or a chat view at `page`, beside this
    /// chat, or full screen where panels do not open beside.
    func openExtensionPanel(_ id: String, page: String? = nil) {
        if opensPanelsBeside {
            showPanel(.panel(id, page: page))
        } else {
            Router.push(makePanelScreen(id, page: page, closes: false), from: self)
        }
    }

    /// A panel's screen: a chat view's page when `id` is one of this chat's
    /// views (`isChatView`), else the widget's panel pane.
    func makePanelScreen(_ id: String, page: String?, closes: Bool) -> UIViewController {
        if isChatView(id), let screen = makeChatViewScreen(id, page: page, closes: closes) { return screen }
        return makeExtensionPanel(id, onClose: closes ? { [weak self] in self?.closePanel(.panel(id, page: page)) } : nil)
    }

    /// The panel pane for a widget of this chat's session. `onClose`: it is
    /// the attached leaf, with Close; a pushed page leaves by Back.
    private func makeExtensionPanel(_ surfaceId: String, onClose: (() -> Void)?) -> ExtensionPanelViewController {
        let connection = connection
        let sessionId = sessionId
        let sessionStore = sessionStore
        return ExtensionPanelViewController(
            source: ExtensionPanelSource(
                surfaceId: surfaceId,
                actions: extensionDrawerActions(),
                snapshot: { [weak connection] in
                    connection?.extensionSurfaces.surface(for: sessionId).layout
                        .nativeSurfaces[surfaceId].map(ExtensionPanelSnapshot.init(state:))
                },
                session: {
                    switch sessionStore.session(id: sessionId)?.status {
                    case .starting?, .busy?: .busy
                    case .ready?, .error?, .unknown?: .idle
                    case .stopping?, .stopped?, nil: .ended
                    }
                },
                chatTitle: { sessionStore.session(id: sessionId)?.displayTitle }
            ),
            lock: pageLock,
            locks: pageLocks,
            onClose: onClose
        )
    }

    /// Opens one of this session's internal URLs (`proc://bash-3`) in the
    /// viewer beside this chat, or full screen where panels do not open beside.
    func openInternalURL(_ url: String) {
        if opensPanelsBeside {
            showPanel(.read(url))
        } else {
            Router.push(makeInternalURLViewer(url, closes: false), from: self)
        }
    }

    /// The viewer for one of this session's internal URLs. `closes`: it is the
    /// attached leaf, with Close; a pushed page leaves by Back.
    func makeInternalURLViewer(_ url: String, closes: Bool) -> InternalURLViewController {
        let connection = connection
        let sessionId = sessionId
        // The session's routes as the chat reaches them now, or did if a lock took it away since; none
        // while it has none yet.
        let lastScope = focusedRouteScope
        let routes: @MainActor () throws -> (APIClient, SessionRouteScope) = { [weak self] in
            guard let api = connection.apiClient, let scope = self?.focusedRouteScope ?? lastScope else {
                throw CancellationError()
            }
            return (api, scope)
        }
        return InternalURLViewController(
            source: InternalURLViewerSource(
                url: url,
                read: { from in
                    let (api, scope) = try routes()
                    return try await api.getInternalURLView(scope: scope, sessionId: sessionId, url: url, from: from)
                },
                stop: {
                    let (api, scope) = try routes()
                    try await api.stopInternalURL(scope: scope, sessionId: sessionId, url: url)
                },
                pinMenu: { [weak self, weak connection] in
                    let route = PaneRoute.read(session: sessionId, url: url)
                    guard let self, let connection, connection.takesPin(route), let api = connection.apiClient else { return [] }
                    return [PinMenu.toggle(
                        route: route,
                        identifiers: ("internalURL.menu.pin", "internalURL.menu.unpin"),
                        pins: connection.pins, api: api, view: view
                    ).action]
                }
            ),
            lock: pageLock,
            locks: pageLocks,
            onClose: closes ? { [weak self] in self?.closePanel(.read(url)) } : nil
        )
    }

    /// The surface this chat's panel pane shows beside it, for its pill.
    var shownPanelSurfaceId: String? {
        if case .panel(let surfaceId, _)? = panelBeside { return surfaceId }
        return nil
    }

    /// A tap on the pill of the surface the pane shows: the pane takes focus.
    func focusExtensionPanel() {
        PaneHostController.hosting(self)?.focusCompanion()
    }

    /// Outline, Git, Context, and Files are UIKit screens; the reader is a
    /// `ChatReaderViewController` hosted as the panel's root instead of
    /// pushed onto the shell's stack.
    private func attachedLeafScreen(_ panel: ChatPanel) -> () -> UIViewController {
        switch panel {
        case .files: filePanelController()
        case .outline: outlineController()
        case .git: gitPanelController(hostedInPanel: true)
        case .context: contextController()
        case .share: shareRedactionController()
        case .reader(let target): readerPanelController(target)
        case .timeline(let target): timelinePanelController(target)
        case .linkedFile(let target): linkedFilePanelController(target)
        case .panel(let id, let page):
            panelController("The extension panel presents only while its chat is alive") {
                $0.makePanelScreen(id, page: page, closes: true)
            }
        case .read(let url):
            panelController("The internal URL viewer presents only while its chat is alive") {
                $0.makeInternalURLViewer(url, closes: true)
            }
        case .thing(let id):
            panelController("The thing panel presents only while its chat is alive") { $0.makeThingScreen(id) }
        }
    }

    private func makeThingScreen(_ id: String) -> UIViewController {
        guard let root, let serverId = resolvedServerId else {
            preconditionFailure("A thing opens only on its chat's server")
        }
        return ServerItemViewController(thing: id, on: serverId, root: root)
    }

    /// A document, image, or the share redaction review reads at its reading
    /// width; Files, Git, Outline, and Context are lists (`PaneReadingWidth`).
    func panelRole(_ panel: ChatPanel) -> PaneContentRole {
        switch panel {
        case .files, .outline, .git, .context: .list
        case .reader, .share, .timeline, .linkedFile, .read, .thing: .reader
        case .panel(let id, _):
            .custom(isChatView(id)
                ? ExtensionPanelSnapshot.widths(size: chatViewListing(id)?.size)
                : ExtensionPanelSnapshot.widths(for: panelHints(id)))
        }
    }

    /// A file this chat's text links to, as the panel's root, the way a file
    /// pill's viewer is: Back closes the panel.
    private func linkedFilePanelController(_ target: WorkspaceLinkedFileNavTarget) -> () -> UIViewController {
        { [weak self] in
            guard let self else {
                preconditionFailure("The linked file panel presents only while its chat is alive")
            }
            let connection = connection
            var configuration = WorkspaceLinkedFileViewController.viewerConfiguration(
                for: target,
                workspaceRuntime: connection.workspaceStore.workspaces
                    .first { $0.id == target.workspaceId }?.runtime,
                addToChatDestination: activeCanvasDestination
            )
            configuration.isPaneRoot = true
            let viewer = FileViewerViewController(configuration: configuration, services: .init(connection: connection))
            viewer.onLineAnchorNotice = { [weak connection] notice in connection?.extensionToast = notice }
            viewer.onBackNavigation = { [weak self] in self?.closePanel(.linkedFile(target)) }
            return viewer
        }
    }

    /// The one action of a refused send's notice above the composer (`TurnRefusalNotice`).
    func performTurnRefusalAction(_ action: TurnRefusalNotice.Action) {
        switch action {
        case .modelProviders:
            guard let serverId = resolvedServerId else { return }
            appNavigation.open(
                .page(.modelProviders(ModelProvidersNavTarget(serverId: serverId))),
                from: .row(paneLeaf ?? appNavigation.panes.mainLeafID)
            )
        }
    }

    /// A linked file over the chat, as narrow width opens it.
    private func openLinkedFileOverChat(_ target: WorkspaceLinkedFileNavTarget) {
        appNavigation.open(.page(.linkedFile(target)), from: .row(paneLeaf ?? appNavigation.panes.mainLeafID))
    }

    /// A file or commit pill's destination as the column's root, built by
    /// the same presenter the narrow-width modal uses.
    private func timelinePanelController(_ target: ChatTimelinePanelTarget) -> () -> UIViewController {
        { [weak self] in
            guard let self else {
                preconditionFailure("The timeline panel presents only while its chat is alive")
            }
            let closePanel: () -> Void = { [weak self] in self?.closePanel(.timeline(target)) }
            // A comment started in the pane closes it first, as in Git's.
            var closing = target
            closing.reviewCommentSelectionScope = SessionFilePages.closingPanelScope(
                target.reviewCommentSelectionScope,
                closePanel: { [weak self] in self?.closeForComposer(.timeline(target)) }
            )
            return ChatTimelineDestinationPresenter(connection: connection).panelScreen(
                for: closing,
                navigation: appNavigation,
                pushChat: { [weak self] chat in self?.closePanelThenPush(chat) },
                onClose: closePanel
            )
        }
    }

    private func readerPanelController(_ target: ChatReaderNavTarget) -> () -> UIViewController {
        { [weak self] in
            guard let self, let root else {
                preconditionFailure("The reader panel presents only while its chat is alive")
            }
            return ChatReaderViewController(
                target: target,
                store: root.chatReaderPayloadStore,
                navigation: self.appNavigation,
                onClose: { [weak self] in self?.closePanel(.reader(target)) }
            )
        }
    }

    /// A panel controller built on demand; it presents only while its chat is up.
    private func panelController(
        _ missingMessage: String,
        _ make: @escaping (ChatViewController) -> UIViewController
    ) -> () -> UIViewController {
        { [weak self] in
            guard let self else { preconditionFailure(missingMessage) }
            return make(self)
        }
    }

    private func outlineController() -> () -> UIViewController {
        panelController("The outline presents only while its chat is alive") { $0.makeOutlineController() }
    }

    private func contextController() -> () -> UIViewController {
        panelController("The context panel presents only while its chat is alive") { $0.makeContextController() }
    }

    private func outlineScreen() -> RouterScreen {
        .controller(outlineController())
    }

    private func contextScreen() -> RouterScreen {
        .controller(contextController())
    }

    func presentReviewCommentStashSheet(editing comment: ReviewComment? = nil) {
        model.reviewCommentDrawerExpanded = false
        model.reviewCommentStashPresentation = ReviewCommentStripChrome.StashPresentation(editing: comment)
        dismissKeyboard()
    }

    /// Session Outline, built when it opens: it lists the timeline loaded
    /// at that moment, then the server's full outline.
    func makeOutlineController() -> UIViewController {
        let reducer = reducer
        let scrollController = scrollController
        let sessionManager = sessionManager
        let connection = connection
        let sessionStore = sessionStore
        // A durable session's tree is its branches, each a conversation of its own: the
        // branch left keeps its history, so a switch summarizes nothing.
        let durable = session?.engine == .durable
        // A fork runs on its source's engine: no fork of a classic session where the server runs
        // no classic sessions. The host lists the fork points and the tree only where it runs them.
        let canFork = resumesHere && connection.runsSessionCommand("get_fork_messages")
        let showsTree = connection.runsSessionCommand("get_session_tree")
        let navigatesTree = connection.runsSessionCommand("navigate_tree")
        return SessionOutlineViewController(
            items: reducer.items,
            toolArgsStore: reducer.toolArgsStore,
            toolDetails: { reducer.toolDetailsStore.details(for: $0) },
            onSelect: { targetID in
                // A landed durable answer keeps its live row id.
                Self.selectOutlineTimelineEntry(
                    reducer.timelineItemID(for: targetID),
                    items: reducer.items,
                    scrollController: scrollController
                ) {
                    let outcome = await sessionManager.loadOlderHistory(
                        through: targetID,
                        connection: connection,
                        sessionStore: sessionStore
                    )
                    Self.reportOlderHistoryJump(outcome, connection: connection)
                    return outcome == .reached
                }
            },
            onFork: canFork ? { [weak self] in self?.forkFromMessage($0) } : nil,
            onNavigateTreeNode: navigatesTree ? { [weak self] request in try await self?.navigateFromTree(request) } : nil,
            allowsBranchSummary: { [weak self] in await self?.requestAISharing() ?? false },
            offersBranchSummary: !durable,
            loadTree: showsTree ? { filterMode in try await connection.getSessionTree(filterMode: filterMode) } : nil,
            loadOutline: { [weak self] in
                guard let self, let routeScope = self.focusedRouteScope else {
                    throw TreeNavigationError.sessionNotReady
                }
                return try await connection.getSessionTraceOutline(
                    routeScope: routeScope,
                    sessionId: self.sessionId
                )
            },
            onClose: { [weak self] in self?.closeOutline() }
        )
    }

    /// A row picked in the outline jumps first, then the outline closes.
    /// Beside the chat that close ends the outline's search and slides the
    /// leaf out, which replaces the landed row's cell, so the jump's arrival
    /// waits until the leaf is gone. A sheet's close already holds it
    /// (the timeline waits while a presentation covers the chat).
    func closeOutline() {
        closePanel(.outline)
        guard opensPanelsBeside else { return }
        timeline.holdsNavigationArrival = true
        updateAttachedLeaf()
        let release = { [weak self] in
            guard let self else { return }
            timeline.holdsNavigationArrival = false
        }
        // Another tab can take the outline's place: then the leaf stays.
        if model.panel == nil { attachedLeaf.whenClosed(release) } else { attachedLeaf.whenSwapped(release) }
    }

    /// The Context panel. It reads this chat's session row live, so its window
    /// totals follow the conversation while it is open.
    func makeContextController() -> UIViewController {
        let sessionStore = sessionStore
        let sessionId = sessionId
        let connection = connection
        let reducer = reducer
        let actionHandler = actionHandler
        let session = { sessionStore.sessions.first { $0.id == sessionId } }
        return ContextInspectorViewController(
            session: session,
            workspace: {
                guard let workspaceId = session()?.workspaceId else { return nil }
                return connection.workspaceStore.workspaces.first { $0.id == workspaceId }
            },
            connection: connection,
            reviewCommentSelectionScope: .activeSession(reviewCommentSelectionRouter),
            loadSessionStats: { try await connection.getSessionStats() },
            loadPromptSection: { key in try await connection.getPromptSection(key: key) },
            reloadSession: {
                // This panel covers the chat, so the success toast presented from the
                // app root would never show: the panel prints the outcome itself.
                await actionHandler.performReload(
                    connection: connection,
                    reducer: reducer,
                    sessionStore: sessionStore,
                    sessionId: sessionId,
                    announcesSuccess: false
                )
            },
            onClose: { [weak self] in self?.closePanel(.context) }
        )
    }
}

extension ChatViewController: PaneChat {
    /// Whether one of this chat's open reader tabs holds `target`.
    func holdsReaderTab(_ target: ChatReaderNavTarget) -> Bool {
        model.tabs.order.contains(.reader(target))
    }

    /// A file this chat's text links to opens beside the chat as its reader,
    /// as a file pill does, where panels open beside it.
    func openLinkedFileBeside(_ target: WorkspaceLinkedFileNavTarget, sessionId: String, serverId: String) -> Bool {
        guard sessionId == self.sessionId, serverId == connection.currentServerId,
              viewIfLoaded?.window != nil, opensPanelsBeside else { return false }
        showPanel(.linkedFile(target))
        return true
    }

    /// Where the reader is, for the window's saved tree: the live tail, or
    /// the item at the top with its offset.
    var paneChatScroll: PaneChatScroll? {
        guard let intent = scrollController.reentryIntent else { return nil }
        let viewport = intent.savedViewport
        return PaneChatScroll(
            sessionId: sessionId,
            itemId: viewport?.itemID,
            relativeY: Double(viewport?.relativeY ?? 0)
        )
    }
}
