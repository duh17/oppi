import UIKit

// MARK: - Server switcher

/// The session lists' server switcher: the current server's pill in the bar
/// (on the rail, its status-colored symbol) with the switcher menu.
/// `HostSwitcherModel` owns the rows and actions; the menu is built each time
/// it opens, so it always lists current states.
///
/// While any stream on the server is live, the server's badge wears a static red
/// dot (on the rail, the item's badge dot), and the menu opens with Live Now: each
/// live stream, who started it, and a one-tap Stop, so the owner always knows what
/// the server's computer streams. The dot takes no width, so the pill never overflows the bar
/// for it, and nothing animates. VoiceOver reads "Live: <streams>" in the value.
@MainActor
final class SessionListServerSwitcher {
    private var model: HostSwitcherModel
    private lazy var pill = ServerSwitcherPillButton()
    private lazy var menu = ServerSwitchMenu.menu { [weak self] in self?.menuElements() ?? [] }
    private(set) var item: UIBarButtonItem
    /// The rail item and the bar pill are different items; a change makes a new switcher.
    let joinsRail: Bool

    init(model: HostSwitcherModel, joinsRail: Bool) {
        self.model = model
        self.joinsRail = joinsRail
        item = UIBarButtonItem()
        if joinsRail {
            item.menu = menu
        } else {
            item.customView = pill
            pill.menu = menu
            pill.showsMenuAsPrimaryAction = true
        }
        update(model)
    }

    /// Repaints the pill from the model's current state. Call from `updateProperties()`: it
    /// reads the server's live streams, so a stream going live or stopping repaints it.
    func update(_ model: HostSwitcherModel) {
        self.model = model
        let state = model.badgeState(for: model.current)
        let live = model.liveStreams
        let colors = SessionRowStyle.for(ThemeRuntimeState.currentThemeID()).colors
        if joinsRail {
            item.image = UIImage(systemName: model.current.resolvedBadgeIcon.symbolName)
            item.tintColor = state.uiColor(colors)
            item.badge = live.isLive ? .indicator() : nil
            item.accessibilityIdentifier = HostSwitcherModel.switcherIdentifier
            item.accessibilityLabel = model.accessibilityLabel
            item.accessibilityValue = [state.title, live.accessibilityValue].compactMap(\.self).joined(separator: ", ")
        } else {
            pill.apply(model, state: state, live: live, colors: colors)
            // Where the bar has no room at all, the system's "…" menu holds the switcher as this row.
            item.menuRepresentation = UIMenu(
                title: state == .connected ? model.current.name : "\(model.current.name) · \(state.title)",
                children: menu.children
            )
        }
    }

    /// Live Now while a stream is live, then the servers, the Connection row, and the
    /// destinations. `ServerSwitchMenu` owns the server rows and the marks a menu draws in its
    /// own blue.
    private func menuElements() -> [UIMenuElement] {
        let model = model
        return Self.liveSection(model) + ServerSwitchMenu(
            coordinator: model.coordinator,
            currentServerId: model.current.id,
            extras: {
                let connection = model.connection
                let connectionRow = UIAction(
                    title: connection.title,
                    image: EntityIcon.menuMark(.role(connection.icon))
                ) { _ in
                    model.retryConnection()
                }
                let destinations: [UIMenuElement] = model.destinations.map { item in
                    let action = UIAction(title: item.menuTitle, image: EntityIcon.menuMark(.symbol(item.systemImage))) { _ in
                        model.open(item)
                    }
                    action.accessibilityIdentifier = item.accessibilityIdentifier
                    return action
                }
                return [
                    UIMenu(title: String(localized: "Connection"), options: .displayInline, children: [connectionRow]),
                    UIMenu(options: .displayInline, children: destinations),
                ]
            },
            activate: { model.switchHost($0) }
        ).elements()
    }

    /// One row per live stream: Stop, with who started it. A tap pauses the stream, as Stop
    /// Stream in its viewer does, and Resume there takes it back.
    private static func liveSection(_ model: HostSwitcherModel) -> [UIMenuElement] {
        let live = model.liveStreams
        guard live.isLive else { return [] }
        let rows = live.live.map { stream in
            let action = UIAction(
                title: String(localized: "Stop \(stream.name)"),
                subtitle: stream.startedBy,
                image: UIImage(systemName: "stop.circle"),
                attributes: .destructive
            ) { _ in
                model.stopLiveStream(stream.name)
            }
            action.accessibilityIdentifier = "hostSwitcher.liveStream.stop.\(stream.name)"
            return action
        }
        return [UIMenu(title: String(localized: "Live Now"), options: .displayInline, children: rows)]
    }
}

