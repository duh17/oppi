import UIKit

// The chat's own chrome around the composer and in the bar: the rows above
// and below the composer, the stopped session's footer, the jump-to-bottom
// hint, and the session title. Each view holds the chat weakly and reads it
// in `updateProperties()`, so UIKit observation repaints it when what it
// shows changes; their heights follow from Auto Layout in the footer stack.

extension ChatViewController {
    /// What an expanded drawer shows under rows linking to child sessions. A closed drawer
    /// reads nothing, so streaming children do not repaint the footer.
    fileprivate var drawerSessionLiveTails: [String: ConversationChildTail] {
        model.extensionDrawerExpanded ? sessionManager.childTails : [:]
    }

    fileprivate var chromeThemeID: ThemeID {
        root?.themeStore.activeThemeID ?? ThemeRuntimeState.currentThemeID()
    }

    /// What an extension drawer opens: this chat's links and reader, and its
    /// panel pane. The reader and the pane look a surface up by protocol id
    /// each time they render, so they follow the updates the drawer would show.
    func extensionDrawerActions() -> ExtensionSurfaceDrawerActions {
        let sessionId = sessionId
        let connection = connection
        return ExtensionSurfaceDrawerActions(
            linkContext: extensionSurfaceLinkContext,
            onOpenURL: { [weak self] in self?.openExtensionSurfaceURL($0) ?? false },
            openReader: { [weak self] in self?.openTimelineReader($0) },
            liveSurface: { [weak connection] id in
                connection?.extensionSurfaces.surface(for: sessionId).layout.nativeSurfaces[id]?.surface
            },
            sessionMenu: { [weak self] linkedId, url, rowState in
                self?.linkedSessionMenu(linkedId, url: url, rowState: rowState)
            },
            readerOpensBeside: opensPanelsBeside,
            openPanel: { [weak self] in self?.openExtensionPanel($0) },
            focusPanel: { [weak self] in self?.focusExtensionPanel() },
            chatViews: chatViewDrawerHost()
        )
    }

    /// The menu of a session a drawer row links to: Open, Copy Branch when it works in a worktree,
    /// Copy Session ID, and Stop last (HIG: destructive items at the end). Stop shows while the
    /// session runs, and on a row that needs attention whatever the session's state: a failed
    /// child stays in Needs You until it is messaged or stopped, so there Stop also dismisses it.
    /// The session is read from the store when the menu opens.
    private func linkedSessionMenu(_ linkedId: String, url: URL, rowState: String?) -> UIMenu {
        let connection = connection
        let session = connection.sessionStore.session(id: linkedId)
        var items: [UIMenuElement] = [
            UIAction(title: String(localized: "Open"), image: UIImage(systemName: "bubble.left.and.text.bubble.right")) { [weak self] _ in
                _ = self?.openExtensionSurfaceURL(url)
            },
        ]
        if let session, let workspaceId = session.workspaceId,
           let worktreeId = session.worktreeId, worktreeId != WorkspaceWorktree.mainId {
            items.append(Self.copyBranchItem(workspaceId: workspaceId, worktreeId: worktreeId, connection: connection, in: view))
        }
        items.append(UIAction(title: String(localized: "Copy Session ID"), image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
            UIPasteboard.general.string = linkedId
            guard let self else { return }
            TransientConfirmationPill.show(String(localized: "Session ID Copied"), in: view)
        })
        let needsAttention = ["warning", "error"].contains(rowState ?? "")
        if let session, session.status != .stopped || needsAttention, let scope = session.routeScope {
            let stop = UIAction(title: String(localized: "Stop"), image: UIImage(systemName: "stop.circle")) { [weak self] _ in
                Task {
                    await SessionListLifecycle.setRunning(false, session, scope: scope, connection: connection) { message in
                        guard let self else { return }
                        TransientConfirmationPill.show(message, in: self.view)
                    }
                }
            }
            stop.attributes = .destructive
            items.append(stop)
        }
        return UIMenu(children: items)
    }

    /// Copy Branch, loaded when the menu opens: the session names its worktree, the workspace's
    /// worktree list has the branch. Nothing shows for a detached worktree or a failed load.
    private static func copyBranchItem(
        workspaceId: String,
        worktreeId: String,
        connection: ServerConnection,
        in chatView: UIView
    ) -> UIMenuElement {
        UIDeferredMenuElement.uncached { [weak connection, weak chatView] completion in
            Task { @MainActor in
                let worktrees = try? await connection?.apiClient?.listWorkspaceWorktrees(workspaceId: workspaceId)
                guard let branch = worktrees?.first(where: { $0.id == worktreeId })?.branch, !branch.isEmpty else {
                    completion([])
                    return
                }
                completion([UIAction(title: String(localized: "Copy Branch"), image: UIImage(systemName: "arrow.triangle.branch")) { _ in
                    UIPasteboard.general.string = branch
                    if let chatView { TransientConfirmationPill.show(String(localized: "Branch Copied"), in: chatView) }
                }])
            }
        }
    }
}

