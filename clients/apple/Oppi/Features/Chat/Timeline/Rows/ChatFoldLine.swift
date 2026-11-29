import UIKit

/// The one-line rows the chat style folds things into, such as a turn's work
/// ("Worked 9s \u{00B7} 2 steps \u{203A}"): a leading mark, dim 15 pt text, and a
/// chevron, at the row's own text edge with no fill, so the user bubble stays the
/// one fill between replies. The row is a 44 pt control; a press dims the line,
/// as a plain text button's title dims.
@MainActor
enum ChatFoldLine {
    static let minimumHeight: CGFloat = 44
    static let markTextGap: CGFloat = 6
    static let chevronGap: CGFloat = 6
    /// The line's opacity while a finger is down on it.
    static let pressedAlpha: CGFloat = 0.4

    /// The subheadline at the standard text size (15 pt).
    private static let textBaseSize = UIFont.preferredFont(
        forTextStyle: .subheadline,
        compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)
    ).pointSize

    /// The subheadline's standard-size base, scaled once. `preferredFont(...).pointSize`
    /// is already scaled at an accessibility size, so the base comes from the standard
    /// size instead. Monospaced digits keep a ticking time from shifting the chevron.
    static func font(compatibleWith traits: UITraitCollection?) -> UIFont {
        UIFontMetrics(forTextStyle: .subheadline).scaledFont(
            for: .monospacedDigitSystemFont(ofSize: textBaseSize, weight: .regular),
            compatibleWith: traits
        )
    }

    /// The leading mark at the size of the text beside it.
    static func markConfiguration(for font: UIFont) -> UIImage.SymbolConfiguration {
        UIImage.SymbolConfiguration(font: .systemFont(ofSize: (font.pointSize * 0.8).rounded(), weight: .semibold))
    }

    static let chevronConfiguration = UIImage.SymbolConfiguration(textStyle: .caption1, scale: .small)
        .applying(UIImage.SymbolConfiguration(weight: .semibold))
}

/// A fold line's control. The line draws no fill to darken, so the button reports
/// its pressed state and the line dims its own mark, text, and chevron.
final class ChatFoldLineButton: UIButton {
    var onHighlightChange: ((Bool) -> Void)?

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            onHighlightChange?(isHighlighted)
        }
    }
}
