import UIKit

/// A usage bar: the remaining share filled from the leading edge, and a tick
/// where the fill would sit at an even pace (the share of the window still
/// ahead). Fill past the tick means usage is ahead of supply; short of it,
/// behind. A changed value slides there unless Reduce Motion is on.
final class ProviderQuotaBar: UIView {
    static let trackHeight: CGFloat = 6
    private static let tickSize = CGSize(width: 2.5, height: 12)

    private let track = UIView()
    private let fill = UIView()
    private let tick = UIView()
    private var fraction: Double = 0
    private var pace: Double?
    private var hasValue = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        for view in [track, fill] {
            view.layer.cornerRadius = Self.trackHeight / 2
            view.layer.cornerCurve = .continuous
        }
        tick.layer.cornerRadius = Self.tickSize.width / 2
        [track, fill, tick].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: Self.tickSize.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        let trackY = (bounds.height - Self.trackHeight) / 2
        track.frame = CGRect(x: 0, y: trackY, width: width, height: Self.trackHeight)
        fill.frame = CGRect(x: 0, y: trackY, width: width * fraction, height: Self.trackHeight)
        layoutTick()
    }

    private func layoutTick() {
        guard let pace else { return }
        // Inset by half the tick so it stays inside the track at 0 and 1.
        let width = bounds.width
        let half = Self.tickSize.width / 2
        let x = min(max(width * pace, half), width - half) - half
        tick.frame = CGRect(origin: CGPoint(x: x, y: 0), size: Self.tickSize)
    }

    /// `fraction` and `pace` are 0...1; a nil `pace` hides the tick.
    func apply(fraction: Double, pace: Double?, color: UIColor, trackColor: UIColor, tickColor: UIColor) {
        let fraction = min(max(fraction, 0), 1)
        let animates = hasValue
            && window != nil
            && !UIAccessibility.isReduceMotionEnabled
            && (fraction != self.fraction || pace != self.pace)
        hasValue = true
        self.fraction = fraction
        tick.isHidden = pace == nil
        // A tick that appears starts where it belongs instead of sliding in from 0.
        let tickAppears = self.pace == nil && pace != nil
        self.pace = pace
        track.backgroundColor = trackColor
        tick.backgroundColor = tickColor
        if tickAppears {
            UIView.performWithoutAnimation { layoutTick() }
        }
        setNeedsLayout()
        guard animates else {
            fill.backgroundColor = color
            return
        }
        UIView.animate(springDuration: 0.5, bounce: 0) {
            fill.backgroundColor = color
            layoutIfNeeded()
        }
    }
}

/// One usage window: title and share left, the bar with its even-pace tick,
/// then the pace in plain words and the reset countdown. One accessibility
/// element per window.
final class ProviderQuotaWindowView: UIView {
    private let titleLabel = UILabel()
    private let remainingLabel = UILabel()
    private let bar = ProviderQuotaBar()
    private let detailLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        titleLabel.font = .scaled(.caption1, monospacedDigits: true)
        titleLabel.adjustsFontForContentSizeCategory = true
        remainingLabel.font = .scaled(.caption1, .semibold, monospacedDigits: true)
        remainingLabel.adjustsFontForContentSizeCategory = true
        remainingLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        remainingLabel.setContentHuggingPriority(.required, for: .horizontal)
        detailLabel.font = .scaled(.caption2, monospacedDigits: true)
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.numberOfLines = 0

