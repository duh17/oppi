import UIKit

/// The selected-server row of a server-global catalog list (Extensions): the
/// server's badge in its connection state's tint, its name, and the state word
/// under it. One paired server is passive; with several, the whole row is one
/// button that opens the switcher menu (`menu`), which the owner builds each
/// time it opens so it lists current states. The button is the row's only
/// accessibility element.
final class ServerCatalogServerRowCell: UICollectionViewListCell {
    private let button = SettingsRowButton(type: .system)
    private let badge = SettingsServerBadgeView()
    private let nameLabel = UILabel()
    private let stateLabel = UILabel()
    private let chevron = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        for view in [badge, nameLabel, stateLabel, chevron, button] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }
        // The system highlight is the cell's own: it fills the whole row and
        // keeps the card's corners, which a content-view fill cannot.
        button.onHighlight = { [weak self] in self?.isHighlighted = $0 }
        nameLabel.font = .scaled(.body, .semibold)
        nameLabel.adjustsFontForContentSizeCategory = true
        nameLabel.numberOfLines = 0
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stateLabel.font = .scaled(.caption1)
        stateLabel.adjustsFontForContentSizeCategory = true
        stateLabel.numberOfLines = 0
        chevron.image = .scaledSymbol("chevron.up.chevron.down", style: .caption1, weight: .semibold)
        chevron.contentMode = .scaleAspectFit
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        chevron.setContentCompressionResistancePriority(.required, for: .horizontal)
        badge.setContentHuggingPriority(.required, for: .horizontal)
        // The labels paint the row; the button above them is its one accessible element.
        accessibilityElements = [button]
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            badge.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 24),
            badge.heightAnchor.constraint(equalToConstant: 24),
            nameLabel.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 12),
            nameLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: -8),
            stateLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            stateLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 2),
            stateLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: -8),
            stateLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            chevron.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            chevron.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            button.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            button.topAnchor.constraint(equalTo: contentView.topAnchor),
            button.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            separatorLayoutGuide.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// `menu` is nil for a single paired server: the row only reports it.
    func configure(
        server: PairedServer,
        state: ServerBadgeConnectionState,
        palette: ThemePalette,
        menu: UIMenu?
    ) {
        badge.apply(icon: server.resolvedBadgeIcon, tint: state.uiColor(ComposerThemeColors(palette: palette)))
        nameLabel.text = server.name
        nameLabel.textColor = palette.ui.fg
        stateLabel.text = state.title
        stateLabel.textColor = palette.ui.comment
        chevron.tintColor = palette.ui.comment
        chevron.isHidden = menu == nil
        button.accessibilityLabel = "Current server: \(server.name)"
        button.accessibilityValue = state.title
        if let menu {
            button.menu = menu
            button.showsMenuAsPrimaryAction = true
            button.isUserInteractionEnabled = true
            button.accessibilityTraits = .button
            button.accessibilityIdentifier = "serverCatalog.server.menu"
        } else {
            button.menu = nil
            button.showsMenuAsPrimaryAction = false
            button.isUserInteractionEnabled = false
            button.accessibilityTraits = .staticText
            button.accessibilityIdentifier = "serverCatalog.server.passive"
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        button.menu = nil
        button.accessibilityIdentifier = nil
        button.accessibilityLabel = nil
        button.accessibilityValue = nil
        nameLabel.text = nil
        stateLabel.text = nil
        isHighlighted = false
    }
}

/// The menu a catalog list's server row opens (`ServerCatalogServerRowCell`):
/// every paired server, the shown one checked, each titled with its name and,
/// unless connected, its connection state ("Name — state", the state also the
/// action's accessibility value); then the shown server's own pages from its server
/// menu: every view it lists there (Usage, Server Metrics while sampling is on), or
/// the app's own Usage for a server that lists none. Choosing a
/// server asks for its lock, then makes it the window's once its connection
/// is ready. `ServerSwitchMenu` owns the rows; the menu is rebuilt each time it
/// opens, so it lists current states.
@MainActor
enum ServerCatalogServerMenu {
    /// - Parameters:
    ///   - shownServerId: the server the list shows, read each time the menu opens.
    ///   - onSwitched: runs after the chosen server is active. A screen's own
    ///     follow-up (clearing its search, loading its catalog) goes here.
    static func make(
        coordinator: ConnectionCoordinator,
        navigation: SceneNavigation,
        shownServerId: @escaping @MainActor () -> String?,
        onSwitched: @escaping @MainActor (PairedServer) -> Void = { _ in }
    ) -> UIMenu {
        ServerSwitchMenu.menu {
            let shown = shownServerId()
            return ServerSwitchMenu(
                coordinator: coordinator,
                currentServerId: shown,
                extras: {
                    guard let shown else { return [] }
                    // A server that refused this device's pairing has no page that
                    // loads; the screen under the menu offers Pair Again itself.
                    if let server = coordinator.serverStore.server(for: shown),
                       HostSwitcherBadgeState.make(for: server, coordinator: coordinator) == .unpaired {
                        return []
                    }
                    // The server's own pages from its menu (Usage, and what else it lists there),
                    // without Model Providers and Server Settings.
                    let pages = HostSwitcherDestination.menuItems(
                        serverMenu: coordinator.connectionOrStandIn(for: shown).serverCapabilities?.pluginServerMenu
                    ).filter { $0 != .modelProviders && $0 != .serverSettings }
                    let actions = pages.map { page in
                        let action = UIAction(title: page.menuTitle, image: UIImage(systemName: page.systemImage)) { _ in
                            navigation.open(.serverJob(page, serverId: shown))
                        }
                        action.accessibilityIdentifier = page.accessibilityIdentifier
                        return action
                    }
                    return [UIMenu(options: .displayInline, children: actions)]
                },
                activate: { server in
                    Task { @MainActor in
                        guard await navigation.switchServerReady(server.id, coordinator: coordinator) else { return }
                        onSwitched(server)
                    }
                }
            ).elements()
        }
    }
}
