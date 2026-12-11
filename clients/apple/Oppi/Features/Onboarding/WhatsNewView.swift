import UIKit

/// Tracks which app build the user has seen the What's New screen for.
enum WhatsNewManager {
    static let lastSeenVersionKey = "\(AppIdentifiers.subsystem).whatsNew.lastSeenVersion"

    /// Current marketing version plus build number from the bundle.
    static var currentVersion: String {
        releaseIdentifier(
            marketingVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            buildNumber: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        )
    }

    static func releaseIdentifier(marketingVersion: String?, buildNumber: String?) -> String {
        let version = marketingVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let build = buildNumber?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanVersion: String
        if let version, !version.isEmpty {
            cleanVersion = version
        } else {
            cleanVersion = "1.0.0"
        }
        guard let build, !build.isEmpty else { return cleanVersion }
        return "\(cleanVersion) (\(build))"
    }

    /// Whether the What's New changelog should be shown.
    /// First install is not a changelog. Upgrades show it once per release.
    static var shouldShow: Bool {
        shouldShowChangelog(
            lastSeenVersion: UserDefaults.standard.string(forKey: lastSeenVersionKey),
            currentVersion: currentVersion
        )
    }

    static func shouldShowChangelog(lastSeenVersion: String?, currentVersion: String) -> Bool {
        guard let lastSeenVersion, !lastSeenVersion.isEmpty else { return false }
        return lastSeenVersion != currentVersion
    }

    /// Persist this release on first launch so a later upgrade can show What's New.
    static func recordFirstLaunchIfNeeded() {
        if UserDefaults.standard.string(forKey: lastSeenVersionKey) == nil {
            markSeen()
        }
    }

    /// Mark the current app build as seen.
    static func markSeen(in defaults: UserDefaults = .standard) {
        defaults.set(currentVersion, forKey: lastSeenVersionKey)
    }

    static func caption(marketingVersion: String?) -> String {
        let version = marketingVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if version.isEmpty {
            return String(localized: "What’s new in this version")
        }
        return String(localized: "Version \(version)")
    }
}

// MARK: - Feature Model

private struct WhatsNewFeature {
    enum Icon {
        case symbol(String)
        /// The Git logo, the one the chat's Git top-bar button draws.
        case gitLogo
        /// The Pi mark the chat's Pi avatar draws, in the row's color.
        case piMark
    }

    let id: String
    let icon: Icon
    let iconColor: KeyPath<ComposerThemeColors, UIColor>
    let title: String
    let description: String
}

// MARK: - Screen

/// The What's New screen: a title, the release's features, and a Done button
/// pinned under the scrolling content. Presented full screen by the router,
/// which closes it when `onContinue` finishes the screen.
///
/// Colors come from the app root's theme store (the active theme when the
/// screen is not under an app root). Dynamic Type
/// refreshes fonts in `updateProperties()`. With Reduce Motion on, the content
/// is in place from the first frame.
@MainActor
final class WhatsNewViewController: UIViewController, RouterModalContainer {
    var onDismissed: (() -> Void)?

    private let onContinue: (WhatsNewViewController) -> Void

    private let scrollView = UIScrollView()
    private let titleLabel = UILabel()
    private let captionLabel = UILabel()
    private let header = UIStackView()
    private let featureStack = UIStackView()
    private let bottomBar = UIView()
    private let doneButton = UIButton(configuration: .borderedProminent())
    private var rows: [FeatureRow] = []
    private var hasAppeared = false

