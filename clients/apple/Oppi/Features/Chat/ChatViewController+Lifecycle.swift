import UIKit

// The chat's lifecycle: view installation, the store changes it reacts to,
// appearance and disappearance, and the incognito session a left chat ends.

extension ChatViewController {
    // MARK: - View lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        let collectionView = timeline.makeCollectionView(
            configuration: makeTimelineConfiguration(),
            contentRoot: root
        )
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        timelineView = collectionView

        view.addLayoutGuide(contentBottomGuide)
        let followsKeyboard = contentBottomGuide.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)
        bottomFollowsKeyboard = followsKeyboard
        bottomAtSafeArea = contentBottomGuide.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)

        footerStack.axis = .vertical
        footerStack.alignment = .fill
        footerStack.spacing = 0
        footerStack.translatesAutoresizingMaskIntoConstraints = false
        footerBacking.translatesAutoresizingMaskIntoConstraints = false
        footerBacking.isHidden = true
        barBacking.translatesAutoresizingMaskIntoConstraints = false
        barBacking.isHidden = true
        view.addSubview(barBacking)
        view.addSubview(footerBacking)
        view.addSubview(footerStack)
        // The timeline's bottom edge effect reaches up behind the whole footer (the strip, an open
        // drawer, the composer), so rows scrolled under it fade out instead of reading through the
        // glass of the composer and between the strip's pills. A scroll view inside the footer
        // keeps its scrolled-away content out of this effect (`keepsContentOutOfEnclosingEdgeEffects`).
        let footerEdge = UIScrollEdgeElementContainerInteraction()
        footerEdge.scrollView = collectionView
        footerEdge.edge = .bottom
        footerStack.addInteraction(footerEdge)

        // A drawer grows the footer up from the composer. The footer stops short of the bar, and
        // a drawer's scrolling body (`CappedScrollView`'s hug, a chat view's `ChatViewDrawerBody`,
        // both 249) gives the height up.
        // Just under the 750 that labels compress at, so nothing but that body gives way: not
        // text, and not the composer, which holds its own height at 999.
        let footerTopLimit = footerStack.topAnchor.constraint(
            greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor,
            constant: 8
        )
        footerTopLimit.priority = .defaultHigh - 1
        let timelineTrailing = collectionView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor)
        self.timelineTrailing = timelineTrailing
        // The footer follows the timeline's reading column: the chat's width up to
        // `widestColumnSpan`, centred, so the composer and strip line up with the rows. Required and
        // set from the chat's width (`viewWillLayoutSubviews`), never from what the footer holds: under a
        // breakable "fill the chat" constraint an open drawer's content could win and narrow the strip
        // and composer to the drawer's own width. A drawer grows up over the timeline, never in.
        let footerWidth = footerStack.widthAnchor.constraint(equalToConstant: 0)
        self.footerWidth = footerWidth

        NSLayoutConstraint.activate([
            footerTopLimit,
            contentBottomGuide.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            contentBottomGuide.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            contentBottomGuide.topAnchor.constraint(equalTo: view.topAnchor),
            followsKeyboard,
            // The timeline reaches up under the navigation bar so rows scroll
            // under its glass; `topOverlap` keeps the first row below the bar.
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            timelineTrailing,
            collectionView.bottomAnchor.constraint(equalTo: contentBottomGuide.bottomAnchor),
            footerWidth,
            footerStack.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            footerStack.bottomAnchor.constraint(equalTo: contentBottomGuide.bottomAnchor),
            barBacking.topAnchor.constraint(equalTo: view.topAnchor),
            barBacking.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            barBacking.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            barBacking.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            footerBacking.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            footerBacking.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footerBacking.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        composer.source = self
        addChild(composer)
        composer.didMove(toParent: self)

        addChild(canvasAnchor)
        canvasAnchor.view.frame = .zero
        canvasAnchor.view.isHidden = true
        view.addSubview(canvasAnchor.view)
        canvasAnchor.didMove(toParent: self)

        addChild(attachedLeaf)
        attachedLeaf.view.frame = .zero
        view.addSubview(attachedLeaf.view)
        attachedLeaf.didMove(toParent: self)
        // Dragging or flinging the divider past the close threshold closes
        // the open panel the same way its own Close or Done control does.
        attachedLeaf.onDismissRequested = { [weak self] in
            guard let self else { return }
            if usesTabs {
                showTab(nil)
            } else {
                showPanel(nil)
            }
        }
        attachedLeaf.onBackRequested = { [weak self] in
            guard let self, usesTabs, let shown = model.tabs.shown else { return }
            if !attachedLeaf.stepBack() { closeTab(shown) }
        }
        attachedLeaf.onLeaveWords = { [weak self] leave in
            guard let self, let shown = model.tabs.shown else { return }
            askToDiscard(in: [shown], then: leave)
        }
        attachedLeaf.menuAnchor = { [weak self] in
            guard let self else { return nil }
            return barItems.pageMenuButton(for: self)
        }
        attachedLeaf.onPageChange = { [weak self] in self?.setNeedsUpdateProperties() }
        attachedLeaf.onPlacementChanged = { [weak self] in self?.setNeedsUpdateProperties() }
        appNavigation.panes.register(chat: self)

        modals.anchor = self
        barItems.chat = self
        installNotificationObservers()
        installLeavesIfNeeded()
        registerForTraitChanges(
            [UITraitHorizontalSizeClass.self, UITraitPreferredContentSizeCategory.self]
        ) { (self: Self, _) in
            self.setNeedsUpdateProperties()
            // The composer's pickers change chrome with both (`ComposerAction.Chrome.pickers`).
            self.composer.setNeedsUpdateProperties()
        }
        SystemVerticalBar.observeEdgeChanges(of: self) { $0.setNeedsUpdateProperties() }
    }

    /// The chrome follows the app root's theme, which a controller finds once
    /// it is in its stack.
    private func installLeavesIfNeeded() {
        guard footerAbove == nil, root != nil else { return }

        let above = ChatFooterAboveView(chat: self)
        footerStack.addArrangedSubview(above)
        footerStack.addArrangedSubview(composer.view)
        footerBacking.topAnchor.constraint(equalTo: composer.view.centerYAnchor).isActive = true
        let below = ChatFooterBelowView(chat: self)
        footerStack.addArrangedSubview(below)
        footerStack.addArrangedSubview(ChatStoppedFooterView(chat: self))
        footerAbove = above
        footerBelow = below

        barItems.titleControl.install(ChatTitleView(chat: self))

        let jump = ChatJumpToBottomView(chat: self)
        jump.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(jump)

        // Under the bar, so it reads as being about the bar's menu. The
        // timeline's top inset makes room for it while it shows.
        topBarTip.translatesAutoresizingMaskIntoConstraints = false
        topBarTip.onHeightChange = { [weak self] in self?.view.setNeedsLayout() }
        view.addSubview(topBarTip)

        NSLayoutConstraint.activate([
            topBarTip.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            topBarTip.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            topBarTip.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            jump.widthAnchor.constraint(equalToConstant: Self.jumpToBottomSlotSize),
            jump.heightAnchor.constraint(equalToConstant: Self.jumpToBottomSlotSize),
            jump.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -27),
            jump.bottomAnchor.constraint(equalTo: footerStack.topAnchor, constant: -10),
        ])
    }

    /// The jump-to-bottom hint's slot; the button sits at its bottom trailing corner.
    static let jumpToBottomSlotSize: CGFloat = 44

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        appearIfNeeded(animated: animated)
        // Bar items come back after a pop that was cancelled (`viewWillDisappear`).
        barItems.isSuspended = false
        noteOnScreen(true)
        setNeedsUpdateProperties()
    }

    /// Tells the app's call center whether this chat is on screen, so the call strip stays out
    /// of the way of the call's own chat and shows everywhere else. Coming is said as the
    /// transition starts, and going too, except for a back swipe, which says it once the swipe
    /// completes.
    private func noteOnScreen(_ shown: Bool) {
        guard shown else {
            callCenterShowingChat?.chatDisappeared(self)
            callCenterShowingChat = nil
            return
        }
        guard let calls = root?.liveVoiceCalls, let serverId = resolvedServerId else { return }
        calls.chatAppeared(self, serverId: serverId, sessionId: sessionId)
        callCenterShowingChat = calls
    }

    /// A lock can take the chat away while it still comes in, and then it hears of no disappearance.
    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil { tabPopHold.hold(nil) }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // A covering tab holds no back gesture once the chat leaves the screen,
        // or the screen below loses its swipe.
        tabPopHold.hold(nil)
        // Leaving the stack: take the chat's items off the bar now. UIKit
        // otherwise fades them out after the pop, and for that moment the
        // chat's Back, Files, and context still answer on the screen below.
        if screen.isMovingFromParent || screen.isBeingDismissed {
            barItems.clear()
        }
        // A back swipe can be called off: the chat leaves only once the finger lets go of a
        // swipe that completes, so the strip never pushes the layouts down mid-gesture.
        if let coordinator = transitionCoordinator, coordinator.isInteractive {
            coordinator.notifyWhenInteractionChanges { [weak self] context in
                if !context.isCancelled { self?.noteOnScreen(false) }
            }
        } else {
            noteOnScreen(false)
        }
    }

    /// Runs once per appearance, from the first of `viewWillAppear` and
    /// `viewDidAppear`. A child added while its parent is mid-transition (the
    /// shell route builds the chat in its first `updateProperties()`, during
    /// the push) gets only `viewDidAppear`; skipping the work there left the
    /// chat unfocused and its session stream unopened.
    private func appearIfNeeded(animated: Bool) {
        guard !hasAppeared else { return }
        hasAppeared = true
        installLeavesIfNeeded()
        // The chat never shows the stack's bottom toolbar.
        screen.navigationController?.setToolbarHidden(true, animated: animated)
        handleAppear()
#if DEBUG
        seedE2EChatImageAttachmentIfRequested()
#endif
        applyExtensionToolsExpandedState()
        startSessionEntryTasks()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        appearIfNeeded(animated: animated)
        // Modals asked for while the chat was off screen present now.
        modals.sync()
        // In the window now, which `viewWillAppear` cannot promise.
        updateTopBarTip()
        noteOnScreen(true)
        playOpeningIconMoment()
    }

    /// The chat opening is one of an icon's moments, once per chat: coming back
    /// from a pushed screen is not an opening.
    private func playOpeningIconMoment() {
        guard !hasPlayedOpenMoment else { return }
        hasPlayedOpenMoment = true
        playIconMoment()
    }

    /// One icon moment: the bar's icon and, while the chat is empty, its hero
    /// play one short burst (`IconChoiceUIView.playBurst`). The moments are the
    /// chat opening, a turn ending, and the session needing the person; nothing
    /// here loops.
    func playIconMoment() {
        barItems.playIconMoment()
        timeline.ownedClock.emptyOverlay?.playIconMoment()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        noteOnScreen(false)
        // A sheet over the chat keeps it in the window; only leaving the
        // window (a push, a full-screen cover, a pop) is a disappearance.
        guard viewIfLoaded?.window == nil || isMovingFromParent || screen.isMovingFromParent else { return }
        // AVKit full screen also takes the chat out of the window, but the
        // person is still in it. The media overlay flag is app-wide: it covers
        // any AVKit full screen in the app's single scene, here the inline video
        // that opened over this chat. Leaving would drop the session stream; the
        // reconnect on return reloads history, the reply's live item becomes its
        // persisted one, and the reconfigured row tears down the player that just
        // came back from full screen. The overlay begins before AVKit removes the
        // chat, so it covers this call. Popping the chat still leaves.
        if appNavigation.isMediaOverlayActive, !isMovingFromParent, !screen.isMovingFromParent { return }
        handleDisappear()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let chatWidth = view.bounds.inset(by: view.safeAreaInsets).width
        footerWidth?.constant = max(0, min(chatWidth, ChatTimelineCachedHeightLayout.widestColumnSpan))
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let timelineView else { return }
        // Measured in window coordinates from the two frames, never from an
        // inset: it covers the bar down to the top of the safe area, and the
        // top bar hint under it while that shows.
        let headerFrame = CGRect(
            x: 0, y: view.safeAreaInsets.top, width: view.bounds.width, height: topBarTip.reservedHeight
        )
        let top = ChatTimelineChromeOverlap.topInset(
            timelineFrame: timelineView.convert(timelineView.bounds, to: nil),
            headerFrame: view.convert(headerFrame, to: nil)
        )
        updateFooterBacking()
        // The timeline's bottom inset is the footer without its open drawers: a drawer covers the
        // rows under it instead of pushing them up, so opening one never moves the timeline (and
        // never moves it only when it sits at the bottom, as a growing inset would). The drawers'
        // frames are read after the footer lays out.
        footerStack.layoutIfNeeded()
        let drawers = (footerAbove?.openDrawerHeight ?? 0) + (footerBelow?.openDrawerHeight ?? 0)
        let bottom = max(0, footerStack.frame.height - drawers)
        let width = timelineView.bounds.width
        if abs(top - timelineTopOverlap) > 0.5 || abs(bottom - footerHeight) > 0.5 || abs(width - timelineWidth) > 0.5 {
            timelineTopOverlap = top
            footerHeight = bottom
            timelineWidth = width
            setNeedsUpdateProperties()
        }
        composer.roomMayHaveChanged()
        if activeComposerAskRequest != nil, !chatViews.pills.isEmpty {
            let shows = showsChatViewsWithActiveAsk
            if shows != lastShowsChatViewsWithActiveAsk {
                lastShowsChatViewsWithActiveAsk = shows
                footerAbove?.setNeedsUpdateProperties()
            }
        } else {
            lastShowsChatViewsWithActiveAsk = nil
        }
    }

    /// Moving between a pane above another and one at the window's bottom
    /// changes the safe area even when the chat's size does not.
    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        view.setNeedsLayout()
    }

    /// The backing shows while the chat stops short of the window's bottom.
    private func updateFooterBacking() {
        let reachesBottom = view.window.map { window in
            view.convert(view.bounds, to: nil).maxY >= window.bounds.maxY - 1
        } ?? true
        let hidden = reachesBottom || composer.view.isHidden || composer.view.superview == nil
        if footerBacking.isHidden != hidden { footerBacking.isHidden = hidden }
    }

    override func updateProperties() {
        super.updateProperties()
        installLeavesIfNeeded()
        // The Agent's chat style is the server's, read once per run; the read's
        // notification redraws this chat in it. A chat without an Agent never asks.
        if let serverId = resolvedServerId, session?.launch?.agentId != nil {
            AgentChatStyleDirectory.load(serverId: serverId, api: apiClient)
        }
        let root = root
        view.backgroundColor = root?.themeStore.backgroundColor
        footerBacking.color = root?.themeStore.backgroundColor
        barBacking.backgroundColor = view.backgroundColor
        timeline.contentRoot = root
        _ = model.chatDisplayRefresh
        _ = model.topBarRefresh

        observeChanges()
        updateTitleMaxWidth()
        updateTimelineChrome()
        composer.view.isHidden = isStopped
        loadSessionTouchedListIfNeeded()
        updateTabs()
        barItems.update()
        updateTopBarTip()
        updateAttachedLeaf()
        barItems.updateTitlesAfterLeaf(for: self)
        openPendingPanel()
        openPendingEntry()
        takeHandedThings()
        loadOffersIfNeeded()
        loadMadeThingsIfNeeded()
        followChatViews()
        updateModals()
        canvasAnchor.sessionId = sessionId
        canvasAnchor.destination = activeCanvasDestination
        canvasAnchor.reviewCommentSelectionRouter = reviewCommentSelectionRouter
    }

    // MARK: - Observed changes

    /// The chat's reactions to store changes (the SwiftUI screen's
    /// `onChange`s): each fires when its value changes, not on the first pass.
    private func observeChanges() {
        let session = session
        let next = ChatObservedValues(
            sessionTitle: session?.displayTitle,
            sessionModel: session?.model,
            sessionStatus: session?.status,
            sessionWarnings: ExtensionNotifyChipStore.messages(from: session?.warnings),
            entryState: sessionManager.entryState,
            askRequestID: activeComposerAskRequest?.id,
            toolsExpanded: extensionSurfaceState.toolsExpanded,
            editorTextRevision: chatState.extensionEditorTextUpdate?.revision,
            hostStateChanges: sessionManager.hostStateChanges,
            showsNowPlayingPill: showsNowPlayingPill,
            showsReviewCommentPill: showsReviewCommentPill,
            liveVoiceHoldsComposer: liveVoiceCall?.holdsComposer == true,
            draftKey: ChatDraftAttachmentKey(key: composerDraftKey, isEphemeral: composerDraftIsMemoryOnly),
            reviewCommentLoadKey: ReviewCommentLoadKey(localScopeId: reviewCommentLocalScopeId, sessionId: sessionId),
            sessionGitWork: sessionGitWork,
            scenePhaseIsActive: AppScenePhase.shared.isActive,
            scenePhasePausesTimeline: AppScenePhase.shared.pausesTimelinePresentation
        )
        let previous = observed
        observed = next
        guard previous.isInitialized else {
            // First pass: the keyed tasks run once, as `.task(id:)` did.
            attachComposerDraftIfPossible()
            loadReviewCommentsIfPossible()
            return
        }
        if previous.sessionTitle != next.sessionTitle || previous.sessionModel != next.sessionModel {
            audioPlayer.setSessionContext(session)
        }
        if previous.draftKey != next.draftKey {
            attachComposerDraftIfPossible()
        }
        if previous.reviewCommentLoadKey != next.reviewCommentLoadKey {
            loadReviewCommentsIfPossible()
        }
        if previous.editorTextRevision != next.editorTextRevision {
            handleExtensionEditorTextUpdate()
        }
        if previous.hostStateChanges != next.hostStateChanges {
            bringBackReturnedMessages()
        }
        if previous.askRequestID != next.askRequestID {
            synchronizeComposerMode()
        }
        if previous.toolsExpanded != next.toolsExpanded {
            applyExtensionToolsExpandedState()
        }
        if previous.sessionStatus != next.sessionStatus {
            handleSessionStatusChange(next.sessionStatus)
        }
        announceStatusMoment(previous.sessionStatus, next.sessionStatus)
        followSessionGit(from: previous.sessionGitWork, to: next.sessionGitWork)
        if previous.sessionWarnings != next.sessionWarnings {
            applySessionWarnings()
        }
        if previous.entryState != next.entryState, let entryState = next.entryState {
            handleEntryStateChange(entryState)
        }
        if previous.scenePhaseIsActive != next.scenePhaseIsActive
            || previous.scenePhasePausesTimeline != next.scenePhasePausesTimeline {
            handleScenePhaseChange()
        }
        if previous.showsNowPlayingPill, !next.showsNowPlayingPill {
            model.nowPlayingDrawerExpanded = false
        }
        if previous.showsReviewCommentPill, !next.showsReviewCommentPill {
            model.reviewCommentDrawerExpanded = false
        }
        if !previous.liveVoiceHoldsComposer, next.liveVoiceHoldsComposer {
            // Whoever started the call, the draft waits beside it (a no-op when this chat
            // already set it aside in `startLiveVoice`).
            composerDraftController.setAsideMessage()
            synchronizeComposerMode()
        }
        if previous.liveVoiceHoldsComposer, !next.liveVoiceHoldsComposer {
            // The draft set aside when the call started returns when it ends.
            composerDraftController.restoreSetAsideMessage()
            synchronizeComposerMode()
            bringBackReturnedMessages()
        }
    }

    /// The session's status is the row's own attention signal (`SessionStatusKind`),
    /// so a chat plays its icon moment for the same two things a session row
    /// bursts for: a turn that ended, and a session that starts needing the person.
    private func announceStatusMoment(_ previous: SessionStatus?, _ next: SessionStatus?) {
        guard hasAppeared, previous != next else { return }
        let kind = currentStatusKind
        let wasWorking = lastStatusKind == .working
        let wasNeeding = lastStatusKind?.needsAttention == true
        lastStatusKind = kind
        if (wasWorking && kind != .working) || (kind.needsAttention && !wasNeeding) {
            playIconMoment()
        }
    }

    /// This session's status as the session list reads it: blocked on a question,
    /// approval, or sign-in, a run that settled unseen, or working.
    private var currentStatusKind: SessionStatusKind {
        guard let session else { return .idle }
        return SessionStatusKind.resolve(
            session: session,
            pendingAskCount: connection.sessionListAskCount(for: sessionId),
            seenAt: connection.sessionStore.seenAt(for: sessionId)
        )
    }

    private func installNotificationObservers() {
        let center = NotificationCenter.default
        notificationObservers = [
            center.addObserver(
                forName: AppPreferences.ChatDisplay.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.chatDisplayRefresh += 1 }
            },
            center.addObserver(
                forName: AgentChatStyleDirectory.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.chatDisplayRefresh += 1 }
            },
            // The rail's avatar is the Agent's artwork: a Genmoji that finishes
            // loading redraws that one item, not the whole chat.
            center.addObserver(
                forName: .oppiEntityIconDidLoad,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.barItems.refreshRailSessionImage() }
            },
            center.addObserver(
                forName: AppPreferences.ChatTopBar.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.topBarRefresh += 1 }
            },
            center.addObserver(
                forName: .workspaceLinkedFileWillOpen,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let sessionId = notification.object as? String
                let sourceServerID = notification.userInfo?[Notification.Name.workspaceLinkedFileSourceServerIDKey] as? String
                MainActor.assumeIsolated {
                    guard let self, sessionId == self.sessionId,
                          let sourceServerID, sourceServerID == self.connection.currentServerId else { return }
                    // Capture while the source timeline still owns its live geometry;
                    // a push or pop can report tail geometry before the chat disappears.
                    self.scrollController.suspendForNavigation()
                }
            },
        ]
    }

    // MARK: - Keyboard

    func dismissKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }

    // MARK: - Lifecycle actions

    private func handleAppear() {
        isRouteManaged = appNavigation.routeContainsSession(sessionId)
        takeRestoredPaneState()
        incognitoRouteWatch?.cancel()
        incognitoRouteWatch = nil
        logMountTelemetry(
            "Chat appeared",
            metadata: ChatMountTelemetry.appearMetadata(
                sessionId: sessionId,
                presentation: appNavigation.workspaceNavigationPresentation.telemetryLabel
            )
        )

        // Re-establish command routing immediately on re-entry.
        // The async sessionManager.connect() task starts shortly after appear,
        // but users can tap toolbar controls before that task has a chance to
        // refocus the connection on this session.
        connection.prepareForSessionReentry(sessionId, workspaceIdHint: workspaceIdHint)

        sessionManager.markAppeared()
        sessionManager.claimFocusOnAppear(connection: connection, sessionStore: sessionStore)
        if AppScenePhase.shared.pausesTimelinePresentation {
            sessionManager.coalescer.pause()
        } else if AppScenePhase.shared.isActive,
                  sessionManager.coalescer.resume() {
            sessionManager.reloadTimelineAfterPresentationOverflow(
                connection: connection,
                sessionStore: sessionStore
            )
        }
        voiceInputManager.loadPreferences()
        attachComposerDraftIfPossible()
        applySessionWarnings()
        if let wsId = session?.workspaceId, let api = connection.apiClient {
            loadGitStatus()
            // Pre-load file index for @file fuzzy search
            connection.fileIndexStore.ensureLoaded(workspaceId: wsId, sessionId: sessionId, apiClient: api)
        }
    }

    /// What runs each time the chat appears: bind the session, prewarm voice,
    /// then start a pending quick-voice call and send a pending quick-session
    /// message. Cancelled when the chat leaves the window.
    private func startSessionEntryTasks() {
        audioPlayer.setSessionContext(session)
        activateChatVoiceComposer(voiceInputManager)
        // Dictation must use the concrete player as the hardware source of truth.
        voiceInputManager.setPlaybackInterrupter(audioPlayer)
        // Manager owns loop restarts. Leaving the chat must not cancel the
        // connect loop; this only binds the session identity.
        sessionManager.ensureConnected(
            connection: connection,
            sessionStore: sessionStore
        )
        loadReviewCommentsIfPossible()

        sessionEntryTask?.cancel()
        sessionEntryTask = Task { [weak self] in
            await self?.runSessionEntry()
        }
    }

    private func runSessionEntry() async {
        let keyboardLanguage = KeyboardLanguageResolver.shared.resolveForTake(
            responder: nil,
            in: viewIfLoaded?.window
        )
        Task { [voiceInputManager] in
            // Pre-warm voice input pipeline in background (model check + transcriber creation)
            await voiceInputManager.prewarm(keyboardLanguage: keyboardLanguage, source: "chat_view_task")
        }

        // A quick voice session opens straight into its call. The call takes the
        // composer first, so the quick message below lands in it and sends during
        // the call instead of being set aside as a draft.
        if appNavigation.app.pendingLiveVoiceSessionId == sessionId {
            appNavigation.app.pendingLiveVoiceSessionId = nil
            startLiveVoice()
        }

        // Auto-send pending message from Quick Session.
        guard let message = appNavigation.pendingQuickSessionMessage else { return }
        let attachments = appNavigation.pendingQuickSessionAttachments ?? []
        // Consume immediately so it doesn't re-fire
        appNavigation.pendingQuickSessionMessage = nil
        appNavigation.pendingQuickSessionAttachments = nil

        // Pre-fill the composer so the user sees their message while connecting.
        composerDraftController.replaceMessage(
            text: message,
            pendingAttachments: attachments
        )

        // Wait for the session stream to be established AND the WebSocket
        // to be connected. The stream can briefly reach .streaming then
        // drop during app launch; retry the wait if it bounces.
        let deadline = ContinuousClock.now + .seconds(15)
        while true {
            if Task.isCancelled { return }
            if ContinuousClock.now >= deadline { return } // Timeout — user can send manually
            if isReadyForQuickSend { break }
            try? await Task.sleep(for: .milliseconds(100))
        }

        // Brief settle for UI
        try? await Task.sleep(for: .milliseconds(150))
        if Task.isCancelled { return }

        // Auto-send through the normal WebSocket flow
        sendPrompt()
    }

    private func handleDisappear() {
        hasAppeared = false
        chatViews.stop()
        // Off screen, the hint gives its claim back; the next appearance
        // decides again (`updateTopBarTip`).
        topBarTip.stop()
        sessionEntryTask?.cancel()
        sessionEntryTask = nil
        cancelSessionTouchedListLoad()
        if let workspaceId = session?.workspaceId, let gitSession = connection.gitSession(sessionId) {
            connection.gitStatusStore.pause(workspaceId: workspaceId, worktreeId: session?.worktreeId, sessionId: gitSession)
        }
        logMountTelemetry(
            "Chat disappeared",
            metadata: ChatMountTelemetry.disappearMetadata(
                sessionId: sessionId,
                presentation: appNavigation.workspaceNavigationPresentation.telemetryLabel
            )
        )
        // Freeze the viewport before cleanup can publish an empty timeline
        // and make collection geometry look tail-attached during the push.
        scrollController.suspendForNavigation()
        let incognitoEnd = isRouteManaged && session?.ephemeral == true
            ? IncognitoSessionEnd(
                sessionId: sessionId,
                serverId: resolvedServerId,
                scope: focusedRouteScope,
                apiClient: apiClient,
                sessionStore: sessionStore,
                navigation: appNavigation
            )
            : nil
        let incognitoRouteWatch = incognitoEnd.map { _ in IncognitoRouteWatch() }
        self.incognitoRouteWatch?.cancel()
        self.incognitoRouteWatch = incognitoRouteWatch
        guard !appNavigation.isCoveringChat(sessionId: sessionId) else {
            if let incognitoEnd, let incognitoRouteWatch {
                incognitoEnd.endWhenRouteDrops(incognitoRouteWatch)
            }
            return
        }
        connection.extensionNotifyChipStore.collapseForHiddenChat(sessionId: sessionId)
        actionHandler.cleanup()
        // Releases this runtime's focus claim only; a newer chat for the
        // same session keeps its stream (late or repeated cleanup is a no-op).
        sessionManager.cleanup()
        // A Live Voice call on this session is the app's (`LiveVoiceCallCenter`): it keeps
        // running, and the session's next chat shows it.
        let composerDraftStore = root?.composerDraftStore
        let sessionManager = sessionManager
        let connection = connection
        let finishDictation = dictationTakeToFinishOnLeave()
        Task {
            // Runs once this navigation change settles: a pop reaches
            // SceneNavigation in the stack's `didShow`, after this disappearance.
            // A chat still in the route (another tab, a page pushed above it)
            // ends when a later route change drops it.
            let endedIncognito = incognitoEnd.flatMap { $0.chatWasLeft() ? $0 : nil }
            endedIncognito?.forgetLocally()
            if endedIncognito == nil, let incognitoEnd, let incognitoRouteWatch {
                incognitoEnd.endWhenRouteDrops(incognitoRouteWatch)
            }
            // A take this chat started ends apart from the leave work, which must not wait
            // for a final pass; its text lands in this chat's draft, saved again once it has
            // (an ended incognito chat's draft is gone, so nothing is saved for it).
            if let finishDictation {
                let saveDraft = endedIncognito == nil ? composerDraftStore : nil
                Task {
                    await finishDictation()
                    await saveDraft?.flush()
                }
            }
            if let composerDraftStore {
                await composerDraftStore.flush()
            }
            await sessionManager.flushSnapshotIfNeeded(connection: connection, force: true)
            await endedIncognito?.deleteSession()
        }
    }

    /// Leaving the chat ends a dictation take it started, as Stop would: the final text
    /// lands in this chat's draft. Every chat's composer is the same inline owner to the
    /// shared manager, so a take left running would show in, and stop into, the next chat.
    private func dictationTakeToFinishOnLeave() -> (@MainActor () async -> Void)? {
        let manager = voiceInputManager
        guard model.composerTextBeforeRecording != nil,
              ComposerShared.ownsVoiceInput(manager, owner: .inlineComposer),
              manager.isRecording || manager.isPreparing else { return nil }
        return { [self] in
            await composer.finishVoiceBeforeSubmit(stopPath: .leaveChat)
        }
    }

    /// Appearance and disappearance telemetry, with the footprint both report.
    private func logMountTelemetry(_ event: String, metadata: [String: String]) {
        var metadata = metadata
        metadata["footprintMB"] =
            AppDiagnosticsService.currentFootprintMB().map(String.init) ?? "n/a"
        ClientLog.info("Navigation", event, metadata: metadata, flush: true)
    }

    private func handleScenePhaseChange() {
        if AppScenePhase.shared.isBackground {
            sessionManager.cancelLoadMeasurements()
        }
        if AppScenePhase.shared.pausesTimelinePresentation {
            // The timeline stays mounted while the scene cannot present a
            // frame. Keep transport and shared session status alive, but make
            // timeline publication a hard presentation boundary.
            sessionManager.coalescer.pause()
            return
        }

        guard AppScenePhase.shared.isActive else { return }
        if sessionManager.coalescer.resume() {
            sessionManager.reloadTimelineAfterPresentationOverflow(
                connection: connection,
                sessionStore: sessionStore
            )
        }
    }

    private func handleSessionStatusChange(_ newStatus: SessionStatus?) {
        if newStatus != .stopping {
            actionHandler.resetStopState()
            sessionManager.cancelReconciliation()
        }

        let shouldReconnectStoppedSession: Bool
        if let newStatus, newStatus != .stopped,
           case .stopped = sessionManager.entryState {
            shouldReconnectStoppedSession = true
        } else {
            shouldReconnectStoppedSession = false
        }

        if shouldReconnectStoppedSession {
            // A visible session can enter as stopped, then become busy when a
            // external session link resumes the current turn. The stopped entry
            // path intentionally avoided WSS; restart the connect task now so
            // live parent output is subscribed. Queue sync runs after the
            // stream reconnects, so skip the pre-reconnect get_queue request.
            sessionManager.reconnect()
            return
        }

        // An attached durable session's queue is its replica's `pi.inbox`.
        guard newStatus == .busy, !connection.messageQueueStore.isConversationQueue(sessionId) else { return }
        let connection = connection
        let sessionId = sessionId
        Task {
            try? await connection.requestMessageQueue(sessionIdOverride: sessionId)
        }
    }

    private func handleEntryStateChange(_ newState: ChatSessionManager.SessionEntryState) {
        if newState == .streaming {
            actionHandler.clearReconnectFailure()
        }
    }

    private var isReadyForQuickSend: Bool {
        guard sessionManager.entryState == .streaming else { return false }
        return connection.wsClient?.status == .connected
    }

    private func handleExtensionEditorTextUpdate() {
        guard let update = chatState.extensionEditorTextUpdate,
              update.sessionId == sessionId else {
            return
        }
        applyExtensionEditorText(update.text)
    }

    private func applyExtensionToolsExpandedState() {
        guard let toolsExpanded = extensionSurfaceState.toolsExpanded else { return }
        reducer.applyExtensionToolsExpanded(toolsExpanded)
    }

