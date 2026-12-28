import UIKit

/// What a session list does when its rows are used. Each list supplies its own
/// routing and API calls; the rows, Thread strips, long-press menu, and swipe
/// actions stay the same everywhere.
struct SessionListRowActions {
    let open: (Session) -> Void
    /// Opens or closes the thread a root session starts: its descendants list under it.
    var toggleThread: (Session) -> Void = { _ in }
    /// Opens or closes the fold of an open thread's stopped members (`SessionThreadStoppedFold`).
    var toggleStoppedMembers: (SessionThreadStoppedFold) -> Void = { _ in }
    /// Nil when this list stops or resumes no session.
    var stop: ((Session) -> Void)?
    var resume: ((Session) -> Void)?
    /// Whether the row's server can resume the session (`ServerConnection.resumes`): a server
    /// that runs no classic sessions offers no Resume on one.
    var resumes: (Session) -> Bool = { _ in true }
    /// Nil when this list cannot delete the session.
    var delete: (Session) -> (() -> Void)? = { _ in nil }
    /// Renames the session through the chat's own alert, on a server that keeps sessions in places.
    /// Nil elsewhere.
    var rename: (Session) -> (() -> Void)? = { _ in nil }
    /// Archives the session, on a server that keeps sessions in places
    /// (`ServerConnection.hasPlaces`): the one lifecycle action there, in place of Stop, Resume,
    /// Dismiss and Delete. Nil elsewhere.
    var archive: (Session) -> (() -> Void)? = { _ in nil }
    /// Dismisses the error the session stopped on; nil where the list's server offers no Dismiss
    /// (`ServerConnection.sessionDismissAvailable`). Offered only on a row with that error.
    var dismiss: (Session) -> (() -> Void)? = { _ in nil }
    /// The row's lock scope; nil when the list has no server.
    let lockTarget: (Session) -> ScopedLockTarget?
    /// The row's Pin or Unpin, read when the swipe or menu opens; nil where
    /// the list's server keeps no session pins.
    var pin: (Session) -> PinMenu.Toggle? = { _ in nil }
    /// The row's pane items (Open in New Pane ▸ Right / Below), read when its
    /// menu opens; empty where the window shows one pane or the chat cannot
    /// be named.
    var paneItems: (Session) -> [PaneMenuItem] = { _ in [] }
    /// The row's drag as its chat, so a drop on a pane's edge opens it there;
    /// nil where the window shows one pane.
    var dragItem: (Session) -> UIDragItem? = { _ in nil }
}

@MainActor
extension SessionListRowActions {
    /// Open in New Pane ▸ Right / Below for a session row: the chat opens
    /// beside the pane the list is drawn in (Stage 4a), as the row's tap opens
    /// it in that pane. Nothing on a compact window, where the window holds one
    /// pane. `view` is inside the list, so the items read the window's width
    /// and the pane it is in as its rows do.
    static func paneMenuItems(near view: UIView, chat: WorkspaceSessionNavTarget) -> [PaneMenuItem] {
        PaneOpenMenu.items(near: view, includesOpenHere: false, offersOtherPanes: false) { placement in
            PaneOpenMenu.place(placement, from: view) { PaneOpenContent(session: chat) }
        }
    }

    /// A session row lifts as its chat: dropped on a pane's edge it opens in a
    /// new pane there (`PaneHostController.place`, whose chat rules decide
    /// whether that is beside, in the main pane, or the leaf showing it).
    static func sessionDragItem(near view: UIView, chat: WorkspaceSessionNavTarget, name: String?) -> UIDragItem? {
        guard AdaptiveWidth.isWide(view.traitCollection),
              view.nearestViewController.map({ PaneHostController.containing($0) != nil }) == true else { return nil }
        let provider = NSItemProvider()
        provider.suggestedName = name
        let item = UIDragItem(itemProvider: provider)
        item.localObject = PaneDragPayload(chat: chat)
        return item
    }
}

