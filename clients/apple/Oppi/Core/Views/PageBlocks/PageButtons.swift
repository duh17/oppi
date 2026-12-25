import UIKit

/// What a button on a page means, in the words a question's buttons have. A page says it, never a look.
typealias PageButtonMeaning = AskStyle.ButtonRole

extension AskStyle.ButtonRole {
    /// `word` as a page sends it; one this app does not know is a normal button. A page from before
    /// the words only marks what destroys.
    init(word: String?, isDestructive: Bool) {
        switch word {
        case "main": self = .main
        case "quiet": self = .quiet
        case "careful": self = .careful
        case nil: self = isDestructive ? .careful : .normal
        default: self = .normal
        }
    }
}

struct PageButton {
    var title: String
    var image: UIImage?
    var meaning: PageButtonMeaning
    var isEnabled = true
    /// Its action is on its way.
    var isPending = false
    var identifier: String
    var accessibilityHint: String?
    /// What stands right under it: why to choose it.
    var reason: String?
    var action: @MainActor () -> Void

    /// One main button a card: a second reads as normal.
    static func withOneMain(_ buttons: [Self]) -> [Self] {
        var hasMain = false
        return buttons.map { button in
            guard button.meaning == .main else { return button }
            defer { hasMain = true }
            var button = button
            if hasMain { button.meaning = .normal }
            return button
        }
    }
}

/// How a page's button looks where it stands, in UIKit's own configurations: on content as a question's do
/// (`AskStyle.button`), floating as glass.
@MainActor
enum PageButtonStyle {
    /// Where a button stands: on the page's content, or floating over it. Glass is for what floats.
    enum Ground { case content, floating }

    static let gap: CGFloat = 10
    static func height(on ground: Ground) -> CGFloat { ground == .floating ? 50 : 44 }

    static func button(_ button: PageButton, on ground: Ground, style: SettingsStyle = .current) -> UIButton {
        let view = UIButton(configuration: configuration(button, on: ground, style: style))
        view.tintColor = switch button.meaning {
        case .careful: style.destructive
        case _ where ground == .floating: glassAccent(style.accent)
        default: style.accent
        }
        view.titleLabel?.textAlignment = .center
        view.isEnabled = button.isEnabled && !button.isPending
        view.accessibilityIdentifier = button.identifier
        view.accessibilityLabel = button.title
        view.accessibilityHint = [button.reason, button.accessibilityHint].compactMap(\.self).joined(separator: ". ")
        view.heightAnchor.constraint(greaterThanOrEqualToConstant: height(on: ground)).isActive = true
        view.setContentCompressionResistancePriority(.required, for: .vertical)
        view.addAction(UIAction { _ in button.action() }, for: .primaryActionTriggered)
        return view
    }

    static func configuration(_ button: PageButton, on ground: Ground, style: SettingsStyle) -> UIButton.Configuration {
        var configuration: UIButton.Configuration
        switch (ground, button.meaning) {
        case (.content, _):
            configuration = AskStyle.button(button.meaning, title: button.title, ComposerThemeColors(palette: ThemeRuntimeState.currentPalette()))
        case (.floating, .main):
            configuration = .prominentGlass()
            configuration.baseBackgroundColor = glassAccent(style.accent)
            configuration.baseForegroundColor = .white
        case (.floating, .careful):
            configuration = .glass()
            configuration.baseForegroundColor = style.destructive
        case (.floating, .normal), (.floating, .quiet):
            // Bare words can't be read over what scrolls under them: a quiet one floats on glass too.
            configuration = .glass()
            configuration.baseForegroundColor = style.title
        }
        if ground == .floating {
            configuration.title = button.title
            configuration.cornerStyle = .capsule
            configuration.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 18, bottom: 10, trailing: 18)
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = UIFont.scaled(.body, button.meaning == .quiet ? .regular : .semibold)
                return attributes
            }
        }
        configuration.imagePadding = 7
        configuration.image = button.image.map { image in
            // Glass leaves a symbol in its own colour unless the image brings one.
            ground == .floating && button.meaning == .careful
                ? image.withTintColor(style.destructive, renderingMode: .alwaysOriginal) : image
        }
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body, scale: .small)
            .applying(UIImage.SymbolConfiguration(weight: .semibold))
        configuration.showsActivityIndicator = button.isPending
        return configuration
    }

    /// Prominent glass writes in white whatever it is told: `accent`, deepened until white reads on it.
    static func glassAccent(_ accent: UIColor) -> UIColor {
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        guard accent.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else { return accent }
        var color = accent
        while brightness > 0.2, SettingsStyle.contrast(color, .white, isDark: true) < 4.5 {
            brightness -= 0.03
            saturation = min(1, saturation + 0.025)
            color = UIColor(hue: hue, saturation: saturation, brightness: brightness, alpha: alpha)
        }
        return color
    }
}

