import UIKit

/// One on-device dictation model in Settings > Voice & Dictation, like a network
/// in the Wi-Fi list: a leading checkmark on the chosen model, the title, a plain
/// description, a status line (with a progress bar while downloading or
/// preparing), and one trailing action (Download / Resume / Retry pill, Cancel
/// circle, or ••• menu). The whole row is one button that chooses the model;
/// the trailing action is a second button above it. At accessibility text sizes
/// the action drops below the text.
///
/// VoiceOver reads the row button (title, then description and status; the
/// selected trait on the chosen model, not the checkmark image), the progress
/// bar with its percentage, then the action.
final class SettingsModelRowCell: UICollectionViewListCell {
    enum TrailingAction {
        case none
        case pill(title: String, accessibilityLabel: String, handler: () -> Void)
        case cancel(accessibilityLabel: String, handler: () -> Void)
        case menu(accessibilityLabel: String, menu: UIMenu)
    }

    struct Progress {
        let fraction: Double
        /// What VoiceOver calls the bar ("Download progress"); its value is the percentage.
        let label: String
    }

    private let rowButton = SettingsRowButton(type: .system)
    private let check = UIImageView(image: UIImage(systemName: "checkmark"))
    private let textStack = UIStackView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let statusLabel = UILabel()
    private let progressView = UIProgressView(progressViewStyle: .default)
    private let actionButton = UIButton(type: .system)

    /// The action beside the text, centered on the row.
    private var inlineAction: [NSLayoutConstraint] = []
    /// The action under the text, at accessibility text sizes.
    private var stackedAction: [NSLayoutConstraint] = []
    /// No action: the text runs to the trailing margin.
    private var noAction: [NSLayoutConstraint] = []
    private var actionTrailing: NSLayoutConstraint?
    private var actionLeading: NSLayoutConstraint?
    private var textToAction: NSLayoutConstraint?
    private var actionSize: [NSLayoutConstraint] = []
    private var tapAction: UIAction?

    /// Anchor view for popovers triggered from the trailing action button (e.g. Delete confirmation).
    var actionAnchorView: UIView { actionButton }