/// A view inset 16pt from the chat's safe edges, as the footer rows are. An
/// extension panel passes `side: 0`: it spans the chat and insets its own pills
/// (`ExtensionSurfacePanelView.edgeInset`) so its strip scrolls edge to edge.
@MainActor
private func footerInset(_ view: UIView, top: CGFloat = 0, side: CGFloat = 16, box: UIView = UIView()) -> UIView {
    view.translatesAutoresizingMaskIntoConstraints = false
    box.addSubview(view)
    NSLayoutConstraint.activate([
        view.topAnchor.constraint(equalTo: box.topAnchor, constant: top),
        view.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        view.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: side),
        view.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -side),
    ])
    return box
}

// MARK: - Above the composer

/// The rows above the composer: the extension strip with the review-comment
/// and now-playing pills and the notice chip, their drawers, the reconnect
/// failure, and the composer suggestions right above the composer. Each row is
/// 8pt from the next, and from the composer, except that the suggestions sit
/// right under the strip at `stripToChipsSpacing(regular:)`. Session launch
/// warnings are notices on the strip's own chip, never a row here.
final class ChatFooterAboveView: UIView {
    weak var chat: ChatViewController?

    static let rowSpacing: CGFloat = 8

    /// The gap between the strip and the suggestion chips right under it: wide enough that a
    /// pill in each row keeps its whole `ExtensionStripPillMetrics.hitSide` touch band.
    static func stripToChipsSpacing(regular: Bool) -> CGFloat {
        let metrics = ExtensionStripPillMetrics.self
        return max(rowSpacing, metrics.hitSide - (regular ? metrics.regularVisualHeight : metrics.visualHeight))
    }

    private let stack: UIStackView = ExtensionStripPillHitBandStackView()
    private let panel: ExtensionSurfacePanelView
    private let reviewPill = ReviewCommentStripPillView()
    private let nowPlayingPill: InAppNowPlayingPillView
    private let notifyChip = ExtensionNotifyChipView()
    private let reviewDrawer = ReviewCommentStashDrawerView()
    private let nowPlayingDrawer = ChatNowPlayingDrawerView()
    private let notifyDrawer = ExtensionNotifyDrawerView()
    private let noticeStack = UIStackView()
    private var shownNotices: Notices?
    private let suggestionChips = ComposerSuggestionChipsView()
    /// What open drawers add to this view's height. A drawer grows up over the timeline, so the
    /// timeline's bottom inset leaves it out. Read after layout.
    var openDrawerHeight: CGFloat {
        [reviewDrawerRow, nowPlayingDrawerRow, notifyDrawerRow].reduce(panel.openDrawerHeight) { sum, row in
            row.isHidden ? sum : sum + row.frame.height + stack.spacing
        }
    }
    private lazy var panelRow = footerInset(panel, side: 0, box: ExtensionStripPillHitBandView())
    private lazy var reviewDrawerRow = footerInset(reviewDrawer)
    private lazy var nowPlayingDrawerRow = footerInset(nowPlayingDrawer)
    private lazy var notifyDrawerRow = footerInset(notifyDrawer)
    private lazy var suggestionsRow = footerInset(suggestionChips, side: 0, box: ExtensionStripPillHitBandView())