    /// Build 63 · Changes since Build 62. The server row shows only where both
    /// Oppi’s own Tailscale and WireGuard run (not on the Mac), and the dictation
    /// row names Cohere Nano only where it can dictate.
    private static let features: [WhatsNewFeature] = ([
        WhatsNewFeature(
            id: "dictation",
            icon: .symbol("waveform.circle"),
            iconColor: \.purple,
            title: String(localized: "Dictation"),
            description: PlatformCapabilities.cohereDictation
                ? String(localized: "On an iPhone or iPad with enough memory, Cohere Nano (8-bit) dictates on the device with live text and detects the language you speak, also when one take mixes languages such as English and Chinese (916 MB download, 548 MB on the device). Settings → Voice & Dictation chooses On-device (Apple or Cohere Nano) or Server. Final-pass changes show as a word diff with Show and Undo. In the terminal, dictation fills a growing bubble: Insert by default, with Send and Copy one tap away.")
                : String(localized: "Final-pass changes show as a word diff with Show and Undo. Settings → Voice & Dictation chooses On-device or Server. In the terminal, dictation fills a growing bubble: Insert by default, with Send and Copy one tap away.")
        ),
        WhatsNewFeature(
            id: "run-failed",
            icon: .symbol("arrow.triangle.2.circlepath.circle"),
            iconColor: \.red,
            title: String(localized: "When a Run Fails"),
            description: String(localized: "Switch model… answers a failed message on another model, and an Agent’s Fallback Models take over on their own after a quota or rate limit. A session that stopped on an error waits in Your Turn until you dismiss it.")
        ),
        !(PlatformCapabilities.inAppTailnet && PlatformCapabilities.inAppWireGuard) ? nil : WhatsNewFeature(
            id: "reach-server",
            icon: .symbol("point.3.connected.trianglepath.dotted"),
            iconColor: \.blue,
            title: String(localized: "More Ways to Reach Your Server"),
            description: String(localized: "For self-hosters, Oppi’s built-in Tailscale can sign in to a control server you host, such as Headscale (Settings → Tailscale → Control Server), or you can add a WireGuard configuration (paste it, scan its QR code, or choose its file) and reach your server through Oppi’s own tunnel, with no VPN profile.")
        ),
        WhatsNewFeature(
            id: "faster",
            icon: .symbol("bolt.horizontal.circle"),
            iconColor: \.orange,
            title: String(localized: "Faster Reconnects, Lighter Chats"),
            description: String(localized: "After a drop, Oppi picks up the updates it missed instead of reloading. Chats open with short previews of tool output, and the server compresses its replies.")
        ),
        WhatsNewFeature(
            id: "google-ai-ultra",
            icon: .symbol("sparkles"),
            iconColor: \.purple,
            title: String(localized: "Google AI Ultra"),
            description: String(localized: "Sign in with your Google AI Ultra plan in Model Providers to use its models, such as Gemini 4 Neon.")
        ),
        WhatsNewFeature(
            id: "plugin-views",
            icon: .symbol("puzzlepiece.extension"),
            iconColor: \.cyan,
            title: String(localized: "Plugin Views"),
            description: String(localized: "Buttons in a plugin’s panel can send messages to the chat’s agent, and a plugin can appear only in the chats of the Agent it’s made for.")
        ),
        WhatsNewFeature(
            id: "fixes",
            icon: .symbol("checkmark.shield"),
            iconColor: \.green,
            title: String(localized: "Fixes and Stability"),
            description: String(localized: "Oppi connects on its own when a sleeping server wakes, says when a server no longer accepts this device, pairs on a device with no passcode, and starts dictation more reliably. Most of this release needs oppi-server 0.59.0.")
        ),
    ] as [WhatsNewFeature?]).compactMap { $0 }