        let header = UIStackView(arrangedSubviews: [titleLabel, remainingLabel])
        header.axis = .horizontal
        header.alignment = .firstBaseline
        header.spacing = 8
        let stack = UIStackView(arrangedSubviews: [header, bar, detailLabel])
        stack.axis = .vertical
        stack.spacing = 4
        stack.setCustomSpacing(8, after: bar)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(
        _ window: ProviderQuota.Window,
        providerId: String,
        providerName: String,
        palette: ThemePalette,
        now: Date
    ) {
        let tone = window.tone(at: now).color(palette)
        let remaining = "\(Int(window.remainingPercent.rounded()))% left"
        let pace = window.evenPaceRemainingFraction(at: now)
        titleLabel.text = window.title
        titleLabel.textColor = palette.ui.comment
        remainingLabel.text = remaining
        remainingLabel.textColor = tone
        bar.apply(
            fraction: window.remainingPercent / 100,
            pace: pace,
            color: tone,
            trackColor: palette.ui.comment.withAlphaComponent(0.18),
            tickColor: palette.ui.fg
        )

        let reset = Self.resetLabel(for: window, now: now)
        let verdict = window.paceVerdict(at: now)
        detailLabel.text = [window.paceLabel(at: now), reset].compactMap(\.self).joined(separator: "\n")
        detailLabel.textColor = palette.ui.comment
        detailLabel.isHidden = detailLabel.text?.isEmpty ?? true

        accessibilityIdentifier = "provider.quota.\(providerId).\(window.key)"
        accessibilityLabel = "\(providerName) \(window.title) quota"
        accessibilityValue = [
            remaining,
            verdict?.accessibilityLabel,
            verdict?.status == "conserve" ? window.budgetLabel : nil,
            pace.map { "even pace \(Int(($0 * 100).rounded()))% left" },
            reset,
        ].compactMap(\.self).joined(separator: ", ")
    }

    /// The countdown first, then the date where it helps: "resets in 4h 59m ·
    /// 3:15 PM". Once the reset has passed, the reading is the old window's
    /// and the next one replaces it.
    static func resetLabel(for window: ProviderQuota.Window, now: Date) -> String? {
        guard let date = window.resetDate else { return nil }
        guard let countdown = ProviderQuota.resetCountdownLabel(from: now, to: date) else {
            return "Reset — refreshing"
        }
        let secondsUntilReset = date.timeIntervalSince(now)
        // Within the hour, the countdown says it all.
        guard secondsUntilReset >= 60 * 60 else { return "resets in \(countdown)" }
        let formatted: String = if secondsUntilReset <= 36 * 60 * 60, !window.includeWeekdayInReset {
            // Short windows (e.g. Codex 5h): time of day is enough.
            date.formatted(.dateTime.hour().minute())
        } else if secondsUntilReset <= 8 * 24 * 60 * 60 {
            // Within about a week: weekday and time.
            date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        } else {
            // Farther out (monthly): calendar day and time.
            date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        }
        return "resets in \(countdown) · \(formatted)"
    }
}

extension ProviderQuota.BadgeTone {
    func color(_ palette: ThemePalette) -> UIColor {
        switch self {
        case .green: palette.ui.green
        case .blue: palette.ui.blue
        case .orange: palette.ui.orange
        case .red: palette.ui.red
        }
    }
}

/// What Model Providers knows of a connected provider's usage.
enum ProviderUsage: Hashable {
    /// The usage reply has not arrived yet.
    case loading
    /// The usage read failed before any reply arrived.
    case unavailable
    /// The reply has no entry for this provider; the server's own reason, when it gives one.
    case notReported(note: String?)
    case reported(ProviderQuota)

    var quota: ProviderQuota? {
        if case .reported(let quota) = self { quota } else { nil }
    }

    /// The one line the row shows besides its windows and credit, or nil
    /// when the windows say it all.
    var statusLine: ProviderUsageLine? {
        switch self {
        case .loading:
            return .loading("Loading usage…")
        case .unavailable:
            return .warning("Couldn't load usage. Pull to refresh.")
        case .notReported(let note):
            return .note(note ?? "Usage not reported by this provider")
        case .reported(let quota):
            if quota.isLoading { return .loading("Loading usage…") }
            if let error = quota.error { return .warning(error) }
            if !quota.authenticated { return .note("Usage needs a subscription sign-in") }
            if let note = quota.note { return .note(note) }
            if quota.windows.isEmpty, quota.creditLines.isEmpty { return .note("No usage windows reported") }
            return nil
        }
    }
}

/// A usage status line: a spinner, grey guidance, or a warning.
enum ProviderUsageLine: Equatable {
    case loading(String)
    case note(String)
    case warning(String)

    var text: String {
        switch self {
        case .loading(let text), .note(let text), .warning(let text): text
        }
    }
}

