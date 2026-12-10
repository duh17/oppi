import UIKit

/// A non-work event in the chat style, such as a background job's result, a child's
/// report, or a compaction, as one `ChatFoldLine`: the event's status mark in its
/// accent colour, then its title and status in the line's dim text
/// ("Background job bash-82 \u{00B7} failed \u{203A}"). Nothing is bordered, filled, or
/// monospaced; a tap opens the row Full draws.
///
/// It reads only a title, a status, and an accent, so no row here knows a tool,
/// extension, or job by name.
struct QuietCardTimelineRowConfiguration: UIContentConfiguration {
    let itemID: String
    let title: String
    let status: String?
    let accent: String?
    /// Opens the event's details; nil when it has none, so the line is no button.
    var onOpen: (() -> Void)?

    func makeContentView() -> any UIView & UIContentView {
        QuietCardTimelineRowContentView(configuration: self)
    }

    func updated(for state: any UIConfigurationState) -> Self {
        self
    }
}

final class QuietCardTimelineRowContentView: UIView, UIContentView {
    private let stack = UIStackView()
    private let markView = UIImageView()
    private let titleLabel = UILabel()
    private let statusLabel = UILabel()
    private let chevronView = UIImageView()
    private let button = ChatFoldLineButton(type: .custom)
    private var currentConfiguration: QuietCardTimelineRowConfiguration

    init(configuration: QuietCardTimelineRowConfiguration) {
        currentConfiguration = configuration
        super.init(frame: .zero)
        setupViews()
        apply(configuration: configuration)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    var configuration: UIContentConfiguration {
        get { currentConfiguration }
        set {
            guard let configuration = newValue as? QuietCardTimelineRowConfiguration else { return }
            apply(configuration: configuration)
        }
    }

    private func setupViews() {
        backgroundColor = .clear
        isAccessibilityElement = false

        markView.contentMode = .center
        markView.setContentHuggingPriority(.required, for: .horizontal)
        markView.setContentCompressionResistancePriority(.required, for: .horizontal)
        // The longer of title and status truncates when the row is too narrow (`apply`).
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.lineBreakMode = .byTruncatingTail
        statusLabel.adjustsFontForContentSizeCategory = true
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)
        chevronView.contentMode = .center
        chevronView.preferredSymbolConfiguration = ChatFoldLine.chevronConfiguration
        chevronView.image = UIImage(systemName: "chevron.right")
        chevronView.setContentHuggingPriority(.required, for: .horizontal)
        chevronView.setContentCompressionResistancePriority(.required, for: .horizontal)
        for label in [titleLabel, statusLabel] {
            // The line's button reads the whole line; its parts are not elements.
            label.isAccessibilityElement = false
        }

        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = ChatFoldLine.markTextGap
        stack.isUserInteractionEnabled = false
        for view in [markView, titleLabel, statusLabel, chevronView] {
            stack.addArrangedSubview(view)
        }
        button.translatesAutoresizingMaskIntoConstraints = false
        // The button takes the line's width; its own (empty) size must not narrow the line.
        button.setContentHuggingPriority(.fittingSizeLevel, for: .horizontal)
        button.setContentCompressionResistancePriority(.fittingSizeLevel, for: .horizontal)
        button.addAction(UIAction { [weak self] _ in self?.currentConfiguration.onOpen?() }, for: .primaryActionTriggered)
        button.onHighlightChange = { [weak self] pressed in
            self?.stack.alpha = pressed ? ChatFoldLine.pressedAlpha : 1
        }
        addSubview(stack)
        addSubview(button)

        // The line starts at the row's text edge, level with the replies, inside a
        // 44 pt touch row; a larger text size makes the row taller around it.
        let minimumHeight = heightAnchor.constraint(greaterThanOrEqualToConstant: ChatFoldLine.minimumHeight)
        minimumHeight.priority = .required - 1
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: Self.verticalInset),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -Self.verticalInset),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            minimumHeight,
            button.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            button.topAnchor.constraint(equalTo: topAnchor),
            button.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.apply(configuration: self.currentConfiguration)
        }
    }

    private static let verticalInset: CGFloat = 11

    private func apply(configuration: QuietCardTimelineRowConfiguration) {
        currentConfiguration = configuration
        let palette = ThemeRuntimeState.currentPalette()
        let font = ChatFoldLine.font(compatibleWith: traitCollection)
        let wraps = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        titleLabel.font = font
        statusLabel.font = font
        titleLabel.numberOfLines = wraps ? 0 : 1
        markView.preferredSymbolConfiguration = ChatFoldLine.markConfiguration(for: font)
        markView.image = UIImage(systemName: TraceEventCardChrome.symbolName(for: configuration.accent))
        markView.tintColor = TraceEventCardChrome.color(for: configuration.accent, palette: palette)

        let status = configuration.status?.trimmingCharacters(in: .whitespacesAndNewlines)
        let shownStatus = status?.isEmpty == false ? status : nil
        // The shorter part stays whole: a job's title gives way to its status word, a
        // report's first line to its sender.
        let statusTruncates = (shownStatus?.count ?? 0) > configuration.title.count
        titleLabel.setContentCompressionResistancePriority(statusTruncates ? .defaultHigh : .defaultHigh - 1, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(statusTruncates ? .defaultHigh - 1 : .defaultHigh, for: .horizontal)
        titleLabel.text = configuration.title
        titleLabel.textColor = palette.ui.fgDim
        statusLabel.text = shownStatus.map { " \u{00B7} \($0)" }
        statusLabel.isHidden = shownStatus == nil
        // The status text starts with its " \u{00B7} ", so every dot in the line has the same gaps.
        stack.setCustomSpacing(shownStatus == nil ? ChatFoldLine.markTextGap : 0, after: titleLabel)
        statusLabel.textColor = palette.ui.fgDim
        let canOpen = configuration.onOpen != nil
        chevronView.isHidden = !canOpen
        chevronView.tintColor = palette.ui.fgDim
        stack.alpha = button.isHighlighted ? ChatFoldLine.pressedAlpha : 1

        button.isUserInteractionEnabled = canOpen
        button.isAccessibilityElement = true
        button.accessibilityIdentifier = "chat.timeline.row.\(configuration.itemID).line"
        button.accessibilityLabel = [configuration.title, shownStatus].compactMap(\.self).joined(separator: ", ")
        button.accessibilityTraits = canOpen ? .button : .staticText
        button.accessibilityHint = canOpen ? String(localized: "Shows details") : nil
    }
}
