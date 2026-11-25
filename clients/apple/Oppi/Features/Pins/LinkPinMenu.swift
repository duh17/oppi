import UIKit

// Pin from a link: the Pin or Unpin a link's long-press menu adds above the
// system's items, for the place the link names. A pane's grip menu pins what
// the pane shows, but a pane needs a wide window: on the phone a web page
// opens in Safari's sheet, which Oppi cannot put a menu of its own in, so the
// link's own menu is where both devices pin it.
//
// The item is read when the menu opens: a `[[path]]` resolves against its
// checkout first (a file, else a folder), so only the server says what a link
// names. Pin or Unpin follows `PinStore.pin(for:)` on the route as a pin
// stores it (`PaneRoute.pinTarget`), so a link's pin and a row's are one pin.

@MainActor
enum LinkPinMenu {
    /// The item for `request`'s menu, resolved when the menu opens: one Pin or
    /// Unpin, or nothing where a pin cannot name the place (a server that keeps
    /// no pins, a file it cannot read, a `file://` link to another machine).
    static func element(for request: AppOpenRequest, in view: UIView) -> UIMenuElement {
        UIDeferredMenuElement.uncached { [weak view] completion in
            // The menu asks on the main thread; reading the place may wait on
            // the server, so the item arrives after the menu has opened.
            let finish = DeferredCompletion(completion)
            Task { @MainActor in
                finish.call(await item(for: request, in: view).map { [$0] } ?? [])
            }
        }
    }

    /// Pin or Unpin for the place `request` names, on the server that keeps
    /// its pins; nil where there is nothing a pin can save.
    static func item(for request: AppOpenRequest, in view: UIView?) async -> UIMenuElement? {
        guard let view, let root = AppRootEnvironment.near(view),
              let place = await place(for: request, opener: root.opener),
              let (pins, api) = PaneEntries.pins(place.serverId, coordinator: root.coordinator) else { return nil }
        return PinMenu.toggle(
            route: place.route,
            identifiers: ("link.menu.pin", "link.menu.unpin"),
            pins: pins, api: api, view: view
        ).action
    }

    /// The place a pin saves for `request`, as a pin stores it, on the server
    /// whose list keeps it. A page is named on the window's server, and needs
    /// no read: a server that shows no pages in panes still keeps its pin.
    static func place(for request: AppOpenRequest, opener: AppOpener) async -> (route: PaneRoute, serverId: String)? {
        guard let named = await namedRoute(for: request, opener: opener),
              let route = named.route.pinTarget else { return nil }
        return (route, named.serverId)
    }

    /// The route a link names and the server it names it on; nil where the
    /// link names no place a pin could reach.
    private static func namedRoute(
        for request: AppOpenRequest,
        opener: AppOpener
    ) async -> (route: PaneRoute, serverId: String)? {
        switch request {
        case .webLink(let url):
            return opener.windowServerId.map { (.browser(url), $0) }
        case .pane(let link, let sourceServerID):
            return (link.server ?? sourceServerID ?? opener.windowServerId).map { (link.route, $0) }
        default:
            guard AppOpener.opensInPane(request) else { return nil }
            return await opener.paneContent(for: request)?.pinPlace
        }
    }
}

/// UIKit's menu completion, carried by the main-actor read that fills the item
/// in; the menu holds the menu that asked for it, so it is alive until it does.
private struct DeferredCompletion: @unchecked Sendable {
    private let complete: ([UIMenuElement]) -> Void

    init(_ complete: @escaping ([UIMenuElement]) -> Void) {
        self.complete = complete
    }

    func call(_ elements: [UIMenuElement]) {
        complete(elements)
    }
}
