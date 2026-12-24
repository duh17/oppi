import UIKit

/// An answered question in the chat (`TraceEventPresentation.answers`):
///
/// ```
/// ┌──────────────────────────────────────┐
/// │ Question               ✓ You answered │
/// │ Which icon should the app get?       │
/// │ ▣  Glass house                       │ the pick with its picture
/// │    This one, but darker              │ and the remark
/// └──────────────────────────────────────┘
/// ```
struct AnsweredQuestionTimelineRowConfiguration: UIContentConfiguration {
    let title: String
    let status: String?
    let answers: [TraceEventPresentation.Answer]
    /// What Copy takes: the card as text.
    let message: String
    let resourceAccess: MarkdownResourceAccess

    func makeContentView() -> any UIView & UIContentView {
        AnsweredQuestionTimelineRowContentView(configuration: self)
    }

    func updated(for state: any UIConfigurationState) -> Self { self }
}

final class AnsweredQuestionTimelineRowContentView: UIView, UIContentView, TimelineRowInteractionProvider {
    private let container = UIView()
    private let captionLabel = UILabel()
    private let statusLabel = UILabel()
    private let titleLabel = UILabel()
    private let answerStack = UIStackView()
    private var answerViews: [AnswerView] = []
    private var contextMenuHandler: TimelineRowContextMenuHandler?
    private var shown: AnsweredQuestionTimelineRowConfiguration

    var configuration: UIContentConfiguration {
        get { shown }
        set {
            guard let next = newValue as? AnsweredQuestionTimelineRowConfiguration else { return }
            shown = next
            apply()
        }
    }

    var copyableText: String? { shown.message }
    var interactionFeedbackView: UIView { container }

    init(configuration: AnsweredQuestionTimelineRowConfiguration) {
        shown = configuration
        super.init(frame: .zero)
        captionLabel.text = "Question"
        titleLabel.numberOfLines = 0
        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .right
        statusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        answerStack.axis = .vertical
        answerStack.spacing = AskStyle.sectionGap
        let caption = UIStackView(arrangedSubviews: [captionLabel, statusLabel])
        caption.alignment = .firstBaseline
        caption.spacing = 8
        let stack = UIStackView(arrangedSubviews: [caption, titleLabel, answerStack])
        stack.axis = .vertical
        stack.setCustomSpacing(4, after: caption)
        stack.setCustomSpacing(10, after: titleLabel)
        for view in [container, stack] { view.translatesAutoresizingMaskIntoConstraints = false }
        addSubview(container)
        container.addSubview(stack)
        let insets = AskStyle.settledInsets
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: leadingAnchor),
            container.trailingAnchor.constraint(equalTo: trailingAnchor),
            container.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            container.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: insets.leading),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -insets.trailing),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: insets.top),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -insets.bottom),
        ])
        let handler = TimelineRowContextMenuHandler()
        handler.provider = self
        container.addInteraction(UIContextMenuInteraction(delegate: handler))
        contextMenuHandler = handler
        accessibilityIdentifier = "ask.answered"
        apply()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func apply() {
        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        AskStyle.settled(container.layer, colors)
        captionLabel.font = AskStyle.caption
        captionLabel.textColor = AskStyle.quiet(colors)
        statusLabel.attributedText = shown.status.map { Self.statusLine($0, color: AskStyle.done(colors)) }
        titleLabel.font = AskStyle.settledTitle
        titleLabel.textColor = AskStyle.text(colors)
        titleLabel.text = shown.title

        while answerViews.count > shown.answers.count { answerViews.removeLast().removeFromSuperview() }
        while answerViews.count < shown.answers.count {
            let view = AnswerView()
            answerViews.append(view)
            answerStack.addArrangedSubview(view)
        }
        for (view, answer) in zip(answerViews, shown.answers) {
            view.apply(answer, access: shown.resourceAccess, colors: colors)
        }
        isAccessibilityElement = true
        accessibilityLabel = (["Question", shown.title, shown.status].compactMap(\.self)
            + shown.answers.map(\.spoken)).joined(separator: ". ")
    }

    private static func statusLine(_ status: String, color: UIColor) -> NSAttributedString {
        let font = AskStyle.caption
        let line = NSMutableAttributedString()
        if let check = UIImage.scaledSymbol("checkmark.circle", style: .footnote, color: color) {
            line.append(NSAttributedString(attachment: NSTextAttachment(image: check)))
            line.append(NSAttributedString(string: " "))
        }
        line.append(NSAttributedString(string: status))
        line.addAttributes([.font: font, .foregroundColor: color], range: NSRange(location: 0, length: line.length))
        return line
    }
}

private extension TraceEventPresentation.Answer {
    /// The pick by name, or the person's own words; nil when they passed over it.
    var given: String? { picked.isEmpty ? AskOption.nonBlank(remark) : picked.joined(separator: ", ") }
    /// The words beside a pick.
    var beside: String? { picked.isEmpty ? nil : AskOption.nonBlank(remark) }

    var spoken: String {
        [question, given ?? "Skipped", beside].compactMap(\.self).joined(separator: ". ")
    }
}

private final class AnswerView: UIView {
    private let imageView = ArtifactPreviewView()
    private let questionLabel = UILabel()
    private let givenLabel = UILabel()
    private let fileLabel = UILabel()
    private let besideLabel = UILabel()

    init() {
        super.init(frame: .zero)
        imageView.layer.cornerRadius = AskStyle.settledCorner
        imageView.layer.cornerCurve = .continuous
        let labels = [questionLabel, givenLabel, fileLabel, besideLabel]
        for label in labels { label.numberOfLines = 0 }
        let texts = UIStackView(arrangedSubviews: labels)
        texts.axis = .vertical
        let row = UIStackView(arrangedSubviews: [imageView, texts])
        row.alignment = .center
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalToConstant: AskStyle.settledImageSide),
            imageView.heightAnchor.constraint(equalToConstant: AskStyle.settledImageSide),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(_ answer: TraceEventPresentation.Answer, access: MarkdownResourceAccess, colors: ComposerThemeColors) {
        let image = answer.file.flatMap { $0.isImage ? $0 : nil }
        imageView.setHiddenIfChanged(image == nil)
        if let image { imageView.apply(image, side: AskStyle.settledImageSide, from: access.artifacts, look: AskStyle.preview(colors)) }
        questionLabel.font = AskStyle.caption
        givenLabel.font = AskStyle.label(.pick)
        fileLabel.font = AskStyle.caption
        besideLabel.font = AskStyle.settledRemark
        questionLabel.text = answer.question
        givenLabel.text = answer.given ?? "Skipped"
        fileLabel.text = image == nil ? answer.file?.about : nil
        besideLabel.text = answer.beside
        givenLabel.textColor = answer.given == nil ? AskStyle.quiet(colors) : AskStyle.text(colors)
        for label in [questionLabel, fileLabel, besideLabel] {
            label.textColor = AskStyle.quiet(colors)
            label.setHiddenIfChanged(label.text == nil)
        }
    }
}