extension ProviderAuthProviderStatus {
    /// The API key action: a key Oppi saves replaces a stored one, and overrides one the host's
    /// configuration supplies (a stored key takes precedence there).
    var apiKeyActionTitle: String {
        if credentialType == .apiKey { return "Replace API Key" }
        return configuredAuth == nil ? "Set API Key" : "Override API Key"
    }
}

extension ProviderConfiguredAuth {
    /// Where the host's Pi finds the key, in the owner's terms. Pi names an environment key by its
    /// variables (`OMLX_API_KEY`), and a built-in provider's own credential chain in prose
    /// (`ECS task role`); only variables read as "Key from".
    var summary: String {
        switch source {
        case "models_json": return "Configured in models.json"
        case "models_json_command": return "Key command in models.json"
        case "environment":
            guard let label else { return "Key from the server environment" }
            return Self.namesEnvironmentVariables(label) ? "Key from \(label)" : "Configured · \(label)"
        case "extension": return "Configured by its extension"
        default: return label.map { "Configured · \($0)" } ?? "Configured"
        }
    }

    /// `NAME` or `NAME, OTHER`: the form Pi uses for environment variables.
    private static func namesEnvironmentVariables(_ label: String) -> Bool {
        label.split(separator: ", ", omittingEmptySubsequences: false).allSatisfy { name in
            name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil
        }
    }
}

extension ModelDestination {
    /// A Providers row's destination line: nil where it would only repeat the page, as a cloud service
    /// named as its provider does, or the host inside the host's own section.
    func providersRowLine(providerTitle: String, hostLabel: String, inHostSection: Bool) -> String? {
        switch kind {
        case .host where inHostSection:
            return nil
        case .cloud where forwardsTo != .modelHost
            && name.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(providerTitle.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame:
            return nil
        default:
            return displayLabel(providerTitle: providerTitle, hostLabel: hostLabel)
        }
    }
}

/// What a provider row's trailing control does.
enum ProviderRowAction {
    /// A sign-in, key save, or sign-out is running for this provider.
    case busy
    /// A borderless menu button (a connected provider's ⋯).
    case menu(UIMenu)
    /// A bordered button: one action, or a menu of connect choices.
    case connect(title: String, enabled: Bool, menu: UIMenu?, action: (() -> Void)?)
    /// Nothing to do here: the server takes no sign-in (Provider Sign-In is off).
    case noAction
}

/// A provider in Model Providers: its mark, name with plan, and credential
/// status, the trailing action, and for a connected provider its usage
/// windows, credit, and usage status line. The view updates in place across
/// refreshes, so the usage bars can slide to new values.
struct ProviderRowConfiguration: UIContentConfiguration {
    let provider: ProviderAuthProviderStatus
    /// Nil for a provider that is not connected.
    let usage: ProviderUsage?
    let action: ProviderRowAction
    let themeID: ThemeID
    let now: Date
    let hostLabel: String
    /// The row sits under the host's own machine ("On this Mac"), which already says where it runs.
    let inHostSection: Bool
    /// The place the provider is in, where the page shows one place's and those above it.
    let place: String?

    init(
        provider: ProviderAuthProviderStatus,
        usage: ProviderUsage?,
        action: ProviderRowAction,
        themeID: ThemeID,
        now: Date,
        hostLabel: String = "This server",
        inHostSection: Bool = false,
        place: String? = nil
    ) {
        self.provider = provider
        self.usage = usage
        self.action = action
        self.themeID = themeID
        self.now = now
        self.hostLabel = hostLabel
        self.inHostSection = inHostSection
        self.place = place
    }

    func makeContentView() -> UIView & UIContentView {
        ProviderRowContentView(configuration: self)
    }

    func updated(for state: UIConfigurationState) -> Self { self }
}

private final class ProviderRowContentView: UIView, UIContentView {
    private let icon = UIImageView()
    private let nameLabel = UILabel()
    private let credentialLabel = UILabel()
    private let destinationLabel = UILabel()
    private let tagsRow = ProviderCapabilityTagsView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let actionButton = UIButton(type: .system)
    private let quotaStack = UIStackView()
    private let planPill = ControlStatusPill()
    private let nameRow = UIStackView()
    private let footnoteLabel = UILabel()
    private let statusRow = UIStackView()
    private let statusSpinner = UIActivityIndicatorView(style: .medium)
    private let statusIcon = UIImageView()
    private let statusLabel = UILabel()
    private var windowViews: [String: ProviderQuotaWindowView] = [:]
    private var trailingZeroWidth: NSLayoutConstraint?
    private var textToTrailingConstraint: NSLayoutConstraint?
    private var onAction: (() -> Void)?
    private var iconKey: (provider: String, theme: ThemeID)?
    /// The provider whose actions the button's menu carries, and what it is signed in to again as. A reused view
    /// shows other providers, so their menus are never kept for it.
    private var menuSubject: AnyHashable?

