import UIKit

/// A model row: name and full id on the left, context window and a checkmark
/// on the right, and a trailing star when the presenter can save a default.
/// The row and the star are the cell's two accessibility elements; tapping
/// the row selects through the list's `didSelectItemAt`, VoiceOver
/// activation runs the same owner action.
final class ModelPickerCell: UICollectionViewListCell {
    struct Star {
        let isDefault: Bool
        let isEnabled: Bool
    }

    private let row = SessionOutlineRowElement()
    private let iconView = UIImageView()
    private let nameLabel = UILabel()
    private let currentBadge = InsetLabel.outlineBadge()
    private let hiddenBadge = InsetLabel.outlineBadge()
    private let idLabel = UILabel()
    private let contextLabel = UILabel()
    private let checkmark = UIImageView()
    private let starButton = UIButton(type: .system)
    private var onStar: (() -> Void)?
    private var isEditingList = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        currentBadge.text = "current"
        hiddenBadge.text = String(localized: "Hidden")
        idLabel.lineBreakMode = .byTruncatingMiddle
        contextLabel.setContentHuggingPriority(.required, for: .horizontal)
        checkmark.contentMode = .center
        checkmark.setContentHuggingPriority(.required, for: .horizontal)
        iconView.contentMode = .scaleAspectFit
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        iconView.isAccessibilityElement = false

        let nameRow = UIStackView(arrangedSubviews: [nameLabel, currentBadge, hiddenBadge])
        nameRow.spacing = 6
        nameRow.alignment = .center
        let names = UIStackView(arrangedSubviews: [nameRow, idLabel])
        names.axis = .vertical
        names.alignment = .leading
        names.spacing = 3
        // The context column is right-aligned: the spacer takes the slack.
        let slack = UIView()
        slack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let trailing = UIStackView(arrangedSubviews: [slack, contextLabel, checkmark])
        trailing.spacing = 8
        trailing.alignment = .center
        trailing.setContentHuggingPriority(.required, for: .horizontal)
        trailing.widthAnchor.constraint(greaterThanOrEqualToConstant: 50).isActive = true
        let info = UIStackView(arrangedSubviews: [iconView, names, trailing])
        info.spacing = 10
        info.alignment = .center
        info.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(info)

