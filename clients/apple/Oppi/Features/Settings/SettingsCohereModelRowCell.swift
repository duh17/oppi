import UIKit

/// A settings row for an on-device speech model (Cohere Transcribe 2 Nano).
///
/// Renders title, state subtitle (normal or warning tone), optional progress bar
/// while downloading or preparing, and a trailing action control (Download / Resume /
/// Retry pill, Cancel circle button, or ••• menu button).
final class SettingsCohereModelRowCell: UICollectionViewListCell {
    enum TrailingAction {
        case none
        case pill(title: String, handler: () -> Void)
        case cancel(accessibilityLabel: String, handler: () -> Void)
        case menu(accessibilityLabel: String, menu: UIMenu)
    }

    private let summaryContainer = UIView()
    private let textStack = UIStackView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let progressTrack = UIView()
    private let progressFill = UIView()
    private let actionButton = UIButton(type: .system)

    private var progressFillWidth: NSLayoutConstraint?
    private var trailingControlWidth: NSLayoutConstraint?
    private var trailingControlHeight: NSLayoutConstraint?
    private var trailingButtonToMargin: NSLayoutConstraint?
    private var stackToTrailingButton: NSLayoutConstraint?
    private var stackToTrailingMargin: NSLayoutConstraint?
    private var tapAction: UIAction?
    private var progressFraction: CGFloat = 0

    /// Anchor view for popovers triggered from the trailing action button (e.g. Delete confirmation).
    var actionAnchorView: UIView { actionButton }

    override init(frame: CGRect) {
        super.init(frame: frame)

        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0

        subtitleLabel.font = .preferredFont(forTextStyle: .footnote)
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.numberOfLines = 0

        progressTrack.translatesAutoresizingMaskIntoConstraints = false
        progressTrack.layer.cornerRadius = 2
        progressTrack.clipsToBounds = true
        progressTrack.isHidden = true

        progressFill.translatesAutoresizingMaskIntoConstraints = false
        progressFill.layer.cornerRadius = 2
        progressTrack.addSubview(progressFill)

        let fillWidth = progressFill.widthAnchor.constraint(equalToConstant: 0)
        progressFillWidth = fillWidth
        NSLayoutConstraint.activate([
            progressTrack.heightAnchor.constraint(equalToConstant: 4),
            progressFill.leadingAnchor.constraint(equalTo: progressTrack.leadingAnchor),
            progressFill.topAnchor.constraint(equalTo: progressTrack.topAnchor),
            progressFill.bottomAnchor.constraint(equalTo: progressTrack.bottomAnchor),
            fillWidth,
        ])

        textStack.axis = .vertical
        textStack.alignment = .fill
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(subtitleLabel)
        textStack.addArrangedSubview(progressTrack)
        textStack.setCustomSpacing(8, after: subtitleLabel)

        summaryContainer.translatesAutoresizingMaskIntoConstraints = false
        summaryContainer.addSubview(textStack)
        NSLayoutConstraint.activate([
            textStack.leadingAnchor.constraint(equalTo: summaryContainer.leadingAnchor),
            textStack.trailingAnchor.constraint(equalTo: summaryContainer.trailingAnchor),
            textStack.topAnchor.constraint(equalTo: summaryContainer.topAnchor),
            textStack.bottomAnchor.constraint(equalTo: summaryContainer.bottomAnchor),
        ])

        actionButton.translatesAutoresizingMaskIntoConstraints = false
        actionButton.setContentHuggingPriority(.required, for: .horizontal)
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        contentView.addSubview(summaryContainer)
        contentView.addSubview(actionButton)

        let toButton = summaryContainer.trailingAnchor.constraint(
            equalTo: actionButton.leadingAnchor,
            constant: -12
        )
        let toMargin = summaryContainer.trailingAnchor.constraint(
            equalTo: contentView.layoutMarginsGuide.trailingAnchor
        )
        let buttonTrailing = actionButton.trailingAnchor.constraint(
            equalTo: contentView.layoutMarginsGuide.trailingAnchor
        )
        stackToTrailingButton = toButton
        stackToTrailingMargin = toMargin
        trailingButtonToMargin = buttonTrailing

        NSLayoutConstraint.activate([
            summaryContainer.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            summaryContainer.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            summaryContainer.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
            toButton,
            buttonTrailing,
            actionButton.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 56),
            separatorLayoutGuide.leadingAnchor.constraint(equalTo: summaryContainer.leadingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        title: String,
        subtitle: String,
        subtitleIsWarning: Bool = false,
        progress: Double? = nil,
        isDimmed: Bool = false,
        identifier: String,
        actionIdentifier: String,
        trailingAction: TrailingAction
    ) {
        let style = SettingsStyle.current
        titleLabel.text = title
        titleLabel.textColor = style.title
        subtitleLabel.text = subtitle
        subtitleLabel.textColor = subtitleIsWarning ? style.warning : style.value

        let contentAlpha: CGFloat = isDimmed ? 0.45 : 1.0
        titleLabel.alpha = contentAlpha
        subtitleLabel.alpha = contentAlpha

        if let progress {
            progressFraction = CGFloat(min(1.0, max(0.0, progress)))
            progressTrack.isHidden = false
            progressTrack.backgroundColor = style.value.withAlphaComponent(0.25)
            progressFill.backgroundColor = style.accent
        } else {
            progressFraction = 0
            progressTrack.isHidden = true
        }

        resetActionButton()

        switch trailingAction {
        case .none:
            actionButton.isHidden = true
            stackToTrailingButton?.isActive = false
            stackToTrailingMargin?.isActive = true

        case .pill(let label, let handler):
            actionButton.isHidden = false
            stackToTrailingMargin?.isActive = false
            stackToTrailingButton?.constant = -12
            stackToTrailingButton?.isActive = true
            trailingButtonToMargin?.constant = 0
            var config = UIButton.Configuration.filled()
            config.cornerStyle = .capsule
            config.baseBackgroundColor = style.accent.withAlphaComponent(0.16)
            config.baseForegroundColor = style.accent
            // Visual pill keeps 6pt vertical / 14pt horizontal padding while the
            // button hit target stays >= 44x44 pt via backgroundInsets.
            config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14)
            config.background.backgroundInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)
            var container = AttributeContainer()
            container.font = .preferredFont(forTextStyle: .subheadline, compatibleWith: nil)
                .withWeight(.semibold)
            config.attributedTitle = AttributedString(label, attributes: container)
            actionButton.configuration = config
            let width = actionButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44)
            let height = actionButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
            trailingControlWidth = width
            trailingControlHeight = height
            NSLayoutConstraint.activate([width, height])
            actionButton.accessibilityLabel = label
            actionButton.accessibilityIdentifier = actionIdentifier
            setTapHandler(handler)

        case .cancel(let accessibilityLabel, let handler):
            actionButton.isHidden = false
            stackToTrailingMargin?.isActive = false
            stackToTrailingButton?.constant = -4
            stackToTrailingButton?.isActive = true
            trailingButtonToMargin?.constant = 8
            var config = UIButton.Configuration.filled()
            config.cornerStyle = .capsule
            config.baseBackgroundColor = style.value.withAlphaComponent(0.22)
            config.baseForegroundColor = style.title
            config.contentInsets = .zero
            // 44x44 pt hit target around the 28x28 pt visual cancel circle.
            config.background.backgroundInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
            config.image = UIImage(
                systemName: "xmark",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            )
            actionButton.configuration = config
            let width = actionButton.widthAnchor.constraint(equalToConstant: 44)
            let height = actionButton.heightAnchor.constraint(equalToConstant: 44)
            trailingControlWidth = width
            trailingControlHeight = height
            NSLayoutConstraint.activate([width, height])
            actionButton.accessibilityLabel = accessibilityLabel
            actionButton.accessibilityIdentifier = actionIdentifier
            setTapHandler(handler)

        case .menu(let accessibilityLabel, let menu):
            actionButton.isHidden = false
            stackToTrailingMargin?.isActive = false
            stackToTrailingButton?.constant = -4
            stackToTrailingButton?.isActive = true
            trailingButtonToMargin?.constant = 10
            var config = UIButton.Configuration.plain()
            config.baseForegroundColor = style.value
            config.contentInsets = .zero
            config.image = UIImage(
                systemName: "ellipsis",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
            )
            actionButton.configuration = config
            let width = actionButton.widthAnchor.constraint(equalToConstant: 44)
            let height = actionButton.heightAnchor.constraint(equalToConstant: 44)
            trailingControlWidth = width
            trailingControlHeight = height
            NSLayoutConstraint.activate([width, height])
            actionButton.menu = menu
            actionButton.showsMenuAsPrimaryAction = true
            actionButton.accessibilityLabel = accessibilityLabel
            actionButton.accessibilityIdentifier = actionIdentifier
        }