extension Confirmation {
    /// "Delete Session?" with the deletion's full reach as its message.
    static func deleteSession(_ session: Session) -> Confirmation {
        Confirmation(
            title: String(localized: "Delete Session?"),
            message: "This permanently deletes SQLite session metadata, local pi JSONL trace files for this session, chat attachment copies under .pi/attachments/\(session.id), generated media attachments served by Oppi, this device's cached timeline copy, and its local message draft.",
            actionTitle: String(localized: "Delete Session")
        )
    }
}

/// One session-list entry, drawn the same in All Sessions and workspace lists:
/// the session row (one line for a pinned session, `SessionRowView.Layout`),
/// then its Thread strip or a link to the thread it belongs to. The collection owns the row-body tap (selection), the trailing swipes,
/// and the long-press menu (`SessionListRowMenus`). The row keeps its
/// accessibility activation. The strip folds the thread open and closed, and the
/// link opens the thread's root chat; each is a control of its own, so a swipe
/// on it cancels the tap. A child row listed under an open thread is an ordinary
/// row, one column in; a lead's own sessions, at any depth, fold into a card under
/// it and list, once it is open, as compact rows on one tree guide.
struct SessionListEntryConfiguration: UIContentConfiguration {
    let row: SessionListRowContent
    let display: SessionRowDisplay
    let themeID: ThemeID
    /// The list's server's icon cache, for saved-Agent Genmoji.
    let iconAssetCache: IconAssetCache?
    let actions: SessionListRowActions

    func makeContentView() -> any UIView & UIContentView {
        SessionListEntryContentView(configuration: self)
    }

    func updated(for state: any UIConfigurationState) -> Self {
        self
    }
}

final class SessionListEntryContentView: UIView, UIContentView {
    private let stack = UIStackView()
    private let rowView: SessionRowView
    /// One Thread control and the slot that carries it. Made on first use: most rows have neither.
    struct ThreadControl<Control: UIControl> {
        let control: Control
        /// The full-width slot the control sits in. The list hides the slot, so a hidden control
        /// takes the stack's spacing with it.
        let slot: UIView

        @MainActor var isShown: Bool { !slot.isHidden }
    }

    private var strip: ThreadControl<SessionThreadStripView>?
    private var link: ThreadControl<SessionThreadLinkView>?
    private var applied: SessionListEntryConfiguration
    /// Where the row starts: the list's margin plus the indent of a thread's child row.
    private var leadingConstraint: NSLayoutConstraint?
    /// The tree guide through a compact row's icon, from the lead's card above. Made on first use.
    private var guide: TreeGuide?
    /// The tree guide a lead with an open card drops from its icon to its rows. Made on first use.
    private var trunk: UIView?
    /// The row's vertical inset, top and bottom, set on each apply.
    private var verticalInsets: [NSLayoutConstraint] = []
    private var observers: [NSObjectProtocol] = []

    /// A guide line and its two possible ends: the cell's bottom, or the icon's center on the last row
    /// under its parent.
    struct TreeGuide {
        let line: UIView
        let toBottom: NSLayoutConstraint
        let toIcon: NSLayoutConstraint
    }

    var configuration: UIContentConfiguration {
        get { applied }
        set {
            guard let configuration = newValue as? SessionListEntryConfiguration else { return }
            apply(configuration)
        }
    }