    init(chat: ChatViewController) {
        self.chat = chat
        nowPlayingPill = InAppNowPlayingPillView(
            audioPlayer: chat.audioPlayer,
            accessibilityPrefix: "chat.nowPlaying",
            density: .chat,
            onExpand: { [weak chat] in chat?.toggleNowPlayingDrawer() },
            onOpen: { [weak chat] in
                guard let chat else { return }
                chat.openTimelineReader(.nowPlaying(chat.audioPlayer))
            }
        )
        panel = ExtensionSurfacePanelView(placement: .aboveEditor, actions: chat.extensionDrawerActions())
        super.init(frame: .zero)
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = Self.rowSpacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        noticeStack.axis = .vertical
        noticeStack.spacing = 8
        for row in [panelRow, reviewDrawerRow, nowPlayingDrawerRow, notifyDrawerRow, noticeStack, suggestionsRow] {
            stack.addArrangedSubview(row)
        }
        suggestionChips.onSelect = { [weak chat] in chat?.applyComposerSuggestion($0) }

        panel.onExpandedEntryChange = { [weak chat] in chat?.handleExtensionDrawerExpansion($0, in: .aboveEditor) }
        reviewPill.onToggle = { [weak chat] in chat?.toggleReviewCommentDrawer() }
        reviewPill.onOpenFullScreen = { [weak chat] in chat?.presentReviewCommentStashSheet() }
        reviewDrawer.onEdit = { [weak chat] in chat?.presentReviewCommentStashSheet(editing: $0) }
        reviewDrawer.onDelete = { [weak chat] in chat?.deleteReviewComment($0) }
        notifyChip.onToggleExpanded = { [weak self] in
            self?.animated { self?.chat?.toggleNotifyChip() }
        }
        notifyDrawer.onCollapse = { [weak self] in
            self?.animated { self?.chat?.collapseNotifyChip() }
        }
        notifyDrawer.onDismiss = { [weak chat] in
            guard let chat else { return }
            chat.connection.extensionNotifyChipStore.dismiss(sessionId: chat.sessionId)
        }
        notifyDrawer.onOpenURL = { [weak chat] in chat?.openExtensionSurfaceURL($0) ?? false }
        nowPlayingDrawer.onOpen = { [weak chat] in
            guard let chat else { return }
            chat.openTimelineReader(.nowPlaying(chat.audioPlayer))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The strip's pills draw short at the top of this view; their touch bands reach above it.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        ExtensionStripPillHitBand.hitTest(point, in: self, with: event)
    }

    private func animated(_ change: () -> Void) {
        change()
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        UIView.animate(withDuration: 0.10, delay: 0, options: .curveEaseOut) {
            self.updatePropertiesIfNeeded()
            self.window?.layoutIfNeeded()
        }
    }

    override func updateProperties() {
        super.updateProperties()
        guard let chat, !chat.isStopped else {
            setHiddenIfChanged(true)
            return
        }
        let themeID = chat.chromeThemeID
        let palette = themeID.palette
        let surface = chat.extensionSurfaceState
        let showsReviewPill = chat.showsReviewCommentPill
        let showsNowPlayingPill = chat.showsNowPlayingPill
        let showsMessageQueue = chat.showsMessageQueue
        let notifyState = chat.notifyChipState
        let chatViews = chat.chatViews.pills
        let blocking = chat.hasBlockingExtensionInput
        let showsFullStrip = !blocking && ReviewCommentStripChrome.shouldShowAboveEditorStrip(
            showsReviewCommentPill: showsReviewPill,
            showsNowPlayingPill: showsNowPlayingPill,
            hasAboveEditorSurface: surface.hasVisibleContent(in: .aboveEditor) || !chatViews.isEmpty,
            showsMessageQueue: showsMessageQueue,
            showsNotifyChip: notifyState != nil
        )
        let showsChatViewsDuringBlocking = blocking && !chatViews.isEmpty && chat.showsChatViewsWithActiveAsk
        let showsStrip = showsFullStrip || showsChatViewsDuringBlocking
        let reconnectFailure = chat.actionHandler.reconnectFailureMessage
        let turnRefusal = chat.actionHandler.turnRefusal
        // The chat keeps its cached timeline; where it would reconnect silently it
        // says why it cannot, with the one action that fixes it.
        let unpaired = chat.connection.devicePairing == .rejected
            ? DevicePairingState.unpairedTitle(serverName: chat.connection.unpairedServerName)
            : nil

        let unreached = unpaired == nil ? chat.connection.unreachedNotice : nil

        panelRow.setHiddenIfChanged(!showsStrip)
        if showsFullStrip {
            var leading: [UIView] = []
            if showsReviewPill {
                reviewPill.apply(
                    count: chat.reviewComments.stagedCount,
                    isExpanded: chat.model.reviewCommentDrawerExpanded,
                    palette: palette
                )
                leading.append(reviewPill)
            }
            if showsNowPlayingPill {
                nowPlayingPill.update(
                    audioPlayer: chat.audioPlayer,
                    density: .chat,
                    isExpanded: chat.model.nowPlayingDrawerExpanded
                )
                leading.append(nowPlayingPill)
            }
            var trailing: [UIView] = []
            if let notifyState {
                notifyChip.apply(notifyState, palette: palette)
                trailing.append(notifyChip)
            }
            panel.actions = chat.extensionDrawerActions()
            panel.setStripAccessories(leading: leading, trailing: trailing)
            panel.apply(ExtensionSurfacePanelView.Content(
                surface: surface,
                messageQueue: showsMessageQueue ? chat.messageQueueSurfaceConfiguration : nil,
                themeID: themeID,
                collapseRequestID: chat.model.extensionDrawerCollapseRequestID,
                sessionLiveTails: chat.drawerSessionLiveTails,
                paneSurfaceId: chat.shownPanelSurfaceId,
                chatViews: chatViews,
                chatViewsOpeningPane: chat.chatViewsOpeningPane(chatViews)
            ))
        } else if showsChatViewsDuringBlocking {
            panel.actions = chat.extensionDrawerActions()
            panel.setStripAccessories(leading: [], trailing: [])
            panel.apply(ExtensionSurfacePanelView.Content(
                surface: ExtensionSurfaceState(),
                messageQueue: nil,
                themeID: themeID,
                collapseRequestID: chat.model.extensionDrawerCollapseRequestID,
                sessionLiveTails: chat.drawerSessionLiveTails,
                paneSurfaceId: chat.shownPanelSurfaceId,
                chatViews: chatViews,
                chatViewsOpeningPane: chat.chatViewsOpeningPane(chatViews),
                isAskPending: true,
                hidesDrawer: !chat.composer.isAskCollapsed
            ))
        }

        let showsReviewDrawer = showsFullStrip && showsReviewPill && chat.model.reviewCommentDrawerExpanded
        reviewDrawerRow.setHiddenIfChanged(!showsReviewDrawer)
        if showsReviewDrawer {
            reviewDrawer.apply(comments: chat.reviewComments.stagedComments, themeID: themeID)
        }
        let showsNowPlayingDrawer = showsFullStrip && showsNowPlayingPill && chat.model.nowPlayingDrawerExpanded
        nowPlayingDrawerRow.setHiddenIfChanged(!showsNowPlayingDrawer)
        // The drawer reads the player's clock itself, so playback ticks repaint
        // the drawer, not this footer; a closed drawer reads nothing.
        nowPlayingDrawer.audioPlayer = showsNowPlayingDrawer ? chat.audioPlayer : nil
        let showsNotifyDrawer = showsFullStrip && notifyState?.isExpanded == true
        notifyDrawerRow.setHiddenIfChanged(!showsNotifyDrawer)
        if showsNotifyDrawer, let notifyState {
            notifyDrawer.apply(notifyState, themeID: themeID)
        }

        let notices = Notices(unpaired: unpaired, unreached: unreached, reconnectFailure: reconnectFailure, turnRefusal: turnRefusal, themeID: themeID)
        if notices != shownNotices {
            shownNotices = notices
            for view in noticeStack.arrangedSubviews { view.removeFromSuperview() }
            if let unpaired {
                noticeStack.addArrangedSubview(ChatFooterNoticeView(
                    text: unpaired,
                    symbol: "key.slash",
                    color: palette.ui.red,
                    palette: palette,
                    identifier: "chat.unpaired.message",
                    action: .init(
                        title: String(localized: "Pair Again"),
                        identifier: "chat.unpaired.pairAgain"
                    ) { [weak chat] in
                        guard let chat, let root = chat.root,
                              let serverId = chat.connection.unpairedServerId,
                              let server = root.coordinator.serverStore.server(for: serverId) else { return }
                        PairAgainFlow.present(for: server, root: root)
                    }
                ))
            }
            if let unreached {
                noticeStack.addArrangedSubview(ChatFooterNoticeView(
                    text: unreached,
                    color: palette.ui.orange,
                    palette: palette,
                    identifier: "chat.unreached.message"
                ))
            }
            if let reconnectFailure {
                noticeStack.addArrangedSubview(
                    ChatFooterNoticeView(text: reconnectFailure, color: palette.ui.red, palette: palette)
                )
            }
            if let turnRefusal {
                noticeStack.addArrangedSubview(ChatFooterNoticeView(
                    text: turnRefusal.message,
                    symbol: "key.fill",
                    color: palette.ui.blue,
                    palette: palette,
                    identifier: "chat.turnRefusal.message",
                    action: .init(title: turnRefusal.actionTitle, identifier: "chat.turnRefusal.action") { [weak chat] in
                        chat?.performTurnRefusalAction(turnRefusal.action)
                    }
                ))
            }
        }
        noticeStack.setHiddenIfChanged(notices.isEmpty)

        let suggestions = chat.shownComposerSuggestions
        suggestionsRow.setHiddenIfChanged(suggestions.isEmpty)
        if !suggestions.isEmpty {
            suggestionChips.apply(suggestions, themeID: themeID)
        }
        let chipsUnderStrip = showsStrip && !suggestions.isEmpty && notices.isEmpty
            && !showsReviewDrawer && !showsNowPlayingDrawer && !showsNotifyDrawer
        stack.setCustomSpacing(
            chipsUnderStrip ? Self.stripToChipsSpacing(regular: AdaptiveWidth.isWide(traitCollection)) : Self.rowSpacing,
            after: panelRow
        )
        setHiddenIfChanged(!showsStrip && notices.isEmpty && suggestions.isEmpty)
    }

    /// The notices shown; rebuilt only when they change.
    private struct Notices: Equatable {
        let unpaired: String?
        let unreached: String?
        let reconnectFailure: String?
        let turnRefusal: TurnRefusalNotice?
        let themeID: ThemeID

        var isEmpty: Bool { unpaired == nil && unreached == nil && reconnectFailure == nil && turnRefusal == nil }
    }
}

/// A notice above the composer: a server that doesn't answer, a reconnect failure, or a refused send with the one action
/// that resolves it (`TurnRefusalNotice`).
private final class ChatFooterNoticeView: UIView {
    struct Action {
        let title: String
        let identifier: String
        let perform: () -> Void
    }

