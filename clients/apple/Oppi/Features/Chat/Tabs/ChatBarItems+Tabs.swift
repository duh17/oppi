import UIKit

extension ChatViewController {
    /// A panel shows beside the chat, rather than covering it below the bar.
    /// Answered from where the panel will show, not only where the leaf is now:
    /// before it mounts and while it is parked the leaf is not under the bar.
    var columnIsBeside: Bool {
        guard let panel = model.panel else { return false }
        return !attachedLeaf.opensUnderBar(PaneReadingWidth.widths(for: panelRole(panel)))
    }
}

/// What `loadMadeThingsIfNeeded` last saw, so a pass that changes none of it asks nothing.
struct MadeThingsGateState: Equatable {
    var offered: Bool
    var streamUp: Bool
    var busy: Bool
    var locked: Bool
    var serverId: String?
}

/// The chat's picture in its tab: its icon, and around it how full its context window is.
@MainActor
final class ChatTabIconView: UIView {
    private let icon = ChatIdentityIconView(side: 26)
    private let track = CAShapeLayer()
    private let fill = CAShapeLayer()

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        for layer in [track, fill] {
            layer.fillColor = UIColor.clear.cgColor
            self.layer.addSublayer(layer)
        }
        track.lineWidth = 2
        fill.lineWidth = 2.4
        fill.lineCap = .round
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(_ chat: ChatViewController, colors: ComposerThemeColors) {
        icon.apply(chat)
        let progress = chat.contextUsageSnapshot.progress
        track.strokeColor = colors.comment.withAlphaComponent(0.35).cgColor
        let used = progress ?? 0
        fill.strokeColor = (used > 0.9 ? colors.red : used > 0.7 ? colors.orange : colors.green).cgColor
        fill.isHidden = progress == nil
        fill.strokeEnd = CGFloat(progress ?? 0)
    }

    func playMoment() { icon.playMoment() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let path = UIBezierPath(
            arcCenter: CGPoint(x: bounds.midX, y: bounds.midY), radius: 16.4,
            startAngle: -.pi / 2, endAngle: 1.5 * .pi, clockwise: true
        ).cgPath
        track.path = path
        fill.path = path
    }
}

extension ChatBarItems {
    /// Whether other tabs than the chat's stand in the title: some are open, and not beside the chat in its column.
    func tabsInTitle(for chat: ChatViewController) -> Bool {
        chat.usesTabs && !chat.model.tabs.order.isEmpty && !chat.columnIsBeside
    }

    // MARK: - Every pass

    /// Builds both bars' contents and callbacks, watches the shown screen's title,
    /// sets the leaf's header, and refreshes "+", its dot and the ….
    func updateTabsBars(for chat: ChatViewController, colors: ComposerThemeColors) {
        guard ChatTabsSwitch.level != .off else {
            if chat.attachedLeaf.header === columnHeader { chat.attachedLeaf.header = nil }
            titleTabs.isHidden = true
            columnTabs.isHidden = true
            columnHeader.isHidden = true
            actionsItem.isHidden = true
            return
        }
        if titleTabs.addMenu == nil {
            titleTabs.addMenu = makeViewsMenu()
            columnTabs.addMenu = makeViewsMenu()
        }
        chatIcon.apply(chat, colors: colors)
        actionsItem.isHidden = false
        titleTabs.isHidden = false
        columnTabs.isHidden = false
        columnHeader.isHidden = false

        let order = chat.model.tabs.order
        var panelsByKey: [String: ChatPanel] = [:]
        var items: [ChatTabsBarView.Item] = []
        items.append(ChatTabsBarView.Item(
            key: "chat",
            title: chat.sessionDisplayName,
            isChat: true,
            mirror: TerminalMirrorIndicatorPresentation(session: chat.session),
            value: [
                chat.sessionManager.isBusy ? String(localized: "Working") : nil, chat.contextUsageSnapshot.accessibilityLabel,
            ].compactMap(\.self).joined(separator: ", ")
        ))
        for panel in order {
            let key = panel.tabKey
            panelsByKey[key] = panel
            items.append(ChatTabsBarView.Item(
                key: key,
                title: title(of: panel, in: chat),
                image: panel.tabImage(in: chat),
                isChat: false,
                isPreview: chat.model.tabs.preview == panel,
                isNew: chat.model.tabs.new.contains(panel)
            ))
        }
        let shownKey = chat.model.tabs.shown?.tabKey ?? "chat"
        // A page being edited has the bar to itself: the chat's picture to go back to, and its name.
        let page = shownPage(of: chat)
        let isEdited = page?.isEdited == true
        if isEdited { items.removeAll { !$0.isChat && $0.key != shownKey } }
        // Beside the chat the column carries the tabs, and "+" with them.
        let isAlone = chat.columnIsBeside
        let titleContent = ChatTabsBarView.Content(
            items: isAlone ? Array(items.prefix(1)) : items,
            shown: isAlone ? "chat" : shownKey,
            closes: !isEdited,
            adds: !isAlone && !isEdited
        )
        let columnContent = ChatTabsBarView.Content(
            items: items,
            shown: shownKey,
            closes: !isEdited,
            showsChat: false,
            adds: !isEdited
        )
        let style = ChatTabsBarView.Style(
            text: colors.fg,
            dim: colors.fgDim,
            platter: colors.fg.withAlphaComponent(0.14),
            lifted: colors.bgHighlight,
            new: colors.blue
        )
        applyHandlers(to: titleTabs, chat: chat, panelsByKey: panelsByKey)
        applyHandlers(to: columnTabs, chat: chat, panelsByKey: panelsByKey)
        titleTabs.apply(titleContent, style: style, animated: true)
        columnTabs.apply(columnContent, style: style, animated: true)

        if chat.usesTabs {
            configureColumnHeader(colors: colors)
            columnBackButton.setHiddenIfChanged(page?.step == nil)
            columnBackButton.accessibilityLabel = page?.stepLabel
            show(page?.actions ?? .none, on: columnMoreButton)
            columnDoneButton.setHiddenIfChanged(page?.done == nil)
            showDone(page?.done)
            chat.attachedLeaf.header = columnHeader
        } else {
            chat.attachedLeaf.header = nil
        }

        show(chat.tabCoversChat ? page?.actions ?? .none : .menu, on: actionsButton)

        updateNews(of: chat, openKeys: Set(order.map(\.tabKey)))
    }