    init(configuration: SessionListEntryConfiguration) {
        applied = configuration
        rowView = SessionRowView(combinesAccessibility: true, layout: configuration.row.rowLayout)
        super.init(frame: .zero)
        rowView.accessibilityTraits = .button
        rowView.onActivate = { [weak self] in
            guard let self else { return }
            applied.actions.open(applied.row.entry.session)
        }
        stack.axis = .vertical
        stack.alignment = .trailing
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(rowView)
        addSubview(stack)
        // The list's own leading and trailing margins; the vertical inset the
        // hosted SwiftUI rows had.
        directionalLayoutMargins = .zero
        preservesSuperviewLayoutMargins = true
        let margins = layoutMarginsGuide
        let leading = stack.leadingAnchor.constraint(equalTo: margins.leadingAnchor)
        leadingConstraint = leading
        // The cell is as tall as its content: stack views fit loosely, so a
        // tall proposed size would otherwise stretch them.
        let hug = heightAnchor.constraint(equalToConstant: 0)
        hug.priority = .defaultLow
        verticalInsets = [
            stack.topAnchor.constraint(equalTo: topAnchor),
            bottomAnchor.constraint(equalTo: stack.bottomAnchor),
        ]
        NSLayoutConstraint.activate(verticalInsets + [
            hug,
            leading,
            stack.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
        ])
        rowView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        // A thread's children move in past the wider column where they are, so a
        // deepened icon never leaves a child row hanging off its parent's grid.
        observers.append(NotificationCenter.default.addObserver(
            forName: AppPreferenceStore.Appearance.sessionIconSizeDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyIndent() }
        })
        // Settings › Session Rows › Row Detail: a compact row on screen shows the new detail where it is.
        if configuration.row.rowLayout == .compact {
            observers.append(NotificationCenter.default.addObserver(
                forName: AppPreferenceStore.Appearance.sessionRowDetailDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.apply(self.applied)
                }
            })
        }
        apply(configuration)
    }

    isolated deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// A Thread row under the row, on the row's grid: the control starts on the row's title column and
    /// ends on its trailing text column, so the strip reads as part of the row rather than a card
    /// beside it. The slot keeps the stack's spacing and hiding for it.
    private func addThreadControl<Control: UIControl>(
        _ control: Control,
        action: @escaping (SessionListEntryContentView) -> Void
    ) -> ThreadControl<Control> {
        control.addAction(UIAction { [weak self] _ in self.map(action) }, for: .touchUpInside)
        control.translatesAutoresizingMaskIntoConstraints = false
        let slot = SessionThreadRowSlot()
        slot.translatesAutoresizingMaskIntoConstraints = false
        slot.addSubview(control)
        stack.addArrangedSubview(slot)
        NSLayoutConstraint.activate([
            // The slot spans the row, so the stack can space and hide it; inside it the control sits on
            // the grid, and a touch beside the control reaches the row as a touch outside the slot does.
            slot.widthAnchor.constraint(equalTo: stack.widthAnchor),
            control.topAnchor.constraint(equalTo: slot.topAnchor),
            slot.bottomAnchor.constraint(equalTo: control.bottomAnchor),
            control.leadingAnchor.constraint(equalTo: rowView.textLeadingAnchor),
            control.trailingAnchor.constraint(equalTo: rowView.textTrailingAnchor),
        ])
        return ThreadControl(control: control, slot: slot)
    }

    static var verticalInset: CGFloat { 12 }
    /// A pinned row's one line keeps a standard row's height at the smallest icon.
    static var pinnedVerticalInset: CGFloat { 4 }
    static var compactVerticalInset: CGFloat { 5 }
    private static var guideWidth: CGFloat { 1.5 }

    /// A cell keeps this view only for a row of the same layout: the row view is
    /// built for one.
    func supports(_ configuration: any UIContentConfiguration) -> Bool {
        (configuration as? SessionListEntryConfiguration)?.row.rowLayout == applied.row.rowLayout
    }

    /// The separator starts under the title, past the identity icon.
    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        guard let cell = superview as? UICollectionViewListCell else { return }
        cell.separatorLayoutGuide.leadingAnchor.constraint(equalTo: rowView.textLeadingAnchor).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// A child row starts where its depth and the current icon size put it.
    private func applyIndent() {
        leadingConstraint?.constant = SessionRowIdentity.current.indent(forDepth: applied.row.entry.depth)
        setNeedsLayout()
    }

    private func apply(_ configuration: SessionListEntryConfiguration) {
        applied = configuration
        applyIndent()
        let inset = switch configuration.row.rowLayout {
        case .full: Self.verticalInset
        case .pinned: Self.pinnedVerticalInset
        case .compact: Self.compactVerticalInset
        }
        for constraint in verticalInsets { constraint.constant = inset }
        let row = configuration.row
        let entry = row.entry
        let session = entry.session
        let style = SessionRowStyle.for(configuration.themeID)
        let status = row.status(of: session)
        applyGuides(entry, color: style.colors.comment.withAlphaComponent(0.35))

        rowView.apply(
            SessionRowView.Content(
                presentation: row.presentation,
                lockBadge: row.lockBadge(of: session),
                hidesDetails: row.lockBadge(of: session) == .locked,
                isDurable: row.isDurable,
                callBadge: row.callBadge,
                hasPlaces: row.hasPlaces,
                projectIcon: row.projectIcon,
                compactDetail: AppPreferenceStore.Appearance.sessionRowDetail,
                showsUnseenOutcome: entry.depth == 0,
                tallies: row.tallies
            ),
            display: configuration.display,
            themeID: configuration.themeID,
            iconAssetCache: configuration.iconAssetCache
        )
        rowView.accessibilityIdentifier = "session.nav.\(session.id)"
        rowView.accessibilityValue = status.isBlocked && row.lockBadge(of: session) != .locked ? status.word(hasPlaces: row.hasPlaces) : ""

        if let thread = entry.thread {
            let strip = strip ?? addThreadControl(SessionThreadStripView()) { $0.toggleThread() }
            self.strip = strip
            strip.slot.setHiddenIfChanged(false)
            // A lead's card inside an open thread has an id of its own, so the top-level card keeps
            // `thread.nav.<root>`.
            let isBranch = entry.depth >= 1
            strip.control.accessibilityIdentifier = isBranch
                ? "thread.branch.\(thread.root.id)"
                : "thread.nav.\(thread.root.id)"
            // The strip counts and names no locked member, and those under a locked session are locked with it.
            let isLocked = { (member: Session) in row.lockBadge(of: member) == .locked }
            strip.control.apply(
                SessionThreadStripView.Content(
                    rollup: SessionThreadRollup(
                        root: thread.root, members: thread.members.filter { $0.id == thread.root.id || !isLocked($0) }
                    ),
                    askCounts: row.askCounts,
                    expiredFailures: row.expiredFailures,
                    hidesCost: thread.members.contains(where: isLocked),
                    isExpanded: entry.isExpanded,
                    isBranch: isBranch,
                    hasPlaces: row.hasPlaces
                ),
                display: configuration.display,
                style: style,
                iconAssetCache: configuration.iconAssetCache
            )
        } else {
            strip?.slot.setHiddenIfChanged(true)
        }

        if entry.thread == nil, let root = entry.outsideRoot {
            let link = link ?? addThreadControl(SessionThreadLinkView()) { $0.openRoot() }
            self.link = link
            link.slot.setHiddenIfChanged(false)
            link.control.apply(
                root: root,
                workspaceName: row.foreignWorkspaceNames[root.id],
                lockBadge: row.lockBadge(of: root),
                colors: style.colors
            )
            link.control.accessibilityIdentifier = "thread.link.\(session.id)"
        } else {
            link?.slot.setHiddenIfChanged(true)
        }
        var elements: [UIView] = [rowView]
        if let strip, strip.isShown { elements.append(strip.control) }
        if let link, link.isShown { elements.append(link.control) }
        accessibilityElements = elements
    }

    /// The tree guides, drawn behind the row: on a compact row, a line through its icon that continues the
    /// guide its lead drops, ending at the icon on the last row in that lead's card; on a lead whose card is
    /// open, a line from its icon down to its first listed row.
    private func applyGuides(_ entry: SessionListEntry, color: UIColor) {
        let showsGuide = entry.depth >= 2
        if showsGuide || guide != nil {
            let guide = guide ?? makeGuide()
            self.guide = guide
            guide.line.setHiddenIfChanged(!showsGuide)
            guide.line.backgroundColor = color
            guide.toBottom.isActive = !entry.isLastSibling
            guide.toIcon.isActive = entry.isLastSibling
        }
        let showsTrunk = entry.depth == 1 && entry.isExpanded && entry.thread != nil
        if showsTrunk || trunk != nil {
            let trunk = trunk ?? makeTrunk()
            self.trunk = trunk
            trunk.setHiddenIfChanged(!showsTrunk)
            trunk.backgroundColor = color
        }
    }

    private func makeGuideLine() -> UIView {
        let line = UIView()
        line.translatesAutoresizingMaskIntoConstraints = false
        line.isUserInteractionEnabled = false
        line.isAccessibilityElement = false
        insertSubview(line, at: 0)
        NSLayoutConstraint.activate([
            line.widthAnchor.constraint(equalToConstant: Self.guideWidth),
            line.centerXAnchor.constraint(equalTo: rowView.iconCenterXAnchor),
        ])
        return line
    }

    private func makeGuide() -> TreeGuide {
        let line = makeGuideLine()
        line.topAnchor.constraint(equalTo: topAnchor).isActive = true
        return TreeGuide(
            line: line,
            toBottom: line.bottomAnchor.constraint(equalTo: bottomAnchor),
            toIcon: line.bottomAnchor.constraint(equalTo: rowView.iconCenterYAnchor)
        )
    }

    private func makeTrunk() -> UIView {
        let line = makeGuideLine()
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: rowView.iconBottomAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        return line
    }

    private func toggleThread() {
        guard let root = applied.row.entry.thread?.root else { return }
        applied.actions.toggleThread(root)
    }

    private func openRoot() {
        guard let root = applied.row.entry.outsideRoot else { return }
        applied.actions.open(root)
    }
}