        starButton.translatesAutoresizingMaskIntoConstraints = false
        starButton.addAction(UIAction { [weak self] _ in self?.onStar?() }, for: .primaryActionTriggered)
        let content = UIStackView(arrangedSubviews: [row, starButton])
        content.alignment = .center
        content.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(content)
        NSLayoutConstraint.activate([
            info.topAnchor.constraint(equalTo: row.topAnchor, constant: 19.5),
            info.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -19.5),
            info.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            info.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            content.topAnchor.constraint(equalTo: contentView.topAnchor),
            content.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            content.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),
            starButton.widthAnchor.constraint(equalToConstant: 44),
            starButton.heightAnchor.constraint(equalToConstant: 44),
        ])
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        model: ModelInfo,
        id: String,
        isCurrent: Bool,
        isEnabled: Bool,
        star: Star?,
        isEditingList: Bool = false,
        isChosen: Bool = false,
        showsHiddenBadge: Bool = false,
        palette: ThemePalette,
        onSelect: @escaping () -> Void,
        onStar: @escaping () -> Void
    ) {
        self.isEditingList = isEditingList
        iconView.image = model.providerName?.trimmedNonEmpty.map { EntityIcon.image(.modelNamed(id, $0), size: 18) }
            ?? EntityIcon.image(.model(id), size: 18)
        nameLabel.text = model.name
        nameLabel.font = SessionOutlineStyle.font(.subheadline, bold: isCurrent)
        nameLabel.textColor = isCurrent ? palette.blue : palette.fg
        currentBadge.isHidden = !isCurrent
        currentBadge.font = .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .caption2).pointSize, weight: .medium)
        currentBadge.textColor = palette.ui.blue
        currentBadge.backgroundColor = palette.ui.blue.withAlphaComponent(0.14)
        hiddenBadge.isHidden = isEditingList || !showsHiddenBadge
        hiddenBadge.font = .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .caption2).pointSize, weight: .medium)
        hiddenBadge.textColor = palette.ui.orange
        hiddenBadge.backgroundColor = palette.ui.orange.withAlphaComponent(0.14)
        idLabel.text = id
        idLabel.font = SessionOutlineStyle.font(.caption1, monospaced: true)
        idLabel.textColor = palette.ui.comment
        contextLabel.isHidden = model.contextWindow <= 0
        contextLabel.text = SessionFormatting.tokenCount(model.contextWindow)
        contextLabel.font = .monospacedDigitSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .caption1).pointSize, weight: .regular)
        contextLabel.textColor = palette.ui.fgDim
        checkmark.isHidden = isEditingList || !isCurrent
        checkmark.image = UIImage(
            systemName: "checkmark",
            withConfiguration: UIImage.SymbolConfiguration(textStyle: .subheadline, scale: .default)
                .applying(UIImage.SymbolConfiguration(weight: .semibold))
        )
        checkmark.tintColor = palette.ui.blue

        var background = UIBackgroundConfiguration.listCell()
        background.backgroundColor = isCurrent ? palette.ui.blue.withAlphaComponent(0.12) : palette.ui.bg
        backgroundConfiguration = background

        row.onActivate = onSelect
        row.accessibilityIdentifier = "model.picker.row.\(id)"
        row.accessibilityLabel = model.name
        row.accessibilityValue = [
            id,
            model.contextWindow > 0 ? SessionFormatting.tokenCount(model.contextWindow) : nil,
            showsHiddenBadge && !isEditingList ? String(localized: "Hidden") : nil,
        ].compactMap { $0 }.joined(separator: ", ")
        var traits: UIAccessibilityTraits = [.button]
        if isEditingList ? isChosen : isCurrent { traits.insert(.selected) }
        // Saving blocks the list; VoiceOver must not select a row meanwhile.
        if !isEnabled { traits.insert(.notEnabled) }
        row.accessibilityTraits = traits
        accessories = [.multiselect(displayed: .whenEditing)]

        starButton.isHidden = star == nil || isEditingList
        if let star, !isEditingList {
            var config = UIButton.Configuration.plain()
            config.image = UIImage(
                systemName: star.isDefault ? "star.fill" : "star",
                withConfiguration: UIImage.SymbolConfiguration(textStyle: .body, scale: .default)
                    .applying(UIImage.SymbolConfiguration(weight: .semibold))
            )
            config.baseForegroundColor = star.isDefault ? palette.orange : palette.comment
            starButton.configuration = config
            starButton.isEnabled = star.isEnabled
            self.onStar = onStar
            starButton.accessibilityLabel = star.isDefault ? "Default model" : "Set as default"
            starButton.accessibilityTraits = star.isDefault ? [.button, .selected] : .button
            starButton.accessibilityIdentifier = "model.picker.star.\(id)"
        }
        accessibilityElements = star == nil || isEditingList ? [row] : [row, starButton]
    }

    /// Keeps VoiceOver's selected state in step with Edit's checks; the multiselect accessory draws the tick.
    func updateEditingSelection(_ selected: Bool) {
        guard isEditingList else { return }
        var traits = row.accessibilityTraits
        if selected {
            traits.insert(.selected)
        } else {
            traits.remove(.selected)
        }
        row.accessibilityTraits = traits
    }
}

/// A section header: "Recent", or a provider with its quota pills, model
/// count, and a collapse chevron. The provider header is one button element
/// whose tap toggles the section; the quota pills stay out of VoiceOver and
/// read in its label instead. The pills sit inline when the row has room and
/// wrap below the name otherwise.
final class ModelPickerHeaderView: UICollectionReusableView {
    /// A provider's plan paying for its models (a sign-in program's `planLabel`) and the page managing its usage.
    struct Plan: Equatable {
        let label: String
        let manageUsageURL: URL?
    }

