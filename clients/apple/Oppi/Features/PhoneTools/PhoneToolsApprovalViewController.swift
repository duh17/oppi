import UIKit

/// The sheet that asks the owner about one phone tool call, at full height so nothing that matters needs a scroll:
/// the verb as its title ("Add an event to your calendar?"); a header with who asks (the session, then its Agent and
/// model on which machine) and the countdown; exactly what will be read or added; the caller again row by row; and
/// Allow Once, Always Allow (naming the kind of caller it covers), and Deny pinned under the list with what Always
/// Allow and leaving Oppi do. A read's primary answer is Always Allow (ask once, then remember); a write's is Allow
/// Once.
///
/// It mirrors `PhoneToolsApprovals.presented`: `PhoneToolsApprovalPresentation` shows it once per request. Every
/// answer names the request it shows, so a tap can only answer that one. It cannot be swiped away: a sheet that
/// left without an answer would leave the caller waiting for nothing.
@MainActor
final class PhoneToolsApprovalViewController: ListScreenController<PhoneToolsApprovalViewController.Section, PhoneToolsApprovalViewController.Item> {
    enum Section: Hashable, Sendable { case header, caller, details }
    enum Item: Hashable, Sendable {
        case header
        case machine, session, agent, model
        case detail(String)
    }

    let request: PhoneToolsApprovalRequest
    private let approvals: PhoneToolsApprovals
    private let actionBar: PhoneToolsApprovalActionBar
    private var expiryTimer: Timer?
    private var tick = 0
    private var barHeight: CGFloat = 0

    init(request: PhoneToolsApprovalRequest, approvals: PhoneToolsApprovals) {
        self.request = request
        self.approvals = approvals
        actionBar = PhoneToolsApprovalActionBar(request: request)
        super.init(title: request.title, listIdentifier: "phoneTools.approval.list", headers: true)
        isModalInPresentation = true
    }

    isolated deinit {
        expiryTimer?.invalidate()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        actionBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(actionBar)
        NSLayoutConstraint.activate([
            actionBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            actionBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            actionBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        let id = request.id
        actionBar.onAnswer = { [weak self] answer in self?.approvals.answer(id, answer) }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.isModalInPresentation = true
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        expiryTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.tick += 1
                self.setNeedsUpdateProperties()
            }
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
        let height = actionBar.bounds.height
        guard height != barHeight else { return }
        barHeight = height
        let inset = max(0, height - view.safeAreaInsets.bottom)
        collectionView.contentInset.bottom = inset
        collectionView.verticalScrollIndicatorInsets.bottom = inset
    }

    override func updateProperties() {
        super.updateProperties()
        actionBar.configure(palette: ThemeRuntimeState.currentPalette())
    }

    // MARK: - Rows

    override func sections() -> [ListSection<Section, Item>] {
        var caller: [Item] = [.machine]
        if request.caller.sessionName != nil { caller.append(.session) }
        if request.caller.agent != nil { caller.append(.agent) }
        if request.caller.model != nil { caller.append(.model) }
        let detailsHeader = request.tool.isWrite ? String(localized: "Will Add") : String(localized: "Will Read")
        // Who asks and what the call does come first; the caller's rows, with the full names, follow.
        return [
            ListSection(.header, items: [.header]),
            ListSection(.details, header: detailsHeader, items: request.details.map { .detail($0.key) }),
            ListSection(.caller, header: String(localized: "Asked By"), items: caller),
        ]
    }

    override func inputs(of item: Item) -> AnyHashable {
        item == .header ? AnyHashable(tick) : AnyHashable(0)
    }

    private lazy var headerRow = UICollectionView.CellRegistration<PhoneToolsApprovalHeaderCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        cell.configure(request: request, now: Date())
    }

