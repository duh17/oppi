import UIKit

struct CustomTimelineRowConfiguration: UIContentConfiguration {
    let message: String
    let presentation: TraceEventPresentation
    let isExpanded: Bool
    let bodyWidth: CGFloat
    var openFullScreen: ((ChatReaderPayload) -> Void)?
    var onToggleExpand: (() -> Void)?
    /// Runs one of the card's actions (`TraceEventPresentation.runnableActions`).
    var onAction: ((TraceEventPresentation.Action, UIView) -> Void)?
    /// The row's item, which names each action button for UI tests.
    var itemID = ""
    /// The chat style draws a closed event as one line (`QuietCardTimelineRowContent`),
    /// so the card is always open: its whole (bounded) body wraps, a collapse chevron
    /// shows, and its tap closes it, whether or not its body expands.
    var foldsToLine = false
    /// The picture of the thing the card was sent from, an attachment of the chat.
    var fetchStill: ThingCardView.FetchStill?
    var sessionId: String?

    /// Whether a tap on the card opens or closes it.
    var canToggle: Bool { canExpand || foldsToLine }

    var canExpand: Bool {
        guard let body = presentation.body?.trimmingCharacters(in: .whitespacesAndNewlines),
              !body.isEmpty else { return false }
        let font = UIFont.preferredFont(forTextStyle: .caption1)
        let height = (body as NSString).boundingRect(
            with: CGSize(width: max(1, bodyWidth), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font],
            context: nil
        ).height
        return height > font.lineHeight * 2 + 1
    }

    func makeContentView() -> any UIView & UIContentView {
        CustomTimelineRowContentView(configuration: self)
    }

    func updated(for state: any UIConfigurationState) -> Self {
        self
    }
}

final class CustomTimelineRowContentView: UIView, UIContentView, TimelineRowInteractionProvider, UIGestureRecognizerDelegate {
    private let containerView = UIView()
    private let stackView = UIStackView()
    private let headerStack = UIStackView()
    private let iconImageView = UIImageView()
    private let titleStack = UIStackView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let statusLabel = CustomTimelinePillLabel()
    private let foldChevronView = UIImageView()
    private let bodyLabel = UILabel()
    private let bashBodyView = BashToolRowView()
    private let terminalHitControl = UIButton(type: .custom)
    private let fieldsLabel = UILabel()
    private var thingCard: (view: ThingCardView, theme: ThemeID)?
    private let actionsView = TimelineCardActionsView()

