import UIKit

/// The chat's composer suggestions (`ChatSessionManager.composerSuggestions`): a row of chips
/// right above the empty composer, either after a turn while the chat is idle or while a
/// typed-answer Ask/input card is up. A tap puts the chip's text in the composer as a draft to
/// edit; it never sends. The row scrolls edge to edge, its chips inset as the strip's pills are.
final class ComposerSuggestionChipsView: UIView {
    /// The chip's text was tapped.
    var onSelect: ((String) -> Void)?

    private let scroll = ExtensionStripPillHitBandScrollView()
    private let row: UIStackView = ExtensionStripPillHitBandStackView()
    private var shown: (texts: [String], themeID: ThemeID)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "chat.composerSuggestions"
        accessibilityContainerType = .semanticGroup
        accessibilityLabel = String(localized: "Suggested replies")
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceVertical = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(row)
        let inset = ExtensionSurfacePanelView.edgeInset
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            row.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: inset),
            row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -inset),
            scroll.frameLayoutGuide.heightAnchor.constraint(equalTo: row.heightAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The chips' short drawing; their touch bands reach above and below this row.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        ExtensionStripPillHitBand.hitTest(point, in: self, with: event)
    }

    func apply(_ texts: [String], themeID: ThemeID) {
        guard shown?.texts != texts || shown?.themeID != themeID else { return }
        let reset = shown?.texts != texts
        shown = (texts, themeID)
        for view in row.arrangedSubviews { view.removeFromSuperview() }
        let chips = texts.enumerated().map { index, text in
            let chip = ComposerSuggestionChip(text: text, index: index, palette: themeID.palette)
            chip.addAction(UIAction { [weak self] _ in self?.onSelect?(text) }, for: .touchUpInside)
            row.addArrangedSubview(chip)
            return chip
        }
        guard reset else { return }
        scroll.contentOffset.x = 0
        arrive(chips)
    }

    /// A new set rises into place one chip after another; a theme change only repaints.
    private func arrive(_ chips: [UIView]) {
        guard window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        for (index, chip) in chips.enumerated() {
            chip.alpha = 0
            chip.transform = CGAffineTransform(translationX: 0, y: 6).scaledBy(x: 0.96, y: 0.96)
            UIView.animate(springDuration: 0.4, bounce: 0.2, delay: 0.05 * Double(index), options: [.allowUserInteraction]) {
                chip.alpha = 1
                chip.transform = .identity
            }
        }
    }
}

/// One suggestion: the strip pill's look (glass capsule, caption type) with a tinted mark that
/// says what a tap does, insert text, the way an extension pill leads with its tone.
private final class ComposerSuggestionChip: ExtensionStripPillControl {
    init(text: String, index: Int, palette: ThemePalette) {
        super.init(frame: .zero)
        let mark = UIImageView(image: UIImage(systemName: "text.insert"))
        mark.tintColor = palette.ui.blue
        mark.setContentHuggingPriority(.required, for: .horizontal)
        mark.setContentCompressionResistancePriority(.required, for: .horizontal)
        let label = ExtensionChromeFont.label(.caption1, .semibold)
        label.text = text
        label.textColor = palette.ui.fg
        label.lineBreakMode = .byTruncatingTail
        label.widthAnchor.constraint(lessThanOrEqualToConstant: 260).isActive = true
        row.spacing = 5
        row.addArrangedSubview(mark)
        row.addArrangedSubview(label)
        scalesWithPill(mark, .caption1, .semibold)
        scalesWithPill(label, .caption1, .semibold)
        surface.apply(palette: palette)
        accessibilityIdentifier = "chat.composerSuggestion.\(index)"
        accessibilityLabel = text
        accessibilityHint = String(localized: "Puts it in the input field to edit before sending")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}
