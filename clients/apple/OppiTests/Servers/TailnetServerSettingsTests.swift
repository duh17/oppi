import Foundation
import Testing
import UIKit
@testable import Oppi

/// Tailscale's paired-peer row opens Server Settings for that peer's server.
@Suite("Tailscale peer opens its server's settings")
@MainActor
struct TailnetServerSettingsTests {
    private func makeServer(_ host: String, order: Int) throws -> PairedServer {
        try #require(PairedServer(
            from: ServerCredentials(host: host, port: 7749, token: "sk_test", name: host, scheme: .https, serverFingerprint: host),
            sortOrder: order
        ))
    }

    @Test("The peer's server becomes the active one before Server Settings opens, so it never shows the active server's")
    func opensThePeersServerNotTheActiveOne() async throws {
        let active = try makeServer("mac-a.tail1234.ts.net", order: 0)
        let peerServer = try makeServer("mac-b.tail1234.ts.net", order: 1)
        let serverStore = ServerStore()
        serverStore.replaceServersForPreview([active, peerServer])
        let coordinator = ConnectionCoordinator(serverStore: serverStore)
        for server in [active, peerServer] { await coordinator.ensureTestConnectionReady(for: server) }
        #expect(coordinator.restoreActiveServer(active.id))
        let root = makeTestAppRoot(coordinator: coordinator)
        let page = TailnetSettingsViewController(coordinator: coordinator)
        page.traitOverrides.appRootEnvironment = root
        let peer = TailnetPeer(
            id: "peer-b", hostName: "mac-b", dnsName: "mac-b.tail1234.ts.net", os: "macOS",
            tailscaleIPs: ["100.64.0.2"], isOnline: true
        )

        page.openServerSettings(for: peer)

        #expect(coordinator.activeServerId == peerServer.id)
        #expect(root.navigation.workspaceStackRouteElements.last == .serverDetails(ServerDetailsNavTarget(serverId: peerServer.id)))
    }

    @Test("From App Settings the Paired row opens Server Settings; in a sheet it is only a status")
    func pairedRowOpensOnlyOutsideASheet() async throws {
        let paired = try makeServer("mac-b.tail1234.ts.net", order: 0)
        let serverStore = ServerStore()
        serverStore.replaceServersForPreview([paired])
        let coordinator = ConnectionCoordinator(serverStore: serverStore)
        await coordinator.ensureTestConnectionReady(for: paired)
        let peer = TailnetPeer(
            id: "peer-b", hostName: "mac-b", dnsName: "mac-b.tail1234.ts.net", os: "macOS",
            tailscaleIPs: ["100.64.0.2"], isOnline: true
        )
        TailnetNodeController.shared.applyPreviewSnapshot(TailnetStatusSnapshot(
            backendState: .running, authURL: nil, selfDNSName: "oppi-ios.tail1234.ts.net", tailnetName: nil, peers: [peer]
        ))
        defer {
            TailnetNodeController.shared.applyPreviewSnapshot(TailnetStatusSnapshot(
                backendState: .noState, authURL: nil, selfDNSName: nil, tailnetName: nil, peers: []
            ))
        }

        let fromSettings = try show(TailnetSettingsViewController(coordinator: coordinator))
        defer { fromSettings.window.isHidden = true; fromSettings.window.rootViewController = nil }
        let inSheet = try show(TailnetSettingsViewController(coordinator: coordinator, onClose: {}))
        defer { inSheet.window.isHidden = true; inSheet.window.rootViewController = nil }

        // Both lists draw the peer's row; only the one outside a sheet makes it open something.
        for shown in [fromSettings, inSheet] {
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                shown.page.view.layoutIfNeeded()
                return hasText("mac-b", in: shown.page.view)
            })
        }
        #expect(rowButton("tailnet.paired.peer-b", in: fromSettings.page.view) != nil)
        #expect(rowButton("tailnet.paired.peer-b", in: inSheet.page.view) == nil)
    }

    private func show(_ page: TailnetSettingsViewController) throws -> (page: TailnetSettingsViewController, window: UIWindow) {
        let window = try showInWindow(page)
        return (page, window)
    }
}

/// Tailscale › Control Server: the row names the server, the entry page refuses
/// an address the node cannot use, and only a real change asks before it signs
/// the node out. Serialized: each test sets the saved control server.
@Suite("Tailscale control server setting", .serialized)
@MainActor
struct TailnetControlServerSettingsTests {
    private static let custom = URL(string: "https://hs.example.com")!