    override func prepareRegistrations() {
        _ = headerRow
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .header: collectionView.dequeueConfiguredReusableCell(using: headerRow, for: indexPath, item: item)
        case .machine, .session, .agent, .model, .detail: super.dequeue(item, at: indexPath)
        }
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        var content = content(.info)
        let caller = request.caller
        switch item {
        case .machine:
            content.text = String(localized: "Machine")
            content.secondaryText = caller.machine
        case .session:
            content.text = String(localized: "Session")
            content.secondaryText = caller.sessionName
        case .agent:
            content.text = String(localized: "Agent")
            content.secondaryText = caller.agent
        case .model:
            content.text = String(localized: "Model")
            content.secondaryText = caller.model.map { "\($0.provider)/\($0.id)" }
        case .header:
            break
        case .detail(let key):
            let detail = request.details.first { $0.key == key }
            content.text = detail?.label
            content.secondaryText = detail?.value
            content.secondaryTextProperties.numberOfLines = 0
        }
        cell.contentConfiguration = content
        cell.accessibilityIdentifier = switch item {
        case .detail(let key): "phoneTools.approval.detail.\(key)"
        case .machine: "phoneTools.approval.caller.machine"
        case .session: "phoneTools.approval.caller.session"
        case .agent: "phoneTools.approval.caller.agent"
        case .model: "phoneTools.approval.caller.model"
        case .header: nil
        }
    }

    /// "Expires in 1:53", "Expires in 42s", and "Expired" once the time is up.
    static func expiry(_ expiresAt: Date, now: Date) -> String {
        let seconds = Int(expiresAt.timeIntervalSince(now).rounded(.down))
        guard seconds > 0 else { return String(localized: "Expired") }
        return seconds >= 60
            ? String(localized: "Expires in \(seconds / 60):\(String(format: "%02d", seconds % 60))")
            : String(localized: "Expires in \(seconds)s")
    }

    /// "Planner · anthropic/claude-sonnet-5-5 on studio": the Agent and model when known, and the machine.
    static func callerLine(_ caller: PhoneToolCaller) -> String {
        let who = [caller.agent, caller.model.map { "\($0.provider)/\($0.id)" }].compactMap(\.self).joined(separator: " · ")
        return who.isEmpty ? caller.machine : String(localized: "\(who) on \(caller.machine)")
    }
}

// MARK: - Header

/// Who asks, centered on the page (no card) under the tool's icon: the session's name (the machine's when it has
/// none), the Agent and model on which machine, and the countdown.
final class PhoneToolsApprovalHeaderCell: UICollectionViewListCell {
    /// Decorative: the sheet's title already names what the tool does.
    private let toolIcon = UIImageView()
    private let sessionLabel = UILabel()
    private let callerLabel = UILabel()
    private let expiryLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        configurationUpdateHandler = { cell, _ in cell.backgroundConfiguration = .clear() }
        sessionLabel.font = UIFont.scaled(.title3, .bold)
        callerLabel.font = .preferredFont(forTextStyle: .subheadline)
        expiryLabel.font = UIFont.scaled(.subheadline, monospacedDigits: true)
        for label in [sessionLabel, callerLabel, expiryLabel] {
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
            label.textAlignment = .center
        }
        sessionLabel.accessibilityIdentifier = "phoneTools.approval.header.session"
        callerLabel.accessibilityIdentifier = "phoneTools.approval.header.caller"
        expiryLabel.accessibilityIdentifier = "phoneTools.approval.expires"
        toolIcon.contentMode = .center
        toolIcon.isAccessibilityElement = false
        let stack = UIStackView(arrangedSubviews: [toolIcon, sessionLabel, callerLabel, expiryLabel])
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 2
        stack.setCustomSpacing(10, after: toolIcon)
        stack.setCustomSpacing(6, after: callerLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(request: PhoneToolsApprovalRequest, now: Date) {
        let palette = ThemeRuntimeState.currentPalette()
        let caller = request.caller
        // Scales with Large Title type, capped so accessibility sizes keep the details near the top.
        // A fixed point size: a text-style or scaled-font configuration re-scales past any cap as it draws.
        let iconSize = min(UIFontMetrics(forTextStyle: .largeTitle).scaledValue(for: 34, compatibleWith: traitCollection), 44)
        toolIcon.image = ToolIcon.image(
            request.tool.symbol,
            configuration: UIImage.SymbolConfiguration(pointSize: iconSize, weight: .regular, scale: .large)
        )
        toolIcon.tintColor = palette.ui.blue
        sessionLabel.text = caller.sessionName ?? caller.machine
        sessionLabel.textColor = palette.ui.fg
        callerLabel.text = PhoneToolsApprovalViewController.callerLine(caller)
        callerLabel.textColor = palette.ui.fgDim
        expiryLabel.text = PhoneToolsApprovalViewController.expiry(request.expiresAt, now: now)
        expiryLabel.textColor = palette.ui.fgDim
    }
}

// MARK: - Actions

/// The three answers on an opaque bar pinned to the bottom of the sheet, the primary one filled on top and Deny
/// plain, over a footnote: what Always Allow covers for a create, and that leaving Oppi denies.
final class PhoneToolsApprovalActionBar: UIView {
    var onAnswer: ((PhoneToolsApprovalAnswer) -> Void)?

    private let primaryIsAlways: Bool
    private let alwaysTitle: String
    private let allowOnceButton = UIButton(configuration: .filled())
    private let alwaysButton = UIButton(configuration: .filled())
    private let denyButton = UIButton(configuration: .gray())
    private let noteLabel = UILabel()
    private let hairline = UIView()
    private lazy var hairlineHeight = hairline.heightAnchor.constraint(equalToConstant: 1)