    init(
        text: String,
        symbol: String = "exclamationmark.triangle.fill",
        color: UIColor,
        palette: ThemePalette,
        identifier: String? = nil,
        action: Action? = nil
    ) {
        super.init(frame: .zero)
        let card = UIView()
        card.layer.cornerRadius = 14
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 1
        card.layer.borderColor = color.withAlphaComponent(0.35).cgColor
        card.clipsToBounds = true
        let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
        glass.contentView.backgroundColor = color.withAlphaComponent(0.08)
        let icon = UIImageView(image: UIImage.scaledSymbol(symbol, style: .caption1, weight: .regular, color: color))
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let label = ExtensionChromeFont.label(.caption1, lines: 0)
        label.text = text
        label.textColor = palette.ui.fg
        label.accessibilityIdentifier = identifier
        // The action sits under the text, so a long title or a large text size never squeezes it.
        let body = UIStackView(arrangedSubviews: [label])
        body.axis = .vertical
        body.alignment = .leading
        body.spacing = 8
        if let action {
            // Bordered in the accent tint, as the Settings row's Pair Again: the notice's
            // icon and border carry the state, and a filled red button reads as destructive.
            var configuration = UIButton.Configuration.bordered()
            configuration.title = action.title
            configuration.buttonSize = .small
            let button = UIButton(configuration: configuration)
            button.accessibilityIdentifier = action.identifier
            button.addAction(UIAction { _ in action.perform() }, for: .primaryActionTriggered)
            body.addArrangedSubview(button)
        }
        for view in [glass, icon, body] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(view)
        }
        let content = footerInset(card)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: card.topAnchor),
            glass.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            body.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            body.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
            body.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            body.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            icon.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            icon.topAnchor.constraint(equalTo: body.topAnchor, constant: 1),
            icon.bottomAnchor.constraint(lessThanOrEqualTo: card.bottomAnchor, constant: -10),
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

/// The expanded now-playing drawer: the track, its current lyric (double tap
/// opens the full-screen player), and the transport.
final class ChatNowPlayingDrawerView: ExtensionDrawerPanelView {
    var onOpen: (() -> Void)?
    private let header = UIControl()
    private let titleLabel = ExtensionChromeFont.label(.caption1, .semibold)
    private let lyricLabel = UILabel()
    private let loading = UIStackView()
    private let loadingSpinner = UIActivityIndicatorView(style: .medium)
    private let loadingLabel = ExtensionChromeFont.label(.callout)
    private let transport = AudioPlaybackTransportView(density: .drawer, accessibilityPrefix: "chat.nowPlaying.drawer")

