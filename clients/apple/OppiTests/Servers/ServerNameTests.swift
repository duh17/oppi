import Foundation
import Testing
import UIKit
@testable import Oppi

/// The name a person gives a server: this device's own, over the name the server gives itself.
@Suite("Server name", .serialized)
@MainActor
struct ServerNameTests {
    private func makeServer(_ id: String = "sha256:named", name: String = "Pi Roam", host: String = "orchard.example.test") throws -> PairedServer {
        try #require(PairedServer(from: makeTestCredentials(host: host, name: name, fingerprint: id)))
    }

    // MARK: - The record

    @Test("A name is one trimmed line of at most 40 characters; nothing typed, or the server's own, is none", arguments: [
        ("  Attic  ", "Attic"),
        ("Attic\nand\t cellar", "Attic and cellar"),
        (String(repeating: "a", count: 41), String(repeating: "a", count: 40)),
        // A cut that ends in a space is trimmed again.
        (String(repeating: "a", count: 39) + " b", String(repeating: "a", count: 39)),
        ("", nil), (" \n ", nil), ("Pi Roam", nil),
        // Nothing invisible: controls, direction marks and overrides, the byte order mark.
        ("At\u{0}t\u{1B}ic", "Attic"),
        ("\u{202E}Att\u{200F}ic\u{2066}", "Attic"),
        ("\u{FEFF}", nil), ("\u{202E} \u{FEFF}", nil),
        // A joined emoji stays one.
        ("\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} den", "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} den"),
    ] as [(String, String?)])
    func aTypedNameIsCleaned(typed: String, kept: String?) throws {
        var server = try makeServer()
        server.choose(name: "Before")
        server.choose(name: typed)
        #expect(server.chosenName == kept)
        #expect(server.name == kept ?? "Pi Roam")
        #expect(server.ownName == "Pi Roam")
    }