#if DEBUG
    private func seedE2EChatImageAttachmentIfRequested() {
        guard !hasSeededE2EChatImageAttachment else { return }
        guard let rawBase64 = ProcessInfo.processInfo.environment["OPPI_E2E_CHAT_PENDING_IMAGE_BASE64"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawBase64.isEmpty else {
            return
        }

        hasSeededE2EChatImageAttachment = true
        let compactBase64 = rawBase64.filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: compactBase64, options: .ignoreUnknownCharacters),
              let image = UIImage(data: data) else {
            return
        }

        let configuredMimeType = ProcessInfo.processInfo.environment["OPPI_E2E_CHAT_PENDING_IMAGE_MIME_TYPE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        let mimeType = configuredMimeType.isEmpty ? "image/png" : configuredMimeType
        let attachment = PendingAttachment(
            id: "e2e-chat-image",
            source: .image,
            displayName: Self.e2eImageDisplayName(mimeType: mimeType),
            thumbnail: image,
            imageAttachment: ImageAttachment(data: compactBase64, mimeType: mimeType),
            localFileData: nil,
            localMimeType: nil
        )
        let current = composerDraftController.pendingAttachments
        if !current.contains(where: { $0.id == attachment.id }) {
            composerDraftController.setPendingAttachments(current + [attachment])
        }
    }

    private static func e2eImageDisplayName(mimeType: String) -> String {
        switch mimeType.split(separator: ";", maxSplits: 1).first?.lowercased() {
        case "image/jpeg", "image/jpg":
            return "e2e-image.jpg"
        case "image/gif":
            return "e2e-image.gif"
        case "image/webp":
            return "e2e-image.webp"
        default:
            return "e2e-image.png"
        }
    }
#endif
}

