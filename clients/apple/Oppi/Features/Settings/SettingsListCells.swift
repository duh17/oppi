import UIKit

/// A settings navigation row: an optional accent symbol or an entity's artwork
/// (`EntityIcon`: a workspace, an Agent, a model's provider), a Title Case title
/// in the theme's title color, an optional current-value summary, and the system
/// disclosure chevron. The whole row is one button, so a tap, a VoiceOver
/// activation, and `app.buttons[id]` all run the row's push. Without a symbol
/// or artwork the title starts at the row's margin. The value sits beside the
/// title when both fit on one line, and under it when they do not (a long
/// summary, or a large text size), so neither is squeezed. Optional `detail`
/// lines (where the value sends data, a note) sit under both and wrap.
final class SettingsIndexRowCell: UICollectionViewListCell {
    /// The row's leading mark: a symbol in the kit's accent, or an entity's
    /// artwork (`EntityIcon.image(_:size:)`), which brings its own color.
    enum Image {
        case symbol(String)
        case artwork(UIImage)
    }

    private let button = SettingsRowButton(type: .system)
    private let iconView = UIImageView()
    /// The title-and-value line, then the detail lines under it.
    private let column = UIStackView()
    private let textStack = UIStackView()
    private let titleLabel = UILabel()
    private let valueLabel = UILabel()
    private let detailLabel = UILabel()
    private var stackAfterIcon: NSLayoutConstraint?
    private var stackAtMargin: NSLayoutConstraint?
    private var isSideBySide = true

    private static let iconWidth: CGFloat = 24
    private static let iconSpacing: CGFloat = 12
    /// The gap between the title and the value, beside or under it.
    private static let textSpacing: CGFloat = 8
    private static let stackedSpacing: CGFloat = 2
    private static let detailSpacing: CGFloat = 3

