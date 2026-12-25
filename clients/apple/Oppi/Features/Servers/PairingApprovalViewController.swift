import UIKit

/// The sheet that asks the owner of an already-paired device to approve a new device:
/// who is asking (its name, the server it wants to pair with), what is
/// known about the request (how, from where, when, and how long it stays open), and
/// Approve or Deny pinned under the scrolling list so they stay reachable at any detent or
/// text size. A failure shows above them. While a request is in flight the sheet cannot be
/// swiped away.
///
/// It is a mirror of `PairingApprovalController.presented`: `PairingApprovalPresentation`
/// shows it once per request and hands it each newer state through `apply(_:)` (busy,
/// error), so a state change never presents it again. Approve and Deny name the request
/// the sheet is showing (`Presented.id`), so a tap can only reach that request on its own
/// server; the controller authenticates the owner before anything is signed, and refuses a
/// request that has expired.
@MainActor
final class PairingApprovalViewController: ListScreenController<PairingApprovalViewController.Section, PairingApprovalViewController.Item> {
    enum Section: Hashable, Sendable { case header, facts }
    enum Item: Hashable, Sendable { case header, method, source, compare, requested, expires }

    private(set) var presented: PairingApprovalController.Presented
    private let controller: PairingApprovalController
    private let root: AppRootEnvironment
    private let actionBar = PairingApprovalActionBar()
    private var expiryTimer: Timer?
    /// Advances every second so the countdown row is drawn again.
    private var tick = 0
    private var barHeight: CGFloat = 0
    /// When the sheet stood still: a tap meant for what was there before decides nothing.
    private var shownAt: ContinuousClock.Instant?

    init(presented: PairingApprovalController.Presented, controller: PairingApprovalController, root: AppRootEnvironment) {
        self.presented = presented
        self.controller = controller
        self.root = root
        super.init(
            title: String(localized: "Approve New Device?"),
            listIdentifier: "pairing.approval.prompt",
            scope: .server(presented.serverName)
        )
        traitOverrides.appRootEnvironment = root
    }

    isolated deinit {
        expiryTimer?.invalidate()
    }

    /// The newer state of the request on screen. Another request is not this sheet's to show.
    func apply(_ next: PairingApprovalController.Presented) {
        guard next.id == presented.id else { return }
        presented = next
        setNeedsUpdateProperties()
    }