// MARK: - Observed values

/// The values the chat reacts to when they change; the first pass records them.
struct ChatObservedValues: Equatable {
    /// The session's work that can change its folder's Git status.
    struct SessionGitWork: Equatable {
        let edits: Int
        let isRunning: Bool
    }

    var isInitialized = false
    var sessionTitle: String?
    var sessionModel: String?
    var sessionStatus: SessionStatus?
    var sessionWarnings: [String] = []
    var entryState: ChatSessionManager.SessionEntryState?
    var askRequestID: String?
    var toolsExpanded: Bool?
    var editorTextRevision: Int?
    var hostStateChanges = 0
    var showsNowPlayingPill = false
    var showsReviewCommentPill = false
    var liveVoiceHoldsComposer = false
    var draftKey: ChatDraftAttachmentKey?
    var reviewCommentLoadKey: ReviewCommentLoadKey?
    var sessionGitWork: SessionGitWork?
    var scenePhaseIsActive = false
    var scenePhasePausesTimeline = false

    init() {}

    init(
        sessionTitle: String?,
        sessionModel: String?,
        sessionStatus: SessionStatus?,
        sessionWarnings: [String],
        entryState: ChatSessionManager.SessionEntryState,
        askRequestID: String?,
        toolsExpanded: Bool?,
        editorTextRevision: Int?,
        hostStateChanges: Int,
        showsNowPlayingPill: Bool,
        showsReviewCommentPill: Bool,
        liveVoiceHoldsComposer: Bool,
        draftKey: ChatDraftAttachmentKey,
        reviewCommentLoadKey: ReviewCommentLoadKey,
        sessionGitWork: SessionGitWork?,
        scenePhaseIsActive: Bool,
        scenePhasePausesTimeline: Bool
    ) {
        isInitialized = true
        self.sessionTitle = sessionTitle
        self.sessionModel = sessionModel
        self.sessionStatus = sessionStatus
        self.sessionWarnings = sessionWarnings
        self.entryState = entryState
        self.askRequestID = askRequestID
        self.toolsExpanded = toolsExpanded
        self.editorTextRevision = editorTextRevision
        self.hostStateChanges = hostStateChanges
        self.showsNowPlayingPill = showsNowPlayingPill
        self.showsReviewCommentPill = showsReviewCommentPill
        self.liveVoiceHoldsComposer = liveVoiceHoldsComposer
        self.draftKey = draftKey
        self.reviewCommentLoadKey = reviewCommentLoadKey
        self.sessionGitWork = sessionGitWork
        self.scenePhaseIsActive = scenePhaseIsActive
        self.scenePhasePausesTimeline = scenePhasePausesTimeline
    }
}