    override init(frame: CGRect) {
        super.init(frame: frame)
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(valueLabel)
        column.axis = .vertical
        column.spacing = Self.detailSpacing
        column.addArrangedSubview(textStack)
        column.addArrangedSubview(detailLabel)
        detailLabel.font = .preferredFont(forTextStyle: .subheadline)
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.numberOfLines = 0
        detailLabel.isHidden = true
        for view in [iconView, column, button] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }
        // The system highlight is the cell's own: it fills the whole row and
        // keeps the card's corners, which a content-view fill cannot.
        button.onHighlight = { [weak self] in self?.isHighlighted = $0 }
        iconView.contentMode = .scaleAspectFit
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        valueLabel.font = .preferredFont(forTextStyle: .body)
        valueLabel.adjustsFontForContentSizeCategory = true
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)
        arrange(sideBySide: true, force: true)
        button.accessibilityTraits = .button
        // The labels paint the row; the button above them is its one accessible
        // element, so the row reads as a single control.
        accessibilityElements = [button]
        // One of the two text starts is active, by whether the row has a symbol.
        let afterIcon = column.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: Self.iconSpacing)
        stackAfterIcon = afterIcon
        stackAtMargin = column.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor)
        NSLayoutConstraint.activate([
            afterIcon,
            iconView.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            iconView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: Self.iconWidth),
            column.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            column.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            column.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: 12),
            column.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -12),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            button.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            button.topAnchor.constraint(equalTo: contentView.topAnchor),
            button.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            // A grouped list's separator starts where the row's title does.
            separatorLayoutGuide.leadingAnchor.constraint(equalTo: column.leadingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// A disabled row cannot open: its title is dimmed, it has no chevron, and
    /// `value` is where it says why ("No server paired").
    ///
    /// `image` is the row's leading mark: an accent symbol
    /// (`UIImage(systemName:)`), or an entity's artwork (`EntityIcon`), which
    /// takes the icon slot. `detail` is the lines under the title and value.
    func configure(
        title: String,
        image: Image?,
        value: String?,
        detail: String? = nil,
        valueNeedsAttention: Bool = false,
        identifier: String,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) {
        let style = SettingsStyle.current
        iconView.image = switch image {
        case .symbol(let name): UIImage(systemName: name)
        case .artwork(let artwork): artwork
        case nil: nil
        }
        iconView.isHidden = image == nil
        stackAfterIcon?.isActive = image != nil
        stackAtMargin?.isActive = image == nil
        iconView.tintColor = style.accent
        titleLabel.text = title
        titleLabel.textColor = isEnabled ? style.title : style.title.withAlphaComponent(0.4)
        iconView.tintColor = isEnabled ? style.accent : style.accent.withAlphaComponent(0.4)
        valueLabel.text = value
        // A value that asks for something ("Needs setup") is drawn in the warning color.
        valueLabel.textColor = valueNeedsAttention ? style.warning : style.value
        valueLabel.isHidden = value == nil
        detailLabel.text = detail
        detailLabel.textColor = style.value
        detailLabel.isHidden = detail == nil
        accessories = isEnabled ? [.disclosureIndicator()] : []
        button.isEnabled = isEnabled
        button.accessibilityTraits = isEnabled ? .button : [.button, .notEnabled]
        button.accessibilityIdentifier = identifier
        button.accessibilityLabel = title
        let spoken = [value, detail].compactMap { $0 }.joined(separator: ", ")
        button.accessibilityValue = spoken.isEmpty ? nil : spoken
        button.setTapAction(action)
        setNeedsLayout()
    }

    /// The value sits beside the title when both fit on one line in the text
    /// stack as laid out, and under it otherwise. The stack's width is the same
    /// either way (its leading and trailing edges are pinned), so the choice
    /// cannot flip back and forth.
    private func updateArrangement() {
        guard !valueLabel.isHidden, textStack.bounds.width > 0 else {
            arrange(sideBySide: true)
            return
        }
        func lineWidth(_ label: UILabel) -> CGFloat {
            ((label.text ?? "") as NSString).size(withAttributes: [.font: label.font as Any]).width
        }
        let needed = lineWidth(titleLabel) + Self.textSpacing + lineWidth(valueLabel)
        arrange(sideBySide: needed <= textStack.bounds.width)
    }

    private func arrange(sideBySide: Bool, force: Bool = false) {
        guard force || sideBySide != isSideBySide else { return }
        isSideBySide = sideBySide
        textStack.axis = sideBySide ? .horizontal : .vertical
        // Stacked labels take the stack's full width: at `.leading` a title
        // keeps the width it was squeezed to beside a long value and wraps.
        textStack.alignment = sideBySide ? .center : .fill
        textStack.spacing = sideBySide ? Self.textSpacing : Self.stackedSpacing
        valueLabel.textAlignment = sideBySide ? .right : .natural
        valueLabel.numberOfLines = sideBySide ? 1 : 0
        // A stacked value wraps, so it gives way before the title does.
        valueLabel.setContentCompressionResistancePriority(sideBySide ? .required : .defaultLow, for: .horizontal)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let before = isSideBySide
        updateArrangement()
        if before != isSideBySide { super.layoutSubviews() }
    }

    /// The row is laid out at the width it will have before its height is
    /// measured, so the choice between beside and under uses the real width.
    override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        if bounds.width != layoutAttributes.size.width {
            bounds.size.width = layoutAttributes.size.width
        }
        layoutIfNeeded()
        updateArrangement()
        layoutIfNeeded()
        return super.preferredLayoutAttributesFitting(layoutAttributes)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        button.setTapAction(nil)
        button.accessibilityIdentifier = nil
        button.accessibilityLabel = nil
        button.accessibilityValue = nil
        iconView.image = nil
        titleLabel.text = nil
        valueLabel.text = nil
        detailLabel.text = nil
        isHighlighted = false
    }
}

/// A row's overlay button. It is transparent over the row's labels, so the
/// cell's own highlight never fires; this hands the press to the cell, which
/// paints the pressed fill.
final class SettingsRowButton: UIButton {
    var onHighlight: ((Bool) -> Void)?
    private var tapAction: UIAction?