    override init(frame: CGRect) {
        super.init(frame: frame)
        titleLabel.font = .preferredFont(forTextStyle: .body)
        detailLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        for label in [titleLabel, detailLabel, statusLabel] {
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
            textStack.addArrangedSubview(label)
        }
        textStack.addArrangedSubview(progressView)
        textStack.setCustomSpacing(8, after: statusLabel)
        textStack.axis = .vertical
        textStack.spacing = 2
        // Taps on the text reach the row button under it.
        textStack.isUserInteractionEnabled = false

        // A symbol with a text style follows Dynamic Type on its own. The image stays set and
        // only its alpha changes, so every row keeps the same check column.
        check.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
            .applying(UIImage.SymbolConfiguration(weight: .semibold))
        check.isAccessibilityElement = false
        check.setContentHuggingPriority(.required, for: .horizontal)
        check.setContentCompressionResistancePriority(.required, for: .horizontal)

        actionButton.setContentHuggingPriority(.required, for: .horizontal)
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        rowButton.onHighlight = { [weak self] in self?.isHighlighted = $0 }
        // The row button lies under the text and the action, so the action keeps its own taps.
        for view in [rowButton, check, textStack, actionButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }

        let margins = contentView.layoutMarginsGuide
        let actionTrailing = actionButton.trailingAnchor.constraint(equalTo: margins.trailingAnchor)
        let actionLeading = actionButton.leadingAnchor.constraint(equalTo: textStack.leadingAnchor)
        let textToAction = textStack.trailingAnchor.constraint(equalTo: actionButton.leadingAnchor, constant: -12)
        self.actionTrailing = actionTrailing
        self.actionLeading = actionLeading
        self.textToAction = textToAction
        inlineAction = [
            textToAction,
            textStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -11),
            actionTrailing,
            actionButton.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            actionButton.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor),
        ]
        stackedAction = [
            textStack.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            actionLeading,
            actionButton.trailingAnchor.constraint(lessThanOrEqualTo: margins.trailingAnchor),
            actionButton.topAnchor.constraint(equalTo: textStack.bottomAnchor, constant: 4),
            actionButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -7),
        ]
        noAction = [
            textStack.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            textStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -11),
        ]
        NSLayoutConstraint.activate([
            rowButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            rowButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            rowButton.topAnchor.constraint(equalTo: contentView.topAnchor),
            rowButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            check.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            check.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            textStack.leadingAnchor.constraint(equalTo: check.trailingAnchor, constant: 10),
            textStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 11),
            progressView.heightAnchor.constraint(equalToConstant: 4),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            // A grouped list's separator starts where the row's title does.
            separatorLayoutGuide.leadingAnchor.constraint(equalTo: textStack.leadingAnchor),
        ])
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.arrangeAction()
            self.invalidateIntrinsicContentSize()
            self.setNeedsLayout()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// - Parameters:
    ///   - spokenTitle: the title as VoiceOver says it (without separator dots).
    ///   - status: the model's current state, in the value color,
    ///     or the warning color when `statusIsWarning`.
    ///   - isChosen: draws the checkmark and gives the row the selected trait.
    ///   - isEnabled: false for a model this device cannot run: the title and description dim,
    ///     the status (the reason) stays readable, and the row does nothing.
    ///   - choose: what a tap on the row does.
    func configure(
        title: String,
        spokenTitle: String,
        detail: String,
        status: String?,
        statusIsWarning: Bool = false,
        progress: Progress? = nil,
        isChosen: Bool,
        isEnabled: Bool = true,
        identifier: String,
        actionIdentifier: String,
        trailingAction: TrailingAction,
        choose: @escaping () -> Void
    ) {
        let style = SettingsStyle.current
        check.tintColor = style.accent
        check.alpha = isChosen ? 1 : 0
        titleLabel.text = title
        titleLabel.textColor = style.title
        detailLabel.text = detail
        detailLabel.textColor = style.value
        statusLabel.text = status
        statusLabel.isHidden = status == nil
        statusLabel.textColor = statusIsWarning ? style.warning : style.value
        let contentAlpha: CGFloat = isEnabled ? 1 : 0.45
        titleLabel.alpha = contentAlpha
        detailLabel.alpha = contentAlpha

        if let progress {
            let clamped = min(1, max(0, progress.fraction))
            progressView.isHidden = false
            progressView.progress = Float(clamped)
            progressView.progressTintColor = style.accent
            progressView.trackTintColor = style.value.withAlphaComponent(0.25)
            progressView.accessibilityLabel = progress.label
            progressView.accessibilityValue = clamped.formatted(.percent.precision(.fractionLength(0)))
        } else {
            progressView.isHidden = true
            progressView.accessibilityLabel = nil
            progressView.accessibilityValue = nil
        }

        rowButton.isEnabled = isEnabled
        rowButton.accessibilityIdentifier = identifier
        rowButton.accessibilityLabel = spokenTitle
        rowButton.accessibilityValue = [detail, status].compactMap { $0 }.joined(separator: ", ")
        var traits: UIAccessibilityTraits = isEnabled ? .button : [.button, .notEnabled]
        if isChosen { traits.insert(.selected) }
        rowButton.accessibilityTraits = traits
        rowButton.setTapAction(choose)

        configureAction(trailingAction, identifier: actionIdentifier, style: style)
        arrangeAction()
        accessibilityElements = [rowButton, progressView, actionButton].filter { !$0.isHidden }
    }

    private func configureAction(_ action: TrailingAction, identifier: String, style: SettingsStyle) {
        resetActionButton()
        let side: CGFloat
        switch action {
        case .none:
            actionButton.isHidden = true
            return

        case .pill(let title, let accessibilityLabel, let handler):
            var config = UIButton.Configuration.filled()
            config.cornerStyle = .capsule
            config.baseBackgroundColor = style.accent.withAlphaComponent(0.16)
            config.baseForegroundColor = style.accent
            // Visual pill keeps 6pt vertical / 14pt horizontal padding while the
            // button hit target stays >= 44x44 pt via backgroundInsets.
            config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14)
            config.background.backgroundInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)
            var container = AttributeContainer()
            container.font = .preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
            config.attributedTitle = AttributedString(title, attributes: container)
            actionButton.configuration = config
            actionSize = [
                actionButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
                actionButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            ]
            actionButton.accessibilityLabel = accessibilityLabel
            setTapHandler(handler)
            side = 0

        case .cancel(let accessibilityLabel, let handler):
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
            actionSize = squareTarget()
            actionButton.accessibilityLabel = accessibilityLabel
            setTapHandler(handler)
            side = 8

        case .menu(let accessibilityLabel, let menu):
            var config = UIButton.Configuration.plain()
            config.baseForegroundColor = style.value
            config.contentInsets = .zero
            config.image = UIImage(
                systemName: "ellipsis",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
            )
            actionButton.configuration = config
            actionSize = squareTarget()
            actionButton.menu = menu
            actionButton.showsMenuAsPrimaryAction = true
            actionButton.accessibilityLabel = accessibilityLabel
            side = 10
        }
        NSLayoutConstraint.activate(actionSize)
        actionButton.isHidden = false
        actionButton.accessibilityIdentifier = identifier
        // The glyph of a circle or ••• sits inside a 44 pt target: line the glyph up with the
        // margin (inline) or with the text (stacked), not the target's edge.
        actionTrailing?.constant = side
        actionLeading?.constant = -side
        textToAction?.constant = side > 0 ? -4 : -12
    }

    private func squareTarget() -> [NSLayoutConstraint] {
        [
            actionButton.widthAnchor.constraint(equalToConstant: 44),
            actionButton.heightAnchor.constraint(equalToConstant: 44),
        ]
    }

    /// Beside the text, under it at accessibility text sizes, or no action at all.
    private func arrangeAction() {
        NSLayoutConstraint.deactivate(inlineAction + stackedAction + noAction)
        if actionButton.isHidden {
            NSLayoutConstraint.activate(noAction)
        } else if traitCollection.preferredContentSizeCategory.isAccessibilityCategory {
            NSLayoutConstraint.activate(stackedAction)
        } else {
            NSLayoutConstraint.activate(inlineAction)
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        resetActionButton()
        rowButton.setTapAction(nil)
        rowButton.accessibilityIdentifier = nil
        rowButton.accessibilityLabel = nil
        rowButton.accessibilityValue = nil
        titleLabel.text = nil
        detailLabel.text = nil
        statusLabel.text = nil
        progressView.isHidden = true
        progressView.accessibilityLabel = nil
        progressView.accessibilityValue = nil
        accessibilityElements = nil
        isHighlighted = false
    }

    private func resetActionButton() {
        if let tapAction {
            actionButton.removeAction(tapAction, for: .touchUpInside)
            self.tapAction = nil
        }
        NSLayoutConstraint.deactivate(actionSize)
        actionSize = []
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
