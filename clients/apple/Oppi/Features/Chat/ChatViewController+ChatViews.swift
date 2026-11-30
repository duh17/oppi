import UIKit

// A durable chat's views (`ChatViews`): a pill each by the composer, from the chat's index
// (`ChatViewIndex`), in the strip beside the extension surfaces' pills. A pill's drawer hosts the
// view's real page (`PluginScreenViewController` in `session:<id>`); a view listed `opens: pane`
// opens beside the chat instead, where the chat has a pane. Every path reads the index and
// `/server/info` `chat`, never a view's id.
extension ChatViewController {
    /// Watches this chat's index while it shows a durable session on a server that draws this
    /// app's plugin pages; a Classic chat has no views.
    func followChatViews() {
        let shows = hasAppeared && session?.engine == .durable && connection.serverCapabilities?.pluginSidebar != nil
        chatViews.follow(connection, sessionId: sessionId, shows: shows)
    }

    /// The server's listing of a chat view (`/server/info` `chat`): what it opens in, its size.
    func chatViewListing(_ id: String) -> PluginScreenSidebarEntry? {
        connection.serverCapabilities?.pluginChat?.first { $0.id == id }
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
    /// pushed full screen, which Back leaves. Nil while the chat is out of its window.
    func makeChatViewScreen(_ id: String, page: String?, closes: Bool) -> PluginScreenViewController? {
        guard let root else { return nil }
        let title = chatViews.pills.first { $0.id == id }?.title ?? chatViewListing(id)?.title ?? ""
        return PluginScreenViewController(
            entry: id, scope: ChatViews.scope(sessionId: sessionId), page: page ?? ChatViews.indexPage,
            title: title, root: root, connection: connection,
            onClose: closes ? { [weak self] in self?.showPanel(nil) } : nil, showsClose: closes
        )
    }

    /// What a chat view's drawer hosts: the view's page as this chat's child, at most as tall as
    /// its size allows, and the drawer's menu.
    func chatViewDrawerHost() -> ChatViewDrawerHost {
        ChatViewDrawerHost(
            parent: self,
            makePage: { [weak self] pill, collapse in
                guard let self, let root else { return nil }
                let page = PluginScreenViewController(
                    entry: pill.id, scope: ChatViews.scope(sessionId: sessionId), page: pill.page ?? ChatViews.indexPage,
                    title: pill.title, root: root, connection: connection, onClose: collapse
                )
                // The drawer's glass shows behind the page's cards; the drawer puts its menu and
                // collapse on the page's first header line (`ChatViewDrawerBody`).
                page.paintsBackground = false
                return page
            },
            maxHeight: { [weak self] pill in
                ChatViewDrawerMetrics.maxHeight(ChatViewSize(self?.chatViewListing(pill.id)?.size))
            },
            menu: { [weak self] pill in
                UIMenu(children: [UIDeferredMenuElement.uncached { completion in
                    MainActor.assumeIsolated { completion(self?.chatViewMenuItems(pill) ?? []) }
                }])
            }
        )
    }

    /// The drawer's menu, read when it opens: Open in Side Pane where the chat has one (Open Full
    /// Screen where it has not), then Pin or Unpin the view's link where the server keeps pins and
    /// lists the view `pinnable`. A pin made before still opens the view from Pinned.
    func chatViewMenuItems(_ pill: ChatViewPill) -> [UIMenuElement] {
        let beside = opensPanelsBeside
        let open = UIAction(
            title: beside ? String(localized: "Open in Side Pane") : String(localized: "Open Full Screen"),
            image: UIImage(systemName: beside ? "rectangle.righthalf.inset.filled" : "arrow.up.left.and.arrow.down.right")
        ) { [weak self] _ in
            guard let self else { return }
            // The page shows once: the drawer closes as it opens.
            model.extensionDrawerCollapseRequestID &+= 1
            openExtensionPanel(pill.id, page: pill.page)
        }
        open.accessibilityIdentifier = beside ? "chatView.menu.openInPane" : "chatView.menu.fullScreen"
        var items: [UIMenuElement] = [open]
        if connection.pinsAvailable, chatViewListing(pill.id)?.pinnable == true, let api = connection.apiClient {
            items.append(PinMenu.toggle(
                route: pill.route(sessionId: sessionId),
                identifiers: ("chatView.menu.pin", "chatView.menu.unpin"),
                pins: connection.pins, api: api, view: view
            ).action)
        }
        return items
    }
}