    init(request: PhoneToolsApprovalRequest) {
        primaryIsAlways = !request.tool.isWrite
        alwaysTitle = switch request.caller.kind {
        case .server: String(localized: "Always Allow from Servers")
        case .thisIPhone: String(localized: "Always Allow on \(request.caller.machine)")
        }
        super.init(frame: .zero)
        allowOnceButton.accessibilityIdentifier = "phoneTools.approval.allowOnce"
        alwaysButton.accessibilityIdentifier = "phoneTools.approval.alwaysAllow"
        denyButton.accessibilityIdentifier = "phoneTools.approval.deny"
        noteLabel.accessibilityIdentifier = "phoneTools.approval.note"
        allowOnceButton.addAction(UIAction { [weak self] _ in self?.onAnswer?(.allowOnce) }, for: .touchUpInside)
        alwaysButton.addAction(UIAction { [weak self] _ in self?.onAnswer?(.alwaysAllow) }, for: .touchUpInside)
        denyButton.addAction(UIAction { [weak self] _ in self?.onAnswer?(.deny) }, for: .touchUpInside)
        noteLabel.font = .preferredFont(forTextStyle: .footnote)
        noteLabel.adjustsFontForContentSizeCategory = true
        noteLabel.numberOfLines = 0
        noteLabel.textAlignment = .center
        let leaving = String(localized: "Leaving Oppi denies this request.")
        noteLabel.text = switch (request.tool.isWrite, request.caller.kind) {
        case (true, .server): String(localized: "Always Allow adds without asking from any server session.") + "\n" + leaving
        case (true, .thisIPhone): String(localized: "Always Allow adds without asking from any \(request.caller.machine) chat.") + "\n" + leaving
        case (false, _): leaving
        }
        let ordered = primaryIsAlways ? [alwaysButton, allowOnceButton, denyButton] : [allowOnceButton, alwaysButton, denyButton]
        let stack = UIStackView(arrangedSubviews: ordered + [noteLabel])
        stack.axis = .vertical
        stack.spacing = 8
        stack.setCustomSpacing(10, after: denyButton)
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
        hairlineHeight.constant = 1 / max(traitCollection.displayScale, 1)
    }

    func configure(palette: ThemePalette) {
        backgroundColor = palette.ui.bg
        hairline.backgroundColor = palette.ui.comment.withAlphaComponent(0.25)
        noteLabel.textColor = palette.ui.fgDim
        func button(_ title: String, _ style: UIButton.Configuration) -> UIButton.Configuration {
            var configuration = style
            configuration.title = title
            configuration.buttonSize = .medium
            configuration.cornerStyle = .capsule
            return configuration
        }
        var primary = UIButton.Configuration.filled()
        primary.baseBackgroundColor = palette.ui.blue
        var secondary = UIButton.Configuration.tinted()
        secondary.baseBackgroundColor = palette.ui.blue
        secondary.baseForegroundColor = palette.ui.blue
        var deny = UIButton.Configuration.gray()
        deny.baseForegroundColor = palette.ui.fg
        allowOnceButton.configuration = button(String(localized: "Allow Once"), primaryIsAlways ? secondary : primary)
        alwaysButton.configuration = button(alwaysTitle, primaryIsAlways ? primary : secondary)
        denyButton.configuration = button(String(localized: "Deny"), deny)
    }
}

// MARK: - Presentation

/// Presents the sheet for `PhoneToolsApprovals.presented` over whatever the window shows, in a router modal slot
/// on the app root, driven from the root's `updateProperties()`; one sheet at a time, the next after an answer.
@MainActor
final class PhoneToolsApprovalPresentation {
    private let slot = RouterModalPresenter()
    private let approvals: PhoneToolsApprovals
    private let root: AppRootEnvironment

    init(approvals: PhoneToolsApprovals, root: AppRootEnvironment, anchor: UIViewController) {
        self.approvals = approvals
        self.root = root
        slot.anchor = anchor
    }

    /// Reads `approvals.presented`, so the anchor's `updateProperties()` runs again when it changes.
    func update() {
        let presented = approvals.presented
        let approvals = approvals
        slot.update(
            id: presented?.id,
            // Full height: who asks, what it reads or adds, and the answers show without a scroll.
            presentation: .sheet.detents([.large()]).inNavigation(),
            root: root,
            // The sheet cannot be swiped away; a dismissal by anything else is a denial.
            clear: { if let id = presented?.id { approvals.answer(id, .deny) } },
            screen: {
                guard let presented else { return .controller({ UIViewController() }) }
                return .controller({ PhoneToolsApprovalViewController(request: presented, approvals: approvals) })
            }
        )
    }

    func anchorDidAppear() {
        slot.sync()
    }
}
