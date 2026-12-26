import UIKit

/// A page where it stands in a chat or a document: the page itself, running, over a line with its name and Full Screen.
///
/// `LivePageCenter` says when it runs; at any other time it shows the page's last picture, or before there is one a plain
/// card, at the same size. So the row's height changes in one case alone: the page, in sight, asks for another. That waits
/// until no finger moves the document, and is remembered for the next time.
///
/// The document keeps its scrolling (`LivePageHost.Place.document`). Without a subject, as in an export or where the
/// document has no way to read the page, only its line stands.
@MainActor
class LivePageView: UIView, LivePageSpot {
    private enum Phase: Equatable {
        /// The message is still being written.
        case writing
        case resting
        case running
        case failed(String)
        /// The person has to say yes first.
        case asking(title: String, message: String)
    }

    private let card = UIView()
    private let box = UIView()
    private let still = UIImageView()
    private let status = UILabel()
    private let details = UILabel()
    /// Try Again, or a question's yes.
    private let retryButton = UIButton(type: .system)
    private let notNowButton = UIButton(type: .system)
    private let playArea = UIButton(type: .custom)
    private let nameButton = UIButton(type: .system)
    private let fullScreenButton = UIButton(type: .system)
    private var boxHeight: NSLayoutConstraint?
    private var sizedWidth: NSLayoutConstraint?
    private var fullWidth: NSLayoutConstraint?

    private var subject: (any LivePageSubject)?
    /// What its line says while it has no subject.
    private var name = ""
    private var openName: ((UIView) -> Void)?
    private var allow: (() -> Void)?
    /// The question that waits for an answer, also behind Review.
    private var asked: LivePageQuestion?
    private var standing: Task<Void, Never>?
    /// The page ran in this very place.
    private var hasRun = false
    /// A view said in the protocol's way how tall it is: what is measured counts no more.
    private var saysItsHeight = false
    private var themeID: ThemeID?
    private var displayWidth: CGFloat = 320
    private var height = LivePageHeight()
    private var phase: Phase = .resting
    private weak var host: LivePageHost?
    private var scrollObservations: [NSKeyValueObservation] = []
    private var lastSight: LivePageSight?
    /// A height waits here for the document to come to rest.
    private var waiting: Task<Void, Never>?
    private var stillTakenAt: ContinuousClock.Instant?
    /// The page's text field with the cursor, in the box.
    private var field: CGRect?
    /// The keyboard's top in the window.
    private var keyboardTop: CGFloat?
    private var pages: LivePageCenter { Self.pages }

    /// Another one in tests.
    static var pages = LivePageCenter.shared

    /// Pictures of pages that don't run, by page, width and look. In memory only.
    private static let stills: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        setUp()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit { pages.left(self) }

    // MARK: Content

    /// `subject` nil: the line alone, with `name`. `isWriting`: the message isn't complete.
    func apply(
        _ subject: (any LivePageSubject)?, name: String, open: ((UIView) -> Void)?, isWriting: Bool, themeID: ThemeID, preferredDisplayWidth: CGFloat?
    ) {
        let width = preferredDisplayWidth.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? (bounds.width > 0 ? bounds.width : 320)
        let isNew = subject?.page != self.subject?.page || subject?.size != self.subject?.size
        let isReady = !isWriting && (isNew || phase == .writing)
        if isNew, self.subject != nil { rest() }
        if isNew { (asked, allow, hasRun, isLasting) = (nil, nil, false, false) }
        self.subject = subject
        self.name = name
        openName = open
        displayWidth = width
        if isNew || isWriting || phase == .writing { phase = isWriting ? .writing : .resting }
        if isReady, let page = subject?.page, LivePageLayout.stopsByItself(page) { phase = .failed(Self.words(for: LivePageError.stuck)) }
        if isNew { height = LivePageHeight(knownHeight) }
        if themeID != self.themeID {
            self.themeID = themeID
            applyColors()
        }
        applySize()
        applyPhase()
        if isReady { pages.added(self) } else { pages.changed(self) }
    }

    private var knownHeight: CGFloat {
        subject.map { LivePageLayout.boxHeight(for: $0.page, size: $0.size, width: displayWidth) } ?? LivePageHeight.fallback
    }

    /// Room for why it doesn't run, and Try Again.
    private static let failedHeight: CGFloat = 110
    private static let buttonHeight: CGFloat = 44
    /// What it says now it says at the next visit too.
    private var isLasting = false

