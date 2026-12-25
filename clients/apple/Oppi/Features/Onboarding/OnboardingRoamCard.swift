import UIKit

/// The sentence that sets Oppi up from a chat in Pi Roam, with Copy and Share.
@MainActor
final class OnboardingRoamCard: UIView {
    /// What the person writes to their agent. Not translated: it names the
    /// plugin, and docs/pi-roam.md shows the same words.
    static let sentence = "Install the plugin npm:oppi-roam and set up Oppi on my phone."

    private static let pluginName = "npm:oppi-roam"
    /// The sentence with a word joiner after the name's hyphen, for a line that
    /// can hold the whole name: the hyphen then never reads as one the line break
    /// added. On a narrower line the joiner would break the name inside a word.
    private static let joinedSentence = sentence.replacingOccurrences(of: "oppi-roam", with: "oppi-\u{2060}roam")

    /// Opens the share sheet for the sentence, from the button that was tapped.
    var onShare: ((UIView) -> Void)?

    private let titleLabel = UILabel()
    private let sentenceLabel = UILabel()
    private let nextLabel = UILabel()
    private let copyButton = UIButton(configuration: .bordered())
    private let shareButton = UIButton(configuration: .bordered())
    private let actions = UIStackView()
    private var showsCopied = false { didSet { setNeedsUpdateProperties() } }
    private var copiedReset: Task<Void, Never>?
    private var colors: ComposerThemeColors?

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous

        titleLabel.text = String(localized: "On your computer, write in Pi Roam:")
        titleLabel.font = .scaled(.subheadline, .semibold)
        sentenceLabel.text = Self.sentence
        sentenceLabel.accessibilityLabel = Self.sentence
        sentenceLabel.font = .scaledMonospaced(.subheadline)
        sentenceLabel.accessibilityIdentifier = "onboarding.roam.sentence"
        sentenceLabel.accessibilityLanguage = "en"
        nextLabel.text = String(localized: "Pi Roam then shows a code for this \(UIDevice.current.model).")
        nextLabel.font = .scaled(.footnote)
        nextLabel.accessibilityIdentifier = "onboarding.roam.next"
        for label in [titleLabel, sentenceLabel, nextLabel] {
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
        }

        copyButton.accessibilityIdentifier = "onboarding.roam.copy"
        copyButton.addAction(UIAction { [weak self] _ in self?.copySentence() }, for: .primaryActionTriggered)
        shareButton.accessibilityIdentifier = "onboarding.roam.share"
        shareButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            onShare?(shareButton)
        }, for: .primaryActionTriggered)
        actions.addArrangedSubview(copyButton)
        actions.addArrangedSubview(shareButton)
        actions.spacing = 8
        actions.distribution = .fillEqually

        let stack = UIStackView(arrangedSubviews: [titleLabel, sentenceLabel, nextLabel, actions])
        stack.axis = .vertical
        stack.spacing = 8
        stack.setCustomSpacing(12, after: nextLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(colors: ComposerThemeColors) {
        self.colors = colors
        setNeedsUpdateProperties()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The card's margins, on both sides.
        let line = bounds.width - 32
        let name = (Self.pluginName as NSString).size(withAttributes: [.font: sentenceLabel.font as Any]).width
        let shown = name <= line ? Self.joinedSentence : Self.sentence
        if sentenceLabel.text != shown { sentenceLabel.text = shown }
    }

    override func updateProperties() {
        super.updateProperties()
        // Side by side until the text needs the whole width.
        let stacksActions = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        actions.axis = stacksActions ? .vertical : .horizontal
        guard let colors else { return }
        backgroundColor = colors.bgHighlight
        titleLabel.textColor = colors.fg
        sentenceLabel.textColor = ComposerColorContrast.readable(on: colors.bgHighlight, candidates: [colors.green, colors.fg])
        nextLabel.textColor = ComposerColorContrast.readable(on: colors.bgHighlight, candidates: [colors.comment, colors.fg])
        copyButton.configuration = Self.configuration(
            title: showsCopied ? String(localized: "Copied") : String(localized: "Copy"),
            image: showsCopied ? .icon(.actionPicked) : nil,
            color: showsCopied ? colors.green : colors.blue,
            colors: colors,
            traits: traitCollection
        )
        shareButton.configuration = Self.configuration(
            title: String(localized: "Share"),
            image: nil,
            color: colors.blue,
            colors: colors,
            traits: traitCollection
        )
    }

    private static func configuration(
        title: String,
        image: UIImage?,
        color: UIColor,
        colors: ComposerThemeColors,
        traits: UITraitCollection
    ) -> UIButton.Configuration {
        let font = UIFont.scaled(.subheadline, .semibold, traits: traits)
        var configuration = UIButton.Configuration.bordered()
        // The screen's own background: accents are picked to read on it, not on
        // the system's grey over the card.
        configuration.background.backgroundColor = colors.bg
        configuration.title = title
        configuration.image = image
        configuration.imagePadding = 6
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(font: font)
        configuration.baseForegroundColor = ComposerColorContrast.readable(on: colors.bg, candidates: [color, colors.fg])
        configuration.cornerStyle = .capsule
        configuration.titleLineBreakMode = .byWordWrapping
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = font
            return outgoing
        }
        return configuration
    }

    private func copySentence() {
        UIPasteboard.general.string = Self.sentence
        showsCopied = true
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied"))
        copiedReset?.cancel()
        copiedReset = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.showsCopied = false
        }
    }
}
