import UIKit

/// What the asker wrote about a question, whole, in a frame that says whose words they are:
///
/// ```
/// ┌──────────────────────────────────────┐
/// │ From the agent                       │ only where an agent asks
/// │ Markdown: words, tables, lists, code │
/// └──────────────────────────────────────┘
/// ```
///
/// Reusable wherever a question is shown; `fit(width:)` before it is measured.
@MainActor
final class AskContextView: UIView {
    private let captionLabel = UILabel()
    private let markdownView = AssistantMarkdownContentView()
    private let stack = UIStackView()
    private let density: AskOptionDensity
    /// The words grew or shrank by themselves: a picture or diagram came later.
    var onHeightChange: (() -> Void)?
    private var lastHeight: CGFloat = 0

    init(density: AskOptionDensity) {
        self.density = density
        super.init(frame: .zero)
        captionLabel.text = "From the agent"
        captionLabel.accessibilityIdentifier = "ask.context.caption"
        captionLabel.numberOfLines = 0
        markdownView.backgroundColor = .clear
        markdownView.setContentHuggingPriority(.required, for: .vertical)
        markdownView.setContentCompressionResistancePriority(.required, for: .vertical)
        stack.axis = .vertical
        stack.spacing = AskStyle.contextCaptionGap
        stack.isLayoutMarginsRelativeArrangement = true
        stack.directionalLayoutMargins = AskStyle.contextInsets
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(captionLabel)
        stack.addArrangedSubview(markdownView)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(
        markdown: String,
        isAgents: Bool,
        colors: ComposerThemeColors,
        resourceAccess: MarkdownResourceAccess
    ) {
        AskStyle.frame(layer, colors)
        captionLabel.font = AskStyle.contextCaption
        captionLabel.textColor = AskStyle.quiet(colors)
        captionLabel.setHiddenIfChanged(!isAgents)
        // Inside the card text selection stays off: a drag on the card scrolls it.
        markdownView.apply(configuration: .make(
            content: markdown,
            isStreaming: false,
            themeID: ThemeRuntimeState.currentThemeID(),
            textSelectionEnabled: density == .expanded,
            resourceAccess: resourceAccess,
            readerPreferences: FullScreenReaderPreferences(textScale: AskStyle.contextScale(density), spacing: .standard),
            renderingMode: .staticReader,
            compactCodeBlocks: density == .inline
        ))
    }

    /// The width it is drawn at, for diagrams and pictures that wait for one.
    func fit(width: CGFloat) { markdownView.hostLayoutWidth = innerWidth(width) }

    /// Runs a measurement of a view it stands in, with its words as high as `width` makes them.
    func measure<T>(atWidth width: CGFloat, _ body: () -> T) -> T {
        fit(width: width)
        return markdownView.measure(atWidth: innerWidth(width), body)
    }

    private func innerWidth(_ width: CGFloat) -> CGFloat {
        width - AskStyle.contextInsets.leading - AskStyle.contextInsets.trailing
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard abs(bounds.height - lastHeight) > 0.5 else { return }
        lastHeight = bounds.height
        onHeightChange?()
    }

    // MARK: Headline

    /// A sender-supplied title is plain text; a title split off a question may
    /// carry inline Markdown.
    static func titleText(_ text: String, verbatim: Bool, font: UIFont, color: UIColor) -> NSAttributedString {
        verbatim
            ? NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
            : inlineMarkdown(text, font: font, color: color)
    }

    /// Inline Markdown (bold, italic, code) in the title's font; plain text when
    /// the string does not parse.
    static func inlineMarkdown(_ text: String, font: UIFont, color: UIColor) -> NSAttributedString {
        guard let parsed = try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) else {
            return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        }
        let result = NSMutableAttributedString()
        for run in parsed.runs {
            var runFont = font
            if let intent = run.inlinePresentationIntent {
                var traits = font.fontDescriptor.symbolicTraits
                if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
                if intent.contains(.emphasized) { traits.insert(.traitItalic) }
                if let descriptor = font.fontDescriptor.withSymbolicTraits(traits) {
                    runFont = UIFont(descriptor: descriptor, size: font.pointSize)
                }
                if intent.contains(.code) {
                    runFont = UIFont.monospacedSystemFont(ofSize: font.pointSize * 0.94, weight: .medium)
                }
            }
            result.append(NSAttributedString(
                string: String(parsed[run.range].characters),
                attributes: [.font: runFont, .foregroundColor: color]
            ))
        }
        return result
    }
}
