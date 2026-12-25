import UIKit

/// How what a card tells of stands, as its symbol, colour and word.
struct PageCardState: Equatable {
    var icon: IconRole
    var tone: KeyPath<ThemeUIKitPalette, UIColor>
    /// What VoiceOver says for the symbol.
    var word: String

    static var failed: Self { .init(icon: .statusError, tone: \.red, word: String(localized: "Failed")) }
    static var waiting: Self { .init(icon: .statusBlockedOnQuestion, tone: \.orange, word: String(localized: "Waiting for you")) }
    static var done: Self { .init(icon: .statusDone, tone: \.green, word: String(localized: "Done")) }

    /// `word` as a page sends it; nil for one this app does not know.
    init?(word: String?) {
        switch word {
        case "failed": self = .failed
        case "waiting": self = .waiting
        case "done": self = .done
        default: return nil
        }
    }

    init(icon: IconRole, tone: KeyPath<ThemeUIKitPalette, UIColor>, word: String) {
        self.icon = icon
        self.tone = tone
        self.word = word
    }
}

/// The parts of a card about one thing, plain on the page's own card: who it is from and when, its state's
/// symbol on the headline's first line, the headline whole, and what it says under it. What follows
/// (details, previews, buttons) stands under it in the same card.
@MainActor
enum PageCardView {
    static let insets = NSDirectionalEdgeInsets(top: 14, leading: 0, bottom: 14, trailing: 0)
    /// Before the buttons, or what stands in their place.
    static let buttonGap: CGFloat = 14
    /// Between the lines of its words.
    static let lineGap: CGFloat = 6
    private static let signWidth: CGFloat = 26

    /// `state`'s symbol in its colour, for the headline's first line.
    static func sign(_ state: PageCardState, palette: ThemePalette) -> UIView {
        let view = UIImageView(image: .icon(state.icon, UIImage.SymbolConfiguration(textStyle: .title3)))
        view.tintColor = palette.ui[keyPath: state.tone]
        view.contentMode = .center
        return view
    }

    /// `title` and, after its icon, the project's: one text, which wraps as one.
    static func source(_ title: String, icon: UIImage?, place: String?, placeIcon: UIImage?, style: SettingsStyle) -> UILabel {
        let font = UIFont.scaled(.footnote)
        let text = NSMutableAttributedString()
        func add(_ icon: UIImage?, _ words: String) {
            if text.length > 0 { text.append(NSAttributedString(string: "   ")) }
            if let icon {
                let sign = icon.isSymbolImage
                    ? icon.applyingSymbolConfiguration(UIImage.SymbolConfiguration(font: font))?
                        .withTintColor(style.value, renderingMode: .alwaysOriginal) ?? icon
                    : icon
                let attachment = NSTextAttachment(image: sign)
                if !icon.isSymbolImage {
                    let side = font.lineHeight.rounded(.down)
                    attachment.bounds = CGRect(x: 0, y: ((font.capHeight - side) / 2).rounded(), width: side, height: side)
                }
                text.append(NSAttributedString(attachment: attachment))
                text.append(NSAttributedString(string: "\u{00A0}"))
            }
            text.append(NSAttributedString(string: words))
        }
        add(icon, title)
        if let place { add(placeIcon, place) }
        text.addAttributes([.font: font, .foregroundColor: style.value], range: NSRange(location: 0, length: text.length))
        let label = UILabel()
        label.attributedText = text
        label.numberOfLines = 0
        label.adjustsFontForContentSizeCategory = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    /// The card's words, `sign` on the headline's first line. `time` stands at the end of the first line; under it at a large text size.
    static func words(
        source: UILabel? = nil, sign: UIView?, time: UILabel?, headline: String, reason: String?, isLarge: Bool, style: SettingsStyle
    ) -> UIView {
        let title = ControlRowViews.label(headline, style: .title3, weight: .semibold, color: style.title)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        time?.font = .scaled(.footnote)
        time?.textColor = style.value
        time?.setContentHuggingPriority(.required, for: .horizontal)
        func beside(_ first: UIView, _ time: UIView?) -> UIView {
            guard let time else { return first }
            return isLarge
                ? ControlRowViews.stack([first, time], spacing: 4, alignment: .leading)
                : ControlRowViews.stack([first, ControlRowViews.spacer(), time], axis: .horizontal, spacing: 8, alignment: .firstBaseline)
        }
        if let sign {
            sign.setContentHuggingPriority(.required, for: .horizontal)
            sign.setContentCompressionResistancePriority(.required, for: .horizontal)
            if !isLarge { sign.widthAnchor.constraint(equalToConstant: signWidth).isActive = true }
        }
        let led = sign.map {
            isLarge
                ? ControlRowViews.stack([$0, title], spacing: 6, alignment: .leading)
                : ControlRowViews.stack([$0, title], axis: .horizontal, spacing: 8, alignment: signAlignment($0))
        } ?? title
        var lines: [UIView] = source.map { [beside($0, time), led] } ?? [beside(led, time)]
        if let reason, !reason.isEmpty { lines.append(ControlRowViews.label(reason, style: .body, color: style.value)) }
        return ControlRowViews.stack(lines, spacing: lineGap)
    }

    /// A symbol sits on the headline's baseline; a mark that is drawn, not set, has none.
    private static func signAlignment(_ sign: UIView) -> UIStackView.Alignment { sign is UIImageView ? .firstBaseline : .top }

    /// "Details" and its chevron, which open what is folded under them.
    static func fold(isOpen: Bool, identifier: String, style: SettingsStyle, toggle: @escaping @MainActor () -> Void) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.title = String(localized: "Details")
        configuration.image = ListHeaderCell.chevron(isFolded: !isOpen)
        configuration.imagePlacement = .trailing
        configuration.imagePadding = 5
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .caption2, scale: .small)
            .applying(UIImage.SymbolConfiguration(weight: .bold))
        configuration.baseForegroundColor = style.value
        configuration.contentInsets = .zero
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.scaled(.subheadline, .medium)
            return attributes
        }
        let button = UIButton(configuration: configuration)
        button.contentHorizontalAlignment = .leading
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        button.accessibilityIdentifier = identifier
        button.accessibilityValue = isOpen ? String(localized: "Expanded") : String(localized: "Collapsed")
        button.addAction(UIAction { _ in toggle() }, for: .primaryActionTriggered)
        return button
    }

    /// One folded fact: its name in a column, its value beside it.
    static func fact(_ name: String, _ value: String, isLarge: Bool, style: SettingsStyle) -> UIView {
        let key = ControlRowViews.label(name, style: .subheadline, color: style.value)
        let words = ControlRowViews.label(value, style: .subheadline, color: style.title)
        if isLarge { return ControlRowViews.stack([key, words], spacing: 4) }
        key.widthAnchor.constraint(equalToConstant: UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 84)).isActive = true
        return ControlRowViews.stack([key, words], axis: .horizontal, spacing: 8, alignment: .firstBaseline)
    }
}