    private var expiresAt: Date { Date(timeIntervalSince1970: TimeInterval(presented.approval.expiresAt) / 1_000) }
    private var isExpired: Bool { expiresAt <= Date() }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        actionBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(actionBar)
        NSLayoutConstraint.activate([
            actionBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            actionBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            actionBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        actionBar.onApprove = { [weak self] in self?.approve() }
        actionBar.onDeny = { [weak self] in self?.deny() }
        // A request that came while the app was away is first seen now.
        NotificationCenter.default.addObserver(self, selector: #selector(sceneActivated(_:)), name: UIScene.didActivateNotification, object: nil)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.contentSizeCategoryDidChange()
        }
    }

    private func contentSizeCategoryDidChange() {
        syncSheetDetents()
        setNeedsUpdateProperties()
        view.setNeedsLayout()
    }

    private func syncSheetDetents() {
        guard let sheet = (navigationController ?? self).sheetPresentationController else { return }
        let isAccessibility = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        let nextDetents = Self.detents(for: traitCollection, comparesCode: presented.approval.showsCode != nil)
        sheet.animateChanges {
            sheet.detents = nextDetents
            if isAccessibility {
                sheet.selectedDetentIdentifier = .large
            } else if sheet.selectedDetentIdentifier == .large,
                      let first = nextDetents.first?.identifier {
                sheet.selectedDetentIdentifier = first
            }
            sheet.invalidateDetents()
        }
    }

    @objc func sceneActivated(_ notification: Notification) {
        guard let scene = view.window?.windowScene, (notification.object as? UIScene) === scene else { return }
        if shownAt != nil { shownAt = .now }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        syncSheetDetents()
        shownAt = .now
        expiryTimer?.invalidate()
        // In the common modes, so the countdown keeps ticking while the list scrolls.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.secondPassed() }
        }
        RunLoop.main.add(timer, forMode: .common)
        expiryTimer = timer
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        expiryTimer?.invalidate()
        expiryTimer = nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The list scrolls above the pinned actions: inset it by the bar (which already covers
        // the home indicator the list's own safe-area inset would count again).
        let height = actionBar.bounds.height
        guard height != barHeight else { return }
        barHeight = height
        let inset = max(0, height - view.safeAreaInsets.bottom)
        collectionView.contentInset.bottom = inset
        collectionView.verticalScrollIndicatorInsets.bottom = inset
    }

    override func updateProperties() {
        super.updateProperties()
        // Approve or Deny is in flight: the sheet stays until it settles.
        isModalInPresentation = presented.isBusy
        navigationController?.isModalInPresentation = presented.isBusy
        let palette = ThemeRuntimeState.currentPalette()
        actionBar.configure(
            isBusy: presented.isBusy,
            canApprove: !presented.isBusy && !isExpired,
            errorMessage: presented.errorMessage,
            isAccessibility: traitCollection.preferredContentSizeCategory.isAccessibilityCategory,
            palette: palette
        )
    }

    /// The countdown moves. At zero (by this device's clock; the server decides for itself)
    /// the controller drops the request and the sheet goes, unless an approval is in flight:
    /// that one settles first, and what it leaves behind is synced after.
    private func secondPassed() {
        tick += 1
        setNeedsUpdateProperties()
        if isExpired, !presented.isBusy {
            expiryTimer?.invalidate()
            expiryTimer = nil
            controller.sync(coordinator: root.coordinator)
        }
    }

    // MARK: - Actions

    var takesTaps: Bool { shownAt.map { .now - $0 >= .milliseconds(500) } ?? false }

    private func approve() {
        guard takesTaps else { return }
        let id = presented.id
        Task { [controller, coordinator = root.coordinator] in
            await controller.approve(presentedId: id, coordinator: coordinator)
        }
    }

    private func deny() {
        guard takesTaps else { return }
        let id = presented.id
        Task { [controller, coordinator = root.coordinator] in
            await controller.deny(presentedId: id, coordinator: coordinator)
        }
    }

    // MARK: - Rows

    override func sections() -> [ListSection<Section, Item>] {
        // First what decides it: where it asks from, with the code it shows, and how long is left.
        var facts: [Item] = [.expires, .method, .requested]
        if presented.approval.showsCode != nil { facts.insert(.compare, at: 0) }
        if PairingApprovalPromptFormatting.source(presented.approval.source) != nil { facts.insert(.source, at: 0) }
        return [
            ListSection(.header, items: [.header]),
            ListSection(.facts, items: facts),
        ]
    }

    /// The device's name stands close under the title, and the facts close under it.
    override func layoutSection(for section: Section, environment: NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection? {
        var config = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        config.backgroundColor = .clear
        let layout = NSCollectionLayoutSection.list(using: config, layoutEnvironment: environment)
        layout.contentInsets.top = 0
        layout.contentInsets.bottom = section == .header ? 8 : 12
        return layout
    }

    /// Full height at accessibility text sizes so the verification code and expiry stay visible
    /// without scrolling; at normal text, tall enough to show all four facts, and when to approve if
    /// the server says it, cleanly without slicing a row at the bottom edge.
    static func detent(for traits: UITraitCollection? = nil, comparesCode: Bool = false) -> UISheetPresentationController.Detent {
        .custom(identifier: .init("pairing.approval")) { context in
            let category = (traits ?? UITraitCollection.current).preferredContentSizeCategory
            if category.isAccessibilityCategory {
                return context.maximumDetentValue
            }
            let scaled = UIFontMetrics.default.scaledValue(for: comparesCode ? 580 : 510, compatibleWith: traits)
            return min(context.maximumDetentValue, max(context.maximumDetentValue / 2, scaled))
        }
    }

    static func detents(for traits: UITraitCollection?, comparesCode: Bool = false) -> [UISheetPresentationController.Detent] {
        if traits?.preferredContentSizeCategory.isAccessibilityCategory == true {
            return [.large()]
        }
        return [detent(for: traits, comparesCode: comparesCode), .large()]
    }

    override func inputs(of item: Item) -> AnyHashable {
        let category = traitCollection.preferredContentSizeCategory.rawValue
        switch item {
        case .header:
            return AnyHashable([presented.approval.deviceName, presented.serverName, category])
        case .method:
            return AnyHashable([presented.approval.method, category])
        case .source:
            return AnyHashable([presented.approval.source ?? "", category])
        case .compare:
            return AnyHashable([PairingApprovalPromptFormatting.compare(presented.approval.showsCode) ?? "", category])
        case .requested:
            return AnyHashable([String(presented.approval.requestedAt), category])
        case .expires:
            return AnyHashable([String(tick), category])
        }
    }

    private lazy var headerRow = UICollectionView.CellRegistration<PairingApprovalHeaderCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        cell.configure(
            deviceName: presented.approval.deviceName,
            serverName: presented.serverName
        )
    }

    override func prepareRegistrations() {
        _ = headerRow
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .header: collectionView.dequeueConfiguredReusableCell(using: headerRow, for: indexPath, item: item)
        case .method, .source, .compare, .requested, .expires: super.dequeue(item, at: indexPath)
        }
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        var content = content(.info)
        let approval = presented.approval
        let isAccessibility = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        switch item {
        case .method:
            content.text = String(localized: "Method")
            content.secondaryText = PairingApprovalPromptFormatting.method(approval.method)
            cell.accessibilityIdentifier = "pairing.approval.method"
        case .source:
            content.text = String(localized: "Source")
            content.secondaryText = PairingApprovalPromptFormatting.source(approval.source)
            cell.accessibilityIdentifier = "pairing.approval.source"
        case .compare:
            content.text = PairingApprovalPromptFormatting.compare(approval.showsCode)
            cell.accessibilityIdentifier = "pairing.approval.compare"
        case .requested:
            content.text = String(localized: "Requested")
            content.secondaryText = PairingApprovalPromptFormatting.timestamp(approval.requestedAt)
            cell.accessibilityIdentifier = "pairing.approval.requested"
        case .expires:
            content.text = String(localized: "Expires")
            content.secondaryText = PairingApprovalPromptFormatting.expiry(approval.expiresAt, now: Date())
            content.secondaryTextProperties.font = UIFont.scaled(.body, monospacedDigits: true)
            cell.accessibilityIdentifier = "pairing.approval.expiry"
        case .header:
            break
        }
        if isAccessibility, item != .header {
            // Keep the deciding facts (code and time left) clearly large yet compact enough to fit
            // above the action buttons without scrolling even at AX5 on iPhone SE with a 64-char name.
            content.textProperties.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(
                for: .systemFont(ofSize: 15), maximumPointSize: 19
            )
            if item == .expires {
                let base = UIFont.monospacedDigitSystemFont(ofSize: 17, weight: .regular)
                content.secondaryTextProperties.font = UIFontMetrics(forTextStyle: .body).scaledFont(
                    for: base, maximumPointSize: 24
                )
            } else {
                content.secondaryTextProperties.font = UIFontMetrics(forTextStyle: .body).scaledFont(
                    for: .systemFont(ofSize: 17), maximumPointSize: 24
                )
            }
            content.textToSecondaryTextVerticalPadding = 2
            content.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16)
        }
        cell.contentConfiguration = content
    }
}

