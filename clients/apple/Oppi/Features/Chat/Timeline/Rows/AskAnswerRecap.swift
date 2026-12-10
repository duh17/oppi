import UIKit

/// An answered ask's recap in the chat style, which keeps trailing bubbles for what the
/// owner wrote: folded, the bubble names each question on one dim line with the answer
/// under it; opened, it draws the full option list (`ToolCallFormatting.askAnswerSummary`)
/// as its text. Full draws the full list and never folds.
///
/// The row reads only the answer's own pairs, from the interactive call's result, so no
/// tool is known here by name.
struct AskAnswerRecap {
    let pairs: [AskAnswerPair]
    let isExpanded: Bool
    /// The row's fold owner; the footer's tap and its accessibility activation share it.
    var onToggle: (() -> Void)?

    /// "3 answers · show questions", or "Hide questions" while open.
    var footerTitle: String {
        if isExpanded {
            return pairs.count == 1 ? String(localized: "Hide question") : String(localized: "Hide questions")
        }
        let answers = pairs.count == 1
            ? String(localized: "1 answer")
            : String(localized: "\(pairs.count) answers")
        let show = pairs.count == 1 ? String(localized: "show question") : String(localized: "show questions")
        return "\(answers) \u{00B7} \(show)"
    }
}

/// The folded pairs and the footer that opens or closes the recap, inside the user bubble.
final class AskAnswerRecapView: UIView {
    private let stack = UIStackView()
    private let pairStack = UIStackView()
    private let footer = UIButton(type: .custom)
    private let footerLabel = UILabel()
    private var onToggle: (() -> Void)?
    /// What the pairs were last built from, so a reapplied configuration keeps its views.
    private var renderedPairs: [AskAnswerPair] = []
    private var renderedColor: UIColor?

    override init(frame: CGRect) {
        super.init(frame: frame)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 8
        pairStack.axis = .vertical
        pairStack.alignment = .fill
        pairStack.spacing = 8

        footerLabel.font = .preferredFont(forTextStyle: .subheadline)
        footerLabel.adjustsFontForContentSizeCategory = true
        footerLabel.numberOfLines = 0
        footerLabel.isUserInteractionEnabled = false
        footerLabel.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(footerLabel)
        footer.addAction(UIAction { [weak self] _ in self?.onToggle?() }, for: .primaryActionTriggered)
        footer.isAccessibilityElement = true
        footer.accessibilityTraits = .button

        stack.addArrangedSubview(pairStack)
        stack.addArrangedSubview(footer)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            // Pin both horizontal edges to `footer` (equality, not `<=`) so Auto Layout
            // always derives `footerLabel`'s wrapping width from the bubble instead of
            // latching onto a transient narrow pass (`preferredMaxLayoutWidth`).
            footerLabel.topAnchor.constraint(equalTo: footer.topAnchor),
            footerLabel.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            footerLabel.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            footerLabel.bottomAnchor.constraint(equalTo: footer.bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The footer stays inside the bubble's padding, so its touch reaches past its text
    /// to a finger's height; the bubble itself also folds on a tap (the cell's selection).
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let footerFrame = footer.convert(footer.bounds, to: self)
        let grow = max(0, (44 - footerFrame.height) / 2)
        if !footer.isHidden, footerFrame.insetBy(dx: 0, dy: -grow).contains(point) { return footer }
        return super.hitTest(point, with: event)
    }

    func apply(_ recap: AskAnswerRecap, textColor: UIColor, identifierScope: String?) {
        onToggle = recap.onToggle
        pairStack.isHidden = recap.isExpanded
        if !recap.isExpanded, recap.pairs != renderedPairs || renderedColor != textColor {
            rebuildPairs(recap.pairs, textColor: textColor)
        }
        let dim = Self.dimColor(textColor)
        let font = UIFont.preferredFont(forTextStyle: .subheadline)
        let footerText = NSMutableAttributedString(
            string: recap.footerTitle,
            attributes: [.font: font, .foregroundColor: dim]
        )
        let symbolConfig = UIImage.SymbolConfiguration(font: font, scale: .small)
            .applying(UIImage.SymbolConfiguration(weight: .semibold))
        if let chevron = UIImage(
            systemName: recap.isExpanded ? "chevron.up" : "chevron.down",
            withConfiguration: symbolConfig
        )?.withTintColor(dim, renderingMode: .alwaysOriginal) {
            footerText.append(
                NSAttributedString(string: "\u{00A0}\u{202F}", attributes: [.font: font, .foregroundColor: dim])
            )
            footerText.append(NSAttributedString(attachment: NSTextAttachment(image: chevron)))
        }
        footerLabel.attributedText = footerText
        footer.accessibilityLabel = recap.isExpanded
            ? recap.footerTitle
            : (recap.pairs.count == 1 ? String(localized: "Show question") : String(localized: "Show questions"))
        footer.accessibilityValue = recap.isExpanded
            ? String(localized: "Expanded")
            : String(localized: "Collapsed")
        footer.accessibilityIdentifier = identifierScope.map { "\($0).ask-recap.toggle" }
    }

    private func rebuildPairs(_ pairs: [AskAnswerPair], textColor: UIColor) {
        renderedPairs = pairs
        renderedColor = textColor
        for view in pairStack.arrangedSubviews {
            pairStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for pair in pairs {
            let question = UILabel()
            question.text = pair.question
            question.font = .preferredFont(forTextStyle: .subheadline)
            question.adjustsFontForContentSizeCategory = true
            question.textColor = Self.dimColor(textColor)
            question.numberOfLines = 1
            question.lineBreakMode = .byTruncatingTail
            let answer = UILabel()
            answer.text = pair.answer
            answer.font = AppFont.messageBody
            answer.adjustsFontForContentSizeCategory = true
            answer.textColor = textColor
            answer.numberOfLines = 0
            let pairView = UIStackView(arrangedSubviews: [question, answer])
            pairView.axis = .vertical
            pairView.spacing = 2
            // One stop for VoiceOver: the whole question, then what was chosen.
            pairView.isAccessibilityElement = true
            pairView.accessibilityLabel = "\(pair.question), \(pair.answer)"
            pairStack.addArrangedSubview(pairView)
        }
    }

    /// Secondary text on the user bubble: the bubble's own text, quieter.
    private static func dimColor(_ textColor: UIColor) -> UIColor {
        textColor.withAlphaComponent(0.72)
    }
}
