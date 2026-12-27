import UIKit

/// The bar that draws a chat's tabs: what `apply` is given is all it holds.
@MainActor
final class ChatTabsBarView: UIView {
    struct Item: Equatable {
        var key: String
        var title: String
        var image: UIImage? = nil
        var isChat = false
        var isPreview = false
        var isNew = false
        var isWorking = false
    }

    struct Content: Equatable {
        var items: [Item]
        var shown: String
        var closes: Bool
        var showsChat = true
    }

    struct Style: Equatable {
        var text: UIColor
        var dim: UIColor
        var platter: UIColor
        var new: UIColor
        var working: UIColor
    }

    var onShow: ((String) -> Void)?
    var onClose: ((String) -> Void)?
    var onCloseOthers: ((String) -> Void)?
    var onCloseAll: (() -> Void)?
    var onKeep: ((String) -> Void)?

    /// The chat's tab opens it while the chat is shown.
    var chatMenu: UIMenu? {
        didSet { updateChatMenus() }
    }

    private var content: Content?
    private var style: Style?
    private var controls: [String: ChatTabsBarTabControl] = [:]
    private let moreButton = UIButton(type: .custom)
    private let moreDot = UIView()
    private var closeButton: UIButton?

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        accessibilityIdentifier = "chat.tabs"

        let height = heightAnchor.constraint(equalToConstant: 44)
        height.isActive = true
        let width = widthAnchor.constraint(equalToConstant: 2000)
        width.priority = UILayoutPriority(240)
        width.isActive = true