// MARK: - Header

/// The requesting device's name and "wants to pair with <server>", compact and centered (no card).
final class PairingApprovalHeaderCell: UICollectionViewListCell {
    private let nameLabel = UILabel()
    private let serverLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        // On the page itself, not on a card.
        configurationUpdateHandler = { cell, _ in cell.backgroundConfiguration = .clear() }
        nameLabel.font = UIFontMetrics(forTextStyle: .headline).scaledFont(
            for: .systemFont(ofSize: 17, weight: .semibold), maximumPointSize: 22
        )
        serverLabel.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(
            for: .systemFont(ofSize: 13), maximumPointSize: 18
        )
        for label in [nameLabel, serverLabel] {
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
            label.textAlignment = .center
        }
        nameLabel.accessibilityIdentifier = "pairing.approval.deviceName"
        serverLabel.accessibilityIdentifier = "pairing.approval.server"
        let stack = UIStackView(arrangedSubviews: [nameLabel, serverLabel])
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -2),
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(deviceName: String, serverName: String) {
        let palette = ThemeRuntimeState.currentPalette()
        nameLabel.text = deviceName
        nameLabel.textColor = palette.ui.fg
        serverLabel.text = String(localized: "wants to pair with \(serverName)")
        serverLabel.textColor = palette.ui.fgDim
    }
}

