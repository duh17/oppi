import UIKit

/// The live view under a tool row (`TimelineLiveStreamTail`): the stream the running turn's
/// tool names, as a Markdown stream embed draws it (it connects only while it shows), its label,
/// and Open, which opens the stream's viewer beside the chat where there is room. It shows only
/// while the turn runs, so a publish that ends here waits for the agent's next step.
struct LiveStreamTimelineRowConfiguration: UIContentConfiguration {
    let tail: TimelineLiveStreamTail

    func makeContentView() -> any UIView & UIContentView {
        LiveStreamTimelineRowContentView(configuration: self)
    }

    func updated(for state: any UIConfigurationState) -> Self {
        self
    }
}

final class LiveStreamTimelineRowContentView: UIView, UIContentView {
    /// At most this wide, so a wide window does not make the view a screen tall.
    private static let maxWidth = MarkdownEmbedSize("520")
    private let live = NativeMarkdownLiveStreamView()
    private let caption = UILabel()
    private let openButton = UIButton(type: .system)
    private var currentConfiguration: LiveStreamTimelineRowConfiguration

    init(configuration: LiveStreamTimelineRowConfiguration) {
        currentConfiguration = configuration
        super.init(frame: .zero)
        caption.font = UIFont.preferredFont(forTextStyle: .caption1)
        caption.adjustsFontForContentSizeCategory = true
        caption.isAccessibilityElement = false
        live.waitsForAgent = true
        openButton.addAction(UIAction { [weak self] _ in self?.live.openViewer() }, for: .primaryActionTriggered)
        // The label and Open sit at the view's leading edge; the spacer takes the rest of the row.
        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for view in [caption, openButton] as [UIView] {
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let footer = UIStackView(arrangedSubviews: [caption, openButton, spacer])
        footer.axis = .horizontal
        footer.alignment = .center
        footer.spacing = 6
        let stack = UIStackView(arrangedSubviews: [live, footer])
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            // Indented under the tool row's icon, like a subagent's tail.
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
        apply(configuration)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    var configuration: UIContentConfiguration {
        get { currentConfiguration }
        set {
            guard let configuration = newValue as? LiveStreamTimelineRowConfiguration else { return }
            apply(configuration)
        }
    }

    private func apply(_ configuration: LiveStreamTimelineRowConfiguration) {
        currentConfiguration = configuration
        let tail = configuration.tail
        let palette = ThemeRuntimeState.currentPalette()
        live.apply(
            embed: MarkdownStreamEmbed(name: tail.stream.name, label: tail.stream.label, size: Self.maxWidth, serverID: tail.serverID),
            renderingMode: .live,
            preferredDisplayWidth: nil
        )
        caption.text = tail.stream.label
        caption.textColor = palette.fgDim
        var open = UIButton.Configuration.plain()
        open.attributedTitle = AttributedString(
            String(localized: "Open"),
            attributes: AttributeContainer([.font: UIFont.preferredFont(forTextStyle: .caption1)])
        )
        open.image = UIImage(systemName: "arrow.up.left.and.arrow.down.right", withConfiguration: UIImage.SymbolConfiguration(textStyle: .caption2))
        open.imagePadding = 4
        open.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4)
        open.baseForegroundColor = palette.ui.blue
        openButton.configuration = open
        let id = "chat.timeline.liveStream.\(tail.stream.name)"
        accessibilityIdentifier = id
        live.accessibilityIdentifier = "\(id).view"
        openButton.accessibilityIdentifier = "\(id).open"
        openButton.accessibilityLabel = String(localized: "Open \(tail.stream.label) live view")
    }
}