    /// `onContinue` runs after the build is marked seen; it closes the screen.
    init(onContinue: @escaping (WhatsNewViewController) -> Void) {
        self.onContinue = onContinue
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        buildHierarchy()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.setNeedsUpdateProperties()
        }
        if !UIAccessibility.isReduceMotionEnabled {
            applyAppearance(revealed: false)
        }
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        guard !hasAppeared else { return }
        hasAppeared = true
        reveal(animated: !UIAccessibility.isReduceMotionEnabled)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil, let onDismissed {
            self.onDismissed = nil
            onDismissed()
        }
    }

    override func updateProperties() {
        super.updateProperties()
        let root = AppRootEnvironment.near(self)
        if let root {
            overrideUserInterfaceStyle = root.themeStore.userInterfaceStyle
        }
        let themeID = root?.themeStore.activeThemeID ?? ThemeRuntimeState.currentThemeID()
        let palette = themeID.palette
        let colors = ComposerThemeColors(palette: palette)
        view.backgroundColor = colors.bg
        bottomBar.backgroundColor = colors.bgDark

        titleLabel.font = .scaled(.largeTitle, .bold)
        titleLabel.textColor = colors.fg
        captionLabel.font = .scaled(.subheadline, .medium)
        captionLabel.textColor = colors.comment
        for row in rows {
            row.apply(colors: colors)
        }

        // SwiftUI's `.borderedProminent` with a `.headline` label: a capsule in
        // the theme blue, a semibold label. The label color is the better of
        // fg and bg against the blue (the rule behind `ThemeUIKitPalette.onBlue`),
        // so it keeps its contrast on light blues too.
        var configuration = doneButton.configuration ?? .borderedProminent()
        configuration.cornerStyle = .capsule
        configuration.baseBackgroundColor = colors.blue
        configuration.baseForegroundColor = ThemeColorContrast.contrastingForeground(
            on: palette.blue,
            candidates: [palette.fg, palette.bg]
        )
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 20, bottom: 7, trailing: 20)
        configuration.attributedTitle = AttributedString(
            String(localized: "Done"),
            attributes: AttributeContainer([.font: UIFont.scaled(.headline, .semibold)])
        )
        doneButton.configuration = configuration
    }

    // MARK: Layout

    private func buildHierarchy() {
        titleLabel.text = String(localized: "What’s New in Oppi")
        titleLabel.numberOfLines = 0
        titleLabel.textAlignment = .center
        titleLabel.accessibilityIdentifier = "whatsNew.title"
        titleLabel.accessibilityTraits.insert(.header)

        captionLabel.text = WhatsNewManager.caption(
            marketingVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        )
        captionLabel.numberOfLines = 0
        captionLabel.textAlignment = .center
        captionLabel.accessibilityIdentifier = "whatsNew.caption"

        header.axis = .vertical
        header.spacing = 6
        header.addArrangedSubview(titleLabel)
        header.addArrangedSubview(captionLabel)

        featureStack.axis = .vertical
        featureStack.spacing = 18
        rows = Self.features.map(FeatureRow.init)
        rows.forEach(featureStack.addArrangedSubview)

        let content = UIStackView(arrangedSubviews: [header, featureStack])
        content.axis = .vertical
        content.setCustomSpacing(28, after: header)
        content.translatesAutoresizingMaskIntoConstraints = false

        scrollView.alwaysBounceVertical = false
        // `.automatic` insets only a scrollable axis, so cards that fit would
        // start under the status bar; keep the safe-area inset either way.
        scrollView.contentInsetAdjustmentBehavior = .always
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(content)

        doneButton.accessibilityIdentifier = "whatsNew.done"
        doneButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            WhatsNewManager.markSeen()
            onContinue(self)
        }, for: .primaryActionTriggered)
        doneButton.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.addSubview(doneButton)

        view.addSubview(scrollView)
        view.addSubview(bottomBar)

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomBar.topAnchor),

            content.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 28),
            content.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 24),
            content.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -24),
            content.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -24),
            content.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -48),

            bottomBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            doneButton.topAnchor.constraint(equalTo: bottomBar.topAnchor, constant: 12),
            doneButton.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 24),
            doneButton.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -24),
            doneButton.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -8),
            // The old label's 44 pt minimum plus the style's 7 pt above and below.
            doneButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 58),
        ])
    }

    // MARK: Appear animation

    /// The header, rows, and bar before the appear animation: invisible and
    /// shifted down. `revealed` puts them in place.
    private func applyAppearance(revealed: Bool) {
        header.alpha = revealed ? 1 : 0
        header.transform = revealed ? .identity : CGAffineTransform(translationX: 0, y: 20)
        for row in rows {
            row.alpha = revealed ? 1 : 0
            row.transform = revealed ? .identity : CGAffineTransform(translationX: 0, y: 30)
        }
        bottomBar.alpha = revealed ? 1 : 0
    }

    /// The header fades in over half a second, each row follows 60 ms after
    /// the one above, and the Done bar comes last.
    private func reveal(animated: Bool) {
        guard animated else {
            applyAppearance(revealed: true)
            return
        }
        let ease: UIView.AnimationOptions = [.curveEaseOut, .allowUserInteraction]
        UIView.animate(withDuration: 0.5, delay: 0, options: ease) {
            self.header.alpha = 1
            self.header.transform = .identity
        }
        for (index, row) in rows.enumerated() {
            UIView.animate(withDuration: 0.5, delay: Double(index) * 0.06 + 0.1, options: ease) {
                row.alpha = 1
                row.transform = .identity
            }
        }
        UIView.animate(withDuration: 0.4, delay: 0.6, options: ease) {
            self.bottomBar.alpha = 1
        }
    }
}

