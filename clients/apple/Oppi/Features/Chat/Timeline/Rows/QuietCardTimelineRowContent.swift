import UIKit

/// A non-work event in the chat style, such as a background job's result, a child's
/// report, or a compaction, as one `ChatFoldLine`: the event's status mark in its
/// accent colour, then its title and status in the line's dim text
/// ("Background job bash-82 \u{00B7} failed \u{203A}"). Nothing is bordered, filled, or
/// monospaced; a tap opens the row Full draws.
///
/// It reads only a title, a status, an accent, and the card's actions, so no row
/// here knows a tool, extension, or job by name.
struct QuietCardTimelineRowConfiguration: UIContentConfiguration {
    let itemID: String
    let title: String
    let status: String?
    let accent: String?
    /// Opens the event's details; nil when it has none, so the line is no button.
    var onOpen: (() -> Void)?
    /// The card's runnable actions, drawn after the line ("Switch model…").
    var actions: [TraceEventPresentation.Action] = []
    /// Runs an action; the view is the button, for a popover to point at.
    var onAction: ((TraceEventPresentation.Action, UIView) -> Void)?

    func makeContentView() -> any UIView & UIContentView {
        QuietCardTimelineRowContentView(configuration: self)
    }

    func updated(for state: any UIConfigurationState) -> Self {
        self
    }
}

final class QuietCardTimelineRowContentView: UIView, UIContentView {
    private let foldLine = ChatFoldLineView()
    private let actionsView = TimelineCardActionsView()
    private var actionsGap: NSLayoutConstraint?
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

        foldLine.translatesAutoresizingMaskIntoConstraints = false
        foldLine.chevronView.image = UIImage(systemName: "chevron.right")
        foldLine.onTap = { [weak self] in self?.currentConfiguration.onOpen?() }
        addSubview(foldLine)

        actionsView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(actionsView)

        // The actions follow the line; the line gives way before they do.
        let actionsGap = actionsView.leadingAnchor.constraint(equalTo: foldLine.trailingAnchor)
        self.actionsGap = actionsGap
        NSLayoutConstraint.activate([
            foldLine.leadingAnchor.constraint(equalTo: leadingAnchor),
            foldLine.topAnchor.constraint(equalTo: topAnchor),
            foldLine.bottomAnchor.constraint(equalTo: bottomAnchor),
            actionsGap,
            actionsView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            actionsView.centerYAnchor.constraint(equalTo: centerYAnchor),
            actionsView.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
            actionsView.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
        ])
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.apply(configuration: self.currentConfiguration)
        }
    }

    private func apply(configuration: QuietCardTimelineRowConfiguration) {
        currentConfiguration = configuration
        let palette = ThemeRuntimeState.currentPalette()
        let font = foldLine.applyTypography(compatibleWith: traitCollection)
        let isStacked = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        foldLine.markView.image = UIImage(systemName: TraceEventCardChrome.symbolName(for: configuration.accent))
        foldLine.markView.tintColor = TraceEventCardChrome.color(for: configuration.accent, palette: palette)

        let status = configuration.status?.trimmingCharacters(in: .whitespacesAndNewlines)
        let shownStatus = status?.isEmpty == false ? status : nil
        // The shorter part stays whole: a job's title gives way to its status word, a
        // report's first line to its sender.
        let statusTruncates = (shownStatus?.count ?? 0) > configuration.title.count
        foldLine.titleLabel.setContentCompressionResistancePriority(statusTruncates ? .defaultHigh : .defaultHigh - 1, for: .horizontal)
        foldLine.detailLabel.setContentCompressionResistancePriority(statusTruncates ? .defaultHigh - 1 : .defaultHigh, for: .horizontal)
        foldLine.titleLabel.text = configuration.title
        foldLine.titleLabel.textColor = palette.ui.fgDim
        // Inline, the status text starts with its " · ", so every dot in the line has the same gaps.
        foldLine.detailLabel.text = isStacked ? shownStatus : shownStatus.map { " \u{00B7} \($0)" }
        foldLine.detailLabel.isHidden = shownStatus == nil
        foldLine.detailLabel.textColor = palette.ui.fgDim
        let canOpen = configuration.onOpen != nil
        foldLine.chevronView.isHidden = !canOpen
        foldLine.chevronView.tintColor = palette.ui.fgDim
        foldLine.syncHighlight()

        foldLine.button.isUserInteractionEnabled = canOpen
        foldLine.button.isAccessibilityElement = true
        foldLine.button.accessibilityIdentifier = "chat.timeline.row.\(configuration.itemID).line"
        foldLine.button.accessibilityLabel = [configuration.title, shownStatus].compactMap(\.self).joined(separator: ", ")
        foldLine.button.accessibilityTraits = canOpen ? .button : .staticText
        foldLine.button.accessibilityHint = canOpen ? String(localized: "Shows details") : nil

        actionsView.apply(
            actions: configuration.actions,
            itemID: configuration.itemID,
            font: font,
            tint: palette.ui.blue,
            onAction: configuration.onAction
        )
        actionsGap?.constant = configuration.actions.isEmpty ? 0 : ChatFoldLine.markTextGap * 2
    }
}

/// A card's actions as plain text buttons in the accent colour, one per action, by
/// title. Shared by the chat style's line and Full's card; it knows no action by name.
final class TimelineCardActionsView: UIStackView {
    private var onAction: ((TraceEventPresentation.Action, UIView) -> Void)?

    init() {
        super.init(frame: .zero)
        axis = .horizontal
        alignment = .center
        spacing = 12
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func apply(
        actions: [TraceEventPresentation.Action],
        itemID: String,
        font: UIFont,
        tint: UIColor,
        onAction: ((TraceEventPresentation.Action, UIView) -> Void)?
    ) {
        self.onAction = onAction
        let shown = onAction == nil ? [] : actions
        isHidden = shown.isEmpty
        for view in arrangedSubviews { view.removeFromSuperview() }
        for action in shown {
            var configuration = UIButton.Configuration.plain()
            configuration.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 0)
            configuration.attributedTitle = AttributedString(action.title, attributes: AttributeContainer([.font: font]))
            configuration.baseForegroundColor = tint
            let button = UIButton(configuration: configuration)
            button.accessibilityIdentifier = "chat.timeline.row.\(itemID).action.\(action.id)"
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.addAction(UIAction { [weak self, weak button] _ in
                guard let self, let button else { return }
                self.onAction?(action, button)
            }, for: .primaryActionTriggered)
            addArrangedSubview(button)
        }
    }
}