    init() {
        super.init(spacing: 12)
        accessibilityIdentifier = "chat.nowPlaying.drawer"
        titleLabel.lineBreakMode = .byTruncatingMiddle
        lyricLabel.numberOfLines = 0
        lyricLabel.adjustsFontForContentSizeCategory = true
        loadingSpinner.transform = CGAffineTransform(scaleX: 0.6, y: 0.6)
        loadingSpinner.startAnimating()
        loadingLabel.text = "Loading lyrics…"
        loading.addArrangedSubview(loadingSpinner)
        loading.addArrangedSubview(loadingLabel)
        loading.axis = .horizontal
        loading.spacing = 6
        loading.alignment = .center

        let titles = UIStackView(arrangedSubviews: [titleLabel, lyricLabel, loading])
        titles.axis = .vertical
        titles.alignment = .leading
        titles.spacing = 3
        titles.isUserInteractionEnabled = false
        titles.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(titles)
        header.isAccessibilityElement = true
        header.accessibilityHint = "Double tap to open the full-screen audio player"
        header.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "Open Full Screen") { [weak self] _ in
                self?.onOpen?()
                return true
            },
        ]
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(open))
        doubleTap.numberOfTapsRequired = 2
        header.addGestureRecognizer(doubleTap)
        // The header hugs its titles, centred in at least 44pt. A control has no height of its own,
        // so without the hug nothing bounds it and the drawer could take the room up to the bar.
        let hug = titles.topAnchor.constraint(equalTo: header.topAnchor)
        hug.priority = .defaultHigh
        NSLayoutConstraint.activate([
            hug,
            titles.topAnchor.constraint(greaterThanOrEqualTo: header.topAnchor),
            titles.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            titles.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            titles.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor),
            header.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])

        stack.addArrangedSubview(header)
        stack.addArrangedSubview(transport)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    @objc private func open() { onOpen?() }

    /// The player it shows. The drawer reads its state in its own
    /// `updateProperties()`, so the lyric clock repaints only the drawer.
    weak var audioPlayer: AudioPlayerService? {
        didSet { if audioPlayer !== oldValue { setNeedsUpdateProperties() } }
    }

    override func updateProperties() {
        super.updateProperties()
        guard let audioPlayer else { return }
        let themeID = AppRootEnvironment.near(self)?.themeStore.activeThemeID ?? ThemeRuntimeState.currentThemeID()
        let palette = themeID.palette
        surface.apply(palette: palette)
        let title = audioPlayer.nowPlayingPresentation?.title ?? "Now Playing"
        titleLabel.text = title
        titleLabel.textColor = palette.ui.comment
        loadingLabel.textColor = palette.ui.comment
        let presentation = InAppNowPlayingChrome.subtitlePresentation(
            in: audioPlayer.nowPlayingTimedText,
            at: audioPlayer.currentTime,
            isLoading: audioPlayer.isNowPlayingTimedTextLoading
        )
        loading.isHidden = presentation != .loading
        lyricLabel.isHidden = presentation == .loading
        lyricLabel.accessibilityLabel = nil
        switch presentation {
        case .cue(let text):
            lyricLabel.text = text
            lyricLabel.font = UIFont.scaled(.body, .medium)
            lyricLabel.textColor = palette.ui.fg
        case .gap:
            lyricLabel.text = "…"
            lyricLabel.font = UIFont.scaled(.body, .medium)
            lyricLabel.textColor = palette.ui.comment
            lyricLabel.accessibilityLabel = "No lyric at the current position"
        case .unavailable:
            lyricLabel.text = "No lyrics"
            lyricLabel.font = UIFont.scaled(.callout)
            lyricLabel.textColor = palette.ui.comment
        case .loading:
            break
        }
        header.accessibilityLabel = [title, lyricLabel.isHidden ? loadingLabel.text : (lyricLabel.accessibilityLabel ?? lyricLabel.text)]
            .compactMap(\.self)
            .joined(separator: ", ")
        transport.apply(.init(
            itemID: audioPlayer.playingItemID ?? audioPlayer.loadingItemID ?? "",
            audioPlayer: audioPlayer,
            play: { [weak audioPlayer] in
                if audioPlayer?.isPaused == true { audioPlayer?.resume() }
            },
            openFile: nil
        ))
    }
}