// MARK: - Actions

/// The error line, Approve, and Deny, on an opaque bar pinned to the bottom of the sheet.
final class PairingApprovalActionBar: UIView {
    var onApprove: (() -> Void)?
    var onDeny: (() -> Void)?

    private let errorLabel = UILabel()
    private let approveButton = UIButton(configuration: .filled())
    private let denyButton = UIButton(configuration: .bordered())
    private let stack = UIStackView()
    private let hairline = UIView()
    private lazy var hairlineHeight = hairline.heightAnchor.constraint(equalToConstant: 1)

    override init(frame: CGRect) {
        super.init(frame: frame)
        errorLabel.font = .preferredFont(forTextStyle: .footnote)
        errorLabel.adjustsFontForContentSizeCategory = true
        errorLabel.numberOfLines = 0
        errorLabel.accessibilityIdentifier = "pairing.approval.error"
        approveButton.accessibilityIdentifier = "pairing.approval.approve"
        denyButton.accessibilityIdentifier = "pairing.approval.deny"
        approveButton.addAction(UIAction { [weak self] _ in self?.onApprove?() }, for: .touchUpInside)
        denyButton.addAction(UIAction { [weak self] _ in self?.onDeny?() }, for: .touchUpInside)
        // The error line sits 4 pt inside the buttons' edges.
        let errorRow = UIView()
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorRow.addSubview(errorLabel)
        NSLayoutConstraint.activate([
            errorLabel.topAnchor.constraint(equalTo: errorRow.topAnchor),
            errorLabel.bottomAnchor.constraint(equalTo: errorRow.bottomAnchor),
            errorLabel.leadingAnchor.constraint(equalTo: errorRow.leadingAnchor, constant: 4),
            errorLabel.trailingAnchor.constraint(equalTo: errorRow.trailingAnchor, constant: -4),
        ])
        for view in [errorRow, approveButton, denyButton] as [UIView] {
            stack.addArrangedSubview(view)
        }
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        hairline.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        addSubview(hairline)
        NSLayoutConstraint.activate([
            hairline.topAnchor.constraint(equalTo: topAnchor),
            hairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            hairlineHeight,
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -4),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        // One device pixel.
        hairlineHeight.constant = 1 / max(traitCollection.displayScale, 1)
    }

    func configure(isBusy: Bool, canApprove: Bool, errorMessage: String?, isAccessibility: Bool, palette: ThemePalette) {
        backgroundColor = palette.ui.bg
        hairline.backgroundColor = palette.ui.comment.withAlphaComponent(0.25)
        let message = errorMessage.flatMap { $0.isEmpty ? nil : $0 }
        errorLabel.text = message
        errorLabel.textColor = palette.ui.red
        errorLabel.superview?.isHidden = message == nil

        stack.spacing = isAccessibility ? 8 : 10
        let buttonSize: UIButton.Configuration.Size = isAccessibility ? .medium : .large
        let titleTransformer: UIConfigurationTextAttributesTransformer? = isAccessibility
            ? UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = UIFontMetrics(forTextStyle: .headline).scaledFont(
                    for: .systemFont(ofSize: 17, weight: .semibold), maximumPointSize: 24
                )
                return out
            }
            : nil

        var approve = UIButton.Configuration.filled()
        approve.title = String(localized: "Approve")
        approve.buttonSize = buttonSize
        approve.cornerStyle = .capsule
        approve.baseBackgroundColor = palette.ui.blue
        approve.showsActivityIndicator = isBusy
        approve.titleTextAttributesTransformer = titleTransformer
        approveButton.configuration = approve
        approveButton.isEnabled = canApprove

        var deny = UIButton.Configuration.tinted()
        deny.title = String(localized: "Deny")
        deny.buttonSize = buttonSize
        deny.cornerStyle = .capsule
        deny.baseForegroundColor = palette.ui.red
        deny.baseBackgroundColor = palette.ui.red
        deny.titleTextAttributesTransformer = titleTransformer
        denyButton.configuration = deny
        denyButton.isEnabled = !isBusy
    }
}

