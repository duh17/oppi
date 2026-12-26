import UIKit

/// A plugin view a link names beside no chat (`oppi://panel` without `session`): its page, on the
/// link's server, in its workspace's scope or the server's, at the link's page. A view of a chat
/// opens beside that chat instead (`ChatViewController.makePanelScreen`).
@MainActor
enum PluginViewScreens {
    /// `entry`'s page, or nil when it names no such view or its server is not connected. `close`
    /// shuts the pane that holds it, with its own Close; nil for a pushed page, which Back leaves.
    static func screen(for entry: PaneStackEntry, root: AppRootEnvironment, close: (() -> Void)?) -> UIViewController? {
        // A host that serves no plugin screens has no page: a link naming one of its views opens nothing.
        guard case .panel(nil, let id, let workspace, let page) = entry.route,
              let connection = PaneEntries.connection(entry.serverId, root.coordinator),
              connection.offersPluginScreens else { return nil }
        let capabilities = connection.serverCapabilities
        let listed = [capabilities?.pluginSidebar, capabilities?.pluginServerMenu].compactMap(\.self).flatMap(\.self)
        let screen = PluginScreenViewController(
            entry: id, scope: workspace.map { "workspace:\($0)" } ?? "server", page: page ?? "list",
            title: listed.first { $0.id == id }?.title ?? "", root: root, connection: connection,
            onClose: close, showsClose: close != nil
        )
        // The opener asked for the unlock; the page goes behind it again when the lock falls.
        if workspace != nil { screen.locks.about = PaneEntries.lockTarget(entry) }
        return screen
    }
}
