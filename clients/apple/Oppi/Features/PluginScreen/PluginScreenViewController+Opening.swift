import UIKit

// Where a plugin page's taps lead: another page of its entry, a host file, a web page, an `oppi://` link.
// What opens from something with a lock (`about`) stays behind that lock.
extension PluginScreenViewController {
    /// A page pushed from one of the server menu's destinations is still that
    /// destination: it keeps the menu's pill, so its server stays named.
    func open(page: String, about: ScopedLockTarget?) {
        let screen = PluginScreenViewController(
            entry: entry, scope: scope, page: page, title: "", root: root, serverMenu: serverMenu, connection: pinned
        )
        screen.scopedLocks = scopedLocks
        (screen.locks.about, screen.locks.place) = (about, locks.place)
        Router.push(screen, from: self)
    }

    func present(page: String, about: ScopedLockTarget?) {
        let screen = PluginScreenViewController(entry: entry, scope: scope, page: page, title: "", root: root, connection: pinned)
        screen.scopedLocks = scopedLocks
        (screen.locks.about, screen.locks.place) = (about, locks.place)
        Router.present(screen, presentation: .sheet.inNavigation(), from: self)
    }

    /// The request a card's text names. What the card itself offers (Decline) stands on its page too, and is done here,
    /// where Undo has its place.
    func open(approval request: String, from row: String, in section: String) {
        whenUnlocked(row, in: section) { [weak self] in
            guard let self, let connection else { return }
            let head = content?.sections.first { $0.id == section }?.head
            let about = lockTarget(ofRow: row, in: section)
            let others = (head?.itemActions ?? []).filter { $0.disabled != true }.map { action in
                PageButton(
                    title: action.title, meaning: PageButtonMeaning(word: action.meaning, isDestructive: action.role == "destructive"),
                    identifier: "requestApproval.\(action.id)"
                ) { [weak self] in
                    guard let self, let head else { return }
                    if locate(head.id) != nil { return run(action, on: head.id, in: section) }
                    // Its card went while the request was read.
                    PluginScreenRefusals.tell(.init(
                        answer: action.title, headline: head.title,
                        reason: String(localized: "It changed or was answered meanwhile. Look at it again."), lock: about, locks: scopedLocks
                    ), in: view.window)
                }
            }
            Router.push(RequestApprovalViewController(
                request: request, connection: connection, about: about, locks: scopedLocks, others: others
            ), from: self)
        }
    }

    func openFile(_ path: String, about: ScopedLockTarget?) {
        guard let connection else { return }
        let root = root
        Task { [weak self] in
            guard let screen = await HostFileScreen.make(path: path, connection: connection, root: root, lock: about), let self else { return }
            Router.push(screen, from: self)
        }
    }

    /// `isSignIn`: a button's address, which is how a page has the person sign in;
    /// an item's is a page to read.
    func openURL(_ text: String, isSignIn: Bool) {
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme) else { return }
        root.opener.follow(.webLink(url, sourceServerID: connection?.currentServerId, isSignIn: isSignIn))
    }

    /// An `oppi://` link, through the app's link router, as a link in a chat on this server opens.
    /// A link to a message of the chat this page lies over goes back to that chat, which then shows it.
    func openLink(_ text: String) {
        guard let url = URL(string: text), url.scheme?.lowercased() == "oppi" else { return }
        if case .success(let link)? = PaneLinkCodec.decode(url), let entry = link.at, case .session(let session) = link.route,
           scope == ChatViews.scope(sessionId: session), let below = ChatBelow(self), below.chat.sessionId == session {
            root.navigation.panes.openChat(session, at: entry)
            navigationController?.popToViewController(below.screen, animated: true)
            return
        }
        root.opener.follow(AppOpenRequest(url: url, origin: .link, sourceServerID: connection?.currentServerId))
    }
}