    private var isLineOnly: Bool { subject == nil }

    // MARK: LivePageSpot

    var page: LivePageID? { subject?.page }

    var sight: LivePageSight? {
        guard !isLineOnly, phase != .writing, let window, !AppLockService.shared.isLocked,
              AppScenePhase.shared.phase(of: window.windowScene) != .background else { return nil }
        switch phase {
        case .failed, .asking: return nil
        default: break
        }
        let visible = shownRect(in: window)
        guard visible.height > 1, visible.width > 1, box.bounds.height > 0 else { return nil }
        return LivePageSight(
            shown: min(1, visible.height / box.bounds.height), distance: abs(visible.midY - window.bounds.midY),
            isWide: AdaptiveWidth.windowIsWide(self)
        )
    }

    var isMoving: Bool {
        guard window != nil else { return false }
        return enclosingScrollViews.contains { $0.isTracking || $0.isDragging || $0.isDecelerating || $0.isScrollAnimating }
    }

    func makeHost() async throws -> LivePageHost {
        guard let subject else { throw LivePageError.notFound }
        return try await subject.makeHost()
    }

    func currentRevision() async -> Int? {
        await subject?.currentRevision()
    }

    func show(_ host: LivePageHost) {
        guard self.host !== host || host.webView.superview !== box else { return }
        self.host = host
        host.onEvent = { [weak self, weak host] event in
            guard let self, let host else { return }
            heard(event, from: host)
        }
        host.onFullScreen = { [weak self] isAsked in
            guard isAsked, let self else { return false }
            return openFullScreen()
        }
        saysItsHeight = false
        field = nil
        subject?.took(host)
        host.show(in: box, at: .document)
        surround(host)
        host.start()
        host.webView.alpha = host.isDrawn ? 1 : 0
        phase = .running
        isLasting = false
        hasRun = true
        (asked, allow) = (nil, nil)
        applyPhase()
    }

    func rest() {
        if let host, host.webView.superview === box { host.webView.removeFromSuperview() }
        host = nil
        field = nil
        if phase == .running { phase = .resting }
        applyPhase()
    }

    /// Tells a view with a bridge where it stands.
    private func surround(_ host: LivePageHost) {
        let palette = ThemeRuntimeState.currentPalette().ui
        host.surround {
            $0.isDark = traitCollection.userInterfaceStyle == .dark
            $0.isFullScreen = false
            $0.width = box.bounds.width > 1 ? box.bounds.width : displayWidth
            $0.height = LivePageHeight.most
            $0.colors = McpAppBridge.colors(palette)
        }
    }

    func failed(_ error: any Error) {
        rest()
        if let question = error as? LivePageQuestion {
            allow = question.allow
            asked = question
            // Where a page ran a moment ago a finger may still be tapping: the question comes at a tap of its own.
            if hasRun {
                phase = .failed(String(localized: "This view wants to reach something new."))
            } else {
                ask(question)
            }
            applySize()
            applyPhase()
            return
        }
        phase = .failed(Self.words(for: error))
        isLasting = error is LivePageRefusal || error as? LivePageError == .notFound || error as? LivePageError == .tooLarge
        applySize()
        applyPhase()
    }

    private static func words(for error: any Error) -> String {
        switch error {
        case let refusal as LivePageRefusal: refusal.words
        case LivePageError.notFound: String(localized: "The page isn\u{2019}t there.")
        case LivePageError.tooLarge: String(localized: "This page is too large to run here.")
        case LivePageError.unreadable: String(localized: "This page couldn\u{2019}t be shown.")
        case LivePageError.stuck: String(localized: "This page stopped answering.")
        default: String(localized: "The page couldn\u{2019}t be loaded.")
        }
    }