    /// Says on "+" that something new is there: with a motion as it comes, then with a dot until it is opened.
    private func updateNews(of chat: ChatViewController, openKeys: Set<String>) {
        // What is a tab has been looked at, and stays so once the tab closes.
        for news in chat.madeThings.news where openKeys.contains(news.panel.tabKey) { chat.madeThings.markSeen(news) }
        let bars = [titleTabs, columnTabs]
        let count = chat.usesTabs ? chat.madeThings.news.count : 0
        for bar in bars { bar.newCount = count }

        let arrivals = chat.madeThings.takeArrivals()
        guard chat.usesTabs, let last = arrivals.last, let window = chat.viewIfLoaded?.window else { return }
        let names = arrivals.map(\.title).formatted(.list(type: .and))
        UIAccessibility.post(notification: .announcement, argument: String(localized: "New: \(names)"))
        let scrolls = NavigationSwipeGesturePolicy.descendantScrollViews(in: window).contains { $0.isTracking || $0.isDecelerating }
        guard !scrolls else { return }
        for bar in bars { bar.showArrival(ChatPanel.symbolImage(last.symbol)) }
    }

    /// Reads what the shown tab's page says of itself after the leaf has shown or swapped it. The leaf runs another
    /// pass whenever that changes (`AttachedLeafController.onPageChange`).
    func updateTitlesAfterLeaf(for chat: ChatViewController) {
        guard ChatTabsSwitch.level != .off, chat.usesTabs, let shown = chat.model.tabs.shown,
              let page = chat.attachedLeaf.page(of: AnyHashable(shown)) else { return }
        if shown.readsTitleFromScreen, chat.model.tabTitles[shown] != page.rootName {
            chat.model.tabTitles[shown] = page.rootName
        }
        let says = [page.rootName, page.deeperName, page.stepLabel, page.actions.key, page.doneKey]
        guard says != saidOfPage else { return }
        saidOfPage = says
        let palette = AppRootEnvironment.near(chat)?.themeStore.activeThemeID.palette
            ?? ThemeRuntimeState.currentPalette()
        updateTabsBars(for: chat, colors: ComposerThemeColors(palette: palette))
        updateBackLabels(backLabel(for: chat))
        titleTabs.settleWithBar()
    }

    /// The shown tab carries its page's name, the others their own.
    private func title(of panel: ChatPanel, in chat: ChatViewController) -> String {
        let shown = chat.model.tabs.shown == panel ? chat.attachedLeaf.page(of: AnyHashable(panel)) : nil
        return shown?.deeperName ?? panel.tabTitle(in: chat)
    }

    /// What Back in the chat's bar does now, for VoiceOver.
    func backLabel(for chat: ChatViewController) -> String {
        guard chat.usesTabs, chat.tabCoversChat, let shown = chat.model.tabs.shown else { return "Back" }
        return chat.attachedLeaf.page(of: AnyHashable(shown))?.stepLabel
            ?? String(localized: "Close \(shown.tabTitle(in: chat))")
    }