struct ChatDraftAttachmentKey: Equatable {
    let key: ComposerDraftKey?
    let isEphemeral: Bool
}

/// Cancelled when the chat that started it shows again, so the session it
/// watches stays. A stack/split swap remounts the chat in a new controller and
/// leaves the old controller's watch running; when the session is later left,
/// both end it, and the second delete's 404 counts as done.
@MainActor
final class IncognitoRouteWatch {
    private(set) var isCancelled = false

    func cancel() {
        isCancelled = true
    }
}

/// Ends an incognito session whose chat was left: the server stops and
/// deletes it, and this device drops its row, cached trace, and lock, so it
/// shows in no list. A failed delete leaves it on the server, and the next
/// list sync shows it again.
@MainActor
struct IncognitoSessionEnd {
    let sessionId: String
    let serverId: String?
    let scope: SessionRouteScope?
    let apiClient: APIClient?
    let sessionStore: SessionStore
    let navigation: SceneNavigation

    /// Popped or replaced in the workspace route. A push above the chat, a tab
    /// switch, a lock cover, a stack/split swap, or reopening the same session
    /// all keep it in the route.
    func chatWasLeft() -> Bool {
        !navigation.routeContainsSession(sessionId)
    }

    /// Drops the session here, and from every pane that still names it, as
    /// any deletion does (`ServerConnection.removeSession`).
    func forgetLocally() {
        sessionStore.remove(id: sessionId)
        if let serverId {
            navigation.panes.chatTabs.forget(ChatTabsKey(serverId: serverId, sessionId: sessionId))
            ServerConnection.postSessionDeleted(serverId: serverId, sessionId: sessionId)
        }
    }