    /// The row's tap, replacing the one a reused cell had; `nil` clears it.
    func setTapAction(_ handler: (() -> Void)?) {
        if let tapAction {
            removeAction(tapAction, for: .touchUpInside)
            self.tapAction = nil
        }
        guard let handler else { return }
        let action = UIAction { _ in handler() }
        tapAction = action
        addAction(action, for: .touchUpInside)
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            onHighlight?(isHighlighted)
        }
    }
}

/// One choice in a menu row's menu: its title, optional artwork (`EntityIcon`,
/// drawn always-original so the menu keeps its colors), and whether it is the
/// choice the row shows.
struct SettingsMenuOption {
    var title: String
    var subtitle: String?
    var image: UIImage?
    var selected: Bool
    var isEnabled: Bool
    var action: () -> Void

    init(
        title: String,
        subtitle: String? = nil,
        image: UIImage? = nil,
        selected: Bool = false,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.image = image
        self.selected = selected
        self.isEnabled = isEnabled
        self.action = action
    }
}

/// A choice row: an optional leading artwork (`EntityIcon`), the title in the
/// theme's title color and the current choice (in the accent color, with the
/// up/down mark a pop-up button shows), and the whole row one button whose menu
/// lists the choices with a checkmark on the current one. Like
/// `SettingsIndexRowCell`, the labels paint the row and the button is its one
/// accessible element, so a tap, a VoiceOver activation, and `app.buttons[id]`
/// all open the menu. The choice sits beside the title when both fit on one
/// line, and under it when they do not (a long choice, or a large text size),
/// where it wraps instead of running off the row.
///
/// The menu's rows are built when it opens (`UIDeferredMenuElement`), so
/// artwork that arrives after the first pass is in the row's next menu, and a
/// pass that reconfigures the row (a theme change, a Genmoji landing) leaves an
/// open menu alone.
final class SettingsMenuRowCell: UICollectionViewListCell {
    private let button = SettingsRowButton(type: .system)
    private let iconView = UIImageView()
    private let stack = UIStackView()
    private let titleLabel = UILabel()
    private let valueLabel = UILabel()
    private let chevron = UIImageView(image: UIImage(systemName: "chevron.up.chevron.down"))
    private var isSideBySide = true
    /// The choices, asked for each time the menu opens.
    private var menuOptions: (() -> [SettingsMenuOption])?
    private var stackAfterIcon: NSLayoutConstraint?
    private var stackAtMargin: NSLayoutConstraint?

    private static let spacing: CGFloat = 8
    private static let chevronSpacing: CGFloat = 4
    private static let iconWidth: CGFloat = 24
    private static let iconSpacing: CGFloat = 12

