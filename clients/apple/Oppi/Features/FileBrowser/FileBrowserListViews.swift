import UIKit

/// The breadcrumb row of `FileBrowserViewController`: the root label, then
/// each folder down to the current one. An ancestor jumps back to that
/// folder. The row scrolls sideways and shows the current folder first.
final class FileBrowserBreadcrumbCell: UICollectionViewListCell {
    struct Segment: Equatable {
        let label: String
        let depth: Int
    }

    private let scrollView = UIScrollView()
    /// Buttons and the chevrons between them, laid out by hand at their
    /// natural widths from the leading edge.
    private var pieces: [UIView] = []
    private var shown: [Segment] = []
    private var shownDepth = -1
    private var needsScrollToEnd = false
    private var insetConstraints: [NSLayoutConstraint] = []
    private let heightConstraint: NSLayoutConstraint
    private var onNavigate: ((Int) -> Void)?

    private static let spacing: CGFloat = 2
    private static let verticalPadding: CGFloat = 2

    override init(frame: CGRect) {
        heightConstraint = scrollView.heightAnchor.constraint(equalToConstant: 0)
        super.init(frame: frame)
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(scrollView)
        insetConstraints = [
            scrollView.topAnchor.constraint(equalTo: contentView.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            contentView.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
        ]
        // Below required so the list's fitting height never conflicts.
        heightConstraint.priority = .init(999)
        NSLayoutConstraint.activate(insetConstraints + [heightConstraint])
        // The path is navigation, not one element.
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        segments: [Segment],
        currentDepth: Int,
        insets: NSDirectionalEdgeInsets,
        palette: ThemePalette,
        onNavigate: @escaping (Int) -> Void
    ) {
        self.onNavigate = onNavigate
        insetConstraints[0].constant = insets.top
        insetConstraints[1].constant = insets.leading
        insetConstraints[2].constant = insets.trailing
        insetConstraints[3].constant = insets.bottom
        var background = UIBackgroundConfiguration.clear()
        background.backgroundColor = .clear
        backgroundConfiguration = background
        guard segments != shown || currentDepth != shownDepth else {
            // Same path: a theme change still recolors it.
            applyColors(palette)
            return
        }
        shown = segments
        shownDepth = currentDepth
        for view in pieces {
            view.removeFromSuperview()
        }
        pieces = []
        var buttons: [UIButton] = []
        for (index, segment) in segments.enumerated() {
            if index > 0 {
                let chevron = Self.makeChevron()
                scrollView.addSubview(chevron)
                pieces.append(chevron)
            }
            let isCurrent = segment.depth == currentDepth
            var configuration = UIButton.Configuration.plain()
            var title = AttributedString(segment.label)
            title.font = Self.font(.caption1, isCurrent ? .semibold : .medium)
            configuration.attributedTitle = title
            configuration.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
            let depth = segment.depth
            let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
                guard depth < currentDepth else { return }
                self?.onNavigate?(depth)
            })
            scrollView.addSubview(button)
            pieces.append(button)
            buttons.append(button)
        }
        accessibilityElements = buttons
        applyColors(palette)
        heightConstraint.constant = (pieces.map { $0.intrinsicContentSize.height }.max() ?? 0)
            + Self.verticalPadding * 2
        needsScrollToEnd = true
        setNeedsLayout()
    }

    /// The current folder in the theme's blue, ancestors and chevrons in its
    /// comment color.
    private func applyColors(_ palette: ThemePalette) {
        let current = palette.ui.blue
        let ancestor = palette.ui.comment
        let chevron = ancestor.withAlphaComponent(0.5)
        var segmentIndex = 0
        for piece in pieces {
            if let image = piece as? UIImageView {
                image.tintColor = chevron
                continue
            }
            guard let button = piece as? UIButton, var configuration = button.configuration,
                  shown.indices.contains(segmentIndex) else { continue }
            let isCurrent = shown[segmentIndex].depth == shownDepth
            segmentIndex += 1
            configuration.attributedTitle?.foregroundColor = isCurrent ? current : ancestor
            button.configuration = configuration
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The scroll view's frame first: Auto Layout sets it in the content
        // view's pass, after this one.
        contentView.layoutIfNeeded()
        let height = scrollView.bounds.height
        var x: CGFloat = 0
        for (index, piece) in pieces.enumerated() {
            let size = piece.intrinsicContentSize
            if index > 0 { x += Self.spacing }
            piece.frame = CGRect(x: x, y: ((height - size.height) / 2).rounded(), width: size.width, height: size.height)
            x += size.width
        }
        scrollView.contentSize = CGSize(width: x, height: height)
        guard needsScrollToEnd, scrollView.bounds.width > 0 else { return }
        needsScrollToEnd = false
        // The current folder, at the end, stays in view.
        scrollView.contentOffset = CGPoint(x: max(0, x - scrollView.bounds.width), y: 0)
    }

    /// What stands between two folders of a path.
    static func makeChevron() -> UIImageView {
        let chevron = UIImageView(image: UIImage(
            systemName: "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(font: font(.caption2, .semibold))
        ))
        chevron.contentMode = .center
        chevron.isAccessibilityElement = false
        return chevron
    }

    static func font(_ style: UIFont.TextStyle, _ weight: UIFont.Weight) -> UIFont {
        let descriptor = UIFontDescriptor.preferredFontDescriptor(withTextStyle: style)
            .addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight.rawValue]])
        return UIFont(descriptor: descriptor, size: 0)
    }
}