/// The horizontal bar's pill: server badge (with a red dot while a stream on
/// the server is live), name, lock, a connection word while not connected, and
/// the chevron. The bar draws the capsule.
final class ServerSwitcherPillButton: UIButton {
    private let stack = UIStackView()
    private let badge = UIView()
    private let badgeSymbol = UIImageView()
    private let nameLabel = UILabel()
    private let lockLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let stateLabel = UILabel()
    private let liveDot = UIView()
    private let chevron = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        badge.layer.cornerRadius = 10
        badge.layer.borderWidth = 1
        badge.translatesAutoresizingMaskIntoConstraints = false
        badgeSymbol.translatesAutoresizingMaskIntoConstraints = false
        badgeSymbol.contentMode = .center
        badge.addSubview(badgeSymbol)
        spinner.transform = CGAffineTransform(scaleX: 0.6, y: 0.6)
        applyTextSize()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (pill: Self, _: UITraitCollection) in
            pill.applyTextSize()
        }
        // Static, like a recording light, on the badge's corner: outside the stack, so the
        // pill keeps its width. Its ring in the theme's background parts it from the badge.
        liveDot.layer.cornerRadius = 4.5
        liveDot.layer.borderWidth = 1.5
        liveDot.isUserInteractionEnabled = false
        liveDot.isAccessibilityElement = false
        liveDot.translatesAutoresizingMaskIntoConstraints = false
        liveDot.isHidden = true
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 6
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        [badge, nameLabel, lockLabel, spinner, stateLabel, chevron].forEach(stack.addArrangedSubview)
        addSubview(stack)
        addSubview(liveDot)
        NSLayoutConstraint.activate([
            liveDot.widthAnchor.constraint(equalToConstant: 9),
            liveDot.heightAnchor.constraint(equalToConstant: 9),
            liveDot.centerXAnchor.constraint(equalTo: badge.trailingAnchor, constant: -2),
            liveDot.centerYAnchor.constraint(equalTo: badge.topAnchor, constant: 2),
            badge.widthAnchor.constraint(equalToConstant: 20),
            badge.heightAnchor.constraint(equalToConstant: 20),
            badgeSymbol.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            badgeSymbol.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        for subview in stack.arrangedSubviews {
            subview.isAccessibilityElement = false
        }
        // The bar moves an item that cannot fit into its "…", so beside a long title the pill gives way:
        // first the state's word, then the name.
        stateLabel.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func applyTextSize() {
        nameLabel.font = .barScaled(.caption1, .semibold, traits: traitCollection)
        let small = UIFont.barScaled(.caption2, .semibold, traits: traitCollection)
        stateLabel.font = small
        chevron.image = .scaledSymbol("chevron.down", style: .caption2)?
            .applyingSymbolConfiguration(UIImage.SymbolConfiguration(font: small))
    }

    func apply(
        _ model: HostSwitcherModel,
        state: ServerBadgeConnectionState,
        live: LiveStreamIndicator,
        colors: ComposerThemeColors
    ) {
        let tint = state.uiColor(colors)
        let server = model.current
        badge.backgroundColor = tint.withAlphaComponent(0.16)
        badge.layer.borderColor = tint.withAlphaComponent(0.5).cgColor
        let symbolName = UIImage(systemName: server.resolvedBadgeIcon.symbolName) == nil
            ? "desktopcomputer" : server.resolvedBadgeIcon.symbolName
        badgeSymbol.image = UIImage(
            systemName: symbolName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .bold)
                .applying(UIImage.SymbolConfiguration(hierarchicalColor: tint))
        )
        nameLabel.text = server.name
        nameLabel.textColor = colors.fg
        SessionRowText.setLockBadge(model.currentLockBadge, on: lockLabel, color: colors.comment, key: server.id)
        let connected = state == .connected
        let busy = state == .connecting || state == .recovering
        spinner.isHidden = connected || !busy
        spinner.color = tint
        if spinner.isHidden { spinner.stopAnimating() } else { spinner.startAnimating() }
        stateLabel.isHidden = connected
        stateLabel.text = state.title
        stateLabel.textColor = tint
        liveDot.isHidden = !live.isLive
        liveDot.backgroundColor = colors.red
        liveDot.layer.borderColor = colors.bg.cgColor
        chevron.tintColor = colors.comment
        accessibilityIdentifier = HostSwitcherModel.switcherIdentifier
        accessibilityLabel = model.accessibilityLabel
        accessibilityValue = [state.title, live.accessibilityValue].compactMap(\.self).joined(separator: ", ")
    }
}

extension ServerBadgeConnectionState {
    /// The state's color, from the screen's palette.
    func uiColor(_ colors: ComposerThemeColors) -> UIColor {
        switch tintRole {
        case .green: colors.green
        case .blue: colors.blue
        case .orange: colors.orange
        case .red: colors.red
        }
    }
}