// MARK: - Feature Row

/// An icon beside a title and a description. Its identifiers are
/// `whatsNew.feature.<id>` with `.title` and `.description` on the labels.
@MainActor
private final class FeatureRow: UIView {
    private let feature: WhatsNewFeature
    private let icon = UIImageView()
    private let titleLabel = UILabel()
    private let descriptionLabel = UILabel()

    init(_ feature: WhatsNewFeature) {
        self.feature = feature
        super.init(frame: .zero)
        accessibilityIdentifier = "whatsNew.feature.\(feature.id)"

        icon.contentMode = .center
        icon.isAccessibilityElement = false
        icon.setContentHuggingPriority(.required, for: .horizontal)

        titleLabel.text = feature.title
        titleLabel.numberOfLines = 0
        titleLabel.accessibilityIdentifier = "whatsNew.feature.\(feature.id).title"
        descriptionLabel.numberOfLines = 0
        descriptionLabel.accessibilityIdentifier = "whatsNew.feature.\(feature.id).description"

        let text = UIStackView(arrangedSubviews: [titleLabel, descriptionLabel])
        text.axis = .vertical
        text.spacing = 4

        // The icon sits 1 pt below the first line's top, as the title's cap
        // height wants it.
        let iconSlot = UIView()
        iconSlot.addSubview(icon)
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.topAnchor.constraint(equalTo: iconSlot.topAnchor, constant: 1),
            icon.leadingAnchor.constraint(equalTo: iconSlot.leadingAnchor),
            icon.trailingAnchor.constraint(equalTo: iconSlot.trailingAnchor),
            icon.widthAnchor.constraint(equalToConstant: 28),
            icon.heightAnchor.constraint(equalToConstant: 28),
            iconSlot.bottomAnchor.constraint(greaterThanOrEqualTo: icon.bottomAnchor),
        ])

        let row = UIStackView(arrangedSubviews: [iconSlot, text])
        row.axis = .horizontal
        row.alignment = .top
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The colorful Pi mark, drawn at the size of the symbols (24 pt) in the 28 pt icon slot.
    private static func piMarkImage() -> UIImage {
        let slot: CGFloat = 28
        let mark = PiAvatarRenderer.render(size: 24)
        return UIGraphicsImageRenderer(size: CGSize(width: slot, height: slot)).image { _ in
            mark.draw(at: CGPoint(x: (slot - 24) / 2, y: (slot - 24) / 2))
        }
    }

    func apply(colors: ComposerThemeColors) {
        let color = colors[keyPath: feature.iconColor]
        icon.image = switch feature.icon {
        case .symbol(let name):
            UIImage.scaledSymbol(name, style: .title3, weight: .semibold, color: color)
        case .gitLogo:
            GitLogoImage.image(textStyle: .title3)?.withTintColor(color, renderingMode: .alwaysOriginal)
        case .piMark:
            Self.piMarkImage()
        }
        titleLabel.font = .scaled(.headline, .semibold)
        titleLabel.textColor = colors.fg

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 1
        descriptionLabel.attributedText = NSAttributedString(
            string: feature.description,
            attributes: [
                .font: UIFont.scaled(.subheadline),
                .foregroundColor: colors.comment,
                .paragraphStyle: paragraph,
            ]
        )
    }
}
