import UIKit

/// The one-line rows the chat style folds things into, such as a turn's work
/// ("Worked 9s \u{00B7} 2 steps \u{203A}"): a leading mark, dim 15 pt text, and a
/// chevron, at the row's own text edge with no fill, so the user bubble stays the
/// one fill between replies. The row is a 44 pt control; a press dims the line,
/// as a plain text button's title dims.
@MainActor
enum ChatFoldLine {
    static let minimumHeight: CGFloat = 44
    static let verticalInset: CGFloat = 11
    static let markTextGap: CGFloat = 6
    static let chevronGap: CGFloat = 6
    static let stackedTextGap: CGFloat = 2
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

/// The shared layout for every Chat-style fold row (work lines, report-back lines,
/// background job lines, compactions): a leading mark, title and optional detail,
/// and a trailing chevron centred on one horizontal stack inside a 44 pt
/// `ChatFoldLineButton` that dims the line while pressed.
///
/// At accessibility text sizes the detail stacks beneath the title and both wrap,
/// growing the row taller instead of clipping or overflowing.
@MainActor
final class ChatFoldLineView: UIView {
    let stack = UIStackView()
    let markView = UIImageView()
    let textStack = UIStackView()
    let titleLabel = UILabel()
    let detailLabel = UILabel()
    let chevronView = UIImageView()
    let button = ChatFoldLineButton(type: .custom)

    var onTap: (() -> Void)?

    private var appliedFont: UIFont?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func setupViews() {
        backgroundColor = .clear
        isAccessibilityElement = false

        markView.contentMode = .center
        markView.setContentHuggingPriority(.required, for: .horizontal)
        markView.setContentCompressionResistancePriority(.required, for: .horizontal)

        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.isAccessibilityElement = false

        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.isAccessibilityElement = false
        detailLabel.setContentHuggingPriority(.required, for: .horizontal)

        textStack.axis = .horizontal
        textStack.alignment = .center
        textStack.isUserInteractionEnabled = false
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(detailLabel)

        chevronView.contentMode = .center
        chevronView.preferredSymbolConfiguration = ChatFoldLine.chevronConfiguration
        chevronView.setContentHuggingPriority(.required, for: .horizontal)
        chevronView.setContentCompressionResistancePriority(.required, for: .horizontal)

        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = ChatFoldLine.markTextGap
        stack.isUserInteractionEnabled = false
        for view in [markView, textStack, chevronView] {
            stack.addArrangedSubview(view)
        }

        button.translatesAutoresizingMaskIntoConstraints = false
        // The button takes the line's width; its own (empty) size must not narrow the line.
        button.setContentHuggingPriority(.fittingSizeLevel, for: .horizontal)
        button.setContentCompressionResistancePriority(.fittingSizeLevel, for: .horizontal)
        button.addAction(UIAction { [weak self] _ in self?.onTap?() }, for: .primaryActionTriggered)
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
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: ChatFoldLine.verticalInset),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -ChatFoldLine.verticalInset),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            minimumHeight,
            button.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            button.topAnchor.constraint(equalTo: topAnchor),
            button.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    /// Applies scaled typography, leading mark configuration, and inline vs.
    /// accessibility-stacked text layout for `traits`.
    @discardableResult
    func applyTypography(
        compatibleWith traits: UITraitCollection,
        inlineDetailSpacing: CGFloat = 0
    ) -> UIFont {
        let font = ChatFoldLine.font(compatibleWith: traits)
        let isStacked = traits.preferredContentSizeCategory.isAccessibilityCategory
        let axis: NSLayoutConstraint.Axis = isStacked ? .vertical : .horizontal
        let alignment: UIStackView.Alignment = isStacked ? .leading : .center
        let spacing = isStacked ? ChatFoldLine.stackedTextGap : inlineDetailSpacing
        let lines = isStacked ? 0 : 1

        if textStack.axis != axis { textStack.axis = axis }
        if textStack.alignment != alignment { textStack.alignment = alignment }
        if textStack.spacing != spacing { textStack.spacing = spacing }
        if titleLabel.numberOfLines != lines { titleLabel.numberOfLines = lines }
        if detailLabel.numberOfLines != lines { detailLabel.numberOfLines = lines }
        if appliedFont != font {
            appliedFont = font
            titleLabel.font = font
            detailLabel.font = font
            markView.preferredSymbolConfiguration = ChatFoldLine.markConfiguration(for: font)
        }
        return font
    }

    func syncHighlight() {
        stack.alpha = button.isHighlighted ? ChatFoldLine.pressedAlpha : 1
    }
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
