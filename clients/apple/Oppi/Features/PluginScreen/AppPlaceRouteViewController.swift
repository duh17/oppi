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
                return LoadStatePageViewController(root: root) { [weak connection] in
                    LoadStatePageViewController.serverView(title: title, connection: connection, root: root)
                }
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
}