/// The slot a Thread control sits in, as an arranged subview of the row's stack. It spans the row so
/// the stack can space and hide it, and it lets a touch beside the control through to the cell, as a
/// touch on the row's margin did before the control had a slot: the row, not the slot, takes it.
final class SessionThreadRowSlot: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// One-line link under a session whose thread is rooted in another list, such
/// as another workspace or worktree. Styled like the Thread strip label.
final class SessionThreadLinkView: UIControl {
    private let stack = UIStackView()
    private let glyph = UIImageView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let lockLabel = UILabel()
    private let chevron = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityTraits = .button
        layer.cornerRadius = 8
        layer.cornerCurve = .continuous

        let font = UIFont.scaled(.caption1, .semibold)
        glyph.image = UIImage.scaledSymbol("bubble.left.and.bubble.right", style: .caption1, weight: .semibold)
        titleLabel.text = String(localized: "In thread")
        titleLabel.font = font
        detailLabel.font = UIFont.scaled(.caption1)
        detailLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chevron.image = UIImage.scaledSymbol("chevron.right", style: .caption1, weight: .semibold)
        for view in [glyph, titleLabel, lockLabel, chevron] as [UIView] {
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
            view.setContentHuggingPriority(.required, for: .horizontal)
        }
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 6
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        [glyph, titleLabel, detailLabel, lockLabel, SessionRowSpacer(minWidth: 4), chevron].forEach(stack.addArrangedSubview)
        addSubview(stack)
        let top = stack.topAnchor.constraint(equalTo: topAnchor, constant: 6)
        let bottom = bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: 6)
        NSLayoutConstraint.activate([
            top, bottom,
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            // Sits just under a row that opens chat; keep a comfortable target of its own.
            heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(
        root: Session,
        workspaceName: String?,
        lockBadge: ScopedLockState,
        colors: ComposerThemeColors
    ) {
        backgroundColor = colors.bgHighlight.withAlphaComponent(0.45)
        glyph.tintColor = colors.blue
        titleLabel.textColor = colors.blue
        detailLabel.text = (["· \(root.displayTitle)"] + [workspaceName].compactMap { $0 }).joined(separator: " · ")
        detailLabel.textColor = colors.comment
        SessionRowText.setLockBadge(lockBadge, on: lockLabel, color: colors.comment, key: root.id)
        chevron.tintColor = colors.comment
        accessibilityLabel = "In thread from \(root.displayTitle)" + (workspaceName.map { " in \($0)" } ?? "")
    }
}
