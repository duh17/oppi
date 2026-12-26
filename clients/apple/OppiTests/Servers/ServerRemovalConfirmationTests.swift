import Foundation
import Testing
import UIKit
@testable import Oppi

/// Server Settings' Remove Server asks first with a destructive action sheet that says
/// this device needs a new pairing code to reconnect; Cancel keeps the pairing, and only
/// the confirming button removes it.
@Suite("Remove Server confirmation", .serialized)
@MainActor
struct ServerRemovalConfirmationTests {
    private struct Harness {
        var store: ServerStore
        var page: ServerSettingsViewController
        var window: UIWindow
        var routes: TestURLProtocol.RouteScope
    }

    private func makeServer(_ id: String, name: String, order: Int, deviceId: String? = nil) throws -> PairedServer {
        try #require(PairedServer(
            from: ServerCredentials(
                host: "\(id).remove.test", port: 7749, token: "sk_test", name: name, scheme: .https, serverFingerprint: id,
                deviceCredential: deviceId.map {
                    DeviceCredential(deviceId: $0, accessToken: "at_test", expiresAt: 4_000_000_000_000, refreshChallenge: nil)
                }
            ),
            sortOrder: order
        ))
    }

    /// Two pairings loaded from memory (removal needs a loaded list), `server-a` visible;
    /// Server Settings for `server-b` sits on a stack, as the shell pushes it, in a window
    /// tall enough to show the Remove Server row.
    private func makeHarness(
        deviceId: String? = nil,
        answer: @escaping (URLRequest) throws -> (Data, HTTPURLResponse)? = { _ in nil }
    ) async throws -> Harness {
        let routes = TestURLProtocol.routeScope(mockPageRoutes(answer))
        let servers = [
            try makeServer("server-a", name: "Studio", order: 0),
            try makeServer("server-b", name: "Mini", order: 1, deviceId: deviceId),
        ]
        let store = ServerStore(loadServers: { .init(records: servers, unreadableIds: []) }, saveServer: { _, _ in })
        store.load()
        let coordinator = ConnectionCoordinator(serverStore: store)
        for server in servers {
            await coordinator.ensureTestConnectionReady(for: server)
                .setAPIClientForTesting(makeTestURLProtocolClient(host: "\(server.id).remove.test"))
        }
        #expect(coordinator.restoreActiveServer("server-a"))
        // The page's server settings (prompt texts, Durable Sessions) read from memory.
        let transport = FakeSettingsTransport()
        let root = makeTestAppRoot(
            coordinator: coordinator,
            serverSettings: { id in SettingsStore(serverId: id, server: ServerAdapter { _ in transport }) }
        )
        let page = ServerSettingsViewController(server: servers[1], root: root)
        let navigation = UINavigationController(rootViewController: UIViewController())
        navigation.pushViewController(page, animated: false)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 2400)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        return Harness(store: store, page: page, window: window, routes: routes)
    }

    private func hide(_ h: Harness) async {
        h.window.isHidden = true
        h.window.rootViewController = nil
        #expect(await h.routes.settle(), "a request outlived the test that answered it")
        h.routes.end()
    }

    private static func button(_ identifier: String, in view: UIView) -> UIButton? {
        if let button = view as? UIButton, button.accessibilityIdentifier == identifier { return button }
        for subview in view.subviews {
            if let found = button(identifier, in: subview) { return found }
        }
        return nil
    }

    /// Taps Remove Server as a finger would and returns the sheet it presents.
    private func askToRemove(_ h: Harness) async throws -> UIAlertController {
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            h.page.view.layoutIfNeeded()
            return Self.button("server.remove", in: h.page.view) != nil
        })
        try #require(Self.button("server.remove", in: h.page.view)).sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            (h.page.presentedViewController as? UIAlertController)?.isBeingPresented == false
        })
        return try #require(h.page.presentedViewController as? UIAlertController)
    }

    /// Taps a sheet button the way UIKit does: the sheet closes, then the handler runs.
    private func tap(_ title: String, on alert: UIAlertController) async throws {
        let action = try #require(alert.actions.first { $0.title == title })
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let block = unsafeBitCast(try #require(action.value(forKey: "handler") as AnyObject?), to: Handler.self)
        alert.dismiss(animated: false)
        // Before it is gone, UIKit takes no change of the stack below.
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { alert.presentingViewController == nil })
        block(action)
    }

    @Test("Remove Server asks with a destructive sheet that says reconnecting needs a new pairing code")
    func asksAndExplainsTheNewPairingCode() async throws {
        let h = try await makeHarness()
        let sheet = try await askToRemove(h)

        #expect(sheet.preferredStyle == .actionSheet)
        #expect(sheet.title == "Remove Mini (server-b.remove.test)?")
        #expect(sheet.message == "This removes the server and its cached sessions and files from this device. It does not delete anything on the server. To reconnect, this device will need a new pairing code or link.")
        #expect(sheet.actions.map(\.title) == ["Remove Server", "Cancel"])
        #expect(sheet.actions.map(\.style) == [.destructive, .cancel])
        #expect(h.store.server(for: "server-b") != nil, "asking removed the pairing")
        try await tap("Cancel", on: sheet)
        await hide(h)
    }

    @Test("The last server's sheet also says reconnecting needs a new pairing code")
    func lastServerExplainsTheNewPairingCode() {
        let confirmation = ServerSettingsViewController.removal(serverName: "Mini", isLastServer: true)

        #expect(confirmation.title == "Remove only paired server?")
        #expect(confirmation.message == "This is the only paired server on this device. Removing it deletes its cached sessions and files from this device and returns you to onboarding. To reconnect, this device will need a new pairing code or link.")
        #expect(confirmation.actionTitle == "Remove Last Server")
        #expect(confirmation.style == .actionSheet)
    }

    @Test("Cancel keeps the server paired and the page open")
    func cancelKeepsTheServer() async throws {
        let h = try await makeHarness()
        let sheet = try await askToRemove(h)

        try await tap("Cancel", on: sheet)

        #expect(h.store.servers.map(\.id) == ["server-a", "server-b"])
        #expect(h.page.navigationController?.topViewController === h.page)
        await hide(h)
    }

    @Test("A server that refuses the sign-out is removed, and the page says where to end the sign-in before it closes")
    func saysThatTheSignInMayRemain() async throws {
        let h = try await makeHarness(deviceId: "dev-b") { request in
            guard request.httpMethod == "DELETE" else { return nil }
            return try mockJSONResponse(status: 500, json: #"{"error":"no"}"#, for: request)
        }
        let navigation = try #require(h.page.navigationController)
        try await tap("Remove Server", on: try await askToRemove(h))

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            (h.page.presentedViewController as? UIAlertController)?.title == "Server Removed"
        })
        #expect(h.store.servers.map(\.id) == ["server-a"])
        let alert = try #require(h.page.presentedViewController as? UIAlertController)
        #expect(alert.message == "This device may still be signed in to Mini (server-b.remove.test): end that in Paired Devices on another device, or with “oppi devices” on the server.")
        try await tap("OK", on: alert)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { !navigation.viewControllers.contains(h.page) })
        await hide(h)
    }

    @Test("Where a sign-in is ended goes by what the server says it is")
    func whereToEndTheSignIn() {
        func words(_ software: String?) -> String {
            ServerSettingsViewController.signInMayRemain(serverName: "Mini", hasPlaces: true, software: software)
        }
        #expect(words("Greenhouse Host") == "This device may still be signed in to Mini: end that in Greenhouse Host on your computer.")
        #expect(words(nil) == "This device may still be signed in to Mini: end that on the computer it runs on.")
    }

    @Test("Confirming removes only that server and closes its page")
    func confirmRemovesTheServer() async throws {
        let h = try await makeHarness()
        let navigation = try #require(h.page.navigationController)
        let sheet = try await askToRemove(h)

        try await tap("Remove Server", on: sheet)

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { h.store.server(for: "server-b") == nil })
        #expect(h.store.servers.map(\.id) == ["server-a"])
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { !navigation.viewControllers.contains(h.page) })
        await hide(h)
    }
}
