#if DEBUG
import Foundation

/// The pane-restore server's Pinned (`PANE_RESTORE_PINS=1`): the view its `/server/info` lists as
/// the screen of the app's Pinned place, and that view's page, served in process on the screens
/// stream: one tile for each pin the fixture server keeps (`ChatRoutesPins`), read as each watch
/// starts, so a pin a test saves through the app shows the next time Pinned opens.
@MainActor
enum PaneRestorePinned {
    nonisolated static let entry = PluginScreenSidebarEntry(
        id: "acme.pinned", title: "Pinned", icon: "pin", order: 0, scopes: ["server"], at: "place", place: "pinned"
    )

    /// Serves the page to `connection`'s screens.
    static func serve(on connection: ServerConnection) {
        PreviewScreens.serve(on: connection) { _, _ in page() }
    }

    /// The page: the fixture's pins, as tiles opening their places.
    private static func page() -> [String: Any] {
        let pins = (try? JSONDecoder().decode(PinsList.self, from: ChatRoutesPins.list() ?? Data()))?.pins ?? []
        let rows: [[String: Any]] = pins.compactMap { pin in
            guard let link = PaneLinkCodec.encode(PaneLink(server: nil, route: pin.target)) else { return nil }
            return ["kind": "item", "id": pin.id, "title": pin.displayName(), "link": link.absoluteString]
        }
        return ["title": "Pinned", "sections": [["id": "default", "layout": "tiles", "rows": rows]]]
    }
}
#endif