/// A card's or a page's buttons for one width: two short ones side by side, the main one last; any
/// others under each other, the main one first and the rest in their order, and always so at the
/// accessibility text sizes. Each button's reason stands right under it.
final class PageButtonsView: UIStackView {
    /// The buttons, for a cell whose own element lies over its content.
    private(set) var controls: [UIButton] = []

    init(
        _ buttons: [PageButton], on ground: PageButtonStyle.Ground, width: CGFloat, isLarge: Bool,
        style: SettingsStyle = .current
    ) {
        super.init(frame: .zero)
        let buttons = buttons.filter { $0.meaning == .main } + buttons.filter { $0.meaning != .main }
        let made = buttons.map { PageButtonStyle.button($0, on: ground, style: style) }
        let beside = !buttons.contains { $0.reason != nil }
            && Self.standBeside(made.map(\.intrinsicContentSize.width), in: width, isLarge: isLarge)
        spacing = PageButtonStyle.gap
        if beside {
            distribution = .fillEqually
            controls = buttons.first?.meaning == .main ? made.reversed() : made
            controls.forEach(addArrangedSubview)
            return
        }
        axis = .vertical
        controls = made
        for (button, view) in zip(buttons, made) {
            addArrangedSubview(view)
            guard let reason = button.reason else { continue }
            let label = ControlRowViews.label(reason, style: .footnote, color: style.value)
            label.textAlignment = .center
            // The button's own hint says it.
            label.isAccessibilityElement = false
            addArrangedSubview(label)
            setCustomSpacing(4, after: view)
            setCustomSpacing(14, after: label)
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Whether two buttons as wide as `widths` have room side by side, each half of `width`.
    static func standBeside(_ widths: [CGFloat], in width: CGFloat, isLarge: Bool) -> Bool {
        guard !isLarge, widths.count == 2, let widest = widths.max() else { return false }
        return widest * 2 + PageButtonStyle.gap <= width
    }
}

/// In place of buttons after a tap that can still be taken back: what is on its way, and Undo.
final class PageUndoView: UIStackView {
    private(set) var undoButton: UIButton?
    let wordsLabel: UILabel

    /// `undo` nil: the answer has left the phone.
    init(
        words: String, on ground: PageButtonStyle.Ground, isLarge: Bool, identifier: String,
        style: SettingsStyle = .current, undo: (@MainActor () -> Void)?
    ) {
        let label = ControlRowViews.label(words, style: .body, color: style.title)
        wordsLabel = label
        super.init(frame: .zero)
        axis = isLarge ? .vertical : .horizontal
        alignment = isLarge ? .fill : .center
        spacing = PageButtonStyle.gap
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.accessibilityIdentifier = "\(identifier).words"
        if ground == .floating {
            // On glass of its own: what scrolls under it would run into bare words.
            let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
            glass.cornerConfiguration = .capsule()
            label.translatesAutoresizingMaskIntoConstraints = false
            glass.contentView.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 18),
                label.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -18),
                label.topAnchor.constraint(equalTo: glass.contentView.topAnchor, constant: 10),
                label.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor, constant: -10),
            ])
            addArrangedSubview(glass)
        } else {
            addArrangedSubview(label)
        }
        heightAnchor.constraint(greaterThanOrEqualToConstant: PageButtonStyle.height(on: ground)).isActive = true
        guard let undo else { return }
        let button = PageButtonStyle.button(PageButton(
            title: String(localized: "Undo"), image: .icon(.actionUndo), meaning: .normal,
            identifier: "\(identifier).undo", action: undo
        ), on: ground, style: style)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        addArrangedSubview(button)
        undoButton = button
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }
}