        moreButton.accessibilityIdentifier = "chat.tabs.more"
        moreButton.showsMenuAsPrimaryAction = true
        moreButton.titleLabel?.font = ChatTabsBarTabControl.nameFont(
            isPreview: false,
            traits: traitCollection
        )
        moreButton.showsLargeContentViewer = true
        moreButton.addInteraction(UILargeContentViewerInteraction())
        moreDot.isUserInteractionEnabled = false
        moreDot.isHidden = true
        moreDot.layer.cornerRadius = 4.5
        moreButton.addSubview(moreDot)
        moreButton.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                MainActor.assumeIsolated {
                    completion(self?.overflowMenuElements() ?? [])
                }
            },
        ])

        for (direction, action) in [(UISwipeGestureRecognizer.Direction.left, #selector(handleSwipe(_:))),
                                    (.right, #selector(handleSwipe(_:)))] {
            let swipe = UISwipeGestureRecognizer(target: self, action: action)
            swipe.direction = direction
            addGestureRecognizer(swipe)
        }

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: Self, _) in
            view.applyFonts()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(_ content: Content, style: Style, animated: Bool) {
        if content == self.content {
            if style == self.style { return }
            self.style = style
            applyStyle()
            return
        }
        let oldKeys = self.content.map { visibleItems($0).map(\.key) } ?? []
        let newKeys = visibleItems(content).map(\.key)
        let changedTabs = oldKeys != newKeys || self.content?.shown != content.shown
        let crossFade = animated && changedTabs && !UIAccessibility.isReduceMotionEnabled
        let changes = {
            self.content = content
            self.style = style
            self.reconcileControls()
            self.setNeedsLayout()
        }
        if crossFade {
            UIView.transition(
                with: self,
                duration: 0.2,
                options: [.transitionCrossDissolve, .allowUserInteraction],
                animations: changes
            )
        } else {
            changes()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let content, let style else { return }
        let items = visibleItems(content)
        let tabs = items.map { item in
            ChatTabStripFit.Tab(
                isChat: item.isChat,
                isShown: item.key == content.shown,
                isNew: item.isNew,
                nameWidth: nameWidth(for: item)
            )
        }
        let fit = ChatTabStripFit.fit(tabs, room: bounds.width, closes: content.closes)
        var x: CGFloat = 0
        var shownControl: ChatTabsBarTabControl?
        for (index, item) in items.enumerated() {
            guard let control = controls[item.key] else { continue }
            guard index < fit.widths.count, let width = fit.widths[index] else {
                if control.superview === self { control.removeFromSuperview() }
                continue
            }
            if control.superview !== self { addSubview(control) }
            control.frame = CGRect(x: x, y: 0, width: width, height: 44)
            control.isNamed = fit.named.contains(index)
            control.setNeedsLayout()
            control.layoutIfNeeded()
            if item.key == content.shown { shownControl = control }
            x += width
        }

        if fit.hidden > 0 {
            if moreButton.superview !== self { addSubview(moreButton) }
            moreButton.frame = CGRect(x: x, y: 0, width: 44, height: 44)
            moreButton.setTitle("+\(fit.hidden)", for: .normal)
            moreButton.setTitleColor(style.text, for: .normal)
            moreButton.tintColor = style.dim
            moreButton.accessibilityLabel = fit.hidden == 1
                ? String(localized: "1 more view")
                : String(localized: "\(fit.hidden) more views")
            moreButton.accessibilityValue = fit.hiddenHasNew ? String(localized: "New") : nil
            moreButton.largeContentTitle = "+\(fit.hidden)"
            moreDot.backgroundColor = style.new
            moreDot.isHidden = !fit.hiddenHasNew
            moreDot.frame = CGRect(x: moreButton.bounds.width - 13, y: 5, width: 9, height: 9)
            moreButton.bringSubviewToFront(moreDot)
            x += 44
        } else if moreButton.superview === self {
            moreButton.removeFromSuperview()
            moreButton.accessibilityValue = nil
        }

        if let closeButton, let shownControl {
            closeButton.frame = CGRect(x: shownControl.frame.maxX - 40, y: 0, width: 40, height: 44)
            bringSubviewToFront(closeButton)
        }
        if moreButton.superview === self { bringSubviewToFront(moreButton) }
    }

    // MARK: Actions

    @objc private func tabTapped(_ sender: UIButton) {
        guard let control = sender as? ChatTabsBarTabControl else { return }
        onShow?(control.key)
    }

    @objc private func closeTapped() {
        guard let shown = content?.shown else { return }
        onClose?(shown)
    }

    @objc func handleSwipe(_ gesture: UISwipeGestureRecognizer) {
        guard let content else { return }
        let items = visibleItems(content)
        guard let current = items.firstIndex(where: { $0.key == content.shown }) else { return }
        let target: Int
        switch gesture.direction {
        case .left: target = current + 1
        case .right: target = current - 1
        default: return
        }
        guard items.indices.contains(target) else { return }
        onShow?(items[target].key)
    }

    // MARK: Building

    private func visibleItems(_ content: Content) -> [Item] {
        content.showsChat ? content.items : content.items.filter { !$0.isChat }
    }

    private func nameWidth(for item: Item) -> CGFloat {
        let font = ChatTabsBarTabControl.nameFont(isPreview: item.isPreview, traits: traitCollection)
        return ceil((item.title as NSString).size(withAttributes: [.font: font]).width)
    }

    private func reconcileControls() {
        guard let content, let style else { return }
        let items = visibleItems(content)
        let liveKeys = Set(items.map(\.key))
        for (key, control) in controls where !liveKeys.contains(key) {
            control.removeFromSuperview()
            controls.removeValue(forKey: key)
        }

        for item in items {
            let isShown = item.key == content.shown
            let control: ChatTabsBarTabControl
            if let existing = controls[item.key], existing.isChat == item.isChat {
                control = existing
            } else {
                controls[item.key]?.removeFromSuperview()
                let created = ChatTabsBarTabControl(key: item.key, isChat: item.isChat)
                if !item.isChat {
                    created.addInteraction(UIContextMenuInteraction(delegate: created))
                }
                controls[item.key] = created
                control = created
            }
            if control.superview !== self { addSubview(control) }
            control.apply(item: item, style: style, isShown: isShown, traits: traitCollection)
            control.reservesClose = content.closes && isShown && !item.isChat
            control.onCloseAction = { [weak self] in self?.onClose?(item.key) }
            if !item.isChat {
                control.menuProvider = { [weak self] in self?.contextMenu(for: item) }
            }
            let isShownChat = item.isChat && isShown
            if isShownChat {
                control.showsMenuAsPrimaryAction = true
                if control.menu !== chatMenu { control.menu = chatMenu }
            } else {
                control.showsMenuAsPrimaryAction = false
                control.menu = nil
            }
            control.setTapTarget(!isShownChat, target: self, action: #selector(tabTapped(_:)))
        }

        if content.closes,
           let shown = items.first(where: { $0.key == content.shown }),
           !shown.isChat {
            let button: UIButton
            if let closeButton {
                button = closeButton
            } else {
                let created = UIButton(type: .custom)
                created.setImage(
                    UIImage.icon(.statusFailed, UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)),
                    for: .normal
                )
                created.accessibilityIdentifier = "chat.tabs.close"
                created.accessibilityLabel = String(localized: "Close")
                created.largeContentTitle = String(localized: "Close")
                created.showsLargeContentViewer = true
                created.addInteraction(UILargeContentViewerInteraction())
                created.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
                closeButton = created
                button = created
            }
            button.tintColor = style.dim
            if button.superview !== self { addSubview(button) }
        } else {
            closeButton?.removeFromSuperview()
            closeButton = nil
        }

        moreButton.setTitleColor(style.text, for: .normal)
        moreButton.tintColor = style.dim
        moreDot.backgroundColor = style.new
    }

    private func applyStyle() {
        guard let content, let style else { return }
        for item in visibleItems(content) {
            controls[item.key]?.apply(item: item, style: style, isShown: item.key == content.shown, traits: traitCollection)
        }
        closeButton?.tintColor = style.dim
        moreButton.setTitleColor(style.text, for: .normal)
        moreButton.tintColor = style.dim
        moreDot.backgroundColor = style.new
        setNeedsLayout()
    }

    private func applyFonts() {
        moreButton.titleLabel?.font = ChatTabsBarTabControl.nameFont(isPreview: false, traits: traitCollection)
        if let content {
            for item in visibleItems(content) {
                controls[item.key]?.applyFont(isPreview: item.isPreview, traits: traitCollection)
            }
        }
        setNeedsLayout()
    }

    private func updateChatMenus() {
        guard let content else { return }
        for control in controls.values where control.isChat && control.key == content.shown {
            control.menu = chatMenu
        }
    }

    // MARK: Menus

    func contextMenu(for item: Item) -> UIMenu? {
        guard !item.isChat else { return nil }
        var actions: [UIMenuElement] = []
        if item.isPreview {
            actions.append(UIAction(title: String(localized: "Keep Open")) { [weak self] _ in
                self?.onKeep?(item.key)
            })
        }
        actions.append(UIAction(title: String(localized: "Close")) { [weak self] _ in
            self?.onClose?(item.key)
        })
        actions.append(UIAction(title: String(localized: "Close Others")) { [weak self] _ in
            self?.onCloseOthers?(item.key)
        })
        return UIMenu(children: actions)
    }

    func overflowMenuElements() -> [UIMenuElement] {
        guard let content else { return [] }
        let items = visibleItems(content)
        var elements: [UIMenuElement] = []
        for item in items {
            let action = UIAction(
                title: item.title,
                image: item.image,
                state: item.key == content.shown ? .on : .off
            ) { [weak self] _ in
                self?.onShow?(item.key)
            }
            elements.append(action)
        }
        if let shown = items.first(where: { $0.key == content.shown }), !shown.isChat {
            let close = UIAction(title: String(localized: "Close")) { [weak self] _ in
                self?.onClose?(shown.key)
            }
            let closeOthers = UIAction(title: String(localized: "Close Others")) { [weak self] _ in
                self?.onCloseOthers?(shown.key)
            }
            let closeAll = UIAction(title: String(localized: "Close All")) { [weak self] _ in
                self?.onCloseAll?()
            }
            elements.append(UIMenu(options: .displayInline, children: [close, closeOthers, closeAll]))
        }
        return elements
    }
}

@MainActor
private final class ChatTabsBarTabControl: UIButton {
    let key: String
    let isChat: Bool
    var isShown = false
    var isNamed = false
    var reservesClose = false
    var hasTapTarget = false
    var onCloseAction: (() -> Void)?
    var menuProvider: (() -> UIMenu?)?

    private let platterView = UIView()
    private let pictureView = UIImageView()
    private let nameLabel = UILabel()
    private let dotView = UIView()

    init(key: String, isChat: Bool) {
        self.key = key
        self.isChat = isChat
        super.init(frame: .zero)
        isAccessibilityElement = true
        setTitle(nil, for: .normal)
        setImage(nil, for: .normal)

        platterView.isUserInteractionEnabled = false
        platterView.layer.cornerRadius = 10
        pictureView.contentMode = .scaleAspectFit
        pictureView.isUserInteractionEnabled = false
        pictureView.isAccessibilityElement = false
        nameLabel.numberOfLines = 1
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.isUserInteractionEnabled = false
        nameLabel.isAccessibilityElement = false
        dotView.isUserInteractionEnabled = false
        dotView.layer.cornerRadius = 4.5
        dotView.isHidden = true
        for view in [platterView, pictureView, nameLabel, dotView] {
            view.isAccessibilityElement = false
            addSubview(view)
        }
        showsLargeContentViewer = true
        addInteraction(UILargeContentViewerInteraction())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    static func nameFont(isPreview: Bool, traits: UITraitCollection) -> UIFont {
        let semibold = UIFont.barScaled(.subheadline, .semibold, traits: traits)
        guard isPreview else { return semibold }
        let descriptor = semibold.fontDescriptor.withSymbolicTraits(
            semibold.fontDescriptor.symbolicTraits.union(.traitItalic)
        ) ?? semibold.fontDescriptor
        return UIFont(descriptor: descriptor, size: semibold.pointSize)
    }

    func applyFont(isPreview: Bool, traits: UITraitCollection) {
        nameLabel.font = Self.nameFont(isPreview: isPreview, traits: traits)
        setNeedsLayout()
    }

    func setTapTarget(_ needed: Bool, target: Any, action: Selector) {
        guard needed != hasTapTarget else { return }
        if needed {
            addTarget(target, action: action, for: .touchUpInside)
        } else {
            removeTarget(target, action: action, for: .touchUpInside)
        }
        hasTapTarget = needed
    }

    func apply(
        item: ChatTabsBarView.Item,
        style: ChatTabsBarView.Style,
        isShown: Bool,
        traits: UITraitCollection
    ) {
        self.isShown = isShown
        platterView.backgroundColor = style.platter
        platterView.isHidden = !isShown
        pictureView.image = item.image
        pictureView.tintColor = isShown ? style.text : style.dim
        nameLabel.text = item.title
        nameLabel.font = Self.nameFont(isPreview: item.isPreview, traits: traits)
        nameLabel.textColor = isShown ? style.text : style.dim
        dotView.isHidden = !(item.isWorking || item.isNew)
        dotView.backgroundColor = item.isNew ? style.new : style.working
        largeContentTitle = item.title

        accessibilityLabel = item.title
        accessibilityIdentifier = item.isChat ? "chat.title" : "chat.tabs.tab.\(item.key)"
        var accessibilityTraitsToSet: UIAccessibilityTraits = .button
        if isShown { accessibilityTraitsToSet.insert(.selected) }
        accessibilityTraits = accessibilityTraitsToSet
        accessibilityValue = item.isNew ? String(localized: "New")
            : (item.isWorking ? String(localized: "Working") : nil)
        if item.isChat {
            accessibilityCustomActions = nil
        } else {
            accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: String(localized: "Close")) { [weak self] _ in
                    self?.onCloseAction?()
                    return true
                },
            ]
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        platterView.frame = CGRect(x: 2, y: 4, width: max(0, bounds.width - 4), height: 36)
        if isNamed {
            nameLabel.isHidden = false
            if isChat {
                pictureView.isHidden = false
                pictureView.frame = CGRect(x: 8, y: (bounds.height - 22) / 2, width: 22, height: 22)
                let nameX = pictureView.frame.maxX + 6
                let trailing: CGFloat = reservesClose ? 40 : 8
                nameLabel.frame = CGRect(
                    x: nameX,
                    y: 0,
                    width: max(0, bounds.width - nameX - trailing),
                    height: bounds.height
                )
            } else {
                pictureView.isHidden = true
                pictureView.frame = CGRect(x: 8, y: (bounds.height - 22) / 2, width: 22, height: 22)
                let trailing: CGFloat = reservesClose ? 38 : 12
                nameLabel.frame = CGRect(
                    x: 14,
                    y: 0,
                    width: max(0, bounds.width - 14 - trailing),
                    height: bounds.height
                )
            }
        } else {
            nameLabel.isHidden = true
            pictureView.isHidden = false
            pictureView.frame = CGRect(
                x: (bounds.width - 22) / 2,
                y: (bounds.height - 22) / 2,
                width: 22,
                height: 22
            )
            nameLabel.frame = .zero
        }
        if isNamed && !isChat {
            dotView.frame = CGRect(x: bounds.width - 13, y: 5, width: 9, height: 9)
        } else {
            dotView.frame = CGRect(
                x: pictureView.frame.maxX - 9,
                y: max(0, pictureView.frame.minY - 2),
                width: 9,
                height: 9
            )
        }
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let menu = menuProvider?() else {
            return super.contextMenuInteraction(interaction, configurationForMenuAtLocation: location)
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
    }
}
