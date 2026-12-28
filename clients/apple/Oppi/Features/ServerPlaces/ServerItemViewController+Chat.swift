import UIKit

// A thing and the chats beside it: Send to Chat in the app's menu, and on a phone the line back to the chat its page
// was opened from.

/// The chat a screen was opened from: the nearest one below it in its stack.
@MainActor
struct ChatBelow {
    let screen: UIViewController
    let chat: WorkspaceSessionNavTarget

    /// The chat itself, once it has been on screen.
    var live: ChatViewController? { (screen as? ChatRouteViewController)?.chat ?? screen as? ChatViewController }

    init?(_ screen: UIViewController) {
        guard let stack = screen.navigationController?.viewControllers, let index = stack.firstIndex(of: screen) else { return nil }
        for below in stack[..<index].reversed() {
            if let route = below as? ChatRouteViewController {
                (self.screen, chat) = (below, route.target)
                return
            }
            if let one = below as? ChatViewController, let server = one.resolvedServerId {
                (self.screen, chat) = (below, WorkspaceSessionNavTarget(serverId: server, sessionId: one.sessionId, routeScope: one.focusedRouteScope))
                return
            }
        }
        return nil
    }

    /// The chat below `opener`, or below a page that what `opener` lies in was presented from.
    init?(openerOf opener: UIViewController) {
        let screens = [opener] + Router.pages(around: opener).compactMap { $0.screen as UIViewController? }
        guard let found = screens.lazy.compactMap({ Self($0) }).first else { return nil }
        self = found
    }

    /// The chat's lock, also while a lock has taken the chat itself away.
    var lock: ScopedLockTarget {
        PaneLinkSource(serverId: chat.serverId, workspaceId: chat.workspaceId, sessionId: chat.sessionId).lockTarget()
    }
}

extension ServerItemViewController {
    // MARK: Send to Chat

    /// Asks once whether the server can send this thing to a chat at all; its menu has the command only then. One that
    /// didn't answer is asked again as the screen is drawn anew.
    func askWhetherItSends(_ connection: ServerConnection) {
        guard connection.takesThingsInChats, let api = connection.apiClient else { return sends = nil }
        let id = itemId
        guard sends?.id != id else { return }
        sends = (id, nil)
        Task { [weak self] in
            var can: Bool?
            do {
                _ = try await api.thingChip(id, for: nil)
                can = true
            } catch let APIError.server(status, _) where status == 400 || status == 404 {
                can = false
            } catch let APIError.codedServer(status, _, _) where status == 400 || status == 404 {
                can = false
            } catch {}
            guard let self, sends?.id == id else { return }
            sends = can.map { (id, $0) }
            if can == true { offerSending() }
        }
    }

    /// Puts Send to Chat into the menu of what draws the thing now.
    func offerSending() {
        let action = sends?.isIt == true ? sendAction : nil
        switch content {
        case let web as WebPageViewController: web.sendToChat = action
        case let viewer as FileViewerViewController where viewer.hostMenu.isEmpty != (action == nil):
            viewer.hostMenu = action.map { [$0] } ?? []
        case let page as PluginScreenViewController where (page.pinMenu == nil) != (action == nil):
            page.pinMenu = action.map { action in { [action] } }
        case nil where (navigationItem.rightBarButtonItem == nil) != (action == nil):
            // Drawn on the computer only, it can still go to a chat.
            let item = action.map { UIBarButtonItem(title: String(localized: "More"), image: .icon(.actionMore), menu: UIMenu(children: [$0])) }
            item?.accessibilityIdentifier = "serverItem.menu"
            navigationItem.rightBarButtonItem = item
        default: break
        }
    }

    func makeSendAction() -> UIAction {
        let action = UIAction(title: String(localized: "Send to Chat"), image: .icon(.actionSendToChat)) { [weak self] _ in
            self?.sendToChat()
        }
        action.accessibilityIdentifier = "serverItem.sendToChat"
        return action
    }

    /// To the chat the thing lives in, else to the one he came from, else he picks. The thing goes into that chat's
    /// message field and nothing is sent.
    private func sendToChat() {
        guard sending == nil else { return }
        let id = itemId, server = place.serverId
        sending = Task { [weak self, coordinator = root.coordinator] in
            defer { self?.sending = nil }
            let lookup = await coordinator.lookupThing(id, on: server)
            guard let self, itemId == id, viewIfLoaded?.window != nil else { return }
            switch lookup {
            case .found(let thing):
                if let session = thing.home.session {
                    await send(id, to: WorkspaceSessionNavTarget(serverId: server, sessionId: session, workspaceId: thing.home.workspace))
                } else if let chat = chatBeside {
                    await send(id, to: chat)
                } else {
                    pickChat(for: id)
                }
            case .notFound: sayNotSent(ServerPlaceWords.thingNotThere)
            case .older: sayNotSent(ServerPlaceWords.olderServer)
            case .unreachable: sayNotSent(ThingWords.unreached)
            }
        }
    }

    /// The chat of this server the page was opened from, else the one beside it.
    private var chatBeside: WorkspaceSessionNavTarget? {
        if let below = ChatBelow(self)?.chat, below.serverId == place.serverId { return below }
        return root.navigation.panes.chat(ofServer: place.serverId)
    }