    var configuration: UIContentConfiguration {
        didSet { apply() }
    }

    init(configuration: ProviderRowConfiguration) {
        self.configuration = configuration
        super.init(frame: .zero)
        directionalLayoutMargins = .zero
        preservesSuperviewLayoutMargins = true
        // Stacks that are not `.fill` aligned (the name with its plan pill, a
        // window's title row) bound their height only from below, so self-sizing grew the row
        // without limit and UIKit threw. Pull it to its smallest height, as
        // `ControlViewContent` does.
        let hug = heightAnchor.constraint(equalToConstant: 0)
        hug.priority = UILayoutPriority(UILayoutPriority.fittingSizeLevel.rawValue + 1)
        hug.isActive = true

        icon.contentMode = .scaleAspectFit
        icon.isAccessibilityElement = false
        nameLabel.font = .preferredFont(forTextStyle: .body)
        nameLabel.adjustsFontForContentSizeCategory = true
        nameLabel.numberOfLines = 0
        nameLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        nameLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        credentialLabel.font = .preferredFont(forTextStyle: .caption1)
        credentialLabel.adjustsFontForContentSizeCategory = true
        credentialLabel.numberOfLines = 0
        destinationLabel.font = .preferredFont(forTextStyle: .caption1)
        destinationLabel.adjustsFontForContentSizeCategory = true
        destinationLabel.numberOfLines = 0
        destinationLabel.isHidden = true
        // The plan sits beside the name, not on a row of its own.
        planPill.setContentHuggingPriority(.required, for: .horizontal)
        planPill.setContentCompressionResistancePriority(.required, for: .horizontal)
        for view in [nameLabel, planPill, ControlRowViews.spacer()] as [UIView] {
            nameRow.addArrangedSubview(view)
        }
        nameRow.axis = .horizontal
        nameRow.alignment = .center
        nameRow.spacing = 6
        tagsRow.isHidden = true
        let text = UIStackView(arrangedSubviews: [nameRow, credentialLabel, destinationLabel, tagsRow])
        text.axis = .vertical
        text.spacing = 2

        actionButton.addAction(UIAction { [weak self] _ in self?.onAction?() }, for: .primaryActionTriggered)
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        actionButton.setContentHuggingPriority(.required, for: .horizontal)
        // Drive visibility explicitly through `setHidden` so `startAnimating`/`stopAnimating`
        // never mutate `isHidden` on a `UIStackView` arranged subview behind our back.
        spinner.hidesWhenStopped = false
        spinner.isHidden = true
        spinner.setContentHuggingPriority(.required, for: .horizontal)
        let trailing = UIStackView(arrangedSubviews: [spinner, actionButton])
        trailing.axis = .horizontal
        trailing.alignment = .center
        trailing.setContentHuggingPriority(.required, for: .horizontal)
        trailing.setContentCompressionResistancePriority(.required, for: .horizontal)

        for label in [footnoteLabel, statusLabel] {
            label.font = .scaled(.caption1)
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
        }
        statusSpinner.hidesWhenStopped = false
        statusSpinner.isHidden = true
        statusIcon.image = .scaledSymbol("exclamationmark.triangle.fill", style: .caption1)
        statusIcon.contentMode = .scaleAspectFit
        statusIcon.isHidden = true
        for view in [statusSpinner, statusIcon] as [UIView] {
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
            statusRow.addArrangedSubview(view)
        }
        statusRow.addArrangedSubview(statusLabel)
        statusRow.axis = .horizontal
        statusRow.alignment = .center
        statusRow.spacing = 6
        statusRow.isAccessibilityElement = true
        statusRow.accessibilityTraits = .staticText
        quotaStack.axis = .vertical
        quotaStack.spacing = 12
        // The status line first, then the windows, then credit.
        quotaStack.addArrangedSubview(statusRow)
        quotaStack.addArrangedSubview(footnoteLabel)

        // The header lays out the icon, text, and action; the quota stack
        // under it collapses when hidden.
        let header = UIView()
        for view in [icon, text, trailing] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(view)
        }
        let iconSize: CGFloat = 18
        let textInset = iconSize + 12
        quotaStack.isLayoutMarginsRelativeArrangement = true
        quotaStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: textInset, bottom: 0, trailing: 0)
        let rows = UIStackView(arrangedSubviews: [header, quotaStack])
        rows.axis = .vertical
        rows.spacing = 12
        rows.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rows)
        let margins = layoutMarginsGuide
        let textToTrailing = text.trailingAnchor.constraint(equalTo: trailing.leadingAnchor, constant: -8)
        let trailingZero = trailing.widthAnchor.constraint(equalToConstant: 0)
        textToTrailingConstraint = textToTrailing
        trailingZeroWidth = trailingZero
        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            rows.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            rows.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            icon.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            icon.widthAnchor.constraint(equalToConstant: iconSize),
            icon.heightAnchor.constraint(equalToConstant: iconSize),
            // Centered on the name's first line, not on the whole text block.
            icon.centerYAnchor.constraint(equalTo: nameLabel.firstBaselineAnchor, constant: -nameLabel.font.capHeight / 2),
            text.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: textInset),
            text.topAnchor.constraint(equalTo: header.topAnchor),
            text.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            textToTrailing,
            trailing.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            trailing.centerYAnchor.constraint(equalTo: text.centerYAnchor),
            trailing.topAnchor.constraint(greaterThanOrEqualTo: header.topAnchor),
            trailing.bottomAnchor.constraint(lessThanOrEqualTo: header.bottomAnchor),
        ])
        apply()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func apply() {
        guard let configuration = configuration as? ProviderRowConfiguration else { return }
        let provider = configuration.provider
        let palette = configuration.themeID.palette

        if iconKey?.provider != provider.id || iconKey?.theme != configuration.themeID {
            iconKey = (provider.id, configuration.themeID)
            icon.image = EntityIcon.image(.providerNamed(provider.id, provider.name), size: 18)
        }
        nameLabel.text = provider.name
        nameLabel.textColor = palette.ui.fg
        let credentialText = Self.credentialLine(provider, palette: palette)
        // A provider not connected (Add Provider) shows only its name and its button.
        let destinationText = provider.authenticated
            ? provider.destination?.providersRowLine(
                providerTitle: provider.name,
                hostLabel: configuration.hostLabel,
                inHostSection: configuration.inHostSection
            ) ?? configuration.place
            : nil
        UIView.performWithoutAnimation {
            credentialLabel.attributedText = credentialText
            Self.setHidden(credentialLabel, credentialText == nil)
            credentialLabel.accessibilityIdentifier = credentialText == nil ? nil : "server.modelProviders.\(provider.id).credential"
            if let destinationText, !destinationText.isEmpty {
                destinationLabel.text = destinationText
                destinationLabel.textColor = palette.ui.comment
                Self.setHidden(destinationLabel, false)
                destinationLabel.accessibilityIdentifier = "server.modelProviders.\(provider.id).destination"
            } else {
                destinationLabel.text = nil
                Self.setHidden(destinationLabel, true)
                destinationLabel.accessibilityIdentifier = nil
            }
            // A tag row sits under the last line above it, with room to breathe.
            let lastLine = [destinationLabel, credentialLabel, nameRow].first { !$0.isHidden } ?? nameRow
            for line in [nameRow, credentialLabel, destinationLabel] {
                (line.superview as? UIStackView)?.setCustomSpacing(line === lastLine ? 6 : 2, after: line)
            }
            tagsRow.apply(
                provider.capabilities ?? [],
                palette: palette,
                identifier: "server.modelProviders.\(provider.id).capabilities"
            )
            Self.setHidden(tagsRow, (provider.capabilities ?? []).isEmpty)
            applyAction(configuration.action, palette: palette, provider: provider)
        }
        applyUsage(configuration.usage, provider: provider, palette: palette, now: configuration.now)
        setNeedsLayout()
    }

    /// Guards `UIStackView` arranged subviews against UIKit's cumulative `isHidden` animation bug,
    /// where redundant or rapid `isHidden` writes during a diffable reconfigure can leave `spinner`
    /// visible beside the action button or `quotaStack` hidden after moving sections.
    private static func setHidden(_ view: UIView, _ hidden: Bool) {
        if view.isHidden != hidden {
            view.isHidden = hidden
        }
    }

    private func applyAction(_ action: ProviderRowAction, palette: ThemePalette, provider: ProviderAuthProviderStatus) {
        let providerId = provider.id, name = provider.name
        onAction = nil
        let isBusy: Bool
        let showButton: Bool
        switch action {
        case .noAction:
            isBusy = false
            showButton = false
            setMenu(nil, for: provider)
        case .busy:
            isBusy = true
            showButton = false
            setMenu(nil, for: provider)
        case .menu(let menu):
            isBusy = false
            showButton = true
            var config = UIButton.Configuration.plain()
            config.image = .scaledSymbol("ellipsis.circle", style: .title3)
            config.baseForegroundColor = palette.ui.comment
            // About 44 pt to tap; the margin stays the row's.
            config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 0)
            actionButton.configuration = config
            actionButton.isEnabled = true
            setMenu(menu, for: provider)
            actionButton.showsMenuAsPrimaryAction = true
            actionButton.accessibilityLabel = "Manage \(name)"
            actionButton.accessibilityIdentifier = "server.modelProviders.\(providerId).manage"
        case .connect(let title, let enabled, let menu, let action):
            isBusy = false
            showButton = true
            var config = UIButton.Configuration.bordered()
            config.title = title
            config.buttonSize = .small
            config.cornerStyle = .capsule
            config.baseForegroundColor = palette.ui.blue
            if menu != nil {
                config.image = .scaledSymbol("chevron.down", style: .caption2, weight: .semibold)
                config.imagePlacement = .trailing
                config.imagePadding = 4
            }
            actionButton.configuration = config
            actionButton.isEnabled = enabled
            setMenu(menu, for: provider)
            actionButton.showsMenuAsPrimaryAction = menu != nil
            onAction = action
            actionButton.accessibilityLabel = "\(title), \(name)"
            actionButton.accessibilityIdentifier = "server.modelProviders.\(providerId).connect"
        }
        Self.setHidden(spinner, !isBusy)
        if isBusy {
            if !spinner.isAnimating { spinner.startAnimating() }
        } else {
            if spinner.isAnimating { spinner.stopAnimating() }
        }
        Self.setHidden(actionButton, !showButton)
        let hasTrailing = isBusy || showButton
        trailingZeroWidth?.isActive = !hasTrailing
        textToTrailingConstraint?.constant = hasTrailing ? -8 : 0
    }

    private func applyUsage(_ usage: ProviderUsage?, provider: ProviderAuthProviderStatus, palette: ThemePalette, now: Date) {
        let quota = usage?.quota
        let plan = quota?.planLabel
        UIView.performWithoutAnimation {
            Self.setHidden(quotaStack, usage == nil)
            Self.setHidden(planPill, plan == nil)
            // A reused cell must not leave a hidden pill for VoiceOver.
            planPill.isAccessibilityElement = plan != nil
            nameRow.accessibilityElements = plan != nil ? [nameLabel, planPill] : [nameLabel]
            if let plan {
                planPill.apply(text: plan, tone: palette.ui.blue, emphasis: .tinted, palette: palette)
                planPill.accessibilityTraits = .staticText
                planPill.accessibilityLabel = "\(provider.name) plan \(plan)"
                planPill.accessibilityIdentifier = "provider.quota.\(provider.id).plan"
            } else {
                planPill.accessibilityLabel = nil
            }
            if let usage {
                applyStatusLine(usage.statusLine, provider: provider, palette: palette)
            } else {
                if statusSpinner.isAnimating { statusSpinner.stopAnimating() }
                Self.setHidden(statusSpinner, true)
                Self.setHidden(statusIcon, true)
                Self.setHidden(statusRow, true)
            }
        }
        guard usage != nil else { return }

        // Keyed by window, so a refreshed window keeps its view and its bar slides.
        let windows = quota?.detailWindows ?? []
        let keys = Set(windows.map(\.key))
        for (key, view) in windowViews where !keys.contains(key) {
            view.removeFromSuperview()
            windowViews[key] = nil
        }
        for (offset, window) in windows.enumerated() {
            let view = windowViews[window.key] ?? ProviderQuotaWindowView()
            windowViews[window.key] = view
            // After the status line, in window order.
            if quotaStack.arrangedSubviews.firstIndex(of: view) != offset + 1 {
                quotaStack.insertArrangedSubview(view, at: offset + 1)
            }
            view.apply(window, providerId: provider.id, providerName: provider.name, palette: palette, now: now)
        }

        let credit = quota?.creditLines ?? []
        UIView.performWithoutAnimation {
            footnoteLabel.text = credit.joined(separator: "\n")
            footnoteLabel.textColor = palette.ui.comment
            Self.setHidden(footnoteLabel, credit.isEmpty)
        }
    }

    /// A warning has its icon and color; guidance is grey; loading spins.
    private func applyStatusLine(_ line: ProviderUsageLine?, provider: ProviderAuthProviderStatus, palette: ThemePalette) {
        Self.setHidden(statusRow, line == nil)
        guard let line else {
            if statusSpinner.isAnimating { statusSpinner.stopAnimating() }
            Self.setHidden(statusSpinner, true)
            return
        }
        statusLabel.text = line.text
        statusRow.accessibilityIdentifier = "provider.quota.\(provider.id).status"
        switch line {
        case .loading:
            Self.setHidden(statusSpinner, false)
            if !statusSpinner.isAnimating { statusSpinner.startAnimating() }
            Self.setHidden(statusIcon, true)
            statusLabel.textColor = palette.ui.comment
            statusRow.accessibilityLabel = "\(provider.name) usage: \(line.text)"
        case .note:
            if statusSpinner.isAnimating { statusSpinner.stopAnimating() }
            Self.setHidden(statusSpinner, true)
            Self.setHidden(statusIcon, true)
            statusLabel.textColor = palette.ui.comment
            statusRow.accessibilityLabel = "\(provider.name) usage: \(line.text)"
        case .warning:
            if statusSpinner.isAnimating { statusSpinner.stopAnimating() }
            Self.setHidden(statusSpinner, true)
            Self.setHidden(statusIcon, false)
            statusIcon.tintColor = palette.ui.orange
            statusLabel.textColor = palette.ui.orange
            statusRow.accessibilityLabel = "Warning: \(provider.name) usage: \(line.text)"
        }
    }

    /// The key's source, then the endpoint's live status: one line, green only for an endpoint that runs.
    static func credentialLine(_ provider: ProviderAuthProviderStatus, palette: ThemePalette) -> NSAttributedString? {
        guard let status = statusText(provider) else { return nil }
        if provider.needsSignIn == true {
            let words = provider.signInNote ?? String(localized: "Sign in again to use it")
            return NSAttributedString(string: words, attributes: [.foregroundColor: palette.ui.orange])
        }
        let line = NSMutableAttributedString(string: status, attributes: [.foregroundColor: palette.comment])
        if provider.authenticated, let endpoint = provider.endpointStatus {
            line.append(NSAttributedString(string: " · ", attributes: [.foregroundColor: palette.comment]))
            line.append(endpointText(endpoint, palette: palette))
        }
        if let note = provider.signInNote {
            line.append(NSAttributedString(string: "\n\(note)", attributes: [.foregroundColor: palette.comment]))
        }
        return line
    }

    static func statusText(_ provider: ProviderAuthProviderStatus) -> String? {
        // Not connected: Add Provider lists it with its button, which says how it connects unless
        // it is a Connect menu (or offers nothing).
        guard provider.authenticated else {
            switch (provider.oauth != nil, provider.supportsApiKey) {
            case (true, true): return "Sign in or API key"
            case (false, false): return "Not connected"
            case (true, false), (false, true): return nil
            }
        }
        switch provider.credentialType {
        case .apiKey:
            return provider.maskedKey.map { "API key · \($0)" } ?? "API key connected"
        case .oauth:
            if let planLabel = provider.oauth?.presentation?.planLabel { return planLabel }
            if let expiry = provider.expiresAtDate {
                return "OAuth · expires \(expiry.formatted(date: .abbreviated, time: .shortened))"
            }
            return "OAuth connected"
        case .none:
            return provider.configuredAuth?.summary ?? "Connected"
        }
    }

    /// The endpoint's answer: green while it lists models, orange when it does not answer or
    /// refuses, grey while the first check runs; then any models it serves beyond the configured ones.
    static func endpointText(_ endpoint: ProviderEndpointStatus, palette: ThemePalette) -> NSAttributedString {
        let (line, color): (String, UIColor) = switch endpoint.state {
        case "running":
            (endpoint.modelCount.map { "Running · \($0) \($0 == 1 ? "model" : "models")" } ?? "Running", palette.green)
        case "unreachable": ("Not reachable", palette.ui.orange)
        case "error": (endpoint.httpStatus.map { "Endpoint answered HTTP \($0)" } ?? "Endpoint error", palette.ui.orange)
        case "checking": ("Checking endpoint…", palette.comment)
        default: (endpoint.state, palette.comment)
        }
        let text = NSMutableAttributedString(string: line, attributes: [.foregroundColor: color])
        if let unlisted = endpoint.unlistedModelIds, !unlisted.isEmpty {
            text.append(NSAttributedString(
                string: "\nAlso serves \(unlisted.joined(separator: ", "))",
                attributes: [.foregroundColor: palette.comment]
            ))
        }
        return text
    }

    /// A usage refresh redraws the row, and replacing an open menu would close
    /// it. The menu stays only for the same provider with the same choices:
    /// its actions capture that provider, and the address a sign-in is signed for.
    private func setMenu(_ menu: UIMenu?, for provider: ProviderAuthProviderStatus) {
        let subject = AnyHashable([AnyHashable(provider.id), AnyHashable(provider.signIn)])
        guard menu == nil || menuSubject != subject || !Self.sameChoices(actionButton.menu, menu) else { return }
        actionButton.menu = menu
        menuSubject = menu == nil ? nil : subject
    }

    /// Same titles and enablement: for one provider at one address, the actions do the same thing.
    static func sameChoices(_ lhs: UIMenu?, _ rhs: UIMenu?) -> Bool {
        func choices(_ menu: UIMenu?) -> [String]? {
            menu?.children.map { element in
                let action = element as? UIAction
                return "\(element.title)|\(action?.attributes.rawValue ?? 0)"
            }
        }
        return choices(lhs) == choices(rhs)
    }
}

