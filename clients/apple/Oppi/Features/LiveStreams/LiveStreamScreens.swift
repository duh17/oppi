import UIKit

extension AppRootEnvironment {
    /// A viewer of stream `name` on server `serverId`: that server's connection, never the active
    /// one. Each connect asks it for a socket, so a connection made after the viewer still serves it.
    func liveStreamPlayer(serverId: String, name: String) -> LiveStreamPlayer {
        let coordinator = coordinator
        return LiveStreamPlayer(
            name: name,
            open: { PaneEntries.connection(serverId, coordinator)?.makeLiveStreamClient(name: name) },
            isOffered: { PaneEntries.connection(serverId, coordinator)?.offers(.liveStreams) ?? true }
        )
    }
}

/// The screen of a `stream` route (`oppi://stream/<name>`): the stream's viewer, a pane's root
/// or a page pushed on a compact window. Nil for another route or a server this device has no
/// connection for, which shows the entry's leaf state until it has one.
@MainActor
enum LiveStreamScreens {
    static func screen(for entry: PaneStackEntry, root: AppRootEnvironment) -> UIViewController? {
        guard case .stream(let name) = entry.route,
              PaneEntries.connection(entry.serverId, root.coordinator) != nil else { return nil }
        return LiveStreamViewController(player: root.liveStreamPlayer(serverId: entry.serverId, name: name))
    }
}