    /// Where a comment on the page's text goes: among the waiting ones of the chat beside it. With none open there,
    /// or a locked one, none is offered.
    var commentTarget: ReviewCommentWKWebView.CommentTarget? {
        guard let chat = chatBeside, let router = ReviewCommentSelectionActiveRouter.router(for: chat.sessionId),
              !ScopedLockService.shared.isLocked(
                  PaneLinkSource(serverId: chat.serverId, workspaceId: chat.workspaceId, sessionId: chat.sessionId).lockTarget()
              )
        else { return nil }
        return (router, ReviewCommentSourceContext(sessionId: chat.sessionId, surface: .fullScreenMarkdown, sourceLabel: title))
    }

    /// The same for the app's own reader. It would name the thing by a file's name, which the agent would look for: the
    /// thing goes by its own, with a path only where the server gave one. And it keeps the chat it was made with, so
    /// that is only the one it lies in or was opened from.
    func readerCommentScope(path: String?) -> ReviewCommentSelectionScope? {
        guard chatTab != nil || ChatBelow(self) != nil, let router = commentTarget?.router else { return nil }
        return .activeSession(router.changing { [weak self] request in
            var request = request
            let source = request.source
            request.source = ReviewCommentSourceContext(
                sessionId: source.sessionId, surface: source.surface, sourceLabel: self?.title,
                filePath: path, lineRange: path == nil ? nil : source.lineRange
            )
            return request
        })
    }

    private func pickChat(for id: String) {
        guard let connection = PaneEntries.connection(place.serverId, root.coordinator) else { return sayNotSent(ThingWords.unreached) }
        let server = place.serverId
        let picker = ThingChatPicker(connection: connection) { [weak self] chat in
            Task { await self?.send(id, to: WorkspaceSessionNavTarget(serverId: server, sessionId: chat.id, workspaceId: chat.workspaceId)) }
        }
        Router.present(picker, presentation: .sheet.inNavigation(), from: self)
    }

    private func send(_ id: String, to chat: WorkspaceSessionNavTarget) async {
        guard let api = PaneEntries.connection(chat.serverId, root.coordinator)?.apiClient else { return sayNotSent(ThingWords.unreached) }
        do {
            let chip = try await api.thingChip(id, for: chat.sessionId)
            guard viewIfLoaded?.window != nil else { return }
            root.navigation.panes.hand(chip, to: chat.sessionId)
            show(chat)
        } catch {
            sayNotSent(ThingWords.why(error))
        }
    }

    /// Brings `chat` to the front: the one under this page, one beside it as it is, else it opens.
    private func show(_ chat: WorkspaceSessionNavTarget) {
        if let below = ChatBelow(self), below.chat.serverId == chat.serverId, below.chat.sessionId == chat.sessionId {
            navigationController?.popToViewController(below.screen, animated: true)
        } else if root.navigation.panes.chat(ofServer: chat.serverId)?.sessionId != chat.sessionId {
            root.opener.follow(.session(SessionOpen(
                serverId: chat.serverId, sessionId: chat.sessionId, workspaceId: chat.workspaceId, origin: .link
            )))
        }
    }

    private func sayNotSent(_ words: String) {
        errorAlerts.show(title: String(localized: "Can\u{2019}t Send to Chat"), message: words)
    }

    // MARK: The chat behind the page

    /// The line back, where the page covers its chat: not on a window wide enough to show both, nor behind the chat's lock.
    func showChatLine() {
        guard content is WebPageViewController, !AdaptiveWidth.windowIsWide(view), let below = ChatBelow(self),
              let store = PaneEntries.connection(below.chat.serverId, root.coordinator)?.sessionStore,
              let session = store.session(id: below.chat.sessionId),
              !ScopedLockService.shared.isLocked(ScopedLockService.shared.sessionTarget(
                  serverId: below.chat.serverId, sessionId: session.id, workspaceId: session.workspaceId
              ))
        else {
            chatLine?.removeFromSuperview()
            if chatLine != nil { view.setNeedsLayout() }
            chatLine = nil
            return
        }
        let line = chatLine ?? makeChatLine()
        let status = SessionStatusKind.resolve(session: session, seenAt: store.seenAt(for: session.id))
        // The chat hears of a run before its row in the list does, and that row may still say what he has seen since.
        let works = below.live?.sessionManager.isBusy ?? (status == .working)
        if works { chatHasWorked = true }
        line.show(
            .init(
                name: session.displayTitle,
                says: .init(status, works: works, hasWorked: chatHasWorked, isListed: below.live == nil)
            ), theme: root.themeStore.activeThemeID
        )
    }

    private func makeChatLine() -> ThingChatLine {
        let line = ThingChatLine()
        line.addAction(UIAction { [weak self] _ in
            guard let self, let below = ChatBelow(self) else { return }
            navigationController?.popToViewController(below.screen, animated: true)
        }, for: .touchUpInside)
        view.addSubview(line)
        chatLine = line
        view.setNeedsLayout()
        return line
    }

    /// The page starts under the line.
    func layChatLine() {
        let covered = chatLine?.height(for: view.bounds.width) ?? 0
        chatLine?.frame = CGRect(x: 0, y: view.safeAreaInsets.top, width: view.bounds.width, height: covered)
        if let content, content.additionalSafeAreaInsets.top != covered { content.additionalSafeAreaInsets.top = covered }
    }
}