    @Test("The Control Server row says Tailscale, or the custom server's host")
    func rowNamesTheServer() async throws {
        defer { AppPreferences.Tailnet.setControlURL(nil) }
        let coordinator = ConnectionCoordinator(serverStore: ServerStore())
        for (saved, value) in [(nil, "Tailscale"), (Self.custom, "hs.example.com")] as [(URL?, String)] {
            AppPreferences.Tailnet.setControlURL(saved)
            let page = TailnetSettingsViewController(coordinator: coordinator)
            let window = try showInWindow(page)
            defer { window.isHidden = true; window.rootViewController = nil }
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                page.view.layoutIfNeeded()
                return rowButton("tailnet.controlServer", in: page.view)?.accessibilityValue == value
            })
        }
    }

    @Test("An http address shows why it is refused and saves nothing")
    func httpAddressShowsTheError() async throws {
        AppPreferences.Tailnet.setControlURL(nil)
        let (page, window) = try showEntryPage()
        defer { window.isHidden = true; window.rootViewController = nil }

        page.setDraft("http://hs.example.com")
        page.save()

        let message = TailnetControlURLError.notHTTPS.localizedDescription
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            return hasText(message, in: page.view)
        })
        #expect(window.rootViewController?.presentedViewController == nil)
        #expect(AppPreferences.Tailnet.controlURL == .success(nil))

        // Editing the address clears the error.
        page.setDraft("https://hs.example.com")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            return !hasText(message, in: page.view)
        })
    }

    @Test("Saving the server already in use asks nothing and closes the page", arguments: [
        "https://hs.example.com", "https://hs.example.com/",
    ])
    func unchangedAddressDoesNotAsk(_ typed: String) async throws {
        AppPreferences.Tailnet.setControlURL(Self.custom)
        defer { AppPreferences.Tailnet.setControlURL(nil) }
        let (page, window) = try showEntryPage()
        defer { window.isHidden = true; window.rootViewController = nil }

        page.setDraft(typed)
        page.save()

        #expect(window.rootViewController?.presentedViewController == nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            (window.rootViewController as? UINavigationController)?.viewControllers.count == 1
        })
        #expect(window.rootViewController?.presentedViewController == nil)
        #expect(AppPreferences.Tailnet.controlURL == .success(Self.custom))
    }

    @Test("A new server asks before switching, and nothing changes until the person confirms")
    func newAddressAsksFirst() throws {
        AppPreferences.Tailnet.setControlURL(nil)
        let (page, window) = try showEntryPage()
        defer {
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }

        page.setDraft("https://hs.example.com")
        page.save()

        let alert = try #require(window.rootViewController?.presentedViewController as? UIAlertController)
        #expect(alert.title == "Switch Control Server?")
        // The node is off, so nothing says a sign-in is lost.
        #expect(alert.message == "You sign in again on the new server.")
        #expect(AppPreferences.Tailnet.controlURL == .success(nil))
    }

    @Test("After Switch, the rows, Save and Back stay off until the switch is done, then the page closes")
    func switchLocksThePageThenCloses() async throws {
        AppPreferences.Tailnet.setControlURL(nil)
        defer { AppPreferences.Tailnet.setControlURL(nil) }
        let (page, window) = try showEntryPage()
        defer { window.isHidden = true; window.rootViewController = nil }
        let navigation = try #require(window.rootViewController as? UINavigationController)

        page.setDraft("https://hs.example.com")
        page.save()
        try confirmSwitch(in: window)

        #expect(page.navigationItem.rightBarButtonItem?.isEnabled == false)
        #expect(page.navigationItem.hidesBackButton)
        #expect(page.collectionView.isUserInteractionEnabled == false)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { navigation.viewControllers.count == 1 })
        #expect(AppPreferences.Tailnet.controlURL == .success(Self.custom))
    }

    @Test("A page that left while the switch ran is not closed again")
    func switchAfterThePageLeftDoesNotCloseIt() async throws {
        AppPreferences.Tailnet.setControlURL(nil)
        defer { AppPreferences.Tailnet.setControlURL(nil) }
        let (page, window) = try showEntryPage()
        defer { window.isHidden = true; window.rootViewController = nil }
        let navigation = try #require(window.rootViewController as? UINavigationController)

        page.setDraft("https://hs.example.com")
        page.save()
        try confirmSwitch(in: window)
        navigation.popViewController(animated: false)

        // Router.finish on a page with no navigation controller would trap.
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            AppPreferences.Tailnet.controlURL == .success(Self.custom)
        })
        await Task.yield()
        #expect(page.navigationController == nil)
        #expect(navigation.viewControllers.count == 1)
    }

    /// Taps Switch on the confirmation the way UIKit does: dismiss, then the handler.
    private func confirmSwitch(in window: UIWindow) throws {
        let alert = try #require(window.rootViewController?.presentedViewController as? UIAlertController)
        let confirm = try #require(alert.actions.first { $0.accessibilityIdentifier == "tailnet.controlServer.confirm" })
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let handler = unsafeBitCast(try #require(confirm.value(forKey: "handler") as AnyObject?), to: Handler.self)
        alert.dismiss(animated: false)
        handler(confirm)
    }

    /// The entry page pushed over a root, as the Tailscale page pushes it.
    private func showEntryPage() throws -> (page: TailnetControlServerViewController, window: UIWindow) {
        let page = TailnetControlServerViewController()
        let window = try showInWindow(UIViewController())
        let navigation = try #require(window.rootViewController as? UINavigationController)
        navigation.pushViewController(page, animated: false)
        page.view.layoutIfNeeded()
        return (page, window)
    }
}

/// Shows `page` at the root of a navigation stack in a key window.
@MainActor
private func showInWindow(_ page: UIViewController) throws -> UIWindow {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 900)
    window.rootViewController = UINavigationController(rootViewController: page)
    window.makeKeyAndVisible()
    page.view.layoutIfNeeded()
    return window
}

/// A row's tap overlay, which only a row that opens something shows.
@MainActor
private func rowButton(_ identifier: String, in view: UIView) -> UIButton? {
    if let button = view as? UIButton, button.accessibilityIdentifier == identifier, !button.isHidden { return button }
    for subview in view.subviews {
        if let found = rowButton(identifier, in: subview) { return found }
    }
    return nil
}

@MainActor
private func hasText(_ text: String, in view: UIView) -> Bool {
    if (view as? UILabel)?.text == text { return true }
    return view.subviews.contains { hasText(text, in: $0) }
}