    override init(frame: CGRect) {
        super.init(frame: frame)
        for label in [titleLabel, valueLabel] {
            label.font = .preferredFont(forTextStyle: .body)
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
        }
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)
        // A symbol with a text style follows Dynamic Type on its own.
        chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body, scale: .small)
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        chevron.setContentCompressionResistancePriority(.required, for: .horizontal)
        let value = UIStackView(arrangedSubviews: [valueLabel, chevron])
        value.spacing = Self.chevronSpacing
        value.alignment = .center
        value.setContentHuggingPriority(.required, for: .horizontal)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(value)
        iconView.contentMode = .scaleAspectFit
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        for view in [iconView, stack, button] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }
        // The system highlight is the cell's own, as in `SettingsIndexRowCell`.
        button.onHighlight = { [weak self] in self?.isHighlighted = $0 }
        button.showsMenuAsPrimaryAction = true
        // Installed once: a pass that reconfigures the row only swaps the choices
        // the element asks for, so the menu it already presented survives.
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.menuChoices() ?? [])
        }])
        accessibilityElements = [button]
        let afterIcon = stack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: Self.iconSpacing)
        let atMargin = stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor)
        stackAfterIcon = afterIcon
        stackAtMargin = atMargin
        NSLayoutConstraint.activate([
            atMargin,
            iconView.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            iconView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: Self.iconWidth),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            button.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            button.topAnchor.constraint(equalTo: contentView.topAnchor),
            button.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
        arrange(sideBySide: true, force: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The choice sits beside the title when both fit on one line in the stack
    /// as laid out, and under it otherwise. The stack's width is the same either
    /// way (its edges are pinned), so the choice cannot flip back and forth.
    private func updateArrangement() {
        guard stack.bounds.width > 0, !(valueLabel.text ?? "").isEmpty else {
            arrange(sideBySide: true)
            return
        }
        func lineWidth(_ label: UILabel) -> CGFloat {
            ((label.text ?? "") as NSString).size(withAttributes: [.font: label.font as Any]).width
        }
        let needed = lineWidth(titleLabel) + Self.spacing
            + lineWidth(valueLabel) + Self.chevronSpacing + chevron.intrinsicContentSize.width
        arrange(sideBySide: needed <= stack.bounds.width)
    }

    private func arrange(sideBySide: Bool, force: Bool = false) {
        guard force || sideBySide != isSideBySide else { return }
        isSideBySide = sideBySide
        stack.axis = sideBySide ? .horizontal : .vertical
        stack.alignment = sideBySide ? .center : .leading
        stack.spacing = sideBySide ? Self.spacing : 2
        valueLabel.numberOfLines = sideBySide ? 1 : 0
        // A stacked choice wraps, so it gives way before the title does.
        valueLabel.setContentCompressionResistancePriority(sideBySide ? .required : .defaultLow, for: .horizontal)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let before = isSideBySide
        updateArrangement()
        if before != isSideBySide { super.layoutSubviews() }
    }

    /// The row is laid out at the width it will have before its height is
    /// measured, so the choice between beside and under uses the real width.
    override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        if bounds.width != layoutAttributes.size.width {
            bounds.size.width = layoutAttributes.size.width
        }
        layoutIfNeeded()
        updateArrangement()
        layoutIfNeeded()
        return super.preferredLayoutAttributesFitting(layoutAttributes)
    }

    /// A disabled row keeps its current choice visible and cannot open its
    /// menu. `value` is the text the row shows for the current choice; `menu`
    /// is asked for its choices each time the menu opens.
    func configure(
        title: String,
        image: UIImage? = nil,
        identifier: String,
        isEnabled: Bool = true,
        value current: String?,
        menu: @escaping () -> [SettingsMenuOption]
    ) {
        let style = SettingsStyle.current
        iconView.image = image
        iconView.isHidden = image == nil
        stackAfterIcon?.isActive = image != nil
        stackAtMargin?.isActive = image == nil
        menuOptions = menu
        titleLabel.text = title
        titleLabel.textColor = style.title
        valueLabel.text = current
        valueLabel.textColor = style.accent
        chevron.tintColor = style.accent
        for view in [titleLabel, valueLabel, chevron, iconView] { view.alpha = isEnabled ? 1 : 0.4 }
        button.isEnabled = isEnabled
        button.accessibilityTraits = isEnabled ? .button : [.button, .notEnabled]
        button.accessibilityIdentifier = identifier
        button.accessibilityLabel = title
        button.accessibilityValue = current
    }

    /// The rows the menu will show, as the choices describe them now: a
    /// deferred element asks for these when the menu opens, and a test asks the
    /// row the same question instead of resolving the element.
    func menuChoices() -> [UIAction] {
        (menuOptions?() ?? []).map { option in
            UIAction(
                title: option.title,
                subtitle: option.subtitle,
                image: option.image,
                attributes: option.isEnabled ? [] : .disabled,
                state: option.selected ? .on : .off
            ) { _ in option.action() }
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        menuOptions = nil
        iconView.image = nil
        button.accessibilityIdentifier = nil
        button.accessibilityLabel = nil
        button.accessibilityValue = nil
        titleLabel.text = nil
        valueLabel.text = nil
        isHighlighted = false
    }
}
