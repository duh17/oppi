import UIKit

/// Every look of a question in one place: fills, outlines, corners, spacing, type and buttons.
/// The card, its sheet, the rows, the tiles and the large view read it and hold no look of
/// their own: calm, as a system list. One flat surface, thin outlines, a light fill for what is
/// picked, colour for what can be tapped.
@MainActor
enum AskStyle {
    // MARK: Spacing

    /// The one left and right edge of the card and the field under it.
    static let edge: CGFloat = 16
    static let captionHeight: CGFloat = 30
    static let captionTop: CGFloat = 8
    static let headlineToContext: CGFloat = 10
    static let sectionGap: CGFloat = 12
    static let answerGap: CGFloat = 8
    static let pageAnswerGap: CGFloat = 10

    static let contextInsets = NSDirectionalEdgeInsets(top: 9, leading: 12, bottom: 11, trailing: 12)
    static let contextCaptionGap: CGFloat = 4

    static func rowInsets(_ density: AskOptionDensity) -> NSDirectionalEdgeInsets {
        switch density {
        case .inline: NSDirectionalEdgeInsets(top: 9, leading: 12, bottom: 10, trailing: 12)
        case .expanded: NSDirectionalEdgeInsets(top: 10, leading: 14, bottom: 11, trailing: 14)
        }
    }
    static let rowGap: CGFloat = 11
    static let rowImageSide: CGFloat = 46
    static let markSide: CGFloat = 22
    static let arrowSide: CGFloat = 28
    static let badgeSide: CGFloat = 30
    static let badgeInset: CGFloat = 5
    static let tileGap: CGFloat = 6
    static let tileTextInset: CGFloat = 7
    /// How much smaller "Recommended" may be than its type, so three tiles stand side by side on every
    /// phone but the smallest.
    static let tileShrink: CGFloat = 0.95
    static let tileMarkToText: CGFloat = 5
    static let tileBottom: CGFloat = 10
    static let foldedGap: CGFloat = 10
    static let dotSide: CGFloat = 7
    static let commandInsets = NSDirectionalEdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10)

    /// A question on a page of its own, and the bar under an option seen large.
    static let pageEdge: CGFloat = 20
    static let pageTop: CGFloat = 24
    static let pageBarTop: CGFloat = 12

    static let settledInsets = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 12, trailing: 12)
    static let settledImageSide: CGFloat = 64

    // MARK: Corners

    static let corner: CGFloat = 16
    static let imageCorner: CGFloat = 8
    static let boxCorner: CGFloat = 6
    static let settledCorner: CGFloat = 10

    // MARK: Type

    /// A headline is short; a question written as one long paragraph reads at text size.
    static func headline(_ density: AskOptionDensity, for text: String) -> UIFont {
        guard text.count <= 120 else { return .scaled(.body, .semibold) }
        return .scaled(density == .inline ? .title3 : .title2, .semibold)
    }
    static var caption: UIFont { .scaled(.footnote) }
    static var contextCaption: UIFont { .scaled(.caption1) }
    static func label(_ style: AskAnswerStyle) -> UIFont { .scaled(.body, style == .tap ? .medium : .regular) }
    static func reason(_ density: AskOptionDensity) -> UIFont { .scaled(density == .inline ? .footnote : .subheadline) }
    /// `category`: at that text size, to measure before anything is drawn.
    static func tileLabel(at category: UIContentSizeCategory? = nil) -> UIFont { font(.subheadline, .semibold, at: category) }
    static func tileRecommended(at category: UIContentSizeCategory? = nil) -> UIFont { font(.footnote, .medium, at: category) }
    static func tileReason(at category: UIContentSizeCategory? = nil) -> UIFont { font(.footnote, .regular, at: category) }
    private static func font(_ style: UIFont.TextStyle, _ weight: UIFont.Weight, at category: UIContentSizeCategory?) -> UIFont {
        guard let category else { return .scaled(style, weight) }
        let base = UIFont.preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
        return .systemFont(ofSize: base.pointSize, weight: weight)
    }
    static var foldedTitle: UIFont { .scaled(.subheadline, .medium) }
    static var pageTitle: UIFont { .scaled(.subheadline, .medium) }
    static var fieldText: UIFont { .preferredFont(forTextStyle: .body) }
    static var commandCaption: UIFont { .scaled(.caption2, .semibold) }
    static var command: UIFont { .scaledMonospaced(.footnote, .semibold) }
    static var linkHost: UIFont { .scaled(.title3, .semibold) }
    static var linkAddress: UIFont { .scaledMonospaced(.footnote) }
    static var linkWarning: UIFont { .scaled(.footnote) }
    static var largeTitle: UIFont { .scaled(.headline) }
    static var largePosition: UIFont { .scaled(.subheadline) }
    static var settledTitle: UIFont { .scaled(.headline, .semibold) }
    static var settledRemark: UIFont { .scaled(.subheadline) }
    static func contextScale(_ density: AskOptionDensity) -> CGFloat { density == .inline ? 15.0 / 17 : 1 }

    // MARK: Colors

    static func text(_ colors: ComposerThemeColors) -> UIColor { colors.fg }
    /// Beside the matter: captions, placeholders, signs nobody has to read.
    static func quiet(_ colors: ComposerThemeColors) -> UIColor { colors.comment }
    /// What can be tapped.
    static func accent(_ colors: ComposerThemeColors) -> UIColor { colors.blue }
    static func trouble(_ colors: ComposerThemeColors) -> UIColor { colors.orange }
    static func done(_ colors: ComposerThemeColors) -> UIColor { colors.green }

    /// Behind a question on a page of its own.
    static func page(_ colors: ComposerThemeColors) -> UIColor { colors.bg }
    /// Behind an option seen large, and the bar under it.
    static func largePage(_ colors: ComposerThemeColors) -> UIColor { colors.bgDark }
    static func dot(isCurrent: Bool, _ colors: ComposerThemeColors) -> UIColor {
        isCurrent ? colors.blue : colors.comment.withAlphaComponent(0.35)
    }

    /// The composer while a question is open: the tone its glass has over the chat, opaque. Nil
    /// would leave it the glass.
    static func surface(_ colors: ComposerThemeColors) -> UIColor? {
        var white: CGFloat = 0
        colors.bg.getWhite(&white, alpha: nil)
        return colors.bg.mixed(with: .white, white > 0.5 ? 0.65 : 0.11)
    }
    static func hairline(_ colors: ComposerThemeColors) -> UIColor { colors.comment.withAlphaComponent(0.22) }

    static func labelColor(_ style: AskAnswerStyle, _ colors: ComposerThemeColors) -> UIColor {
        style == .tap ? colors.blue : colors.fg
    }
    static func reasonColor(isPicked: Bool, _ colors: ComposerThemeColors) -> UIColor {
        isPicked ? colors.fgDim : colors.comment
    }
    /// An option's or an answer's file as a small picture.
    static func preview(_ colors: ComposerThemeColors) -> ArtifactPreviewView.Look {
        ArtifactPreviewView.Look(
            backing: colors.comment.withAlphaComponent(0.1), text: quiet(colors), sign: accent(colors),
            font: .preferredFont(forTextStyle: .caption1)
        )
    }

    // MARK: Frames

    /// Around the asker's words.
    static func frame(_ layer: CALayer, _ colors: ComposerThemeColors) {
        outline(layer, corner: corner, width: 1, color: hairline(colors))
    }

    /// Around an answer; `isImage`: over its picture, which would hide a thin line.
    static func answer(_ layer: CALayer, isPicked: Bool, isImage: Bool = false, _ colors: ComposerThemeColors) {
        let width: CGFloat = isPicked ? (isImage ? 2 : 1.5) : 1
        outline(layer, corner: corner, width: width, color: isPicked ? colors.blue : outlineColor(colors))
    }

    /// `surface`: the opaque fill an answer has where no card is behind it.
    static func answerFill(isPicked: Bool, isHighlighted: Bool, on surface: UIColor? = nil, _ colors: ComposerThemeColors) -> UIColor {
        let (tint, amount): (UIColor, CGFloat) = isHighlighted ? (colors.comment, 0.14) : (colors.blue, isPicked ? 0.08 : 0)
        return surface?.mixed(with: tint, amount) ?? tint.withAlphaComponent(amount)
    }

    /// Around the field for own words on a page of its own.
    static func field(_ layer: CALayer, _ colors: ComposerThemeColors) {
        outline(layer, corner: corner, width: 1, color: outlineColor(colors))
    }

    /// Around an answered question in the chat.
    static func settled(_ layer: CALayer, _ colors: ComposerThemeColors) {
        outline(layer, corner: settledCorner, width: 1, color: outlineColor(colors))
    }

    /// The circle (one pick) or box (any number) of an answer.
    static func mark(_ view: UIView, isPicked: Bool, isSquare: Bool, _ colors: ComposerThemeColors) {
        view.backgroundColor = isPicked ? colors.blue : .clear
        outline(view.layer, corner: isSquare ? boxCorner : markSide / 2, width: 1.5, color: isPicked ? colors.blue : colors.comment)
    }

    /// The round Send arrow after an answer that a tap sends.
    static func arrow(_ view: UIImageView, _ colors: ComposerThemeColors) {
        view.image = UIImage(
            systemName: ComposerPrimaryActionLook.sendSymbol,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        )
        view.tintColor = colors.blue
        outline(view.layer, corner: arrowSide / 2, width: 1.2, color: colors.blue)
    }

    /// On a picture that opens large: clear glass, over a shade that keeps it readable on a
    /// bright picture.
    static func badge(_ button: UIButton) {
        var config = UIButton.Configuration.clearGlass()
        config.image = .icon(.actionViewLarge, UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        config.baseForegroundColor = .white
        config.contentInsets = .zero
        config.cornerStyle = .capsule
        button.configuration = config
        button.backgroundColor = .black.withAlphaComponent(0.35)
        button.layer.cornerRadius = badgeSide / 2
    }

    private static func outlineColor(_ colors: ComposerThemeColors) -> UIColor { colors.comment.withAlphaComponent(0.3) }
    private static func outline(_ layer: CALayer, corner: CGFloat, width: CGFloat, color: UIColor) {
        layer.cornerRadius = corner
        layer.cornerCurve = .continuous
        layer.borderWidth = width
        layer.borderColor = color.cgColor
    }

    // MARK: Buttons

    /// A button by what it means, never by how it looks: these four words are a plugin's too.
    enum ButtonRole {
        /// The one that goes on, once a card: Send, Next, Choose.
        case main
        case normal
        /// The way out: Decline, Skip.
        case quiet
        /// It removes something or can't be taken back.
        case careful
    }

    /// A button on a card or page. Its owner gives it 44 pt of height.
    static func button(_ role: ButtonRole, title: String, symbol: String? = nil, _ colors: ComposerThemeColors) -> UIButton.Configuration {
        var config: UIButton.Configuration
        switch role {
        case .main:
            config = .filled()
            config.baseBackgroundColor = accent(colors)
            config.baseForegroundColor = onBlue(colors)
        case .normal:
            config = .gray()
            config.baseForegroundColor = text(colors)
        case .quiet:
            config = .plain()
            config.baseForegroundColor = accent(colors)
        case .careful:
            config = .tinted()
            config.baseBackgroundColor = colors.red
            config.baseForegroundColor = colors.red
        }
        config.title = title
        if let symbol {
            config.image = UIImage(systemName: symbol)
            config.imagePadding = 7
            config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body, scale: .small)
                .applying(UIImage.SymbolConfiguration(weight: .semibold))
        }
        let font = UIFont.scaled(.body, role == .quiet ? .regular : .semibold)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = font
            return outgoing
        }
        // A quiet one stands on the edge of what is over it.
        let side: CGFloat = role == .quiet ? 0 : 18
        config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: side, bottom: 10, trailing: side)
        config.cornerStyle = .capsule
        return config
    }

    static func onBlue(_ colors: ComposerThemeColors) -> UIColor {
        ComposerColorContrast.foreground(for: colors.blue, fg: colors.fg, bg: colors.bg)
    }
}

private extension UIColor {
    func mixed(with other: UIColor, _ amount: CGFloat) -> UIColor {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        var toRed: CGFloat = 0, toGreen: CGFloat = 0, toBlue: CGFloat = 0
        other.getRed(&toRed, green: &toGreen, blue: &toBlue, alpha: nil)
        func mixed(_ value: CGFloat, _ other: CGFloat) -> CGFloat { value + (other - value) * amount }
        return UIColor(red: mixed(red, toRed), green: mixed(green, toGreen), blue: mixed(blue, toBlue), alpha: alpha)
    }
}
