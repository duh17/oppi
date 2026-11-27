import UIKit

/// Hits pass through empty space to the grid; cards and buttons keep theirs.
/// It asks each child for its own hit instead of leaving that to UIKit's
/// default traversal: a pill answers a touch up to 4 pt outside its glass
/// (`SSHTerminalGlassPill.touchOutset`), and with the default traversal this
/// view returned nil for such a touch although the pill's own `hitTest` returned
/// its button (measured on the iOS 27.1 simulator; with the default, the
/// strip-above-the-bar test fails for every button).
final class SSHTerminalPassthroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01, isUserInteractionEnabled, self.point(inside: point, with: event) else { return nil }
        for child in subviews.reversed() {
            if let hit = child.hitTest(convert(point, to: child), with: event) { return hit }
        }
        return nil
    }
}

/// Glass capsule for the terminal's bottom bar. The glass is 36 pt tall and
/// ends 4 pt above the keyboard layout guide, so with a keyboard down it sits
/// just above the home indicator. A touch up to 4 pt outside it still reaches
/// the nearest button. Items are 44 pt wide, and the 36 pt Back circle gets
/// the same 4 pt at its sides, so every button answers a 44 × 44 pt touch.
class SSHTerminalGlassPill: UIView {
    static let height: CGFloat = 36
    static let itemWidth: CGFloat = 44
    static let touchOutset = (44 - height) / 2

    let stack = UIStackView()
    private let glass = UIVisualEffectView(effect: {
        let effect = UIGlassEffect(style: .regular)
        effect.isInteractive = true
        return effect
    }())

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        glass.translatesAutoresizingMaskIntoConstraints = false
        // The capsule has to be the effect view's own shape. A layer mask is
        // not part of the glass's rendering path — UIKit draws the glass with
        // squared corners by default — and when the mask was lost the pill
        // came out as a square-cornered rectangle with a flat grey fill. The
        // clip stays for the pill's content; the shape comes from the glass.
        glass.cornerConfiguration = .capsule()
        glass.layer.cornerRadius = Self.height / 2
        glass.clipsToBounds = true
        addSubview(glass)
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
        ])
        addInteraction(UILargeContentViewerInteraction())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -Self.touchOutset, dy: -Self.touchOutset).contains(point)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01, isUserInteractionEnabled, self.point(inside: point, with: event) else {
            return nil
        }
        if bounds.contains(point), let hit = super.hitTest(point, with: event), hit !== self { return hit }
        // Around the glass: the nearest button's column.
        let buttons = stack.arrangedSubviews.filter { !$0.isHidden && $0.isUserInteractionEnabled }
        let nearest = buttons.min {
            abs(convert($0.center, from: stack).x - point.x) < abs(convert($1.center, from: stack).x - point.x)
        }
        // iOS gives a paste control the clipboard only for a touch inside its
        // own bounds; one in the strip around it pasted nothing (simulator,
        // 2026-10-29). That strip is the grid's.
        return nearest is UIPasteControl ? nil : nearest
    }
}

