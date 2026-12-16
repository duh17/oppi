import UIKit

// MARK: - Fold row

/// What a session list's fold row says: an open thread's "N Stopped", which folds
/// its stopped members (`SessionThreadStoppedFold`), or Pinned's "N More", which
/// folds the pins past the first few (`SessionListPinned`). The folded rows list
/// after the fold row while it is open.
struct SessionListFoldRow: Equatable {
    let title: String
    let isOpen: Bool
    /// Indent level: one title column in for each, as a thread's child rows.
    let depth: Int
    let accessibilityIdentifier: String
    /// What activating it does, open and closed.
    let openHint: String
    let closedHint: String
    /// Whether the lead's tree guide continues through this fold while it is open.
    let continuesGuide: Bool

    /// The last row of an open thread. A stopped member is history, so it stays
    /// behind this row until asked for; the live members list above it. It counts its members as the thread
    /// card does: one that stopped on an error is an error ("2 Stopped · 1 Error"). When some stopped members
    /// list in live leads' cards, the row says "Other", so the thread card's stopped and error counts each
    /// read as this row's plus the leads' cards'.
    static func stoppedMembers(_ fold: SessionThreadStoppedFold, depth: Int) -> Self {
        var parts: [String] = []
        if fold.done > 0 {
            parts.append(String(localized: "\(fold.done) Done"))
        }
        // swiftlint:disable:next empty_count - SessionThreadStoppedFold.count is a tally, not a collection
        if fold.count > 0 {
            parts.append(fold.othersInCards
                ? String(localized: "\(fold.count) Other Stopped")
                : String(localized: "\(fold.count) Stopped"))
        }
        if fold.errors > 0 {
            parts.append(fold.errors == 1 ? String(localized: "1 Error") : String(localized: "\(fold.errors) Errors"))
        }
        let isCard = depth >= 2
        return Self(
            title: parts.joined(separator: " · "),
            isOpen: fold.isOpen,
            depth: depth,
            accessibilityIdentifier: "thread.stopped.\(fold.rootId)",
            openHint: isCard
                ? String(localized: "Hides the lead's stopped sessions")
                : String(localized: "Hides the thread's stopped sessions"),
            closedHint: isCard
                ? String(localized: "Shows the lead's stopped sessions")
                : String(localized: "Shows the thread's stopped sessions"),
            continuesGuide: isCard && fold.isOpen
        )
    }

    /// Pinned's row after its first pins, standing for the `count` pins past
    /// them; it starts on the pinned rows' title column.
    static func pinned(count: Int, isOpen: Bool) -> Self {
        Self(
            title: String(localized: "\(count) More"),
            isOpen: isOpen,
            depth: 1,
            accessibilityIdentifier: "workspace.sessionList.pinned.more",
            openHint: String(localized: "Hides the other pinned sessions"),
            closedHint: String(localized: "Shows the other pinned sessions"),
            continuesGuide: false
        )
    }
}

/// A fold row: the row's words and a chevron, folding its rows open and closed.
///
/// The row sits on the list's grid, not a card of its own: a thread's fold starts one title column
/// in for its depth, a lead card's fold on the compact rows' text column, and both end on the rows'
/// trailing text column, as an open thread's child rows do.
///
/// The whole row is one button. A touch and accessibility activation reach the
/// same list action, `toggle`, and the list owner keeps the open or closed
/// choice. The list never selects this row.
struct SessionListFoldConfiguration: UIContentConfiguration {
    let row: SessionListFoldRow
    let themeID: ThemeID
    let toggle: @MainActor () -> Void

    func makeContentView() -> any UIView & UIContentView {
        SessionListFoldContentView(configuration: self)
    }

    func updated(for state: any UIConfigurationState) -> Self {
        self
    }
}

final class SessionListFoldContentView: UIView, UIContentView {
    private let control = SessionListFoldControl()
    private let chevron = UIImageView()
    private let titleLabel = UILabel()
    private let guideLine = UIView()
    private var applied: SessionListFoldConfiguration
    private var leadingConstraint: NSLayoutConstraint?
    private var guideCenterConstraint: NSLayoutConstraint?
    private var separatorConstraint: NSLayoutConstraint?
    private weak var separatorCell: UICollectionViewListCell?
    private var identityObserver: NSObjectProtocol?

    var configuration: UIContentConfiguration {
        get { applied }
        set {
            guard let configuration = newValue as? SessionListFoldConfiguration else { return }
            apply(configuration)
        }
    }