// MARK: - Below the composer

/// The extension panel below the composer, 8pt under it.
final class ChatFooterBelowView: UIView {
    weak var chat: ChatViewController?
    private let panel: ExtensionSurfacePanelView
    /// The open drawer's share of this view's height (`ChatFooterAboveView.openDrawerHeight`).
    var openDrawerHeight: CGFloat { panel.openDrawerHeight }

    init(chat: ChatViewController) {
        self.chat = chat
        panel = ExtensionSurfacePanelView(placement: .belowEditor, actions: chat.extensionDrawerActions())
        super.init(frame: .zero)
        let row = footerInset(panel, top: 8, side: 0, box: ExtensionStripPillHitBandView())
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        panel.onExpandedEntryChange = { [weak chat] in chat?.handleExtensionDrawerExpansion($0, in: .belowEditor) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The strip's pills draw short at the bottom of this view; their touch bands reach below it.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        ExtensionStripPillHitBand.hitTest(point, in: self, with: event)
    }

    override func updateProperties() {
        super.updateProperties()
        guard let chat, !chat.isStopped, !chat.hasBlockingExtensionInput,
              chat.extensionSurfaceState.hasVisibleContent(in: .belowEditor) else {
            setHiddenIfChanged(true)
            return
        }
        setHiddenIfChanged(false)
        panel.actions = chat.extensionDrawerActions()
        panel.apply(ExtensionSurfacePanelView.Content(
            surface: chat.extensionSurfaceState,
            messageQueue: nil,
            themeID: chat.chromeThemeID,
            collapseRequestID: chat.model.extensionDrawerCollapseRequestID,
            sessionLiveTails: chat.drawerSessionLiveTails,
            paneSurfaceId: chat.shownPanelSurfaceId
        ))
    }
}

// MARK: - Stopped session

/// A stopped session's footer, in place of the composer: a rule, "Session
/// ended" with its token and cost totals, and Resume Session when the server can resume it.
final class ChatStoppedFooterView: UIView {
    weak var chat: ChatViewController?
    private var resumeRow: UIView?
    private let rule = UIView()
    private let icon = UIImageView()
    private let endedLabel = ExtensionChromeFont.label(.subheadline)
    private let tokensLabel = UILabel()
    private let costLabel = UILabel()
    private let resumeButton = UIButton(type: .custom)

    init(chat: ChatViewController) {
        self.chat = chat
        super.init(frame: .zero)
        endedLabel.text = "Session ended"
        for label in [tokensLabel, costLabel] {
            label.font = UIFont.scaled(.caption1, monospacedDigits: true)
            label.adjustsFontForContentSizeCategory = true
        }
        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let summary = UIStackView(arrangedSubviews: [icon, endedLabel, spacer, tokensLabel, costLabel])
        summary.axis = .horizontal
        summary.alignment = .center
        summary.spacing = 8
        summary.isLayoutMarginsRelativeArrangement = true
        summary.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16)

        resumeButton.layer.cornerRadius = 10
        resumeButton.clipsToBounds = true
        resumeButton.addAction(UIAction { [weak chat] _ in chat?.resumeSession() }, for: .touchUpInside)
        let resumeRow = footerInset(resumeButton)
        self.resumeRow = resumeRow