    /// The chat is hidden but its session is still in the route. The chat
    /// may never show again (a sidebar pick or a notification replaces the
    /// whole stack without appearance callbacks), so the route decides.
    func endWhenRouteDrops(_ watch: IncognitoRouteWatch) {
        guard !watch.isCancelled else { return }
        if chatWasLeft() {
            forgetLocally()
            Task { await deleteSession() }
            return
        }
        withObservationTracking {
            _ = chatWasLeft()
        } onChange: {
            // `onChange` runs before the change lands; check on the next turn.
            Task { @MainActor in endWhenRouteDrops(watch) }
        }
    }

    func deleteSession() async {
        if let serverId {
            await TimelineCache.shared.dropSessions([sessionId], serverId: serverId)
        }
        guard let apiClient, let scope else {
            ClientLog.warning("Navigation", "Incognito session not deleted: no server route", metadata: ["sessionId": sessionId])
            return
        }
        do {
            try await apiClient.deleteSession(scope: scope, sessionId: sessionId)
        } catch let error as APIError {
            // Already gone on the server: the same outcome as a delete.
            guard case .server(let status, _) = error, status == 404 else {
                logDeleteFailure(error)
                return
            }
        } catch {
            logDeleteFailure(error)
            return
        }
        if let serverId {
            ScopedLockService.shared.forgetSession(serverId: serverId, sessionId: sessionId)
        }
    }

    private func logDeleteFailure(_ error: Error) {
        ClientLog.warning(
            "Navigation",
            "Incognito session delete failed",
            metadata: ["sessionId": sessionId, "error": error.localizedDescription]
        )
    }
}
