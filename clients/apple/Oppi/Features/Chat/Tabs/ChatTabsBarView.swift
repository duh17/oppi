import UIKit

/// The bar that draws a chat's tabs: one pill of glass, the shown tab a lighter capsule in it, and at its end "+",
/// which opens more and says how many open ones have no room ("+2"). In the title the chat is its first tab, also when
/// nothing else is open. What `apply` is given is all it holds.
@MainActor
final class ChatTabsBarView: UIView {
    struct Item: Equatable {
        var key: String
        var title: String
        var image: UIImage? = nil
        var isChat = false
        var isPreview = false
        var isNew = false
        /// The pi-tui mirror's mark, after the chat's name.
        var mirror: TerminalMirrorIndicatorPresentation?
        /// What else VoiceOver says of it.
        var value: String?
    }

    struct Content: Equatable {
        var items: [Item]
        var shown: String
        var closes: Bool
        var showsChat = true
        /// Whether it ends in "+".
        var adds = true

        var withoutImages: Self {
            var copy = self
            for index in copy.items.indices {
                copy.items[index].image = nil
                copy.items[index].value = nil
            }
            return copy
        }
    }

    struct Style: Equatable {
        var text: UIColor
        var dim: UIColor
        var platter: UIColor
        /// A held tab's capsule, which floats over the page: `platter` with nothing showing through.
        var lifted: UIColor
        var new: UIColor
    }

    /// One spring moves everything. Names never cross: the old one goes at once, the new one comes when its place
    /// is there.
    enum Motion {
        static let spring: TimeInterval = 0.55
        static let bounce: CGFloat = 0.2
        static let nameGoes: TimeInterval = 0.09
        static let nameWaits: TimeInterval = 0.2
        static let nameComes: TimeInterval = 0.2
        /// Something new came: its symbol springs in, stays, and "+" is back.
        static let arrives: TimeInterval = 0.45
        static let arrivalBounce: CGFloat = 0.45
        static let arrivalStays: TimeInterval = 1.5
        /// All there is with Reduce Motion.
        static let crossFade: TimeInterval = 0.2
    }

    var onShow: ((String) -> Void)?
    var onClose: ((String) -> Void)?
    var onCloseOthers: ((String) -> Void)?
    var onCloseAll: (() -> Void)?
    var onKeep: ((String) -> Void)?

    /// What "+" opens.
    var addMenu: UIMenu? {
        get { addButton.menu }
        set { addButton.menu = newValue }
    }

    /// How much new waits behind "+".
    var newCount = 0 {
        didSet { if newCount != oldValue { updateNewDot() } }
    }