        let stack = UIStackView(arrangedSubviews: [rule, summary, resumeRow])
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            rule.heightAnchor.constraint(equalToConstant: 1 / max(traitCollection.displayScale, 1)),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func updateProperties() {
        super.updateProperties()
        guard let chat, chat.isStopped else {
            setHiddenIfChanged(true)
            return
        }
        setHiddenIfChanged(false)
        let palette = chat.chromeThemeID.palette
        let comment = palette.ui.comment
        rule.backgroundColor = comment.withAlphaComponent(0.3)
        icon.image = UIImage.scaledSymbol("checkmark.circle", style: .subheadline, weight: .regular, color: comment)
        endedLabel.textColor = comment
        tokensLabel.textColor = comment
        costLabel.textColor = comment
        let session = chat.session
        let totalTokens = session.map { $0.tokens.input + $0.tokens.output } ?? 0
        tokensLabel.text = SessionFormatting.tokenCount(totalTokens) + " tokens"
        tokensLabel.isHidden = totalTokens <= 0
        costLabel.text = session.map { SessionFormatting.costString($0.cost) }
        costLabel.isHidden = (session?.cost ?? 0) <= 0
        resumeRow?.setHiddenIfChanged(!chat.resumesHere)

        let isResuming = chat.actionHandler.isResuming
        let onGreen = ThemeColorContrast.foreground(for: palette.green)
        var configuration = UIButton.Configuration.filled()
        configuration.baseBackgroundColor = palette.ui.green
        configuration.baseForegroundColor = onGreen
        configuration.background.cornerRadius = 10
        configuration.cornerStyle = .fixed
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 0)
        var title = AttributedString(isResuming ? "Resuming…" : "Resume Session")
        title.font = UIFont.scaled(.subheadline, .medium)
        configuration.attributedTitle = title
        configuration.imagePadding = 6
        configuration.showsActivityIndicator = isResuming
        configuration.activityIndicatorColorTransformer = UIConfigurationColorTransformer { _ in onGreen }
        configuration.image = isResuming ? nil : UIImage(
            systemName: "play.fill",
            withConfiguration: UIImage.SymbolConfiguration(textStyle: .subheadline)
        )
        resumeButton.configuration = configuration
        resumeButton.isEnabled = !isResuming
    }
}

// MARK: - Jump to bottom

/// The jump-to-bottom hint in its 44pt slot at the timeline's bottom trailing
/// corner: a `JumpToBottomButton` fed the chat's state. The slot takes touches
/// only while the button shows.
final class ChatJumpToBottomView: UIView {
    weak var chat: ChatViewController?
    private let button = JumpToBottomButton()