    private var currentConfiguration: CustomTimelineRowConfiguration
    private var contextMenuHandler: TimelineRowContextMenuHandler?
    private lazy var cardTap = UITapGestureRecognizer(target: self, action: #selector(toggleExpand))

    var copyableText: String? {
        let message = currentConfiguration.message.trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? nil : message
    }

    var additionalMenuActions: [UIAction] {
        guard currentConfiguration.canExpand,
              let body = currentConfiguration.presentation.body?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !body.isEmpty else { return [] }
        return [
            UIAction(
                title: String(localized: "Open Full Screen"),
                image: UIImage(systemName: "arrow.up.left.and.arrow.down.right")
            ) { [weak self] _ in
                self?.openBodyFullScreen()
            }
        ]
    }

    var interactionFeedbackView: UIView { containerView }

    init(configuration: CustomTimelineRowConfiguration) {
        self.currentConfiguration = configuration
        super.init(frame: .zero)
        setupViews()
        apply(configuration: configuration)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    var configuration: UIContentConfiguration {
        get { currentConfiguration }
        set {
            guard let config = newValue as? CustomTimelineRowConfiguration else { return }
            apply(configuration: config)
        }
    }

    private func setupViews() {
        backgroundColor = .clear

        containerView.translatesAutoresizingMaskIntoConstraints = false
        containerView.layer.cornerRadius = TimelineBubbleStyle.bubbleCornerRadius
        containerView.layer.borderWidth = 1

        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.axis = .vertical
        stackView.alignment = .fill
        stackView.spacing = 8

        headerStack.axis = .horizontal
        headerStack.alignment = .top
        headerStack.spacing = 10

        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        iconImageView.contentMode = .scaleAspectFit

        titleStack.axis = .vertical
        titleStack.alignment = .fill
        titleStack.spacing = 2

        titleLabel.font = .preferredFont(forTextStyle: .subheadline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 2

        subtitleLabel.font = .preferredFont(forTextStyle: .caption1)
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.numberOfLines = 2

        statusLabel.font = .preferredFont(forTextStyle: .caption2)
        statusLabel.adjustsFontForContentSizeCategory = true
        statusLabel.layer.cornerRadius = 8
        statusLabel.layer.masksToBounds = true
        statusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        foldChevronView.contentMode = .center
        foldChevronView.setContentHuggingPriority(.required, for: .horizontal)
        foldChevronView.setContentCompressionResistancePriority(.required, for: .horizontal)

        bodyLabel.font = .preferredFont(forTextStyle: .caption1)
        bodyLabel.adjustsFontForContentSizeCategory = true
        bodyLabel.numberOfLines = 2
        bodyLabel.lineBreakMode = .byTruncatingTail
        bodyLabel.accessibilityIdentifier = "custom.preview"
        terminalHitControl.translatesAutoresizingMaskIntoConstraints = false
        terminalHitControl.accessibilityIdentifier = "custom.terminal"
        terminalHitControl.accessibilityLabel = String(localized: "Command output")
        terminalHitControl.addTarget(self, action: #selector(openBodyFullScreen), for: .touchUpInside)
        cardTap.delegate = self
        containerView.addGestureRecognizer(cardTap)

        fieldsLabel.font = .preferredFont(forTextStyle: .caption1)
        fieldsLabel.adjustsFontForContentSizeCategory = true
        fieldsLabel.numberOfLines = 0

        addSubview(containerView)
        containerView.addSubview(stackView)

        titleStack.addArrangedSubview(titleLabel)
        titleStack.addArrangedSubview(subtitleLabel)
        headerStack.addArrangedSubview(iconImageView)
        headerStack.addArrangedSubview(titleStack)
        headerStack.addArrangedSubview(statusLabel)
        headerStack.addArrangedSubview(foldChevronView)

        stackView.addArrangedSubview(headerStack)
        stackView.addArrangedSubview(bodyLabel)
        stackView.addArrangedSubview(bashBodyView)
        stackView.addArrangedSubview(fieldsLabel)
        let actionsRow = UIStackView(arrangedSubviews: [actionsView, UIView()])
        actionsRow.axis = .horizontal
        stackView.addArrangedSubview(actionsRow)
        bashBodyView.addSubview(terminalHitControl)

        let handler = TimelineRowContextMenuHandler()
        handler.provider = self
        containerView.addInteraction(UIContextMenuInteraction(delegate: handler))
        contextMenuHandler = handler

        NSLayoutConstraint.activate([
            containerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            containerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            containerView.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            containerView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),

            stackView.leadingAnchor.constraint(equalTo: containerView.leadingAnchor, constant: 12),
            stackView.trailingAnchor.constraint(equalTo: containerView.trailingAnchor, constant: -12),
            stackView.topAnchor.constraint(equalTo: containerView.topAnchor, constant: 12),
            stackView.bottomAnchor.constraint(equalTo: containerView.bottomAnchor, constant: -12),

            terminalHitControl.leadingAnchor.constraint(equalTo: bashBodyView.leadingAnchor),
            terminalHitControl.trailingAnchor.constraint(equalTo: bashBodyView.trailingAnchor),
            terminalHitControl.topAnchor.constraint(equalTo: bashBodyView.topAnchor),
            terminalHitControl.bottomAnchor.constraint(equalTo: bashBodyView.bottomAnchor),

            iconImageView.widthAnchor.constraint(equalToConstant: 17),
            iconImageView.heightAnchor.constraint(equalToConstant: 17),
        ])
    }

    private func apply(configuration: CustomTimelineRowConfiguration) {
        currentConfiguration = configuration

        let palette = ThemeRuntimeState.currentPalette()
        let accent = TraceEventCardChrome.color(for: configuration.presentation.accent, palette: palette)

        containerView.backgroundColor = palette.ui.bgHighlight.withAlphaComponent(0.55)
        containerView.layer.borderColor = palette.ui.comment.withAlphaComponent(0.22).cgColor

        iconImageView.image = .chatIcon(TraceEventCardChrome.icon(for: configuration.presentation.accent))
        iconImageView.tintColor = accent

        titleLabel.textColor = palette.ui.fg
        // What it was sent from has the name on its own card below: here it is who sent it.
        let thing = configuration.presentation.thing
        titleLabel.text = thing == nil ? configuration.presentation.title : configuration.presentation.status

        let subtitle = configuration.presentation.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        subtitleLabel.isHidden = subtitle?.isEmpty ?? true
        subtitleLabel.textColor = palette.ui.fgDim
        subtitleLabel.text = subtitle

        let status = configuration.presentation.status?.trimmingCharacters(in: .whitespacesAndNewlines)
        statusLabel.isHidden = status?.isEmpty ?? true || thing != nil
        statusLabel.text = status?.lowercased()
        statusLabel.textColor = accent
        statusLabel.backgroundColor = accent.withAlphaComponent(0.16)

        // Open in the chat style, the card reads like the other open rows: a collapse
        // chevron, and its whole body as wrapped text rather than a terminal viewport.
        foldChevronView.isHidden = !configuration.foldsToLine
        foldChevronView.tintColor = palette.ui.comment
        foldChevronView.image = configuration.foldsToLine
            ? UIImage.scaledSymbol("chevron.up", style: .caption1, weight: .semibold)
            : nil

        let body = configuration.presentation.body?.trimmingCharacters(in: .whitespacesAndNewlines)
        let showTerminal = !configuration.foldsToLine && configuration.canExpand && configuration.isExpanded
        bodyLabel.numberOfLines = configuration.foldsToLine ? 0 : 2
        bodyLabel.isHidden = body?.isEmpty ?? true || showTerminal
        bodyLabel.textColor = palette.ui.fg.withAlphaComponent(0.9)
        bodyLabel.text = body
        bashBodyView.isHidden = !showTerminal
        terminalHitControl.isHidden = !showTerminal
        if showTerminal, let body {
            bashBodyView.outputShouldAutoFollow = false
            bashBodyView.applyTheme(palette)
            let result = bashBodyView.apply(
                input: BashRenderInput(command: nil, output: body, unwrapped: false,
                                       isError: false, isStreaming: false),
                outputColor: palette.ui.fg,
                wasOutputVisible: false
            )
            bashBodyView.outputContainer.isHidden = !result.showOutput
            bashBodyView.outputLabel.isUserInteractionEnabled = false
            bashBodyView.outputScrollView.isScrollEnabled = true
            bashBodyView.outputScrollView.delaysContentTouches = false
            let mode = ToolRowViewportCalculator.ViewportMode.output
            let geometry = ToolRowViewportCalculator.geometryContext(
                for: self,
                cellWidth: configuration.bodyWidth + 12,
                fallbackHeight: bounds.height
            )
            bashBodyView.outputViewportHeightConstraint?.constant = ToolRowViewportCalculator.preferredViewportHeight(
                for: bashBodyView.outputLabel,
                in: bashBodyView.outputContainer,
                mode: mode,
                expandedScrollView: nil,
                expandedLabelWidthConstraint: nil,
                outputScrollView: bashBodyView.outputScrollView,
                outputUsesUnwrappedLayout: false,
                outputLabelWidthConstraint: bashBodyView.outputLabelWidthConstraint,
                geometry: geometry
            )
        } else {
            bashBodyView.resetOutputState(outputColor: palette.ui.fg)
        }
        if showTerminal {
            bashBodyView.bringSubviewToFront(terminalHitControl)
        }

        let fields = formattedFields(configuration.presentation.fields ?? [])
        fieldsLabel.isHidden = fields == nil
        fieldsLabel.textColor = palette.ui.fgDim
        fieldsLabel.attributedText = fields

        showThing(thing, configuration: configuration, palette: palette)

        actionsView.apply(
            actions: configuration.presentation.runnableActions,
            itemID: configuration.itemID,
            font: .preferredFont(forTextStyle: .subheadline),
            tint: palette.ui.blue,
            onAction: configuration.onAction
        )
        actionsView.superview?.isHidden = actionsView.isHidden
    }

    private func showThing(_ thing: ThingCard?, configuration: CustomTimelineRowConfiguration, palette: ThemePalette) {
        let theme = ThemeRuntimeState.currentThemeID()
        guard thingCard?.view.card != thing || thingCard?.theme != theme else { return }
        thingCard?.view.removeFromSuperview()
        thingCard = thing.map { thing in
            (ThingCardView(
                card: thing, identifier: "chat.timeline.card.\(configuration.itemID).thing", textColor: palette.ui.fg, palette: palette,
                sessionId: configuration.sessionId, fetchStill: configuration.fetchStill
            ), theme)
        }
        guard let view = thingCard?.view, let index = stackView.arrangedSubviews.firstIndex(of: fieldsLabel) else { return }
        stackView.insertArrangedSubview(view, at: index)
    }

    @objc private func toggleExpand() {
        guard currentConfiguration.canToggle else { return }
        currentConfiguration.onToggleExpand?()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === cardTap else { return true }
        guard currentConfiguration.canToggle else { return false }
        var current = touch.view
        while let candidate = current {
            if candidate is UIButton || candidate is ThingCardView
                || candidate === bashBodyView
                || candidate === terminalHitControl
                || candidate === bashBodyView.outputContainer {
                return false
            }
            current = candidate.superview
        }
        return true
    }

    @objc private func openBodyFullScreen() {
        guard let body = currentConfiguration.presentation.body?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !body.isEmpty else { return }
        let content = FullScreenCodeContent.terminal(content: body, command: nil)
        let card = currentConfiguration.presentation
        let payload = ChatReaderPayload(content: content).opened(from: ChatReaderSource(
            name: card.title, picture: .chatIcon(TraceEventCardChrome.icon(for: card.accent))
        ))
        if let openFullScreen = currentConfiguration.openFullScreen {
            openFullScreen(payload)
            return
        }
        if ChatReaderOpenLookup.open(payload, from: self) {
            return
        }
        ToolTimelineRowPresentationHelpers.presentFullScreenContent(content, from: self)
    }

    private func formattedFields(_ fields: [TraceEventPresentationField]) -> NSAttributedString? {
        let visibleFields = fields.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !visibleFields.isEmpty else { return nil }

        let palette = ThemeRuntimeState.currentPalette()
        let result = NSMutableAttributedString()
        for (index, field) in visibleFields.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(string: "\n"))
            }
            result.append(NSAttributedString(
                string: "\(field.label): ",
                attributes: [
                    .foregroundColor: palette.ui.comment,
                    .font: UIFont.preferredFont(forTextStyle: .caption1),
                ]
            ))
            result.append(NSAttributedString(
                string: field.value,
                attributes: [
                    .foregroundColor: palette.ui.fgDim,
                    .font: UIFont.preferredFont(forTextStyle: .caption1),
                ]
            ))
        }
        return result
    }
}

private final class CustomTimelinePillLabel: UILabel {
    var insets = UIEdgeInsets(top: 3, left: 7, bottom: 3, right: 7)

    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(
            width: size.width + insets.left + insets.right,
            height: size.height + insets.top + insets.bottom
        )
    }

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: insets))
    }
}