    /// Something new just came: its symbol stands where "+" is for a moment, once.
    func showArrival(_ image: UIImage) {
        // Not under an open menu, and what comes meanwhile only changes the symbol.
        guard content?.adds == true, window != nil, !addButton.isHeld, !reducesMotion() else { return }
        arrivalView.image = image.applyingSymbolConfiguration(UIImage.SymbolConfiguration(textStyle: .body, scale: .medium)) ?? image
        arrivalView.tintColor = style?.new
        guard !isArriving else { return }
        isArriving = true
        colorAdd()
        arrivalView.transform = CGAffineTransform(scaleX: 0.3, y: 0.3)
        UIView.animate(springDuration: Motion.arrives, bounce: Motion.arrivalBounce, options: [.allowUserInteraction]) {
            self.arrivalView.alpha = 1
            self.arrivalView.transform = .identity
        }
        arrivalEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Motion.arrivalStays))
            guard let self, !Task.isCancelled else { return }
            isArriving = false
            UIView.transition(with: addButton, duration: Motion.crossFade, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                self.arrivalView.alpha = 0
                self.colorAdd()
            }
        }
    }

    private(set) var isArriving = false
    let arrivalView = UIImageView()
    private var arrivalEnd: Task<Void, Never>?

    isolated deinit { arrivalEnd?.cancel() }

    /// Colours "+", which is clear while something stands in its place: a button gives its image's alpha back itself.
    private func colorAdd() {
        let color = isArriving ? .clear : style?.text
        addButton.tintColor = color
        addButton.setTitleColor(color, for: .normal)
    }

    /// Where the bar stands: in the middle of the navigation bar, or at the leading edge above a column.
    enum Location { case title, column }

    /// Unit tests answer for the system.
    var reducesMotion: () -> Bool = { UIAccessibility.isReduceMotionEnabled }

    private static let height: CGFloat = 44
    /// The chat's picture with its ring.
    static let chatIconSide: CGFloat = 36
    private static let addGap: CGFloat = 8

    private var content: Content?
    private var style: Style?
    /// The tabs drawn, and those still leaving.
    private var controls: [String: ChatTabsBarTabControl] = [:]
    private let glass = UIVisualEffectView(effect: nil)
    private let pill = UIVisualEffectView(effect: nil)
    private let platter = UIView()
    /// × for accessibility, which sees nothing inside a tab that is an element itself. A tap on it lands on the ×.
    private let closeElement = UIView()
    let addButton = UIButton(type: .custom)
    let addDot = UIView()
    private var hiddenHasNew = false
    private var withoutRoom = 0

    private let location: Location
    /// Draws the chat's picture in its tab.
    private let chatIcon: UIView?

    /// A change not on screen yet, and whether it moves there. The bar around lays out in the same spring, so the
    /// change waits for the end of the pass that made it.
    private var pendingMove: Bool?
    private var hasPlaced = false
    private var isMoving = false
    private var isSettling = false
    /// Springs still running.
    private var flights = 0

    init(at location: Location = .title, chatIcon: UIView? = nil) {
        self.location = location
        self.chatIcon = chatIcon
        super.init(frame: .zero)
        accessibilityIdentifier = "chat.tabs"
        translatesAutoresizingMaskIntoConstraints = false

        let height = heightAnchor.constraint(equalToConstant: Self.height)
        height.isActive = true
        let width = widthAnchor.constraint(equalToConstant: 2000)
        width.priority = UILayoutPriority(240)
        width.isActive = true

        let container = UIGlassContainerEffect()
        container.spacing = 7
        glass.effect = container
        addSubview(glass)
        pill.cornerConfiguration = .corners(radius: .fixed(Self.height / 2))
        pill.clipsToBounds = true
        glass.contentView.addSubview(pill)
        platter.isUserInteractionEnabled = false
        platter.layer.cornerRadius = 18
        platter.alpha = 0
        closeElement.isUserInteractionEnabled = false
        closeElement.isAccessibilityElement = true
        closeElement.accessibilityIdentifier = "chat.tabs.close"
        closeElement.accessibilityLabel = String(localized: "Close")
        closeElement.accessibilityTraits = .button
        pill.contentView.addSubview(platter)

        addButton.accessibilityIdentifier = location == .title ? "chat.toolbar.add" : "chat.tabs.add"
        addButton.accessibilityLabel = String(localized: "Add a view")
        addButton.toolTip = String(localized: "Add a view")
        addButton.showsMenuAsPrimaryAction = true
        addButton.isPointerInteractionEnabled = true
        addButton.titleLabel?.font = ChatTabsBarTabControl.nameFont(isPreview: false, traits: traitCollection)
        addButton.showsLargeContentViewer = true
        addButton.addInteraction(UILargeContentViewerInteraction())
        addButton.alpha = 0
        addDot.isUserInteractionEnabled = false
        addDot.isHidden = true
        addDot.layer.cornerRadius = ChatTabsBarTabControl.dotSide / 2
        addButton.addSubview(addDot)
        arrivalView.contentMode = .center
        arrivalView.isUserInteractionEnabled = false
        arrivalView.alpha = 0
        addButton.addSubview(arrivalView)
        pill.contentView.addSubview(addButton)
        writeAdd()

        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipe(_:)))
            swipe.direction = direction
            addGestureRecognizer(swipe)
        }

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: Self, _) in
            view.applyFonts()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Changes

    func apply(_ content: Content, style: Style, animated: Bool) {
        if content == self.content {
            if style == self.style { return }
            self.style = style
            applyStyle()
            return
        }
        // A picture that arrives late changes no place.
        if let old = self.content, old.withoutImages == content.withoutImages {
            self.content = content
            self.style = style
            applyStyle()
            return
        }
        // Nothing drawn yet has nowhere to move from.
        let hadTabs = self.content.map { !visibleItems($0).isEmpty } ?? false
        // The last tab of a column leaves with the column.
        let hasTabs = !visibleItems(content).isEmpty
        // A tab that closes while it is held never puts its capsule down.
        if content.shown != self.content?.shown { platter.isHidden = false }
        self.content = content
        self.style = style
        guard hasTabs else { return }
        if !hadTabs { removeControls { _ in true } }
        reconcileControls()
        setNeedsPlacing(moving: animated && hadTabs)
    }

    private func setNeedsPlacing(moving: Bool) {
        pendingMove = moving || pendingMove == true
        setNeedsLayout()
    }

    /// Puts a pending change on screen now, and with it what changed in the bar around: called at the end of the pass
    /// that made them, for later the bar lays itself out without animation.
    func settleWithBar() {
        guard hasPlaced, window != nil, pendingMove != nil else { return }
        let bar = navigationBar
        settle { [self] in
            isSettling = true
            setNeedsLayout()
            bar?.layoutIfNeeded()
            layoutIfNeeded()
            isSettling = false
            place()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, !isSettling else { return }
        if !isMoving, pendingMove == true, hasPlaced, window != nil, !UIView.areAnimationsEnabled {
            // A navigation bar lays its views out without animation: move right after it.
            DispatchQueue.main.async { [weak self] in
                guard let self, pendingMove != nil else { return }
                settle(place)
            }
        } else if !isMoving, pendingMove != nil {
            settle(place)
        } else if !isMoving, flights > 0, glass.frame != bounds, UIView.inheritedAnimationDuration == 0 {
            // The room changed under a running spring: go on from where things are.
            pendingMove = true
            settle(place)
        } else {
            place()
        }
    }

    private var navigationBar: UINavigationBar? {
        var view = superview
        while let next = view {
            if let bar = next as? UINavigationBar { return bar }
            view = next.superview
        }
        return nil
    }

    /// Puts the pending change on screen. `changes` ends in `place()`.
    private func settle(_ changes: @escaping () -> Void) {
        let moves = pendingMove == true && hasPlaced && window != nil
        pendingMove = nil
        guard moves else {
            UIView.performWithoutAnimation(changes)
            finish()
            return
        }
        if reducesMotion() {
            // A layer's own fade starts from what is on screen; `UIView.transition` can start from an older picture.
            let fade = CATransition()
            fade.duration = Motion.crossFade
            layer.add(fade, forKey: kCATransition)
            UIView.performWithoutAnimation(changes)
            finish()
            return
        }
        flights += 1
        UIView.animate(
            springDuration: Motion.spring,
            bounce: Motion.bounce,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            self.isMoving = true
            changes()
            self.isMoving = false
        } completion: { [weak self] _ in
            guard let self else { return }
            flights -= 1
            if flights == 0 { finish() }
        }
    }

    /// Takes away what has left.
    private func finish() {
        guard let content else { return }
        let live = Set(visibleItems(content).map(\.key))
        removeControls { !live.contains($0.key) }
        // What has no room is not there.
        for control in controls.values where control.alpha == 0 { control.removeFromSuperview() }
    }

    private func removeControls(where matches: (ChatTabsBarTabControl) -> Bool) {
        for (key, control) in controls where matches(control) {
            control.removeFromSuperview()
            controls.removeValue(forKey: key)
        }
    }

    // MARK: Places

    /// Puts every piece where the tabs and the room say. Run inside a spring, it is the morph.
    private func place() {
        glass.frame = bounds
        guard let content, style != nil else { return }
        hasPlaced = true
        let items = visibleItems(content)
        guard !items.isEmpty else { return }
        let add = content.adds ? ChatTabStripFit.side : 0
        let fit = ChatTabStripFit.fit(
            items.map { item in
                ChatTabStripFit.Tab(
                    isChat: item.isChat,
                    isShown: item.key == content.shown,
                    isNew: item.isNew,
                    nameWidth: nameWidth(for: item)
                )
            },
            room: bounds.width - add,
            closes: content.closes
        )
        let tabs = fit.widths.reduce(0) { $0 + ($1 ?? 0) }
        // Where the names leave room, "+" stands off from the × before it.
        let gap = content.adds ? min(Self.addGap, bounds.width - add - tabs) : 0
        let width = tabs + gap + add
        let oldEnd = pill.bounds.width - (addButton.alpha == 0 ? 0 : ChatTabStripFit.side)
        pill.frame = CGRect(x: pillStart(width: width), y: 0, width: width, height: Self.height)
        if pill.effect == nil { pill.effect = UIGlassEffect(style: .regular) }

        var x: CGFloat = 0
        var elements: [Any] = []
        var shownFrame: CGRect?
        for (index, item) in items.enumerated() {
            guard let control = controls[item.key] else { continue }
            guard let width = fit.widths[index] else {
                control.frame = CGRect(x: x, y: 0, width: 0, height: Self.height)
                leave(control)
                continue
            }
            let isShown = item.key == content.shown
            let closes = fit.closes && isShown
            show(control, from: oldEnd)
            control.frame = CGRect(x: x, y: 0, width: width, height: Self.height)
            control.alpha = 1
            control.arrange(fit.named.contains(index) ? .named : .picture, closes: closes) { self.fade($0, to: $1) }
            if isShown { shownFrame = control.frame }
            elements.append(control)
            if closes {
                let frame = control.frame
                closeElement.frame = CGRect(x: frame.maxX - 44, y: 0, width: 44, height: Self.height)
                elements.append(closeElement)
            }
            x += width
        }
        for control in controls.values where !items.contains(where: { $0.key == control.key }) { leave(control) }

        if let shownFrame {
            platter.frame = CGRect(x: shownFrame.minX + 4, y: 4, width: max(0, shownFrame.width - 8), height: 36)
        }
        platter.alpha = shownFrame == nil ? 0 : 1
        withoutRoom = fit.hidden
        hiddenHasNew = fit.hiddenHasNew
        UIView.performWithoutAnimation(writeAdd)
        addButton.frame = CGRect(x: x + gap, y: 0, width: ChatTabStripFit.side, height: Self.height)
        addButton.alpha = content.adds ? 1 : 0
        if content.adds { elements.append(addButton) }
        if fit.closes { pill.contentView.addSubview(closeElement) } else { closeElement.removeFromSuperview() }
        pill.contentView.accessibilityElements = elements
    }

    /// The pill's leading edge: in the title as close to the bar's middle as its room allows.
    private func pillStart(width: CGFloat) -> CGFloat {
        guard location == .title else { return 0 }
        let middle = navigationBar.map { convert(CGPoint(x: $0.bounds.midX, y: 0), from: $0).x } ?? bounds.midX
        return min(max(0, middle - width / 2), max(0, bounds.width - width))
    }

    /// Puts a tab that was away where it comes from: out of the tabs' end, beside "+".
    private func show(_ control: ChatTabsBarTabControl, from end: CGFloat) {
        guard control.superview == nil else { return }
        UIView.performWithoutAnimation {
            pill.contentView.addSubview(control)
            control.alpha = 0
            control.frame = CGRect(x: end, y: 0, width: 4, height: Self.height)
            control.arrange(.picture, closes: false) { $0.alpha = $1 }
        }
    }

    private func leave(_ control: ChatTabsBarTabControl) {
        guard control.superview != nil else { return }
        control.frame.size.width = 0
        control.alpha = 0
        control.arrange(.picture, closes: false) { self.fade($0, to: $1) }
    }

    /// "+", or "+2" while two open tabs have no room.
    private func writeAdd() {
        addButton.setTitle(withoutRoom > 0 ? "+\(withoutRoom)" : nil, for: .normal)
        addButton.setImage(
            withoutRoom > 0 ? nil : .icon(.actionAdd, UIImage.SymbolConfiguration(textStyle: .subheadline)), for: .normal
        )
        addButton.largeContentTitle = withoutRoom > 0 ? "+\(withoutRoom)" : addButton.accessibilityLabel
        let side = ChatTabsBarTabControl.dotSide
        // At the button's edge, inside the pill's round end.
        addDot.frame = CGRect(x: 29.5, y: 5.5, width: side, height: side)
        arrivalView.bounds.size = CGSize(width: ChatTabStripFit.side, height: Self.height)
        arrivalView.center = CGPoint(x: ChatTabStripFit.side / 2, y: Self.height / 2)
        addButton.bringSubviewToFront(addDot)
        updateNewDot()
        addButton.layoutIfNeeded()
    }

    private func updateNewDot() {
        let shows = newCount > 0 || hiddenHasNew
        addDot.isHidden = !shows
        let open = withoutRoom == 0 ? nil : withoutRoom == 1
            ? String(localized: "1 more open view") : String(localized: "\(withoutRoom) more open views")
        let new = newCount > 0 ? String(localized: "\(newCount) new") : hiddenHasNew ? String(localized: "New") : nil
        let says = [open, new].compactMap(\.self)
        addButton.accessibilityValue = says.isEmpty ? nil : says.joined(separator: ", ")
    }

    /// Lets a name, a picture or × come or go. The alpha it ends with is set at once, so a change on the way starts
    /// from what is on screen and only the last one counts. What comes is gone first, also when caught on its way out:
    /// it would stand over the one that goes for it.
    private func fade(_ view: UIView, to alpha: CGFloat, after wait: TimeInterval = Motion.nameWaits) {
        guard view.alpha != alpha else { return }
        let time = view.layer.convertTime(CACurrentMediaTime(), from: nil)
        let shown = Self.shownAlpha(of: view, at: time)
        UIView.performWithoutAnimation { view.alpha = alpha }
        view.layer.removeAnimation(forKey: Self.fadeKey)
        guard isMoving else { return }
        let comes = alpha > 0
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.beginTime = time
        fade.duration = comes ? wait + Motion.nameComes : Motion.nameGoes
        fade.values = comes ? [shown, 0, 0, alpha] : [shown, 0]
        fade.keyTimes = comes
            ? [0, NSNumber(value: Motion.nameGoes / fade.duration), NSNumber(value: wait / fade.duration), 1]
            : [0, 1]
        fade.fillMode = .backwards
        view.layer.add(fade, forKey: Self.fadeKey)
    }

    /// From the fade itself: the presentation layer knows nothing of one added in the same frame.
    private static func shownAlpha(of view: UIView, at time: CFTimeInterval) -> CGFloat {
        guard let fade = view.layer.animation(forKey: fadeKey) as? CAKeyframeAnimation,
              let values = fade.values as? [CGFloat], let times = fade.keyTimes?.map(\.doubleValue) else { return view.alpha }
        let done = max(0, (time - fade.beginTime) / fade.duration)
        guard let next = times.firstIndex(where: { $0 > done }), next > 0 else { return view.alpha }
        let part = (done - times[next - 1]) / (times[next] - times[next - 1])
        return values[next - 1] + (values[next] - values[next - 1]) * part
    }

    static let fadeKey = "chat.tabs.fade"

    // MARK: Actions

    @objc private func tabTapped(_ sender: UIButton) {
        guard let control = sender as? ChatTabsBarTabControl else { return }
        onShow?(control.key)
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
        let mark = item.mirror == nil ? 0 : ChatTabsBarTabControl.markWidth
        return ceil((item.title as NSString).size(withAttributes: [.font: font]).width) + mark
    }

    private func reconcileControls() {
        guard let content, let style else { return }
        for item in visibleItems(content) {
            let isShown = item.key == content.shown
            let control: ChatTabsBarTabControl
            if let existing = controls[item.key], existing.isChat == item.isChat {
                control = existing
            } else {
                controls[item.key]?.removeFromSuperview()
                control = ChatTabsBarTabControl(key: item.key, isChat: item.isChat, picture: item.isChat ? chatIcon : nil)
                if !item.isChat {
                    control.addInteraction(UIContextMenuInteraction(delegate: control))
                }
                controls[item.key] = control
            }
            control.apply(item: item, style: style, isShown: isShown, traits: traitCollection)
            control.onClose = { [weak self] in self?.onClose?(item.key) }
            control.liftedColor = style.lifted
            control.onLift = { [weak self] lifts in
                guard let self, !lifts || self.content?.shown == item.key else { return }
                platter.isHidden = lifts
            }
            if !item.isChat {
                control.menuProvider = { [weak self] in self?.contextMenu(for: item) }
            }
            control.setTapTarget(self, action: #selector(tabTapped(_:)))
        }
        styleBar(style)
    }

    private func applyStyle() {
        guard let content, let style else { return }
        for item in visibleItems(content) {
            controls[item.key]?.apply(item: item, style: style, isShown: item.key == content.shown, traits: traitCollection)
            controls[item.key]?.liftedColor = style.lifted
        }
        styleBar(style)
    }

    private func styleBar(_ style: Style) {
        platter.backgroundColor = style.platter
        colorAdd()
        addDot.backgroundColor = style.new
    }

    private func applyFonts() {
        addButton.titleLabel?.font = ChatTabsBarTabControl.nameFont(isPreview: false, traits: traitCollection)
        if let content {
            for item in visibleItems(content) {
                controls[item.key]?.applyFont(isPreview: item.isPreview, traits: traitCollection)
            }
        }
        setNeedsLayout()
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
        if content.map({ $0.items.count { !$0.isChat } > 1 }) == true {
            actions.append(UIAction(title: String(localized: "Close All")) { [weak self] _ in
                self?.onCloseAll?()
            })
        }
        return UIMenu(children: actions)
    }
}

/// One tab: its picture, its name while it has the room, its dot, and × on the shown one.
@MainActor
private final class ChatTabsBarTabControl: UIButton {
    enum Look {
        case named
        case picture
    }

    static let dotSide: CGFloat = 9
    private static let height: CGFloat = 44
    private static let iconSide: CGFloat = 30
    /// The mirror's mark and the gap before it.
    static let markWidth = TerminalMirrorIndicatorUIView.size.width + 4

    let key: String
    let isChat: Bool
    var onClose: (() -> Void)?
    var menuProvider: (() -> UIMenu?)?
    /// The tab is held and floats, or is back.
    var onLift: ((Bool) -> Void)?
    var liftedColor: UIColor?
    let closeButton = UIButton(type: .custom)

    private var hasTapTarget = false
    private let pictureView: UIView
    private let mirrorView = TerminalMirrorIndicatorUIView()
    /// What fades, not the label in it: a label with an alpha of 0 is not drawn, so a name would vanish at once.
    private let nameView = UIView()
    private let nameLabel = UILabel()
    private let dotView = UIView()

    init(key: String, isChat: Bool, picture: UIView?) {
        self.key = key
        self.isChat = isChat
        pictureView = picture ?? UIImageView()
        super.init(frame: .zero)
        clipsToBounds = true
        isAccessibilityElement = true

        pictureView.contentMode = isChat ? .scaleAspectFit : .center
        // A name keeps its leading edge while its room changes.
        nameView.layer.anchorPoint = CGPoint(x: 0, y: 0.5)
        nameLabel.numberOfLines = 1
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        nameView.alpha = 0
        nameView.addSubview(nameLabel)
        dotView.layer.cornerRadius = Self.dotSide / 2
        dotView.alpha = 0
        mirrorView.translatesAutoresizingMaskIntoConstraints = true
        mirrorView.isHidden = true
        for view in [pictureView, nameView, mirrorView, dotView] {
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            addSubview(view)
        }

        closeButton.setImage(
            UIImage.icon(.actionClose, UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)),
            for: .normal
        )
        closeButton.alpha = 0
        closeButton.accessibilityIdentifier = "chat.tabs.close"
        closeButton.largeContentTitle = String(localized: "Close")
        closeButton.showsLargeContentViewer = true
        closeButton.addInteraction(UILargeContentViewerInteraction())
        closeButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)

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
    }

    func setTapTarget(_ target: Any, action: Selector) {
        guard !hasTapTarget else { return }
        addTarget(target, action: action, for: .touchUpInside)
        hasTapTarget = true
    }

    func apply(
        item: ChatTabsBarView.Item,
        style: ChatTabsBarView.Style,
        isShown: Bool,
        traits: UITraitCollection
    ) {
        (pictureView as? UIImageView)?.image = item.image.map { image in
            image.isSymbolImage ? image.applyingSymbolConfiguration(UIImage.SymbolConfiguration(
                pointSize: Self.nameFont(isPreview: false, traits: traits).pointSize + 1, weight: .medium
            )) ?? image : image
        }
        hasMark = item.mirror != nil
        if let mirror = item.mirror { mirrorView.apply(mirror) }
        pictureView.tintColor = isShown ? style.text : style.dim
        nameLabel.text = item.title
        nameLabel.textColor = style.text
        applyFont(isPreview: item.isPreview, traits: traits)
        closeButton.tintColor = style.dim
        hasDot = item.isNew
        dotView.backgroundColor = style.new
        largeContentTitle = item.title

        accessibilityLabel = item.title
        accessibilityIdentifier = item.isChat ? "chat.title" : "chat.tabs.tab.\(item.key)"
        accessibilityTraits = isShown ? [.button, .selected] : .button
        let says = [item.isNew ? String(localized: "New") : nil, item.mirror?.accessibilityLabel, item.value].compactMap(\.self)
        accessibilityValue = says.isEmpty ? nil : says.joined(separator: ", ")
        accessibilityCustomActions = item.isChat ? nil : [
            UIAccessibilityCustomAction(name: String(localized: "Close")) { [weak self] _ in
                self?.onClose?()
                return true
            },
        ]
    }

    private var hasDot = false
    private var hasMark = false

    /// Places the parts for the frame the tab has now.
    func arrange(_ look: Look, closes: Bool, fade: (UIView, CGFloat) -> Void) {
        let width = bounds.width
        let named = look != .picture
        let showsPicture = isChat || !named || width > 190
        let side: CGFloat = isChat ? ChatTabsBarView.chatIconSide : Self.iconSide
        let pictureX: CGFloat = named ? 5 : (width - side) / 2
        pictureView.frame = CGRect(x: pictureX, y: (Self.height - side) / 2, width: side, height: side)
        fade(pictureView, showsPicture ? 1 : 0)

        mirrorView.isHidden = !hasMark || !named
        if named {
            let x: CGFloat = showsPicture ? pictureX + side + 5 : 14
            let mark = hasMark ? Self.markWidth : 0
            let trailing: CGFloat = (closes ? 14 + ChatTabStripFit.closeWidth : 12) + mark
            let size = TerminalMirrorIndicatorUIView.size
            mirrorView.frame = CGRect(origin: CGPoint(x: width - 12 - size.width, y: (Self.height - size.height) / 2), size: size)
            let room = CGSize(width: max(0, width - x - trailing), height: Self.height)
            let isComing = nameView.alpha == 0
            UIView.performWithoutAnimation {
                nameView.bounds.size = room
                if isComing { nameView.center = CGPoint(x: x, y: Self.height / 2) }
            }
            nameView.center = CGPoint(x: x, y: Self.height / 2)
        }
        fade(nameView, named ? 1 : 0)

        if closes, closeButton.superview == nil { addSubview(closeButton) }
        let closeFrame = CGRect(x: width - 44, y: 0, width: 44, height: Self.height)
        if closes, closeButton.alpha == 0 { UIView.performWithoutAnimation { closeButton.frame = closeFrame } }
        closeButton.frame = closeFrame
        fade(closeButton, closes ? 1 : 0)

        dotView.frame = CGRect(
            x: look == .picture ? width / 2 + 6 : width - 15, y: 8, width: Self.dotSide, height: Self.dotSide
        )
        dotView.alpha = hasDot ? 1 : 0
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

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configuration: UIContextMenuConfiguration,
        highlightPreviewForItemWithIdentifier identifier: any NSCopying
    ) -> UITargetedPreview? {
        onLift?(true)
        return liftedCapsule
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configuration: UIContextMenuConfiguration,
        dismissalPreviewForItemWithIdentifier identifier: any NSCopying
    ) -> UITargetedPreview? {
        window == nil ? nil : liftedCapsule
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        willEndFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        guard let animator else { onLift?(false); return }
        animator.addCompletion { [weak self] in self?.onLift?(false) }
    }

    private var liftedCapsule: UITargetedPreview {
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = liftedColor
        let capsule = bounds.insetBy(dx: 4, dy: 4)
        parameters.visiblePath = UIBezierPath(roundedRect: capsule, cornerRadius: capsule.height / 2)
        return UITargetedPreview(view: self, parameters: parameters)
    }
}