// MARK: - Formatting

enum PairingApprovalPromptFormatting {
    static func method(_ raw: String) -> String {
        switch raw.lowercased() {
        case "invite": "Code or link"
        case "tailscale": "Tailscale"
        case "custom": "Custom"
        case "local": "Local"
        default: raw
        }
    }

    static func source(_ raw: String?) -> String? {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// When to approve: a device that shows no code must not look as if it had been compared.
    static func compare(_ showsCode: Bool?) -> String? {
        switch showsCode {
        case true?: String(localized: "Approve only if your new device shows this code.")
        case false?: String(localized: "Your new device shows no code. Approve only if it says it is waiting for approval.")
        case nil: nil
        }
    }

    static func timestamp(_ ms: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(ms) / 1_000)
            .formatted(date: .abbreviated, time: .shortened)
    }

    /// "In 1:30", "In 42s", and "Expired" once the request's time is up.
    static func expiry(_ ms: Int64, now: Date) -> String {
        let remaining = TimeInterval(ms) / 1_000 - now.timeIntervalSince1970
        guard remaining > 0 else { return String(localized: "Expired") }
        let seconds = Int(remaining.rounded(.down))
        let minutes = seconds / 60
        let remainder = seconds % 60
        if minutes > 0 {
            return "In \(minutes):\(String(format: "%02d", remainder))"
        }
        return "In \(remainder)s"
    }
}

// MARK: - Presentation

/// Presents the sheet for `PairingApprovalController.presented` over whatever the window
/// shows: a router modal slot on `anchor` (the app root), set from the controller's state in
/// the anchor's `updateProperties()`. The sheet is made once per request and refreshed in place
/// afterwards (`RouterScreen.liveController`), and swiping it away snoozes the request.
@MainActor
final class PairingApprovalPresentation {
    private let slot = RouterModalPresenter()
    private let controller: PairingApprovalController
    private let root: AppRootEnvironment
    private weak var anchor: UIViewController?
    private let overWait: Bool

    /// `overWait`: `anchor` is the page that waits, and shows the request it waits for alone.
    /// The app root, behind it, shows every other.
    init(controller: PairingApprovalController, root: AppRootEnvironment, anchor: UIViewController, overWait: Bool = false) {
        self.controller = controller
        self.root = root
        self.anchor = anchor
        self.overWait = overWait
        slot.anchor = anchor
    }

    /// Reads `controller.presented`, so the anchor's `updateProperties()` runs again when it changes.
    func update() {
        let presented = controller.presented.flatMap { controller.isWaitedFor($0) == overWait ? $0 : nil }
        let controller = controller
        let root = root
        let detents = PairingApprovalViewController.detents(
            for: anchor?.traitCollection, comparesCode: presented?.approval.showsCode != nil
        )
        slot.update(
            id: presented?.id,
            presentation: .sheet.detents(detents).inNavigation(),
            root: root,
            clear: { if let presented { controller.dismiss(presentedId: presented.id) } },
            screen: {
                guard let presented else { return .controller({ UIViewController() }) }
                return .liveController({
                    PairingApprovalViewController(presented: presented, controller: controller, root: root)
                }, update: { screen in
                    screen.apply(presented)
                })
            }
        )
    }

    /// The anchor is in a window: a request that arrived earlier can present now.
    func anchorDidAppear() {
        slot.sync()
    }
}