/// The search field at the top of the tree column (regular width), where the
/// navigation bar's search would sit above the open file instead.
final class FileBrowserColumnSearchField: UIView {
    let textField = UITextField()
    /// The clear button emptied the field.
    var onClear: (() -> Void)?
    /// The person picked another search scope (`setScopes`).
    var onScopeChange: ((Int) -> Void)?
    private let icon = UIImageView(image: UIImage(systemName: "magnifyingglass"))
    private let clearButton = UIButton(type: .system)
    /// Everywhere / this folder, under the field while a search runs below
    /// the root, as the bar search's scope bar.
    private let scopeControl = UISegmentedControl()

    override init(frame: CGRect) {
        super.init(frame: frame)
        textField.placeholder = String(localized: "Search files")
        textField.autocapitalizationType = .none
        textField.autocorrectionType = .no
        textField.spellCheckingType = .no
        textField.returnKeyType = .search
        textField.font = UIFont.preferredFont(forTextStyle: .body)
        textField.adjustsFontForContentSizeCategory = true
        textField.addAction(UIAction { [weak self] _ in self?.syncClearButton() }, for: .editingChanged)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.isAccessibilityElement = false
        clearButton.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
        clearButton.accessibilityLabel = String(localized: "Clear file search")
        clearButton.setContentHuggingPriority(.required, for: .horizontal)
        clearButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            textField.text = ""
            syncClearButton()
            onClear?()
        }, for: .primaryActionTriggered)
        let row = UIStackView(arrangedSubviews: [icon, textField, clearButton])
        row.axis = .horizontal
        row.spacing = 8
        // The text field's natural height sets the row's, so the field keeps
        // it and the list below takes the rest of the column.
        row.alignment = .fill
        textField.setContentHuggingPriority(.required, for: .vertical)
        textField.setContentCompressionResistancePriority(.required, for: .vertical)
        icon.contentMode = .center
        for view in [icon, clearButton] {
            view.setContentHuggingPriority(.defaultLow, for: .vertical)
        }
        scopeControl.accessibilityIdentifier = "fileBrowser.searchScope"
        scopeControl.isHidden = true
        scopeControl.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            onScopeChange?(scopeControl.selectedSegmentIndex)
        }, for: .valueChanged)
        let column = UIStackView(arrangedSubviews: [row, scopeControl])
        column.axis = .vertical
        column.spacing = 8
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
        ])
        syncClearButton()
    }

    /// The scope buttons (nil hides them) and the chosen one, without
    /// echoing back as a change.
    func setScopes(_ titles: [String]?, selected: Int) {
        let current = (0..<scopeControl.numberOfSegments).map { scopeControl.titleForSegment(at: $0) ?? "" }
        if current != (titles ?? []) {
            scopeControl.removeAllSegments()
            for (index, title) in (titles ?? []).enumerated() {
                scopeControl.insertSegment(withTitle: title, at: index, animated: false)
            }
        }
        scopeControl.isHidden = titles == nil
        if let titles, titles.indices.contains(selected), scopeControl.selectedSegmentIndex != selected {
            scopeControl.selectedSegmentIndex = selected
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The screen's search text, without echoing back as an edit.
    func setText(_ text: String) {
        guard (textField.text ?? "") != text else { return }
        textField.text = text
        syncClearButton()
    }

    func apply(_ palette: ThemePalette) {
        let comment = palette.ui.comment
        icon.tintColor = comment
        clearButton.tintColor = comment
        textField.textColor = palette.ui.fg
        textField.attributedPlaceholder = NSAttributedString(
            string: String(localized: "Search files"),
            attributes: [.foregroundColor: comment]
        )
    }

    private func syncClearButton() {
        clearButton.isHidden = (textField.text ?? "").isEmpty
    }
}

// MARK: - Rows

struct FileBrowserDirectoryRow: Equatable {
    let name: String
    /// Git reports a change somewhere below it.
    let hasChanges: Bool
    let showsChevron: Bool
    let column: Bool
}

struct FileBrowserFileRow: Equatable {
    let name: String
    let size: String
    let modified: String
    let isRecent: Bool
    let mark: FileBrowserChangeMark?
    let column: Bool
    let isSelected: Bool
}

struct FileBrowserResultRow: Equatable {
    struct HighlightRun: Equatable {
        let text: String
        let isMatch: Bool
    }

    let name: String
    let directory: String?
    let highlights: [HighlightRun]
    let mark: FileBrowserChangeMark?
    let column: Bool
    let isSelected: Bool
}

/// How the File Browser's rows draw: the tree column's row, a listing
/// row's icon, change dots and colors, and match highlights. Pure functions
/// of their inputs and the theme's palette.
@MainActor
enum FileBrowserRowStyle {
    /// A file's icon as a listing row draws it (a pin row too).
    static func setListIcon(_ icon: FileIcon, on content: inout UIListContentConfiguration) {
        content.image = icon.uiImage(pointSize: 12)
        content.imageProperties.tintColor = icon.color
        content.imageProperties.maximumSize = CGSize(width: 20, height: 20)
        content.imageProperties.reservedLayoutSize = CGSize(width: 24, height: 24)
    }

    /// A row of the tree column: icon, name over its detail, trailing time,
    /// and the selected file's rounded wash.
    static func configureTreeRow(
        _ cell: UICollectionViewListCell,
        palette: ThemePalette,
        image: UIImage?,
        tint: UIColor,
        title: NSAttributedString,
        subtitle: NSAttributedString?,
        trailingText: String?,
        trailingColor: UIColor,
        changeDot: UICellAccessory? = nil,
        showsChevron: Bool,
        isSelected: Bool
    ) {
        let blue = palette.ui.blue
        let comment = palette.ui.comment
        var content = UIListContentConfiguration.subtitleCell()
        content.image = image
        content.imageProperties.tintColor = isSelected ? blue : tint
        content.imageProperties.reservedLayoutSize = CGSize(width: 22, height: 22)
        content.imageToTextPadding = 10
        content.attributedText = title
        content.textProperties.numberOfLines = 1
        content.textProperties.lineBreakMode = .byTruncatingMiddle
        content.secondaryAttributedText = subtitle
        content.secondaryTextProperties.font = UIFont.scaledMonospaced(.caption2)
        content.secondaryTextProperties.color = comment
        content.secondaryTextProperties.numberOfLines = 1
        content.secondaryTextProperties.lineBreakMode = .byTruncatingMiddle
        content.textToSecondaryTextVerticalPadding = 2
        content.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10)
        cell.contentConfiguration = content
        var accessories: [UICellAccessory] = changeDot.map { [$0] } ?? []
        if let trailingText {
            accessories.append(.label(
                text: trailingText,
                options: .init(tintColor: trailingColor, font: UIFont.preferredFont(forTextStyle: .caption2))
            ))
        }
        if showsChevron {
            let chevron = UIImageView(image: UIImage(systemName: "chevron.right"))
            chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: FileBrowserBreadcrumbCell.font(.caption2, .bold))
            chevron.tintColor = comment.withAlphaComponent(0.7)
            accessories.append(.customView(configuration: .init(customView: chevron, placement: .trailing())))
        }
        cell.accessories = accessories
        let fill = blue.withAlphaComponent(0.16)
        let stroke = blue.withAlphaComponent(0.36)
        let pressed = palette.ui.fg.withAlphaComponent(0.06)
        cell.configurationUpdateHandler = { cell, cellState in
            var background = UIBackgroundConfiguration.clear()
            background.cornerRadius = 14
            if isSelected {
                background.backgroundColor = fill
                background.strokeColor = stroke
                background.strokeWidth = 1
            } else if cellState.isHighlighted {
                background.backgroundColor = pressed
            }
            cell.backgroundConfiguration = background
        }
    }

    static func highlightedName(_ result: FileBrowserResultRow, palette: ThemePalette) -> NSAttributedString {
        let text = NSMutableAttributedString()
        let plain: [NSAttributedString.Key: Any] = [
            .font: UIFont.preferredFont(forTextStyle: .body),
            .foregroundColor: palette.ui.fg,
        ]
        let matched: [NSAttributedString.Key: Any] = [
            .font: FileBrowserBreadcrumbCell.font(.body, .bold),
            .foregroundColor: palette.ui.yellow,
        ]
        for run in result.highlights {
            text.append(NSAttributedString(string: run.text, attributes: run.isMatch ? matched : plain))
        }
        return text
    }

    /// The file name split into matched and unmatched runs. Match positions
    /// index the full path's unicode scalars; only the name's are shown.
    static func fileNameHighlights(fileName: String, fullPath: String, positions: [Int]) -> [FileBrowserResultRow.HighlightRun] {
        let nameScalars = Array(fileName.unicodeScalars)
        let nameStart = fullPath.unicodeScalars.count - nameScalars.count
        let matches = Set(positions.filter { $0 >= nameStart }.map { $0 - nameStart })
        var runs: [FileBrowserResultRow.HighlightRun] = []
        var index = 0
        while index < nameScalars.count {
            let isMatch = matches.contains(index)
            var end = index
            while end + 1 < nameScalars.count, matches.contains(end + 1) == isMatch {
                end += 1
            }
            runs.append(FileBrowserResultRow.HighlightRun(
                text: String(String.UnicodeScalarView(nameScalars[index...end])),
                isMatch: isMatch
            ))
            index = end + 1
        }
        return runs
    }

    /// A changed file's dot, by how Git changed it; a folder's dimmer one.
    static func changeDot(_ color: UIColor, diameter: CGFloat) -> UICellAccessory {
        // A cell accessory's custom view is sized by its frame: UIKit
        // refuses one that sizes itself with constraints.
        let dot = UIView(frame: CGRect(x: 0, y: 0, width: diameter, height: diameter))
        dot.backgroundColor = color
        dot.layer.cornerRadius = diameter / 2
        dot.isAccessibilityElement = false
        return .customView(configuration: .init(
            customView: dot,
            placement: .trailing(),
            reservedLayoutWidth: .custom(diameter),
            maintainsFixedSize: true
        ))
    }

    static func markColor(_ kind: FileBrowserChangeMark.Kind, palette: ThemePalette) -> UIColor {
        switch kind {
        case .added: palette.ui.diffAdded
        case .modified: palette.ui.orange
        case .deleted, .conflicted: palette.ui.diffRemoved
        case .renamed: palette.ui.purple
        }
    }

    /// The size, then Git's line counts in their diff colors.
    static func detailLine(
        size: String,
        mark: FileBrowserChangeMark?,
        palette: ThemePalette,
        font: UIFont
    ) -> NSAttributedString? {
        let comment = palette.ui.comment
        let text = NSMutableAttributedString(string: size, attributes: [.font: font, .foregroundColor: comment])
        func append(_ string: String, _ color: UIColor) {
            if text.length > 0 { text.append(NSAttributedString(string: "  ", attributes: [.font: font])) }
            text.append(NSAttributedString(string: string, attributes: [
                .font: UIFont.scaled(.caption2, monospacedDigits: true),
                .foregroundColor: color,
            ]))
        }
        if let added = mark?.addedLines, added > 0 { append("+\(added)", palette.ui.diffAdded) }
        if let removed = mark?.removedLines, removed > 0 { append("\u{2212}\(removed)", palette.ui.diffRemoved) }
        return text.length > 0 ? text : nil
    }

    static func treeSymbol(_ name: String) -> UIImage? {
        UIImage(
            systemName: name,
            withConfiguration: UIImage.SymbolConfiguration(font: FileBrowserBreadcrumbCell.font(.body, .semibold))
        )
    }
}
