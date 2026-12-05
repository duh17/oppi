import UIKit

/// An app place whose screen is a server view (`WorkspaceUtilityNavTarget.appPlace`: Pinned): the
/// visible server's view for it, as that server lists it in `/server/info` `places`, drawn by
/// `PluginScreenViewController` on that server. The place keeps its own sidebar row, keyboard
/// command and links; which view draws it, and what the view shows, is the server's.
///
/// The route follows the visible server (`PinnedServerRouteViewController`): another server, or a
/// server that lists another view for the place (its plugins loaded, a reload), gets a new page.
/// Until the server's capabilities load the route shows it is loading; a server that lists no
/// view for the place says to update Oppi there.
@MainActor
final class AppPlaceRouteViewController: PinnedServerRouteViewController<UIViewController> {
    private let place: String

    init(target: WorkspaceUtilityNavTarget, title: String, root: AppRootEnvironment) {
        let place = target.appPlace ?? ""
        self.place = place
        super.init(root: root, openedServerId: nil, title: title) { server in
            let connection = Self.connection(of: server, root: root)
            guard let entry = connection?.placeView(for: place) else {
                return AppPlaceUnavailableViewController(title: title, connection: connection, root: root)
            }
            return PluginScreenViewController(
                entry: entry.id, page: "list", title: entry.title, root: root, connection: connection
            )
        }
    }

    /// The page is stale once the server lists another view for the place, or none.
    override func shouldReplace(_ page: UIViewController, for server: PairedServer) -> Bool {
        let listed = Self.connection(of: server, root: root)?.placeView(for: place)?.id
        return listed != (page as? PluginScreenViewController)?.entry
    }

    /// The window's connection, while it is `server`'s: the route follows the window's server.
    private static func connection(of server: PairedServer, root: AppRootEnvironment) -> ServerConnection? {
        let connection = root.windowConnection
        return connection?.currentServerId == server.id ? connection : nil
    }
}

/// The place on a server that lists no view for it: loading until its capabilities arrive, then
/// why there is nothing to show.
@MainActor
private final class AppPlaceUnavailableViewController: UIViewController {
    private weak var connection: ServerConnection?
    private let root: AppRootEnvironment
    private let placeTitle: String

    init(title: String, connection: ServerConnection?, root: AppRootEnvironment) {
        self.connection = connection
        self.root = root
        placeTitle = title
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func updateProperties() {
        super.updateProperties()
        let palette = root.themeStore.activeThemeID.palette
        let state: LoadState
        if let connection, let unpaired = UnpairedServerState.loadState(connection: connection, root: root) {
            // No capabilities and no pairing: the place has no view to ask for, and
            // "update the server" would be the wrong reason.
            state = unpaired
        } else if connection?.serverCapabilities == nil {
            state = .loading(nil)
        } else {
            state = .empty(
                title: String(localized: "\(placeTitle) Isn\u{2019}t Available"),
                systemImage: "exclamationmark.triangle",
                message: String(localized: "Update Oppi on this server to open \(placeTitle).")
            )
        }
        contentUnavailableConfiguration = UIContentUnavailableConfiguration.loadState(
            state, palette: palette, background: root.themeStore.backgroundColor
        )
    }
}