    init(chat: ChatViewController) {
        self.chat = chat
        super.init(frame: .zero)
        button.accessibilityIdentifier = "chat.jumpToBottom"
        button.onTap = { [weak chat] in chat?.scrollController.requestScrollToBottom() }
        addSubview(button)
        NSLayoutConstraint.activate([
            button.trailingAnchor.constraint(equalTo: trailingAnchor),
            button.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func updateProperties() {
        super.updateProperties()
        guard let chat else { return }
        let visible = chat.scrollController.isJumpToBottomHintVisible
        let busy = chat.sessionManager.isBusy
        let palette = chat.chromeThemeID.palette
        button.apply(palette: palette, busyTint: ProviderColor.color(for: chat.session?.model, palette: palette))
        button.accessibilityLabel = busy ? "Agent working, jump to bottom" : "Jump to latest message"
        button.setBusy(busy)
        button.setVisible(visible)
        isUserInteractionEnabled = visible
    }
}

// MARK: - Title

/// The bar title's sizes: its icon's circle, the gap the name keeps beside it,
/// and the name's smallest readable width. The bar's overflow rule counts the
/// whole title from these, so the circle growing takes room from the buttons.
enum ChatTitleMetrics {
    static let iconSide: CGFloat = 40
    static let iconGap: CGFloat = 6
    /// With the 40 pt circle the title still reserves 96 pt, so a 402 pt
    /// iPhone keeps four buttons beside it.
    static let nameMinimumWidth: CGFloat = 50
    /// The narrowest a title may be drawn and still read.
    static var minimumWidth: CGFloat { nameMinimumWidth + iconSide + iconGap }
}

/// The session title in the bar: the session's icon on its circle, the name,
/// its cost, and the pi-tui mirror mark, all on one line centred on the bar's
/// buttons. `ChatTitleControl` owns the tap, the menu, and accessibility.
final class ChatTitleView: UIView {
    weak var chat: ChatViewController?
    /// The Pi mark or the session's Agent icon on its 40 pt circle. It draws
    /// and never takes a touch: the whole title opens the session's menu.
    private let avatar = ChatTitleAvatar()
    private let nameLabel = ExtensionChromeFont.label(.subheadline, .semibold)
    private let costLabel = UILabel()
    private let mirror = TerminalMirrorIndicatorUIView()
    private var maxWidth: NSLayoutConstraint?
    private var appliedAvatar: AvatarKey?
    /// A moment asked for before the circle had anything to draw: the chat can
    /// appear before the bar's first pass, and a burst then would play nothing.
    private var waitsForContent = false

    /// What the avatar shows; it renders again only when this changes.
    private struct AvatarKey: Equatable {
        let identity: AssistantIdentityPresentation
        let icon: IconChoice?
        let themeID: ThemeID
        let hasAssetCache: Bool

        /// What the circle draws: the Agent's icon, or the Pi mark.
        var content: IconChoiceUIView.Content {
            switch identity {
            case .agent: .choice(icon, purpose: .agent, sandbox: false)
            case .globalAvatar: .piAvatar
            }
        }
    }

    init(chat: ChatViewController) {
        self.chat = chat
        super.init(frame: .zero)
        clipsToBounds = true
        isUserInteractionEnabled = false
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        costLabel.font = UIFont.scaled(.caption2, monospacedDigits: true)
        costLabel.adjustsFontForContentSizeCategory = true
        costLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        costLabel.setContentHuggingPriority(.required, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [avatar, nameLabel, costLabel, mirror])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = ChatTitleMetrics.iconGap
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        let maxWidth = widthAnchor.constraint(lessThanOrEqualToConstant: 320)
        self.maxWidth = maxWidth
        // One line, so the box the bar centres is the line itself: its middle is
        // the buttons' centre, not the middle of a stack with a subtitle under it.
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            maxWidth,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func updateProperties() {
        super.updateProperties()
        guard let chat else { return }
        let session = chat.session
        let themeID = chat.chromeThemeID
        let palette = themeID.palette
        maxWidth?.constant = chat.model.titleMaxWidth
        nameLabel.text = chat.sessionDisplayName
        nameLabel.textColor = palette.ui.fg
        if let cost = session?.cost, cost > 0 {
            costLabel.text = SessionFormatting.costString(cost)
            costLabel.isHidden = false
        } else {
            costLabel.isHidden = true
        }
        costLabel.textColor = palette.ui.comment
        let mirrorPresentation = TerminalMirrorIndicatorPresentation(session: session)
        mirror.isHidden = mirrorPresentation == nil
        if let mirrorPresentation { mirror.apply(mirrorPresentation) }

        let assetCache = chat.connection.iconAssetCache
        let key = AvatarKey(
            identity: chat.assistantIdentityPresentation,
            icon: session?.launch?.agentIcon,
            themeID: themeID,
            hasAssetCache: assetCache != nil
        )
        guard key != appliedAvatar else { return }
        appliedAvatar = key
        avatar.apply(key.content, assetCache: assetCache)
        if waitsForContent {
            waitsForContent = false
            avatar.playBurst()
        }
    }

    /// One burst of the circle: the chat opened, a turn ended, or the session
    /// needs the person (`ChatViewController.playIconMoment()`). A chat that
    /// appears before its icon has content plays it when the content lands.
    func playIconMoment() {
        guard appliedAvatar != nil else {
            waitsForContent = true
            return
        }
        avatar.playBurst()
    }

    /// The circle in window coordinates: where the empty chat's own circle
    /// lands when the first message arrives.
    func iconFrameInWindow() -> CGRect? {
        guard window != nil else { return nil }
        return avatar.convert(avatar.bounds, to: nil)
    }
}

/// The session's icon in the chat title: the Agent's, else the Pi mark, on a
/// 40 pt circle. A moment plays it for 2.4 s, and it rests on its first frame
/// after that.
private final class ChatTitleAvatar: UIView {
    /// The largest circle that sits in the bar with the title's own line, as
    /// the identity of the chat (`ChatTitleMetrics.iconSide`).
    static let side = ChatTitleMetrics.iconSide
    private let icon = IconChoiceUIView(frameSize: side, shape: .circle)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = false
        isUserInteractionEnabled = false
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor),
            icon.trailingAnchor.constraint(equalTo: trailingAnchor),
            icon.topAnchor.constraint(equalTo: topAnchor),
            icon.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: Self.side),
            heightAnchor.constraint(equalToConstant: Self.side),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(_ content: IconChoiceUIView.Content, assetCache: IconAssetCache?) {
        icon.apply(content, assetCache: assetCache)
    }

    func playBurst() {
        icon.playBurst()
    }
}

/// The chat's background fading in from the composer's middle to the chat's
/// bottom edge, behind the composer (`ChatViewController.footerBacking`).
/// Draws nothing to touch.
final class ChatFooterBackingView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }

    var color: UIColor? {
        didSet { applyColor() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        (layer as? CAGradientLayer)?.locations = [0, 0.45]
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in self.applyColor() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func applyColor() {
        let solid = (color ?? .systemBackground).resolvedColor(with: traitCollection)
        (layer as? CAGradientLayer)?.colors = [solid.withAlphaComponent(0).cgColor, solid.cgColor]
    }
}