    private static let iconSize: CGFloat = 16
    private static let iconSpacing: CGFloat = 8
    private static let rowSpacing: CGFloat = 6
    private static let topPadding: CGFloat = 16
    private static let bottomPadding: CGFloat = 8
    private static let minTapHeight: CGFloat = 44

    private let iconView = UIImageView()
    private let nameLabel = UILabel()
    private let destinationLabel = UILabel()
    private let manageUsageButton = UIButton(type: .system)
    private let detailRow = UIStackView()
    private var manageUsageURL: URL?
    private let pills = UIStackView()
    private let pillsRow = UIStackView()
    private let countLabel = UILabel()
    private let chevron = UIImageView()
    private let controls = UIStackView()
    private let topRow = UIStackView()
    private let column = UIStackView()
    private var onToggle: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.adjustsFontForContentSizeCategory = true
        nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        destinationLabel.font = .scaled(.caption1)
        destinationLabel.adjustsFontForContentSizeCategory = true
        destinationLabel.numberOfLines = 0
        destinationLabel.lineBreakMode = .byWordWrapping
        destinationLabel.isHidden = true
        var manageUsage = UIButton.Configuration.plain()
        manageUsage.title = "Manage usage"
        manageUsage.contentInsets = .zero
        manageUsage.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attributes = $0
            attributes.font = .scaled(.caption1, .semibold)
            return attributes
        }
        manageUsageButton.configuration = manageUsage
        manageUsageButton.accessibilityIdentifier = "modelPicker.header.manageUsage"
        manageUsageButton.setContentHuggingPriority(.required, for: .horizontal)
        manageUsageButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        manageUsageButton.addAction(UIAction { [weak self] _ in self?.openManageUsage() }, for: .primaryActionTriggered)
        manageUsageButton.isHidden = true
        detailRow.axis = .horizontal
        detailRow.alignment = .firstBaseline
        detailRow.spacing = 8
        detailRow.addArrangedSubview(destinationLabel)
        detailRow.addArrangedSubview(manageUsageButton)
        iconView.contentMode = .scaleAspectFit
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        pills.spacing = 4
        pills.alignment = .leading
        // On its own row the pill keeps its size: the spacer takes the slack.
        let slack = UIView()
        slack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        pillsRow.addArrangedSubview(slack)
        pills.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.adjustsFontForContentSizeCategory = true
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        chevron.contentMode = .center
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        controls.spacing = 6
        controls.alignment = .center
        controls.addArrangedSubview(countLabel)
        controls.addArrangedSubview(chevron)
        controls.setContentHuggingPriority(.required, for: .horizontal)
        topRow.spacing = Self.rowSpacing
        topRow.alignment = .center
        for view in [iconView, nameLabel, controls] { topRow.addArrangedSubview(view) }
        topRow.setCustomSpacing(Self.iconSpacing, after: iconView)
        column.axis = .vertical
        column.alignment = .fill
        column.spacing = 5
        column.addArrangedSubview(topRow)
        column.addArrangedSubview(detailRow)
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        let minHeight = heightAnchor.constraint(greaterThanOrEqualToConstant: Self.minTapHeight)
        minHeight.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: Self.iconSize),
            iconView.heightAnchor.constraint(equalToConstant: Self.iconSize),
            column.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: Self.topPadding),
            column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.bottomPadding),
            column.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: layoutMarginsGuide.trailingAnchor),
            minHeight,
        ])
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    @objc private func tapped() {
        onToggle?()
    }

    private func openManageUsage() {
        guard let manageUsageURL else { return }
        AppRootEnvironment.near(self)?.opener.follow(.webLink(manageUsageURL))
    }

    override func accessibilityActivate() -> Bool {
        guard let onToggle else { return false }
        onToggle()
        return true
    }

    func configure(recentWith palette: ThemePalette) {
        configureText("Recent", palette: palette)
        destinationLabel.text = nil
        destinationLabel.isHidden = true
        configureManageUsage(nil, palette: palette)
        column.setCustomSpacing(5, after: topRow)
        iconView.isHidden = true
        pills.isHidden = true
        controls.isHidden = true
        onToggle = nil
        accessibilityLabel = "Recent"
        accessibilityTraits = .header
        placePills(availableWidth: nil)
    }

    func configure(
        provider: String,
        displayName: String? = nil,
        plan: Plan? = nil,
        note: String? = nil,
        destination: ModelDestination? = nil,
        hostLabel: String = "This server",
        badges: [ProviderQuota.ProviderBadge],
        modelCount: Int,
        hasVisibleModels: Bool,
        isCollapsed: Bool,
        isSearching: Bool,
        isEditingList: Bool = false,
        providerChoice: ModelPickerListPolicy.ProviderChoice? = nil,
        isEnabled: Bool,
        palette: ThemePalette,
        onToggle: @escaping () -> Void
    ) {
        let trimmedDisplayName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String = if let trimmedDisplayName, !trimmedDisplayName.isEmpty {
            trimmedDisplayName
        } else {
            providerDisplayLabel(provider)
        }
        configureText(name, palette: palette)
        var destinationParts: [String] = []
        for part in [destination?.displayLabel(providerTitle: name, hostLabel: hostLabel), plan?.label, note] {
            guard let part, !part.isEmpty, !destinationParts.contains(part) else { continue }
            destinationParts.append(part)
        }
        let destinationText = destinationParts.joined(separator: " \u{00B7} ")
        if !destinationText.isEmpty {
            destinationLabel.text = destinationText
            destinationLabel.font = .scaled(.caption1)
            destinationLabel.textColor = palette.ui.comment
            destinationLabel.isHidden = false
            column.setCustomSpacing(2, after: topRow)
        } else {
            destinationLabel.text = nil
            destinationLabel.isHidden = true
            column.setCustomSpacing(5, after: topRow)
        }
        // Manage usage sits next to the plan's line, as the plan's sign-in program asks.
        configureManageUsage(plan?.manageUsageURL, palette: palette)
        iconView.isHidden = false
        iconView.image = EntityIcon.image(.providerNamed(provider, name), size: Self.iconSize)
        pills.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for badge in badges {
            let pill = InsetLabel(insets: UIEdgeInsets(top: 3, left: 7, bottom: 3, right: 7), capsule: true)
            let color = badge.tone.color(palette)
            pill.text = badge.label
            pill.font = .scaled(.caption2, .semibold, monospacedDigits: true)
            pill.adjustsFontForContentSizeCategory = true
            pill.textColor = color
            pill.backgroundColor = color.withAlphaComponent(0.14)
            pills.addArrangedSubview(pill)
        }
        pills.isHidden = badges.isEmpty
        pills.isAccessibilityElement = false
        if isEditingList {
            let choice = providerChoice ?? .none
            let stateText: String = switch choice {
            case .all: String(localized: "All")
            case .none: String(localized: "None")
            case .some: String(localized: "Some")
            }
            controls.isHidden = false
            countLabel.text = stateText
            countLabel.font = .scaled(.caption1, .semibold)
            countLabel.textColor = choice == .none ? palette.ui.comment : palette.ui.blue
            chevron.isHidden = false
            let role: IconRole = switch choice {
            case .all: .actionAllChosen
            case .some: .actionSomeChosen
            case .none: .actionNoneChosen
            }
            chevron.image = UIImage.icon(
                role,
                UIImage.SymbolConfiguration(textStyle: .subheadline, scale: .default)
            )
            chevron.tintColor = choice == .none ? palette.ui.comment : palette.ui.blue
            let toggles = isEnabled && hasVisibleModels
            self.onToggle = toggles ? onToggle : nil
            accessibilityLabel = "\(name), \(stateText)"
            accessibilityHint = String(localized: "Checks all of this provider's models, or none")
            accessibilityTraits = toggles ? .button : .header
            placePills(availableWidth: nil)
            return
        }
        accessibilityHint = nil
        controls.isHidden = isSearching
        countLabel.text = "\(modelCount)"
        countLabel.font = .scaled(.caption2, .regular, monospacedDigits: true)
        countLabel.textColor = palette.ui.comment
        chevron.isHidden = !hasVisibleModels
        chevron.image = UIImage(
            systemName: isCollapsed ? "chevron.right" : "chevron.down",
            withConfiguration: UIImage.SymbolConfiguration(textStyle: .caption1, scale: .default)
                .applying(UIImage.SymbolConfiguration(weight: .semibold))
        )
        chevron.tintColor = palette.ui.comment

        let toggles = !isSearching && hasVisibleModels && isEnabled
        self.onToggle = toggles ? onToggle : nil
        let base = toggles ? (isCollapsed ? "Expand \(name) models" : "Collapse \(name) models") : name
        let quota = badges.map(\.accessibilityLabel).joined(separator: ", ")
        var labelParts = [base]
        if !destinationText.isEmpty { labelParts.append(destinationText) }
        if !quota.isEmpty { labelParts.append("quota \(quota)") }
        accessibilityLabel = labelParts.joined(separator: ", ")
        accessibilityTraits = toggles ? .button : .header
        placePills(availableWidth: nil)
    }

    /// The header is one accessibility element, so Manage usage is also its custom action.
    private func configureManageUsage(_ url: URL?, palette: ThemePalette) {
        manageUsageURL = url
        manageUsageButton.isHidden = url == nil
        manageUsageButton.tintColor = palette.ui.blue
        detailRow.isHidden = destinationLabel.isHidden && manageUsageButton.isHidden
        accessibilityCustomActions = url == nil ? nil : [
            UIAccessibilityCustomAction(name: "Manage usage") { [weak self] _ in
                self?.openManageUsage()
                return true
            },
        ]
    }

    private func configureText(_ text: String, palette: ThemePalette) {
        nameLabel.text = text
        nameLabel.font = .scaled(.subheadline, .semibold)
        nameLabel.textColor = palette.ui.fg
    }

    /// Pills inline between the name and the controls when they fit, else on
    /// their own row (stacked vertically when even that is too narrow).
    private func placePills(availableWidth: CGFloat?) {
        guard !pills.isHidden else {
            pills.removeFromSuperview()
            pillsRow.removeFromSuperview()
            return
        }
        let compressed = UIView.layoutFittingCompressedSize
        pills.axis = .horizontal
        let pillsWidth = ceil(pills.systemLayoutSizeFitting(compressed).width)
        let iconWidth: CGFloat = iconView.isHidden ? 0 : Self.iconSize + Self.iconSpacing
        let nameWidth = ceil(nameLabel.intrinsicContentSize.width) + Self.rowSpacing
        let controlsWidth: CGFloat = controls.isHidden
            ? 0
            : ceil(controls.systemLayoutSizeFitting(compressed).width) + Self.rowSpacing
        let fixedWidth = iconWidth + nameWidth + controlsWidth
        let width = availableWidth ?? (bounds.width - layoutMargins.left - layoutMargins.right)
        let inline = width <= 0 || fixedWidth + pillsWidth <= width
        if inline {
            if pills.superview !== topRow {
                pills.removeFromSuperview()
                topRow.insertArrangedSubview(pills, at: 2)
            }
            pillsRow.removeFromSuperview()
        } else {
            if pills.superview !== pillsRow {
                pills.removeFromSuperview()
                pillsRow.insertArrangedSubview(pills, at: 0)
            }
            if pillsRow.superview !== column {
                column.addArrangedSubview(pillsRow)
            }
            if pillsWidth > width { pills.axis = .vertical }
        }
    }

    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        placePills(availableWidth: attributes.size.width - layoutMargins.left - layoutMargins.right)
        return super.preferredLayoutAttributesFitting(attributes)
    }
}
