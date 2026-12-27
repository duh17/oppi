import UIKit

// A durable chat's views (`ChatViews`): a pill each by the composer, from the chat's index
// (`ChatViewIndex`), in the strip beside the extension surfaces' pills. A pill's drawer hosts the
// view's real page (`PluginScreenViewController` in `session:<id>`); a view listed `opens: pane`
// opens beside the chat instead, where the chat has a pane. Every path reads the index and
// `/server/info` `chat`, never a view's id. A view its server lists `inMenu` is every chat's and stands in the
// … menu, where nothing of it is asked for before it opens; it has a pill too only where the index lists it.
extension ChatViewController {
    /// Watches this chat's index while it shows a durable session on a server that lists chat views
    /// (`/server/info` `chat`); a Classic chat has no views.
    func followChatViews() {
        let shows = hasAppeared && session?.engine == .durable && connection.serverCapabilities?.pluginChat != nil
        chatViews.follow(connection, sessionId: sessionId, shows: shows)
    }

    /// The server's listing of a chat view (`/server/info` `chat`): what it opens in, its size.
    func chatViewListing(_ id: String) -> PluginScreenSidebarEntry? {
        connection.serverCapabilities?.pluginChat?.first { $0.id == id }
    }

    /// The views that stand in this chat's … menu, in the server's order.
    var menuChatViews: [PluginScreenSidebarEntry] {
        guard session?.engine == .durable else { return [] }
        return connection.serverCapabilities?.pluginChat?.filter { $0.inMenu == true } ?? []
    }

    /// Opens `view` from the … menu: beside this chat when it says so and there is room, else over it.
    func openMenuChatView(_ view: PluginScreenSidebarEntry) {
        if view.opens == "pane" || !opensPanelsBeside {
            openExtensionPanel(view.id)
        } else {
            Router.push(makePanelScreen(view.id, page: nil, closes: false), from: self)
        }
    }

    /// Whether `id` names one of this chat's views rather than an extension surface: the chat's
    /// index lists it, or its server lists it among chat views (a link or a pin opened before the
    /// index came).
    func isChatView(_ id: String) -> Bool {
        chatViews.pills.contains { $0.id == id } || chatViewListing(id) != nil
    }

    /// The views whose pill opens the pane beside this chat: those listed `opens: pane`, while
    /// the chat has a pane. Elsewhere their pill opens the drawer.
    func chatViewsOpeningPane(_ pills: [ChatViewPill]) -> Set<String> {
        guard opensPanelsBeside else { return [] }
        return Set(pills.map(\.id).filter { chatViewListing($0)?.opens == "pane" })
    }

    /// A chat view's page beside this chat (`closes`: the pane's root, shut by its Close), or
    /// pushed full screen, which Back leaves. Nil while the chat is out of its window. A view its
    /// server lists `pinnable` offers Pin or Unpin in the page's … menu, where the server keeps
    /// pins; a pin made before still opens the view.
    func makeChatViewScreen(_ id: String, page: String?, closes: Bool) -> PluginScreenViewController? {
        guard let root else { return nil }
        let title = chatViews.pills.first { $0.id == id }?.title ?? chatViewListing(id)?.title ?? ""
        let sessionId = sessionId
        let pinMenu: (() -> [UIMenuElement])? = chatViewListing(id)?.pinnable == true ? { [weak self, weak connection] in
            let route = PaneRoute.panel(session: sessionId, id: id, page: page)
            guard let self, let connection, connection.takesPin(route), let api = connection.apiClient else { return [] }
            return [PinMenu.toggle(
                route: route,
                identifiers: ("chatView.menu.pin", "chatView.menu.unpin"),
                pins: connection.pins, api: api, view: view
            ).action]
        } : nil
        let screen = PluginScreenViewController(
            entry: id, scope: ChatViews.scope(sessionId: sessionId), page: page ?? ChatViews.indexPage,
            title: title, root: root, connection: connection,
            onClose: closes ? { [weak self] in self?.closePanel(.panel(id, page: page)) } : nil, showsClose: closes, pinMenu: pinMenu
        )
        holdWhole(screen)
        return screen
    }

    /// Has the chat's lock hold all of `page`, and each page opened from it, unless its server lists the view as one
    /// whose titles stay. One the server doesn't list yet, whose pill came first, is held.
    private func holdWhole(_ page: PluginScreenViewController) {
        if let listing = chatViewListing(page.entry), listing.lockedWhole != true { return }
        page.locks.about = page.scopedChatLockTarget
    }

    /// What a chat view's drawer hosts: the view's page as this chat's child, at most as tall as
    /// its size allows, and the way to the page's own screen.
    func chatViewDrawerHost() -> ChatViewDrawerHost {
        ChatViewDrawerHost(
            parent: self,
            makePage: { [weak self] pill, collapse in
                guard let self, let root else { return nil }
                let page = PluginScreenViewController(
                    entry: pill.id, scope: ChatViews.scope(sessionId: sessionId), page: pill.page ?? ChatViews.indexPage,
                    title: pill.title, root: root, connection: connection, onClose: collapse
                )
                // The drawer's glass shows behind the page's cards; the drawer puts its open
                // button on the page's first header line (`ChatViewDrawerBody`).
                page.paintsBackground = false
                holdWhole(page)
                return page
            },
            maxHeight: { [weak self] pill in
                ChatViewDrawerMetrics.maxHeight(ChatViewSize(self?.chatViewListing(pill.id)?.size))
            },
            open: { [weak self] pill in
                guard let self else { return }
                // The page shows once: the drawer closes as it opens.
                model.extensionDrawerCollapseRequestID &+= 1
                openExtensionPanel(pill.id, page: pill.page)
            },
            opensBeside: { [weak self] in self?.opensPanelsBeside ?? false }
        )
    }
}
