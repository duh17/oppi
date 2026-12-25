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

    func openFile(_ path: String, about: ScopedLockTarget?) {
        guard let connection else { return }
        let root = root
        Task { [weak self] in
            guard let screen = await HostFileScreen.make(path: path, connection: connection, root: root, lock: about), let self else { return }
            Router.push(screen, from: self)
        }
    }

    func openURL(_ text: String) {
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme) else { return }
        root.opener.follow(.webLink(url, sourceServerID: connection?.currentServerId))
    }

    /// An `oppi://` link, through the app's link router, as a link in a chat on this server opens.
    func openLink(_ text: String) {
        guard let url = URL(string: text), url.scheme?.lowercased() == "oppi" else { return }
        root.opener.follow(AppOpenRequest(url: url, origin: .link, sourceServerID: connection?.currentServerId))
    }
}