    // MARK: - "…"

    /// The page in front of the shown tab.
    func shownPage(of chat: ChatViewController) -> ChatTabPage? {
        chat.model.tabs.shown.flatMap { chat.attachedLeaf.page(of: AnyHashable($0)) }
    }

    /// The button that stands for the shown page's own: its Done, or the … that lists them.
    func pageMenuButton(for chat: ChatViewController) -> (any UIPopoverPresentationControllerSourceItem)? {
        guard shownPage(of: chat)?.done != nil else { return chat.tabCoversChat ? actionsButton : columnMoreButton }
        return chat.tabCoversChat ? doneItem : columnDoneButton
    }

    /// Draws the page's Done as its picture or a check, under the name it has there.
    private func showDone(_ done: UIBarButtonItem?) {
        guard let done else { return }
        let image = done.image ?? .icon(.actionPicked)
        let label = [done.accessibilityLabel, done.title].compactMap(\.self).first { !$0.isEmpty } ?? String(localized: "Done")
        doneItem.image = image
        columnDoneButton.configuration?.image = image
        for item in [doneItem, columnDoneButton] as [any UIAccessibilityIdentification & NSObject] {
            item.accessibilityLabel = label
            item.accessibilityIdentifier = done.accessibilityIdentifier
        }
        doneItem.isEnabled = done.isEnabled
        columnDoneButton.isEnabled = done.isEnabled
    }

    func pageDone(from sender: Any?) {
        guard let chat, let row = shownPage(of: chat)?.done?.menuRow() as? UIAction else { return }
        row.performWithSender(sender, target: nil)
    }

    /// The shown page's buttons, under its name.
    func pageMenu(of chat: ChatViewController) -> [UIMenuElement] {
        guard let shown = chat.model.tabs.shown, let page = shownPage(of: chat) else { return [] }
        return page.menu(titled: title(of: shown, in: chat))
    }

    /// Right in the chat's bar: what can be done with what is shown, the page over the chat or the chat itself.
    func makeActionsButton() -> UIButton {
        let button = Self.barButton(
            image: .icon(.actionMore), textStyle: .subheadline, weight: .regular, identifier: "chat.toolbar.more", label: Self.actionsLabel
        ) {}
        configureActions(button) { [weak self] in
            guard let self, let chat = self.chat else { return [] }
            return chat.tabCoversChat ? pageMenu(of: chat) : chatMenu(of: chat)
        }
        return button
    }

    private func configureActions(_ button: UIButton, menu: @escaping @MainActor () -> [UIMenuElement]) {
        button.showsMenuAsPrimaryAction = true
        button.menu = Self.deferred(menu)
        button.addAction(UIAction { [weak self, weak button] _ in
            guard button?.showsMenuAsPrimaryAction == false, let chat = self?.chat,
                  case .only(let action)? = self?.shownPage(of: chat)?.actions else { return }
            action.performWithSender(button, target: nil)
        }, for: .touchUpInside)
    }

    private static var actionsLabel: String { String(localized: "More actions") }

    /// Puts what the page offers on its …: dimmed without a button, the one button itself, or their menu.
    private func show(_ actions: ChatTabPage.Actions, on button: UIButton) {
        var only: UIAction?
        if case .only(let action) = actions { only = action }
        var isEnabled = only?.attributes.contains(.disabled) != true
        if case .none = actions { isEnabled = false }
        let label = only?.title ?? Self.actionsLabel
        guard button.isEnabled != isEnabled || button.accessibilityLabel != label || button.showsMenuAsPrimaryAction != (only == nil) else { return }
        button.isEnabled = isEnabled
        button.showsMenuAsPrimaryAction = only == nil
        button.configuration?.image = only?.image ?? .icon(.actionMore)
        button.accessibilityLabel = label
        button.toolTip = label
        button.largeContentTitle = label
        button.largeContentImage = only?.image
        button.showsLargeContentViewer = true
    }