    private func heard(_ event: LivePageHost.Event, from host: LivePageHost) {
        switch event {
        case .drawn:
            UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.15) { host.webView.alpha = 1 }
            applyPhase()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                self?.takeStill()
            }
        case .asked(let content):
            guard subject?.size?.height == nil else { return }
            saysItsHeight = true
            if height.asks(content, at: box.bounds.height) != nil { takeHeight() }
        case .height(let content, let viewport):
            guard !saysItsHeight else { return }
            guard subject?.size?.height == nil, abs(viewport - box.bounds.height) < 1.5 else {
                applyCut()
                return
            }
            if height.asks(content, at: viewport) != nil { takeHeight() }
        case .field(let top, let bottom):
            field = CGRect(x: 0, y: top, width: box.bounds.width, height: max(1, bottom - top))
            showField()
        case .noField:
            field = nil
        case .ended:
            pages.ended(host)
        case .stuck:
            pages.stuck(host)
        }
    }

    // MARK: Size

    /// Takes the height the page asked for: with the document at rest, and where it is measured again.
    private func takeHeight() {
        guard waiting == nil else { return }
        waiting = Task { [weak self] in
            while let self, isMoving, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
            guard let self, !Task.isCancelled else { return }
            waiting = nil
            applyHeight()
        }
    }

    private func applyHeight() {
        guard let subject else { return }
        LivePageLayout.remember(height.box, for: subject.page, size: subject.size, width: displayWidth)
        applySize()
        applyCut()
    }

    private func applySize() {
        sizedWidth?.constant = LivePageLayout.width(for: subject?.size, in: displayWidth)
        sizedWidth?.isActive = subject?.size != nil
        fullWidth?.isActive = subject?.size == nil
        let next: CGFloat = switch phase {
        case _ where isLineOnly: 0
        case .failed(let why): max(Self.failedHeight, wordsHeight(why, nil))
        case .asking(let title, let message): wordsHeight(title, message)
        default: height.box
        }
        // It asks, or isn't there, at the next visit too: then the row has this height from the start.
        if let subject, isLasting { LivePageLayout.remember(next, for: subject.page, size: subject.size, width: displayWidth) }
        guard let boxHeight, abs(boxHeight.constant - next) > 0.5 else { return }
        holdReadingPosition()
        boxHeight.constant = next
        invalidateIntrinsicContentSize()
        if window != nil {
            ToolTimelineRowPresentationHelpers.rowChangedItself(around: self)
            ToolTimelineRowPresentationHelpers.forceInvalidateEnclosingCollectionViewLayout(startingAt: self, deferToNextRunLoop: true)
        }
    }

    /// Keeps this message's top where the reader sees it while its row is measured again, as a row
    /// that expands does: the timeline else takes the growth of its first row in sight for growth
    /// above it, and moves everything. A chat at its end stays at its end.
    private func holdReadingPosition() {
        guard window != nil, let timeline = enclosingScrollViews.compactMap({ $0 as? AnchoredCollectionView }).first,
              timeline.isDetachedFromBottom,
              let row = timeline.indexPathForItem(at: convert(CGPoint(x: bounds.midX, y: 1), to: timeline)) else { return }
        let hold = timeline.setExpandCollapseAnchor(indexPath: row)
        Task { [weak timeline] in
            try? await Task.sleep(for: .milliseconds(400))
            timeline?.clearExpandCollapseAnchor(generation: hold)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width > 0, abs(bounds.width - displayWidth) > 0.5 {
            displayWidth = bounds.width
            // It stays as tall as it is, also at a width it had before: the row was laid out with that. The page says its
            // height at the new width itself.
            height = LivePageHeight(height.box)
            applySize()
            applyStill()
        }
        if let host { surround(host) }
        pages.changed(self)
    }

    // MARK: In sight

    override func didMoveToWindow() {
        super.didMoveToWindow()
        scrollObservations = window == nil ? [] : enclosingScrollViews.map { scrollView in
            scrollView.observe(\.contentOffset, options: []) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.scrolled() }
            }
        }
        pages.changed(self)
    }

    private func scrolled() {
        // The first move after a rest: the page as it is now is what the still will show.
        if phase == .running, stillTakenAt.map({ ContinuousClock.now - $0 > .seconds(2) }) ?? true {
            stillTakenAt = .now
            takeStill()
        }
        pages.changed(self)
    }

    /// Reads the lock and the window's phase: a change of either asks again.
    override func updateProperties() {
        super.updateProperties()
        let now = sight
        guard (now == nil) != (lastSight == nil) else { return }
        lastSight = now
        pages.changed(self)
    }

    private var enclosingScrollViews: [UIScrollView] {
        sequence(first: self as UIView, next: \.superview).compactMap { $0 as? UIScrollView }
    }

    /// The part of the box that shows in `window`: inside every clipping view and, of a scroll view,
    /// between its bars.
    private func shownRect(_ part: CGRect? = nil, in window: UIWindow) -> CGRect {
        var visible = box.convert(part ?? box.bounds, to: window).intersection(window.bounds)
        for view in sequence(first: self as UIView, next: \.superview) where !visible.isEmpty {
            if view.isHidden || view.alpha <= 0.01 { return .null }
            if let scrollView = view as? UIScrollView {
                visible = visible.intersection(scrollView.convert(scrollView.bounds.inset(by: scrollView.adjustedContentInset), to: window))
            } else if view.clipsToBounds, part == nil {
                visible = visible.intersection(view.convert(view.bounds, to: window))
            }
        }
        return visible.isNull ? .zero : visible
    }

    // MARK: Still

    private var stillKey: NSString? {
        guard let page else { return nil }
        let look = traitCollection.userInterfaceStyle == .dark ? "dark" : "light"
        let width = Int(LivePageLayout.width(for: subject?.size, in: displayWidth).rounded())
        return "\(page.server ?? "")|\(page.workspace ?? "")|\(page.session ?? "")|\(page.path)|\(width)|\(look)" as NSString
    }

    private func takeStill() {
        guard phase == .running, let host, host.webView.superview === box, let key = stillKey else { return }
        host.still { [weak self] image in
            Self.stills.setObject(image, forKey: key, cost: Int(image.size.width * image.scale * image.size.height * image.scale * 4))
            self?.applyStill()
        }
    }

    // MARK: Typing

    /// Brings the page's field with the cursor into sight, over the keyboard and what floats over the document.
    private func showField() {
        guard let field, let host, host.webView.superview === box else { return }
        host.settle()
        ToolTimelineRowPresentationHelpers.bringIntoSight(field, of: box, above: keyboardTop)
    }

    @objc private func keyboardMoved(_ notification: Notification) {
        guard let window, let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        keyboardTop = window.convert(frame, from: window.screen.coordinateSpace).minY
        // Once what follows the keyboard has moved.
        if field != nil { Task { [weak self] in self?.showField() } }
    }

    private func applyStill() {
        still.image = phase == .writing || isLineOnly ? nil : stillKey.flatMap { Self.stills.object(forKey: $0) }
    }

    // MARK: Touch

    /// Before each touch the page's own scrollers leave the drag to the document.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if let host, let hit, hit.isDescendant(of: host.webView) { host.holdScrollers(under: hit) }
        return hit
    }

    @discardableResult
    private func openFullScreen() -> Bool {
        // From its own screen, not the window's: so it closes as that one's lock falls (`Router.note`).
        guard let subject, window != nil, let presenter = nearestViewController else { return false }
        LivePageViewController.present(title: subject.title, spot: self, center: pages, from: presenter)
        return true
    }

    // MARK: Look

    private func setUp() {
        translatesAutoresizingMaskIntoConstraints = false
        accessibilityIdentifier = "livePage"
        card.layer.cornerRadius = 12
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 1
        card.clipsToBounds = true
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        box.clipsToBounds = true
        box.accessibilityIdentifier = "livePage.box"
        still.contentMode = .top
        still.clipsToBounds = true
        still.isUserInteractionEnabled = false
        status.font = .scaled(.subheadline)
        status.adjustsFontForContentSizeCategory = true
        status.textAlignment = .center
        status.numberOfLines = 0
        details.font = .scaled(.footnote)
        details.adjustsFontForContentSizeCategory = true
        details.textAlignment = .center
        details.numberOfLines = 0
        notNowButton.setTitle(String(localized: "Not Now"), for: .normal)
        notNowButton.accessibilityIdentifier = "livePage.notNow"
        notNowButton.addAction(UIAction { [weak self] _ in self?.decline() }, for: .primaryActionTriggered)
        retryButton.accessibilityIdentifier = "livePage.retry"
        retryButton.addAction(UIAction { [weak self] _ in self?.answer() }, for: .primaryActionTriggered)
        playArea.accessibilityIdentifier = "livePage.play"
        playArea.addAction(UIAction { [weak self] _ in self?.play() }, for: .primaryActionTriggered)

        for button in [notNowButton, retryButton] {
            var look = UIButton.Configuration.plain()
            look.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { $0.merging(AttributeContainer([.font: UIFont.scaled(.subheadline)])) }
            look.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14)
            button.configuration = look
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.buttonHeight).isActive = true
        }
        let buttons = UIStackView(arrangedSubviews: [notNowButton, retryButton])
        buttons.spacing = 4
        for name in [UIResponder.keyboardWillShowNotification, UIResponder.keyboardDidShowNotification, UIResponder.keyboardDidChangeFrameNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardMoved), name: name, object: nil)
        }
        let middle = UIView()
        buttons.translatesAutoresizingMaskIntoConstraints = false
        middle.addSubview(buttons)
        let words = UIStackView(arrangedSubviews: [status, details, middle])
        words.axis = .vertical
        words.spacing = 6
        NSLayoutConstraint.activate([
            buttons.topAnchor.constraint(equalTo: middle.topAnchor), buttons.bottomAnchor.constraint(equalTo: middle.bottomAnchor),
            buttons.centerXAnchor.constraint(equalTo: middle.centerXAnchor),
        ])
        for view in [still, playArea] as [UIView] {
            view.frame = box.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            box.addSubview(view)
        }
        words.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(words)

        nameButton.contentHorizontalAlignment = .leading
        nameButton.accessibilityIdentifier = "livePage.open"
        nameButton.accessibilityHint = String(localized: "Opens the page in the reader")
        nameButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            openName?(self)
        }, for: .primaryActionTriggered)
        nameButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        fullScreenButton.accessibilityIdentifier = "livePage.fullScreen"
        fullScreenButton.accessibilityLabel = String(localized: "Full Screen")
        fullScreenButton.addAction(UIAction { [weak self] _ in self?.openFullScreen() }, for: .primaryActionTriggered)
        fullScreenButton.setContentHuggingPriority(.required, for: .horizontal)
        let footer = UIStackView(arrangedSubviews: [nameButton, fullScreenButton])
        let stack = UIStackView(arrangedSubviews: [box, footer])
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let height = box.heightAnchor.constraint(equalToConstant: LivePageHeight.fallback)
        height.priority = .required - 1
        let sized = card.widthAnchor.constraint(equalToConstant: 320)
        sized.priority = .required - 1
        let full = card.trailingAnchor.constraint(equalTo: trailingAnchor)
        (boxHeight, sizedWidth, fullWidth) = (height, sized, full)
        // Tied to both sides, so the words take the width there is; a box of no width yet breaks nothing.
        let wordsLeading = words.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16)
        let wordsTrailing = words.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -16)
        wordsTrailing.priority = .required - 1
        NSLayoutConstraint.activate([
            height, full,
            footer.heightAnchor.constraint(equalToConstant: LivePageLayout.footerHeight),
            card.topAnchor.constraint(equalTo: topAnchor), card.bottomAnchor.constraint(equalTo: bottomAnchor),
            card.leadingAnchor.constraint(equalTo: leadingAnchor), card.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: card.topAnchor), stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor), stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            words.centerYAnchor.constraint(equalTo: box.centerYAnchor), wordsLeading, wordsTrailing,
        ])
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: Self, _) in
            view.applyColors()
            view.applyStill()
            if let host = view.host { view.surround(host) }
        }
    }

    /// The question, whose yes can be given once it stood still and in full sight for a second: one that comes up, or
    /// is moved, under a finger would else be answered by a tap meant for something else.
    private func ask(_ question: LivePageQuestion) {
        phase = .asking(title: question.title, message: question.message)
        isLasting = true
        standing?.cancel()
        retryButton.isEnabled = false
        standing = Task { [weak self] in
            var place: CGRect?
            var still = 0
            while still < 10 {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self, case .asking = phase else { return }
                let now = window.map { self.retryButton.convert(self.retryButton.bounds, to: $0) }
                let isSeen = window.map(isQuestionSeen) ?? false
                still = isSeen && now == place && !isMoving ? still + 1 : 0
                place = now
            }
            self?.retryButton.isEnabled = true
        }
    }

    /// All of it, or of one longer than what can show at once, its buttons.
    private func isQuestionSeen(in window: UIWindow) -> Bool {
        let shown = shownRect(in: window)
        let most = shownRect(CGRect(x: 0, y: -10000, width: box.bounds.width, height: 20000), in: window).height
        return (box.bounds.height > most || shown.height >= box.bounds.height - 1) && [retryButton, notNowButton].allSatisfy {
            shown.insetBy(dx: -1, dy: -1).contains($0.convert($0.bounds, to: window))
        }
    }

    private func answer() {
        if case .failed = phase, let asked {
            ask(asked)
            applySize()
            applyPhase()
            return
        }
        if case .asking = phase {
            asked = nil
            allow?()
            allow = nil
            pages.answered()
        }
        play()
    }

    func answered() {
        guard case .asking = phase, let asked, asked.isAllowed() else { return }
        (self.asked, allow) = (nil, nil)
        phase = .resting
        applySize()
        applyPhase()
        pages.added(self)
    }

    private func decline() {
        retryButton.isEnabled = true
        phase = .failed(String(localized: "Not shown."))
        isLasting = false
        applySize()
        applyPhase()
    }

    /// Room for words at this width, and the buttons under them.
    private func wordsHeight(_ title: String, _ message: String?) -> CGFloat {
        let width = LivePageLayout.width(for: subject?.size, in: displayWidth) - 32
        func tall(_ text: String, _ font: UIFont) -> CGFloat {
            (text as NSString).boundingRect(
                with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin], attributes: [.font: font], context: nil
            ).height
        }
        let words = tall(title, .scaled(.subheadline, .semibold)) + (message.map { tall($0, .scaled(.footnote)) } ?? 0)
        return ceil(words + max(Self.buttonHeight, UIFont.scaled(.subheadline).lineHeight + 16) + 48)
    }

    private func play() {
        phase = .resting
        isLasting = false
        applySize()
        applyPhase()
        pages.tapped(self)
    }

    private func applyPhase() {
        let isDrawn = phase == .running && host?.isDrawn == true
        var words: String?
        var more: String?
        switch phase {
        case .failed(let why): words = why
        case .asking(let title, let message): (words, more) = (title, message)
        default: break
        }
        let isStopped = words != nil
        applyStill()
        still.isHidden = isDrawn || isStopped
        status.text = words ?? (still.image == nil && !isDrawn ? name : nil)
        status.font = .scaled(.subheadline, more == nil ? .regular : .semibold)
        details.text = more
        details.isHidden = more == nil
        status.superview?.isHidden = status.text == nil
        retryButton.superview?.superview?.isHidden = !isStopped
        retryButton.setTitle(
            more != nil ? String(localized: "Show") : asked != nil ? String(localized: "Review") : String(localized: "Try Again"), for: .normal
        )
        if more == nil { retryButton.isEnabled = true }
        notNowButton.isHidden = more == nil
        playArea.isHidden = isLineOnly || phase == .writing || phase == .running || isStopped
        playArea.accessibilityLabel = String(localized: "Run \(name)")
        fullScreenButton.isHidden = isLineOnly || phase == .writing || isStopped
        accessibilityValue = switch phase {
        case .writing: "writing"
        case .resting: "still"
        case .running: isDrawn ? "running" : "starting"
        case .failed: "failed"
        case .asking: "asking"
        }
        var line = UIButton.Configuration.plain()
        line.image = .icon(subject?.icon ?? .fileCode, UIImage.SymbolConfiguration(textStyle: .caption1))
        line.imagePadding = 6
        line.titleLineBreakMode = .byTruncatingMiddle
        line.attributedTitle = AttributedString(name, attributes: .init([.font: UIFont.scaled(.footnote)]))
        line.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 8)
        nameButton.configuration = line
        nameButton.isUserInteractionEnabled = openName != nil
        nameButton.accessibilityTraits = openName == nil ? .staticText : .button
        applyCut()
    }

    /// The Full Screen button says it in words where the page goes on below.
    private func applyCut() {
        var button = UIButton.Configuration.plain()
        button.image = .icon(.actionFullScreen, UIImage.SymbolConfiguration(textStyle: .footnote))
        button.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 14)
        if height.isCut {
            button.attributedTitle = AttributedString(String(localized: "Whole Page"), attributes: .init([.font: UIFont.scaled(.footnote)]))
            button.imagePadding = 6
            button.imagePlacement = .trailing
        }
        fullScreenButton.configuration = button
    }

    private func applyColors() {
        let palette = ThemeRuntimeState.currentPalette()
        card.backgroundColor = palette.ui.bgHighlight
        card.layer.borderColor = palette.ui.fgDim.withAlphaComponent(0.2).cgColor
        status.textColor = palette.ui.fg
        details.textColor = palette.ui.fgDim
        nameButton.tintColor = palette.ui.fgDim
        fullScreenButton.tintColor = palette.ui.blue
    }
}