/// One symbol in a glass pill. Large Content Viewer shows it at accessibility
/// text sizes, as bar buttons do. The Rex pane switcher draws its own symbol.
class SSHTerminalPillButton: UIButton {
    /// Every pill symbol's size; a logo is drawn to match it.
    static let symbolConfiguration = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)

    convenience init(systemName: String, label: String, identifier: String, width: CGFloat = SSHTerminalGlassPill.itemWidth) {
        self.init(image: UIImage(systemName: systemName), label: label, identifier: identifier, width: width)
    }

    init(image: UIImage?, label: String, identifier: String, width: CGFloat = SSHTerminalGlassPill.itemWidth) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        var config = UIButton.Configuration.plain()
        config.image = image
        config.preferredSymbolConfigurationForImage = Self.symbolConfiguration
        config.contentInsets = .zero
        configuration = config
        accessibilityLabel = label
        accessibilityIdentifier = identifier
        showsLargeContentViewer = true
        largeContentTitle = label
        largeContentImage = image
        scalesLargeContentImage = true
        // Below required: a hidden item in the pill's stack collapses to zero.
        let fixedWidth = widthAnchor.constraint(equalToConstant: width)
        fixedWidth.priority = .required - 1
        NSLayoutConstraint.activate([
            fixedWidth,
            heightAnchor.constraint(equalToConstant: SSHTerminalGlassPill.height),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(tint: UIColor) {
        configuration?.baseForegroundColor = tint
    }

    /// Draws a short key cap ("Esc", "^C") instead of the symbol, the way the
    /// keyboard bars label those keys. Large Content Viewer keeps the symbol.
    /// A cap longer than four characters (a chord such as ⌃⇧F5) steps down a
    /// size to stay inside the 44 pt button.
    func showKeyCap(_ cap: String) {
        configuration?.image = nil
        configuration?.background = UIButton.Configuration.plain().background
        var title = AttributedString(cap)
        title.font = UIFont.monospacedSystemFont(ofSize: cap.count > 4 ? 11 : 14, weight: .semibold)
        configuration?.attributedTitle = title
    }

    /// Draws `image` at the pill's symbol size, with no key cap or fill.
    func showSymbol(_ image: UIImage?) {
        configuration?.attributedTitle = nil
        configuration?.background = UIButton.Configuration.plain().background
        configuration?.image = image
        configuration?.preferredSymbolConfigurationForImage = Self.symbolConfiguration
        largeContentImage = image
    }

    /// The chat composer's Send or Stop (`ComposerPrimaryActionLook`): its
    /// symbol on its filled circle, as wide as the pill is tall less a small
    /// margin, centred in the button. The tint does not apply.
    func showAgentKey(_ look: ComposerPrimaryActionLook) {
        guard var config = configuration else { return }
        let image = UIImage(systemName: look.systemImage)
        config.attributedTitle = nil
        config.image = image
        config.preferredSymbolConfigurationForImage = look.symbol
        config.baseForegroundColor = look.foreground
        let margin: CGFloat = 3
        let diameter = SSHTerminalGlassPill.height - 2 * margin
        let side = (SSHTerminalGlassPill.itemWidth - diameter) / 2
        var background = UIBackgroundConfiguration.clear()
        background.backgroundColor = look.fill
        background.strokeColor = look.stroke
        background.strokeWidth = 1
        background.cornerRadius = diameter / 2
        background.backgroundInsets = NSDirectionalEdgeInsets(top: margin, leading: side, bottom: margin, trailing: side)
        config.background = background
        configuration = config
        largeContentImage = image
    }
}

/// Back, bottom leading, then the main pane's sidebar button while the
/// terminal's stack shows one (`MainPaneSidebarItem`). Back carries the
/// attention dot while Herdr, Rex, or a blocked program wants you. Where
/// leaving closes the terminal's pane instead of popping, it is Close (✕):
/// a chevron only ever goes back within its own pane.
final class SSHTerminalBackPill: UIView {
    let pill = SSHTerminalGlassPill()
    /// A circle: the glass is as wide as it is tall.
    let button = SSHTerminalPillButton(
        systemName: "chevron.backward", label: "Back", identifier: "sshTerminal.back", width: SSHTerminalGlassPill.height
    )
    let sidebarButton = SSHTerminalPillButton(
        systemName: "sidebar.leading", label: "Show Sidebar", identifier: "", width: SSHTerminalGlassPill.height
    )
    private let attentionDot = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(pill)
        pill.stack.addArrangedSubview(button)
        pill.stack.addArrangedSubview(sidebarButton)
        sidebarButton.isHidden = true

        attentionDot.translatesAutoresizingMaskIntoConstraints = false
        attentionDot.isUserInteractionEnabled = false
        attentionDot.isAccessibilityElement = false
        attentionDot.isHidden = true
        attentionDot.layer.cornerRadius = 5
        attentionDot.layer.borderWidth = 1.5
        addSubview(attentionDot)

        NSLayoutConstraint.activate([
            pill.topAnchor.constraint(equalTo: topAnchor),
            pill.bottomAnchor.constraint(equalTo: bottomAnchor),
            pill.leadingAnchor.constraint(equalTo: leadingAnchor),
            pill.trailingAnchor.constraint(equalTo: trailingAnchor),
            attentionDot.widthAnchor.constraint(equalToConstant: 10),
            attentionDot.heightAnchor.constraint(equalToConstant: 10),
            attentionDot.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: 1),
            attentionDot.topAnchor.constraint(equalTo: pill.topAnchor, constant: -1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        pill.point(inside: convert(point, to: pill), with: event)
    }

    /// The pill answers for the strip around its glass. Forwarded explicitly for
    /// the same reason as `SSHTerminalPassthroughView`: the default traversal
    /// did not ask the pill for a touch outside its frame; the attention dot
    /// takes no touch.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01, isUserInteractionEnabled, self.point(inside: point, with: event) else { return nil }
        return pill.hitTest(convert(point, to: pill), with: event)
    }

    /// `foreground` is the terminal's own text color when its theme sets one.
    /// `closes`: leaving closes the pane (or sheet) the terminal is the root of.
    func apply(
        themeID: ThemeID, attentionPending: Bool, closes: Bool = false, sidebar: MainPaneSidebarItem?, foreground: UIColor? = nil
    ) {
        let label = closes ? "Close" : "Back"
        if button.accessibilityLabel != label {
            button.showSymbol(UIImage(systemName: closes ? "xmark" : "chevron.backward"))
            button.accessibilityLabel = label
            button.largeContentTitle = label
        }
        button.apply(tint: foreground ?? themeID.palette.ui.fg)
        sidebarButton.apply(tint: foreground ?? themeID.palette.ui.fg)
        sidebarButton.isHidden = sidebar == nil
        sidebarButton.accessibilityIdentifier = sidebar?.accessibilityIdentifier
        sidebarButton.accessibilityLabel = sidebar?.title
        sidebarButton.largeContentTitle = sidebar?.title
        attentionDot.backgroundColor = themeID.palette.ui.orange
        attentionDot.layer.borderColor = themeID.palette.ui.bg.cgColor
        attentionDot.isHidden = !attentionPending
        button.accessibilityValue = attentionPending ? "Attention pending" : nil
    }
}

/// Connecting, reconnecting, disconnected, and network-changed copy. Floats
/// over the grid. Work under way shows the app's static working mark: only
/// the chat timeline animates.
final class SSHTerminalConnectionBannerView: UIView {
    var onReconnect: (() -> Void)?

    private let material = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    private let working = WorkingMarkView(textStyle: .caption1)
    private let icon = UIImageView()
    private let label = UILabel()
    private let reconnect = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        accessibilityIdentifier = "sshTerminal.status"

        material.translatesAutoresizingMaskIntoConstraints = false
        material.layer.cornerRadius = 12
        material.clipsToBounds = true
        addSubview(material)

        working.translatesAutoresizingMaskIntoConstraints = false
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = UIImage(systemName: "xmark.circle")
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption1)

        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .preferredFont(forTextStyle: .caption1)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 2
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var config = UIButton.Configuration.plain()
        config.title = "Reconnect"
        config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 8, bottom: 12, trailing: 8)
        reconnect.configuration = config
        reconnect.translatesAutoresizingMaskIntoConstraints = false
        reconnect.accessibilityIdentifier = "sshTerminal.reconnect"
        reconnect.addAction(UIAction { [weak self] _ in self?.onReconnect?() }, for: .touchUpInside)
        reconnect.setContentHuggingPriority(.required, for: .horizontal)

        let row = UIStackView(arrangedSubviews: [working, icon, label, reconnect])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        row.isLayoutMarginsRelativeArrangement = true
        row.layoutMargins = UIEdgeInsets(top: 4, left: 10, bottom: 4, right: 6)
        material.contentView.addSubview(row)

        NSLayoutConstraint.activate([
            material.topAnchor.constraint(equalTo: topAnchor),
            material.bottomAnchor.constraint(equalTo: bottomAnchor),
            material.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            material.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            row.topAnchor.constraint(equalTo: material.contentView.topAnchor),
            row.bottomAnchor.constraint(equalTo: material.contentView.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: material.contentView.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: material.contentView.trailingAnchor),
            reconnect.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(text: String, showsProgress: Bool, showsReconnect: Bool, themeID: ThemeID) {
        label.text = text
        label.textColor = themeID.palette.ui.fg
        icon.tintColor = themeID.palette.ui.red
        working.apply(palette: themeID.palette)
        working.isHidden = !showsProgress
        icon.isHidden = showsProgress
        reconnect.isHidden = !showsReconnect
        reconnect.configuration?.baseForegroundColor = themeID.palette.ui.blue
    }
}

final class SSHTerminalTextBannerView: UIView {
    /// A control beside the text, for a notice whose failure the person can
    /// retry where it shows instead of hunting for the action elsewhere.
    struct Action {
        let title: String
        let handler: () -> Void
    }

    private let material = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    private let label = UILabel()
    private let actionButton = UIButton(type: .system)
    private var actionHandler: (() -> Void)?

    init(identifier: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        accessibilityIdentifier = identifier
        isAccessibilityElement = true

        material.translatesAutoresizingMaskIntoConstraints = false
        material.layer.cornerRadius = 12
        material.clipsToBounds = true
        addSubview(material)

        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 2

        var configuration = UIButton.Configuration.plain()
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)
        actionButton.configuration = configuration
        actionButton.titleLabel?.adjustsFontForContentSizeCategory = true
        actionButton.accessibilityIdentifier = "\(identifier).action"
        // A notice can be missed at a glance, so its one control is a full touch
        // target and never squeezed by a long message.
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        actionButton.setContentCompressionResistancePriority(.required, for: .vertical)
        actionButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        actionButton.addAction(UIAction { [weak self] _ in self?.actionHandler?() }, for: .touchUpInside)

        let row = UIStackView(arrangedSubviews: [label, actionButton])
        row.axis = .horizontal
        row.spacing = 4
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        material.contentView.addSubview(row)

        NSLayoutConstraint.activate([
            material.topAnchor.constraint(equalTo: topAnchor),
            material.bottomAnchor.constraint(equalTo: bottomAnchor),
            material.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            material.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            row.topAnchor.constraint(equalTo: material.contentView.topAnchor, constant: 4),
            row.bottomAnchor.constraint(equalTo: material.contentView.bottomAnchor, constant: -4),
            row.leadingAnchor.constraint(equalTo: material.contentView.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: material.contentView.trailingAnchor, constant: -10),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 28),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// `action` adds a button after the text; without one the banner is a single
    /// readable element, as it has always been.
    func apply(text: String, color: UIColor, action: Action? = nil) {
        label.text = text
        label.textColor = color
        actionHandler = action?.handler
        actionButton.isHidden = action == nil
        if let action {
            actionButton.setTitle(action.title, for: .normal)
            actionButton.tintColor = color
            actionButton.accessibilityLabel = action.title
        }
        // With a button, the pieces are the elements: VoiceOver reads the text
        // and can activate the retry.
        isAccessibilityElement = action == nil
        accessibilityLabel = action == nil ? text : nil
    }
}

/// The pane's program ended and the pane stayed open (`rex run --keep-open`,
/// so the output can be read): how it ended, and the two things left to do —
/// close the pane in Rex, or go Back and leave it as it is. It floats at the
/// grid's top edge like the connection banner and never resizes the grid.
final class SSHTerminalPaneEndedBar: UIView {
    var onClosePane: (() -> Void)?
    var onBack: (() -> Void)?

    private let material = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    private let icon = UIImageView()
    private let label = UILabel()
    private let closePane = UIButton(type: .system)
    private let back = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        accessibilityIdentifier = "sshTerminal.ended"

        material.translatesAutoresizingMaskIntoConstraints = false
        material.layer.cornerRadius = 12
        material.clipsToBounds = true
        addSubview(material)

        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = UIImage(systemName: "stop.circle")
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption1)

        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 2
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = UIStackView(arrangedSubviews: [icon, label])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 6
        row.isLayoutMarginsRelativeArrangement = true
        row.layoutMargins = UIEdgeInsets(top: 4, left: 10, bottom: 0, right: 10)

        for (button, title, identifier, action) in [
            (closePane, String(localized: "Close Pane"), "sshTerminal.ended.closePane",
             #selector(Self.closePaneTapped)),
            (back, String(localized: "Back"), "sshTerminal.ended.back",
             #selector(Self.backTapped)),
        ] {
            var configuration = UIButton.Configuration.plain()
            configuration.title = title
            configuration.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
            button.configuration = configuration
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            button.accessibilityIdentifier = identifier
            button.accessibilityLabel = title
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            button.addTarget(self, action: action, for: .touchUpInside)
        }
        closePane.setContentCompressionResistancePriority(.required, for: .horizontal)
        back.setContentCompressionResistancePriority(.required, for: .horizontal)

        let actions = UIStackView(arrangedSubviews: [closePane, back])
        actions.axis = .horizontal
        actions.spacing = 4
        actions.alignment = .center
        actions.distribution = .fillEqually

        let column = UIStackView(arrangedSubviews: [row, actions])
        column.axis = .vertical
        column.spacing = 0
        column.translatesAutoresizingMaskIntoConstraints = false
        material.contentView.addSubview(column)

        NSLayoutConstraint.activate([
            material.topAnchor.constraint(equalTo: topAnchor),
            material.bottomAnchor.constraint(equalTo: bottomAnchor),
            material.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            material.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            column.topAnchor.constraint(equalTo: material.contentView.topAnchor),
            column.bottomAnchor.constraint(equalTo: material.contentView.bottomAnchor),
            column.leadingAnchor.constraint(equalTo: material.contentView.leadingAnchor, constant: 4),
            column.trailingAnchor.constraint(equalTo: material.contentView.trailingAnchor, constant: -4),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    @objc private func closePaneTapped() { onClosePane?() }
    @objc private func backTapped() { onBack?() }

    /// `failed` reddens the mark: a program that ended with an error is not the
    /// same news as one that finished cleanly.
    func apply(text: String, failed: Bool, themeID: ThemeID) {
        label.text = text
        label.textColor = themeID.palette.ui.fg
        icon.tintColor = failed ? themeID.palette.ui.red : themeID.palette.ui.comment
        for button in [closePane, back] {
            button.configuration?.baseForegroundColor = themeID.palette.ui.blue
        }
    }
}

/// The running take's words that are not typed yet (`SSHTerminalDictation.provisional`).
/// The recogniser may still change them, so they show over the grid instead
/// of in the shell, newest words kept when they do not fit.
final class SSHTerminalDictationTailView: UIView {
    private let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private let label = UILabel()
    private let icon = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = false
        accessibilityIdentifier = "sshTerminal.dictationTail"

        glass.translatesAutoresizingMaskIntoConstraints = false
        glass.cornerConfiguration = .corners(radius: 16)
        glass.layer.cornerRadius = 16
        glass.clipsToBounds = true
        addSubview(glass)

        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = UIImage(systemName: "waveform")
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 2
        label.lineBreakMode = .byTruncatingHead

        let row = UIStackView(arrangedSubviews: [icon, label])
        row.axis = .horizontal
        row.spacing = 6
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        row.isLayoutMarginsRelativeArrangement = true
        row.layoutMargins = UIEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        glass.contentView.addSubview(row)

        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            row.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
        ])
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(text: String, themeID: ThemeID) {
        label.text = text
        // Dimmer than typed text: these words are a guess until typed.
        label.textColor = themeID.palette.ui.fg.withAlphaComponent(0.72)
        icon.tintColor = themeID.palette.ui.blue
        accessibilityLabel = text
    }
}

final class SSHTerminalCopyNoticeView: UIView {
    private let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private let label = UILabel()
    private let icon = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = false
        accessibilityIdentifier = "sshTerminal.copyNotice"

        glass.translatesAutoresizingMaskIntoConstraints = false
        // Same as the bar's pills: the 16 pt corner belongs to the glass, not
        // only to a layer mask the renderer can draw past.
        glass.cornerConfiguration = .corners(radius: 16)
        glass.layer.cornerRadius = 16
        glass.clipsToBounds = true
        addSubview(glass)

        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = UIImage(systemName: "doc.on.clipboard")
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true

        let row = UIStackView(arrangedSubviews: [icon, label])
        row.axis = .horizontal
        row.spacing = 6
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        row.isLayoutMarginsRelativeArrangement = true
        row.layoutMargins = UIEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        glass.contentView.addSubview(row)

        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            row.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
        ])
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(text: String, themeID: ThemeID) {
        label.text = text
        label.textColor = themeID.palette.ui.fg
        icon.tintColor = themeID.palette.ui.fg
        accessibilityLabel = text
    }
}
