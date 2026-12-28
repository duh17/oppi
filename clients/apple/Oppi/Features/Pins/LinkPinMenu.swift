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
    /// Whether `request`'s menu offers a Pin at all: every place the pane
    /// items open, a page an `oppi://browser` link names (which no pane item
    /// opens), and a session's or a thing's own link. The read that fills the item in can
    /// still answer with nothing, so this only spares the other kinds a menu
    /// they would never fill.
    static func offers(_ request: AppOpenRequest) -> Bool {
        switch request {
        case .session(let open): return PaneRoute.session(open.sessionId).isPinnable
        case .thread(let open): return PaneRoute.thread(open.sessionId).isPinnable
        case .thing(let open): return PaneRoute.thing(open.thingId).isPinnable
        case .pane(let link, _): return link.route.isPinnable
        case .resourceReference(let reference):
            // A host path written `/…` names no place a pin saves.
            if reference.kind == .hostFile, reference.fileCandidatePath?.hasPrefix("/") == true { return false }
            return AppOpener.opensInPane(request)
        default: return AppOpener.opensInPane(request)
        }
    }

    /// The item for `request`'s menu, resolved when the menu opens: one Pin or
    /// Unpin, or nothing where a pin cannot name the place (a server that does
    /// not pin its kind, a file it cannot read, a `file://` link to another machine).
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
    static func toggle(for request: AppOpenRequest, in view: UIView?) async -> PinMenu.Toggle? {
        guard let view, let root = AppRootEnvironment.near(view),
              let place = await place(for: request, opener: root.opener),
              let (pins, api) = PaneEntries.pins(for: place.route, on: place.serverId, coordinator: root.coordinator) else { return nil }
        return PinMenu.toggle(
            route: place.route,
            identifiers: ("link.menu.pin", "link.menu.unpin"),
            pins: pins, api: api, view: view
        )
    }

    /// `request`'s Pin or Unpin as the menu item it is.
    static func item(for request: AppOpenRequest, in view: UIView?) async -> UIMenuElement? {
        await toggle(for: request, in: view)?.action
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
        case .webLink(let url, let sourceServerID, _):
            // A server's own address is what that server says it is, as a tap opens it.
            if let owner = opener.serverOwning(url, source: sourceServerID),
               let link = await opener.resolvedLink(of: url, on: owner) {
                return (link.route, owner)
            }
            return opener.windowServerId.map { (.browser(url), $0) }
        case .session(let open):
            return (open.serverId ?? opener.windowServerId).map { (.session(open.sessionId), $0) }
        case .thread(let open):
            return (open.serverId ?? opener.windowServerId).map { (.thread(open.sessionId), $0) }
        case .thing(let open):
            // The server the tap would open it on.
            guard case .success(let found) = await opener.findThing(open) else { return nil }
            return (.thing(open.thingId), found.serverId)
        case .pane(let link, let sourceServerID):
            return (link.server ?? sourceServerID ?? opener.windowServerId).map { (link.route, $0) }
        case .resourceReference(let reference):
            guard AppOpener.opensInPane(request),
                  let content = await opener.paneContent(for: request) else { return nil }
            // A home link's `~/…` is the form a pin stores; the lookup answers
            // with an absolute real path, which a pin cannot name.
            if case .linkedFile(let file) = content.route, case .hostFile(let path, _) = file.kind,
               let home = reference.pinnedHomePath(found: path) {
                return (.file(.host, path: home, line: nil), file.serverId)
            }
            return content.pinPlace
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