    @Test("One character of endless marks is cut too")
    func aNameIsShortInScalars() throws {
        var server = try makeServer()
        server.choose(name: "a" + String(repeating: "\u{301}", count: 100_000))
        #expect(server.name.unicodeScalars.count <= PairedServer.maxChosenNameScalars)
        server.choose(name: String(repeating: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}", count: 40))
        #expect(server.name.count == 40)
    }

    @Test("A record from before names reads, and a chosen name is stored beside the server's own")
    func oldRecordsReadAndNamesRoundTrip() throws {
        let old = """
        {"id":"sha256:old","name":"Pi Roam","host":"old.example.test","port":7749,"token":"sk_old",
         "addedAt":0,"sortOrder":0,"badgeIcon":"cpu"}
        """
        var server = try JSONDecoder().decode(PairedServer.self, from: Data(old.utf8))
        #expect(server.name == "Pi Roam" && server.chosenName == nil)

        server.choose(name: "Attic")
        let data = try JSONEncoder().encode(server)
        #expect(try JSONDecoder().decode(PairedServer.self, from: data) == server)
        // An app from before names reads the server's own name where it always was.
        let stored = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(stored["name"] as? String == "Pi Roam")
    }

    @Test("What the server says of itself changes its own name only, and never carries the chosen one")
    func anUpdateKeepsTheChosenName() throws {
        var server = try makeServer()
        server.choose(name: "Attic")
        #expect(server.credentials.name == "Pi Roam")
        server.updateCredentials(from: makeTestCredentials(
            host: "new.example.test", name: "Pi Roam 2", fingerprint: server.id
        ), replacingStoredDeviceCredential: true)
        #expect(server.name == "Attic" && server.ownName == "Pi Roam 2" && server.host == "new.example.test")
    }

    @Test("A question that must name one server always says its host")
    func theHostStandsBesideEveryName() throws {
        var server = try makeServer()
        #expect(server.nameWithHost == "Pi Roam (orchard.example.test)")
        server.choose(name: "Attic")
        #expect(server.nameWithHost == "Attic (orchard.example.test)")
    }

    @Test("A server's own name cannot reorder or hide the host beside it")
    func theOwnNameIsCleanedBesideTheHost() throws {
        let turned = try makeServer(name: "Pi\u{202E} Roam\n\u{2066}")
        #expect(turned.nameWithHost == "Pi Roam (orchard.example.test)")
        #expect(turned.ownName == "Pi\u{202E} Roam\n\u{2066}", "the stored name is the server's")
        let endless = try makeServer(name: String(repeating: "a", count: 5_000))
        #expect(endless.nameWithHost == String(repeating: "a", count: 40) + " (orchard.example.test)")
        #expect(try makeServer(name: "\u{202E}").nameWithHost == "orchard.example.test")
    }

    // MARK: - The store

    @Test("Two servers may have one name; a name that cannot be saved is not shown")
    func theStoreSavesFirst() throws {
        struct WriteFailed: Error {}
        let servers = [try makeServer("sha256:one"), try makeServer("sha256:two")]
        var saved: [String: PairedServer] = [:]
        var fails = false
        let store = ServerStore(loadServers: { .init(records: servers, unreadableIds: []) }, saveServer: { server, _ in
            if fails { throw WriteFailed() }
            saved[server.id] = server
        })
        store.load()
        for server in servers { try store.setName(id: server.id, to: "Attic") }
        #expect(store.servers.map(\.name) == ["Attic", "Attic"])
        #expect(saved.values.map(\.name) == ["Attic", "Attic"])

        fails = true
        #expect(throws: WriteFailed.self) { try store.setName(id: servers[0].id, to: "Cellar") }
        #expect(store.server(for: servers[0].id)?.name == "Attic")
        fails = false
        try store.setName(id: servers[0].id, to: "")
        #expect(store.server(for: servers[0].id)?.name == "Pi Roam")
        #expect(saved[servers[0].id]?.chosenName == nil)
    }

    // MARK: - Where it shows

    @Test("The switcher, the model pickers and a new device's request call the server by its chosen name")
    func shownNames() async throws {
        let server = try makeServer("sha256:named-shown")
        let store = ServerStore(loadServers: { .init(records: [server], unreadableIds: []) }, saveServer: { _, _ in })
        store.load()
        let coordinator = ConnectionCoordinator(serverStore: store)
        let connection = coordinator.activatePairedServerShell(server)
        connection.connectedServerName = "Pi Roam"
        try store.setName(id: server.id, to: "Attic")

        let menu = ServerSwitchMenu(coordinator: coordinator, currentServerId: nil, activate: { _ in })
        let rows = try #require(menu.elements().first as? UIMenu).children
        #expect(rows.map(\.title).allSatisfy { $0.hasPrefix("Attic") } && rows.count == 1)
        #expect(connection.shownServerName == "Attic")
        #expect(connection.connectedServerName == "Pi Roam", "the software's name is not the person's to give")

        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let event = try AppEventMessage.decode(from: """
        {"type":"pairing_approval_requested","emittedAt":\(now),"approval":{"id":"pa_named","deviceName":"iPad","method":"invite",
         "requestedAt":\(now),"expiresAt":\(now + 100_000),"keyThumbprint":"thumbprint"}}
        """)
        guard case .pairingApprovalRequested(_, let approval) = event else {
            Issue.record("Expected .pairingApprovalRequested, got \(event)")
            return
        }
        connection.pairingApprovals.upsert(approval)
        let approvals = PairingApprovalController()
        approvals.sync(coordinator: coordinator)
        #expect(approvals.presented?.serverName == "Attic (orchard.example.test)")
    }

    // MARK: - The Name row

    private func field(in view: UIView) -> UITextField? {
        if let field = view as? UITextField, field.accessibilityIdentifier == "server.name" { return field }
        return view.subviews.lazy.compactMap { self.field(in: $0) }.first
    }

    private func texts(in view: UIView) -> [String] {
        ((view as? UILabel)?.text).map { [$0] } ?? view.subviews.flatMap { texts(in: $0) }
    }

    @Test("VoiceOver hears a labeled field's label, and a reused cell forgets it")
    func theFieldSaysItsLabel() {
        let cell = SSHTerminalTextFieldCell()
        cell.configure(text: "Attic", placeholder: "Pi Roam", identifier: "x", label: "Name", onChange: { _ in })
        #expect(cell.textField.accessibilityLabel == "Name")
        cell.prepareForReuse()
        #expect(cell.textField.accessibilityLabel == nil)
        cell.configure(text: "", placeholder: "Host", identifier: "y", onChange: { _ in })
        #expect(cell.textField.accessibilityLabel == nil)
    }

    @Test("A name that cannot be saved as the page closes is said over the page below")
    func aFailedSaveWhileLeavingIsSaid() async throws {
        struct WriteFailed: LocalizedError { var errorDescription: String? { "Keychain is locked" } }
        let routes = TestURLProtocol.routeScope(mockPageRoutes { _ in nil })
        let server = try makeServer("sha256:named-leaving", host: "leaving.example.test")
        let store = ServerStore(loadServers: { .init(records: [server], unreadableIds: []) }, saveServer: { _, _ in throw WriteFailed() })
        store.load()
        let (page, window) = try await showSettings(of: server, store: store)
        let navigation = try #require(page.navigationController)
        let row = try #require(field(in: page.view))
        row.text = "Attic"
        row.sendActions(for: .editingChanged)

        // As Back does: the page is gone by the time an alert could show.
        navigation.popViewController(animated: true)

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            (navigation.presentedViewController as? UIAlertController)?.message?.contains("Keychain is locked") == true
        })
        #expect(store.server(for: server.id)?.name == "Pi Roam")
        hideTestWindow(window)
        #expect(await routes.settle(), "a request outlived the test that answered it")
        routes.end()
    }

    /// Server Settings above another page, once its Name row shows.
    private func showSettings(of server: PairedServer, store: ServerStore) async throws -> (ServerSettingsViewController, UIWindow) {
        let coordinator = ConnectionCoordinator(serverStore: store)
        await coordinator.ensureTestConnectionReady(for: server)
            .setAPIClientForTesting(makeTestURLProtocolClient(host: server.host))
        let transport = FakeSettingsTransport()
        let root = makeTestAppRoot(
            coordinator: coordinator,
            serverSettings: { id in SettingsStore(serverId: id, server: ServerAdapter { _ in transport }) }
        )
        let page = ServerSettingsViewController(server: server, root: root)
        let navigation = UINavigationController(rootViewController: UIViewController())
        navigation.pushViewController(page, animated: false)
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 2400)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            return field(in: page.view) != nil && page.transitionCoordinator == nil
        })
        return (page, window)
    }

    @Test("Typing in the Name row and Done renames the server; an empty row gives its own name back")
    func theNameRow() async throws {
        let routes = TestURLProtocol.routeScope(mockPageRoutes { _ in nil })
        let server = try makeServer("sha256:named-row", host: "named.example.test")
        let store = ServerStore(loadServers: { .init(records: [server], unreadableIds: []) }, saveServer: { _, _ in })
        store.load()
        let (page, window) = try await showSettings(of: server, store: store)
        #expect(page.items(in: .badge) == [.name, .badge])
        let row = try #require(field(in: page.view))
        #expect(row.placeholder == "Pi Roam" && row.text == "" && row.accessibilityLabel == "Name")

        func type(_ text: String) {
            row.text = text
            row.sendActions(for: .editingChanged)
        }
        type(String(repeating: "a", count: 50))
        #expect(row.text?.count == 40)
        type("  Attic ")
        #expect(store.server(for: server.id)?.name == "Pi Roam", "saved before Done")
        row.sendActions(for: .editingDidEndOnExit)
        #expect(store.server(for: server.id)?.name == "Attic")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            let shown = texts(in: page.view)
            return field(in: page.view)?.text == "Attic" && shown.contains("Attic")
                && shown.contains { $0.contains("This server calls itself Pi Roam, at named.example.test.") }
        }, "\(texts(in: page.view))")

        let again = try #require(field(in: page.view))
        #expect(again.placeholder == "Pi Roam")
        again.text = " "
        again.sendActions(for: .editingChanged)
        again.sendActions(for: .editingDidEndOnExit)
        #expect(store.server(for: server.id)?.name == "Pi Roam")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            return field(in: page.view)?.text == ""
        })

        hideTestWindow(window)
        #expect(await routes.settle(), "a request outlived the test that answered it")
        routes.end()
    }
}
