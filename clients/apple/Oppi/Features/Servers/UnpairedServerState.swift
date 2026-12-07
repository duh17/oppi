import UIKit

/// A connection whose server refused this device's pairing, as the state a
/// screen shows in place of its missing content: the sentence, Pair Again (the
/// app's one pairing flow, opened on this server) and Switch Server (the app's
/// one server picker, when there is another server to show). One owner, so Pinned,
/// a plugin page, and any other page whose content waits on the connection show
/// the same words and the same two ways on.
@MainActor
enum UnpairedServerState {
    /// `connection`'s refused pairing, or nil while the pairing holds.
    static func loadState(connection: ServerConnection, root: AppRootEnvironment) -> LoadState? {
        guard connection.devicePairing == .rejected else { return nil }
        return loadState(serverId: connection.unpairedServerId, serverName: connection.unpairedServerName, root: root)
    }

    /// The state for a screen that already knows the server refused this device.
    static func loadState(serverId: String?, serverName: String, root: AppRootEnvironment) -> LoadState {
        let pairAgain = RetryAction {
            guard let serverId, let server = root.coordinator.serverStore.server(for: serverId) else { return }
            PairAgainFlow.present(for: server, root: root)
        }
        // One paired server has nothing to switch to.
        let switchServer = root.coordinator.serverStore.servers.count > 1
            ? ServerCatalogServerMenu.make(
                coordinator: root.coordinator,
                navigation: root.navigation,
                shownServerId: { serverId }
            )
            : nil
        return .unpaired(
            serverName: serverName,
            pairAgain: pairAgain,
            switchServer: switchServer
        )
    }

    /// The refused pairing as one row above what a list still shows from its
    /// cache, in place of its "cached … Pull to retry" row (no retry connects
    /// an unpaired device): the red key, the sentence, and a trailing bordered
    /// Pair Again, as on the Settings server row. `identifier` names the row;
    /// its button is `<identifier>.pairAgain`.
    static func configureNoticeRow(
        _ cell: UICollectionViewListCell,
        server: PairedServer,
        root: AppRootEnvironment,
        palette: ThemePalette,
        identifier: String
    ) {
        var content = UIListContentConfiguration.subtitleCell()
        content.image = UIImage(systemName: "key.slash")
        content.imageProperties.tintColor = palette.ui.red
        content.text = DevicePairingState.unpairedTitle(serverName: server.name)
        content.textProperties.font = .scaled(.subheadline, .semibold)
        content.textProperties.adjustsFontForContentSizeCategory = true
        content.textProperties.color = palette.ui.fg
        content.secondaryText = DevicePairingState.unpairedMessage(serverName: server.name)
        content.secondaryTextProperties.font = .scaled(.footnote)
        content.secondaryTextProperties.adjustsFontForContentSizeCategory = true
        content.secondaryTextProperties.color = palette.ui.comment
        cell.contentConfiguration = content
        cell.accessibilityIdentifier = identifier
        var configuration = UIButton.Configuration.bordered()
        configuration.title = String(localized: "Pair Again")
        configuration.buttonSize = .small
        let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in
            PairAgainFlow.present(for: server, root: root)
        })
        button.accessibilityIdentifier = "\(identifier).pairAgain"
        button.accessibilityLabel = String(localized: "Pair Again with \(server.name)")
        cell.accessories = [.customView(configuration: .init(customView: button, placement: .trailing()))]
    }
}