        summaryContainer.isAccessibilityElement = true
        summaryContainer.accessibilityIdentifier = identifier
        summaryContainer.accessibilityLabel = title
        summaryContainer.accessibilityValue = subtitle
        summaryContainer.accessibilityTraits = isDimmed ? [.staticText, .notEnabled] : .staticText

        if actionButton.isHidden {
            accessibilityElements = [summaryContainer]
        } else {
            accessibilityElements = [summaryContainer, actionButton]
        }

        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if !progressTrack.isHidden {
            progressFillWidth?.constant = progressTrack.bounds.width * progressFraction
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        resetActionButton()
        summaryContainer.accessibilityIdentifier = nil
        summaryContainer.accessibilityLabel = nil
        summaryContainer.accessibilityValue = nil
        titleLabel.text = nil
        subtitleLabel.text = nil
        progressTrack.isHidden = true
        progressFraction = 0
        accessibilityElements = nil
    }

    private func resetActionButton() {
        if let tapAction {
            actionButton.removeAction(tapAction, for: .touchUpInside)
            self.tapAction = nil
        }
        if let width = trailingControlWidth {
            width.isActive = false
            trailingControlWidth = nil
        }
        if let height = trailingControlHeight {
            height.isActive = false
            trailingControlHeight = nil
        }
        actionButton.configuration = nil
        actionButton.menu = nil
        actionButton.showsMenuAsPrimaryAction = false
        actionButton.accessibilityIdentifier = nil
        actionButton.accessibilityLabel = nil
    }

    private func setTapHandler(_ handler: @escaping () -> Void) {
        let action = UIAction { _ in handler() }
        tapAction = action
        actionButton.addAction(action, for: .touchUpInside)
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: weight],
        ])
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}