/// What a provider or local service offers (`capabilities`): one quiet pill per tag, labelled as the
/// host sends it, read by VoiceOver as one line.
final class ProviderCapabilityTagsView: UIStackView {
    init() {
        super.init(frame: .zero)
        axis = .horizontal
        alignment = .center
        spacing = 6
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func apply(_ tags: [ProviderCapabilityTag], palette: ThemePalette, identifier: String) {
        for view in arrangedSubviews {
            removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for tag in tags {
            let pill = ControlStatusPill()
            pill.apply(text: tag.label, tone: palette.ui.fg, emphasis: .quiet, palette: palette)
            addArrangedSubview(pill)
        }
        // The pills hug the leading edge.
        addArrangedSubview(ControlRowViews.spacer())
        accessibilityLabel = tags.isEmpty ? nil : "Offers \(tags.map(\.label).formatted(.list(type: .and)))"
        accessibilityIdentifier = tags.isEmpty ? nil : identifier
    }
}

extension ProviderQuota {
    /// Credit and prepaid balance, worded as `oppi quota` prints them.
    var creditLines: [String] {
        var lines: [String] = []
        if let credits {
            if credits.unlimited {
                lines.append("Credits: unlimited")
            } else if let balance = credits.balance {
                lines.append("Credits: \(balance)")
            }
        }
        if let prepaidBalanceCents {
            let dollars = (Double(prepaidBalanceCents) / 100).formatted(.currency(code: "USD"))
            lines.append("Prepaid balance: \(dollars)")
        }
        return lines
    }
}