    init(configuration: SessionListFoldConfiguration) {
        applied = configuration
        super.init(frame: .zero)
        control.onActivate = { [weak self] in
            self?.applied.toggle()
        }
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        chevron.setContentCompressionResistancePriority(.required, for: .horizontal)
        titleLabel.font = UIFont.scaled(.footnote, .semibold)
        titleLabel.adjustsFontForContentSizeCategory = true

        let stack = UIStackView(arrangedSubviews: [chevron, titleLabel])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 8
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        control.translatesAutoresizingMaskIntoConstraints = false
        control.addSubview(stack)
        guideLine.translatesAutoresizingMaskIntoConstraints = false
        guideLine.isUserInteractionEnabled = false
        guideLine.isAccessibilityElement = false
        guideLine.isHidden = true
        addSubview(guideLine)
        addSubview(control)

        directionalLayoutMargins = .zero
        preservesSuperviewLayoutMargins = true
        let margins = layoutMarginsGuide
        let leading = control.leadingAnchor.constraint(equalTo: margins.leadingAnchor)
        leadingConstraint = leading
        let guideCenter = guideLine.centerXAnchor.constraint(equalTo: control.leadingAnchor)
        guideCenterConstraint = guideCenter
        // A fixed gap above and below keeps the row apart from its neighbors. The horizontal inset
        // inside the card matches the strip's, so the two rows' words share a column.
        NSLayoutConstraint.activate([
            leading,
            control.trailingAnchor.constraint(
                equalTo: margins.trailingAnchor, constant: -SessionRowView.trailingTextInset
            ),
            control.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            bottomAnchor.constraint(equalTo: control.bottomAnchor, constant: 4),
            stack.topAnchor.constraint(equalTo: control.topAnchor, constant: 10),
            control.bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: control.leadingAnchor, constant: 8),
            control.trailingAnchor.constraint(greaterThanOrEqualTo: stack.trailingAnchor, constant: 8),
            guideLine.widthAnchor.constraint(equalToConstant: 1.5),
            guideCenter,
            guideLine.topAnchor.constraint(equalTo: topAnchor),
            guideLine.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        // A bigger icon widens the column the fold indents by, where the row is.
        identityObserver = NotificationCenter.default.addObserver(
            forName: AppPreferenceStore.Appearance.sessionIconSizeDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyIndent() }
        }
        apply(configuration)
    }

    isolated deinit {
        if let identityObserver {
            NotificationCenter.default.removeObserver(identityObserver)
        }
    }

    /// A thread-level fold starts where a row at its depth does. A card's fold starts on the compact rows'
    /// text column, clear of the lead's tree guide, and its guide continues that line.
    private func applyIndent() {
        let identity = SessionRowIdentity.current
        let compact = identity.scaled(SessionRowIdentity.compactScale)
        let isCard = applied.row.depth >= 2
        leadingConstraint?.constant = isCard
            ? identity.indent(forDepth: 2) + compact.textInset
            : identity.indent(forDepth: applied.row.depth)
        guideCenterConstraint?.constant = compact.columnWidth / 2 - compact.textInset
        setNeedsLayout()
    }

    /// A card's fold aligns its separator with the compact rows' text column; a thread-level fold keeps the
    /// separator it has always had.
    private func updateSeparator() {
        guard let cell = superview as? UICollectionViewListCell else { return }
        if separatorCell !== cell {
            separatorConstraint?.isActive = false
            separatorConstraint = nil
            separatorCell = cell
        }
        if applied.row.depth >= 2 {
            if separatorConstraint == nil {
                let constraint = cell.separatorLayoutGuide.leadingAnchor.constraint(equalTo: control.leadingAnchor)
                constraint.isActive = true
                separatorConstraint = constraint
            }
        } else {
            separatorConstraint?.isActive = false
            separatorConstraint = nil
        }
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        updateSeparator()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Everything the row shows or announces is set here, so a reused cell keeps nothing of
    /// its last fold: identifier, label, value, hint, and indent.
    private func apply(_ configuration: SessionListFoldConfiguration) {
        applied = configuration
        let row = configuration.row
        let style = SessionRowStyle.for(configuration.themeID)
        let colors = style.colors
        applyIndent()
        updateSeparator()
        guideLine.backgroundColor = colors.comment.withAlphaComponent(0.35)
        guideLine.isHidden = !row.continuesGuide
        control.backgroundColor = colors.bgHighlight.withAlphaComponent(0.45)
        chevron.image = UIImage.scaledSymbol(
            row.isOpen ? "chevron.down" : "chevron.right", style: .caption1, weight: .semibold
        )
        chevron.tintColor = colors.comment
        titleLabel.text = row.title
        titleLabel.textColor = colors.comment

        control.accessibilityIdentifier = row.accessibilityIdentifier
        control.accessibilityLabel = row.title
        control.accessibilityValue = row.isOpen ? String(localized: "Expanded") : String(localized: "Collapsed")
        control.accessibilityHint = row.isOpen ? row.openHint : row.closedHint
        accessibilityElements = [control]
    }
}

/// The row's button: a touch inside it and accessibility activation both run `onActivate`.
final class SessionListFoldControl: UIControl {
    var onActivate: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityTraits = .button
        layer.cornerRadius = 8
        layer.cornerCurve = .continuous
        addAction(UIAction { [weak self] _ in self?.onActivate?() }, for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }

    override func accessibilityActivate() -> Bool {
        onActivate?()
        return true
    }
}
