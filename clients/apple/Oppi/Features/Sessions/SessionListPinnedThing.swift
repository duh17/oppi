import UIKit

// A pinned thing's row in a session list's Pinned section, beside the pinned chats' one-line rows: a symbol
// in the chats' icon column, the name, and what it is where a chat has its status. Its tap, menu and swipe
// are the pin's own (`PinsSection`).

extension PinsSection {
    func configureThing(_ cell: UICollectionViewListCell, row: Row, palette: ThemePalette) {
        cell.contentConfiguration = PinnedThingConfiguration(
            title: row.title, isLocked: row.isLocked, isEditing: row.isEditing, key: row.key, detail: row.detail, symbol: row.symbol, iconSide: SessionRowIdentity.current.side,
            tint: row.isGone ? palette.ui.comment : palette.ui.blue, color: row.isGone ? palette.ui.comment : palette.ui.fg,
            detailColor: palette.ui.comment
        )
        cell.accessories = []
        decorate(cell, row: row, palette: palette, showsLock: false)
    }
}

private struct PinnedThingConfiguration: UIContentConfiguration {
    let title: String
    let isLocked: Bool
    let isEditing: Bool
    let key: String
    let detail: String?
    let symbol: String
    let iconSide: CGFloat
    let tint: UIColor
    let color: UIColor
    let detailColor: UIColor

    func makeContentView() -> any UIView & UIContentView { PinnedThingContentView(self) }
    func updated(for state: any UIConfigurationState) -> Self { self }
}

/// On the grid of a pinned chat's row (`SessionListEntryContentView`), and as high: a list's own content
/// view has other margins in Edit mode and a height of its own.
private final class PinnedThingContentView: UIView, UIContentView {
    private let icon = UIImageView()
    private let title = UILabel()
    private let detail = UILabel()
    /// After the name, where a chat has it.
    private let lock = UILabel()
    private lazy var column = icon.widthAnchor.constraint(equalToConstant: 0)
    private lazy var height = icon.heightAnchor.constraint(equalToConstant: 0)
    private lazy var trailing = layoutMarginsGuide.trailingAnchor.constraint(equalTo: line.trailingAnchor)
    private let line = UIStackView()
    private weak var separated: UICollectionViewListCell?

    var configuration: any UIContentConfiguration {
        didSet { apply() }
    }

    init(_ configuration: PinnedThingConfiguration) {
        self.configuration = configuration
        super.init(frame: .zero)
        directionalLayoutMargins = .zero
        preservesSuperviewLayoutMargins = true
        icon.contentMode = .center
        icon.preferredSymbolConfiguration = .init(textStyle: .body)
        title.font = .scaled(.body)
        detail.font = .scaled(.caption1)
        for label in [title, detail] { label.adjustsFontForContentSizeCategory = true }
        detail.setContentCompressionResistancePriority(.required, for: .horizontal)
        for view in [title, lock] { view.setContentHuggingPriority(.defaultHigh, for: .horizontal) }
        lock.setContentCompressionResistancePriority(.required, for: .horizontal)
        detail.setContentHuggingPriority(.required, for: .horizontal)
        for view in [icon, title, lock, UIView(), detail] { line.addArrangedSubview(view) }
        line.alignment = .center
        line.spacing = SessionRowIdentity.spacing
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        let inset = SessionListEntryContentView.pinnedVerticalInset
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
            trailing,
            line.topAnchor.constraint(equalTo: topAnchor, constant: inset),
            bottomAnchor.constraint(equalTo: line.bottomAnchor, constant: inset),
            column, height,
        ])
        apply()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func apply() {
        guard let shown = configuration as? PinnedThingConfiguration else { return }
        icon.image = UIImage(systemName: shown.symbol)
        icon.tintColor = shown.tint
        title.text = shown.title
        title.textColor = shown.color
        SessionRowText.setLockBadge(shown.isLocked ? .locked : .none, on: lock, color: shown.detailColor, key: shown.key)
        detail.text = shown.detail
        detail.textColor = shown.detailColor
        detail.isHidden = shown.detail == nil
        // Where a chat's status ends; clear of the handle in Edit mode.
        trailing.constant = shown.isEditing ? 12 : 4
        column.constant = SessionRowIdentity.current.columnWidth
        height.constant = shown.iconSide + Self.slack
    }

    /// A chat's row leaves its circle this much room above and below together.
    private static let slack: CGFloat = 4

    /// The separator starts under the title, as a chat's does.
    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        guard let cell = superview as? UICollectionViewListCell, cell !== separated else { return }
        separated = cell
        cell.separatorLayoutGuide.leadingAnchor.constraint(equalTo: title.leadingAnchor).isActive = true
    }
}
