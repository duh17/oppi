import UIKit

extension AppRootEnvironment {
    /// A viewer of stream `name` on server `serverId`: that server's connection, never the active
    /// one. Each connect asks it for a socket, so a connection made after the viewer still serves it.
    /// `surface` names where it shows, for its telemetry; `startsMuted`, whether its sound starts
    /// off.
    func liveStreamPlayer(serverId: String, name: String, surface: String, startsMuted: Bool) -> LiveStreamPlayer {
        let coordinator = coordinator
        return LiveStreamPlayer(
            name: name,
            surface: surface,
            startsMuted: startsMuted,
            open: { PaneEntries.connection(serverId, coordinator)?.makeLiveStreamClient(name: name) },
            isOffered: { PaneEntries.connection(serverId, coordinator)?.offers(.liveStreams) ?? true }
        )
    }

    /// Stop, Resume, and Pin for stream `name` on server `serverId`, through that server's
    /// connection as it is when each is asked, and the link that opens its viewer again.
    func liveStreamControls(serverId: String, name: String) -> LiveStreamControls {
        let coordinator = coordinator
        let opener = opener
        return LiveStreamControls(
            setPaused: { paused in
                guard let api = PaneEntries.connection(serverId, coordinator)?.apiClient else {
                    throw URLError(.notConnectedToInternet)
                }
                try await api.setLiveStreamPaused(name: name, paused: paused)
            },
            pins: { PaneEntries.pins(for: .stream(name), on: serverId, coordinator: coordinator) },
            reopen: { opener.follow(.pane(PaneLink(server: nil, route: .stream(name)), sourceServerID: serverId)) }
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
        return LiveStreamViewController(
            // Opened on purpose, so it plays with sound.
            player: root.liveStreamPlayer(serverId: entry.serverId, name: name, surface: "viewer", startsMuted: false),
            controls: root.liveStreamControls(serverId: entry.serverId, name: name)
        )
    }
}