    /// The chat's own menu, headed by its whole name and its project.
    func chatMenu(of chat: ChatViewController) -> [UIMenuElement] {
        let heading = [chat.sessionDisplayName, chat.session?.workspaceName ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
        let own = UIMenu(title: heading, options: .displayInline, children: [pinRow(of: chat)].compactMap(\.self) + sessionRows(of: chat, namesFirst: true))
        own.accessibilityIdentifier = "chat.own.menu"
        return [own, paneRows(of: chat)].compactMap(\.self)
    }

    static func deferred(_ make: @escaping @MainActor () -> [UIMenuElement]) -> UIMenu {
        UIMenu(children: [UIDeferredMenuElement.uncached { completion in
            // The menu asks on the main thread.
            MainActor.assumeIsolated { completion(make()) }
        }])
    }

    private func applyHandlers(
        to bar: ChatTabsBarView,
        chat: ChatViewController,
        panelsByKey: [String: ChatPanel]
    ) {
        bar.onShow = { [weak chat] key in
            if let panel = panelsByKey[key] {
                chat?.showTab(panel)
            } else {
                chat?.showTab(nil)
            }
        }
        bar.onClose = { [weak chat] key in
            if let panel = panelsByKey[key] { chat?.closeTab(panel) }
        }
        bar.onCloseOthers = { [weak chat] key in
            if let panel = panelsByKey[key] { chat?.closeOtherTabs(than: panel) }
        }
        bar.onKeep = { [weak chat] key in
            if let panel = panelsByKey[key] { chat?.keepTab(panel) }
        }
        bar.onCloseAll = { [weak chat] in
            chat?.closeAllTabs()
        }
    }

    private func configureColumnHeader(colors: ComposerThemeColors) {
        columnHeader.maximumContentSizeCategory = .extraExtraExtraLarge
        if columnHeader.subviews.isEmpty {
            configureColumnButton(columnBackButton, image: UINavigationBarAppearance().backIndicatorImage, identifier: "chat.tabs.back")
            columnBackButton.addAction(UIAction { [weak self] _ in _ = self?.chat?.attachedLeaf.stepBack() }, for: .primaryActionTriggered)
            configureColumnButton(columnMoreButton, image: .icon(.actionMore), identifier: "chat.tabs.page")
            columnMoreButton.isHidden = false
            configureActions(columnMoreButton) { [weak self] in
                guard let self, let chat = self.chat else { return [] }
                return pageMenu(of: chat)
            }
            configureColumnButton(columnDoneButton, image: nil, identifier: "chat.tabs.done")
            columnDoneButton.addAction(UIAction { [weak self] in self?.pageDone(from: $0.sender) }, for: .primaryActionTriggered)
            let stack = UIStackView(arrangedSubviews: [columnBackButton, columnTabs, columnMoreButton, columnDoneButton])
            stack.axis = .horizontal
            stack.alignment = .fill
            stack.spacing = 8
            stack.translatesAutoresizingMaskIntoConstraints = false
            columnHeader.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: columnHeader.leadingAnchor, constant: 10),
                stack.trailingAnchor.constraint(equalTo: columnHeader.trailingAnchor, constant: -10),
                stack.topAnchor.constraint(equalTo: columnHeader.topAnchor),
                stack.bottomAnchor.constraint(equalTo: columnHeader.bottomAnchor),
            ])
        }
        columnHeader.backgroundColor = colors.bg
        columnBackButton.tintColor = colors.fg
        columnMoreButton.tintColor = colors.fg
    }

    private func configureColumnButton(_ button: UIButton, image: UIImage?, identifier: String) {
        button.configuration?.image = image
        button.configuration?.contentInsets = .zero
        button.configuration?.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .subheadline, scale: .large)
        button.accessibilityIdentifier = identifier
        button.isPointerInteractionEnabled = true
        button.isHidden = true
        button.widthAnchor.constraint(equalToConstant: 44).isActive = true
    }

    // MARK: - "+"

    private func makeViewsMenu() -> UIMenu {
        Self.deferred { [weak self] in
            guard let self, let chat = self.chat else { return [] }
            // Opening it is finding the tools the hint points at.
            FeatureEducationTips.markTopBarMoreToolsFound()
            return viewsMenu(of: chat)
        }
    }

    /// Past this many the made things are a menu of their own.
    private static let mostMadeRows = 3

    /// What "+" offers: every view the chat has, in the order of Edit Views, what it made and what it can make, with a
    /// check on those open. An open tab no row stands for (a file, a commit) comes first.
    func viewsMenu(of chat: ChatViewController) -> [UIMenuElement] {
        var open = Dictionary(chat.model.tabs.order.map { ($0.tabKey, $0) }, uniquingKeysWith: { first, _ in first })
        let shown = chat.model.tabs.shown
        func row(_ panel: ChatPanel, title: String, image: UIImage?, identifier: String) -> UIAction {
            let tab = open.removeValue(forKey: panel.tabKey)
            let row = UIAction(title: title, image: image, state: tab == nil ? .off : .on) { [weak chat] _ in
                if let tab { chat?.showTab(tab) } else { chat?.showPanel(panel) }
            }
            if tab != nil, tab == shown { row.accessibilityValue = String(localized: "Shown") }
            row.accessibilityIdentifier = "chat.toolbar.add.\(identifier)"
            return row
        }

        // What is new stands first, and only there until it is opened.
        let news = chat.madeThings.news
        let newKeys = Set(news.map(\.panel.tabKey))
        var new: [UIMenuElement] = news.map { news in
            let identifier = if case .thing(let id) = news.panel { "thing.\(id)" } else { "view.\(news.id)" }
            let row = row(news.panel, title: news.title, image: ChatPanel.symbolImage(news.symbol), identifier: identifier)
            row.subtitle = news.kind
            return row
        }
        if new.count > Self.mostMadeRows {
            let all = UIAction(title: String(localized: "Mark All as Seen"), image: .icon(.actionPicked)) { [weak chat] _ in
                chat?.madeThings.markSeen()
                chat?.setNeedsUpdateProperties()
            }
            all.accessibilityIdentifier = "chat.toolbar.add.seen"
            new.append(all)
        }

        let available = currentAvailability(of: chat)
        var views: [UIMenuElement] = layout(for: chat).order.filter(available.contains).compactMap { action in
            if let panel = action.panel, newKeys.contains(panel.tabKey) { return nil }
            guard let title = addMenuTitle(for: action, in: chat) else { return nil }
            let image = addMenuImage(for: action, in: chat)
            guard let panel = action.panel else {
                let terminal = UIAction(title: title, image: image) { [weak chat] _ in chat?.runTopBarAction(action) }
                terminal.accessibilityIdentifier = "chat.toolbar.add.\(action.rawValue)"
                return terminal
            }
            return row(panel, title: title, image: image, identifier: action.rawValue)
        }

        let made: [UIMenuElement] = chat.madeThings.things.compactMap { thing in
            guard let target = thing.target, !newKeys.contains(ChatPanel.thing(target.id).tabKey) else { return nil }
            let row = row(
                .thing(target.id), title: thing.title, image: ChatPanel.symbolImage(thing.symbol), identifier: "thing.\(target.id)"
            )
            row.subtitle = thing.type
            return row
        }

        if !chat.model.offers.isEmpty {
            let offers = chat.model.offers.map { offer in
                UIAction(title: offer.title, image: ChatPanel.symbolImage(offer.symbol)) { [weak chat] _ in chat?.open(offer) }
            }
            views.append(UIMenu(title: String(localized: "New…"), image: .icon(.actionAdd), children: offers))
        }
        if made.count > Self.mostMadeRows {
            let folded = UIMenu(title: String(localized: "Made Here"), subtitle: "\(made.count)", image: .icon(.entityMadeThings), children: made)
            folded.accessibilityIdentifier = "chat.toolbar.add.made"
            views.append(folded)
        }

        let others: [UIMenuElement] = chat.model.tabs.order.filter { open[$0.tabKey] != nil }.map {
            row($0, title: title(of: $0, in: chat), image: $0.tabImage(in: chat), identifier: $0.tabKey)
        }
        let customize = BarCustomizeEntry.item(
            String(localized: "Edit Views\u{2026}"), identifier: "chat.toolbar.add.customize"
        ) { [weak chat] in chat?.customizeTopBar() }

        let sections = [others, views, made.count > Self.mostMadeRows ? [] : made, [customize]].filter { !$0.isEmpty }.map {
            UIMenu(options: .displayInline, children: $0)
        }
        return (new.isEmpty ? [] : [UIMenu(title: String(localized: "New"), options: .displayInline, children: new)]) + sections
    }

    private func addMenuTitle(for action: ChatTopBarAction, in chat: ChatViewController) -> String? {
        switch action {
        case .files: return ChatPanel.files.tabTitle(in: chat)
        case .git: return Self.menuTitle(ChatPanel.git.tabTitle(in: chat), detail: menuDetail(for: action, chat: chat))
        case .outline: return ChatPanel.outline.tabTitle(in: chat)
        case .context: return ChatPanel.context.tabTitle(in: chat)
        case .terminal: return ChatTopBarAction.terminal.label
        case .view(let id):
            return chat.menuChatViews.first(where: { $0.id == id })?.title
        }
    }

    private func addMenuImage(for action: ChatTopBarAction, in chat: ChatViewController) -> UIImage? {
        if case .view(let id) = action {
            guard let view = chat.menuChatViews.first(where: { $0.id == id }) else { return nil }
            return ChatTopBarAction.viewImage(view, configuration: nil)
        }
        return action.image(textStyle: nil)
    }
}
