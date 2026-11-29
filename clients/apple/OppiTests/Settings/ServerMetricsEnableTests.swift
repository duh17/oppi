import Foundation
import Testing
import UIKit
@testable import Oppi

/// Server Metrics is saved only through `SettingsStore` from Server Settings (the Metrics page
/// is the server's plugin screen, which saves on the server): a fake server route answers the
/// save, and the page and the connection's cached flag follow what the store settles to.
@Suite("Server Metrics enable", .serialized)
@MainActor
struct ServerMetricsEnableTests {
    private let serverId = "metrics-enable-server"

    private struct Harness {
        var transport: FakeSettingsTransport
        var root: AppRootEnvironment
        /// The app's own connected-server refreshes, answered for this test only.
        var routes: TestURLProtocol.RouteScope
    }

    private func makeHarness(revision: Int? = 4) async throws -> Harness {
        // The app's own refreshes once a server is connected are not what these tests are
        // about; they answer as an unreachable server does, and anything else fails.
        let routes = TestURLProtocol.routeScope(mockPageRoutes { _ in nil })
        let transport = FakeSettingsTransport(fields: ["enabled": false], revision: revision)
        let serverId = serverId
        let client = makeTestURLProtocolClient(host: "ready-server.test")
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: client)
        Self.useStores(on: root.coordinator) { _ in transport }
        root.coordinator.setServerMetricsEnabledCache(false, for: serverId)
        return Harness(transport: transport, root: root, routes: routes)
    }

    /// The app's stores over fake routes: `live`'s write side effect included, which
    /// is what keeps the connection's cached flag in step with the store.
    private static func useStores(on coordinator: ConnectionCoordinator, transport: @escaping (String) -> FakeSettingsTransport) {
        coordinator.makeServerSettings = { coordinator, id in
            SettingsStore(
                serverId: id,
                server: ServerAdapter { _ in transport(id) },
                afterWrite: SettingsStore.liveServerAfterWrite(serverId: id, coordinator: coordinator)
            )
        }
    }

    /// Server Settings for `serverId`, tall enough that every row is on screen.
    private func makeServerSettings(_ root: AppRootEnvironment, serverId: String) throws -> (ServerSettingsViewController, UIWindow) {
        let server = try #require(root.coordinator.serverStore.server(for: serverId))
        let page = ServerSettingsViewController(server: server, root: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 2400)
        window.rootViewController = UINavigationController(rootViewController: page)
        window.makeKeyAndVisible()
        return (page, window)
    }

    private static func metricsSwitch(in view: UIView) -> UISwitch? {
        if let toggle = view as? UISwitch, toggle.accessibilityIdentifier == "server.metrics.enabled" { return toggle }
        for subview in view.subviews {
            if let found = metricsSwitch(in: subview) { return found }
        }
        return nil
    }

    /// Flips Server Settings' Server Metrics switch as a finger would.
    private func flipMetricsSwitch(on page: ServerSettingsViewController, to isOn: Bool) async throws {
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.view.layoutIfNeeded()
            return Self.metricsSwitch(in: page.view)?.isEnabled == true
        })
        let toggle = try #require(Self.metricsSwitch(in: page.view))
        toggle.isOn = isOn
        toggle.sendActions(for: .valueChanged)
    }

    private func hide(_ harness: Harness) {
        harness.routes.end()
    }

    @Test("Coming back to Server Settings shows a change another device made meanwhile")
    func returningReloadsTheServerSettings() async throws {
        let h = try await makeHarness()
        defer { hide(h) }
        let (settings, window) = try makeServerSettings(h.root, serverId: serverId)
        defer { window.isHidden = true; window.rootViewController = nil }
        let store = h.root.coordinator.settings(for: serverId)
        let metrics = SettingsCatalog.serverMetricsEnabled
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { store.read(metrics).current == false })

        h.transport.changeElsewhere(["enabled": true])
        // The return from a page this one pushed.
        settings.viewWillAppear(true)

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { store.read(metrics).current == true })
        // Coming back also loads the page's own rows (its summary, its providers, its devices),
        // over this test's routes. That load ends here, while a handler still answers it: a
        // request it left running would reach TestURLProtocol with no handler and no test left.
        #expect(await h.routes.settle(), "a request outlived the test that answered it")
    }

    @Test("A conflict that brings another device's value updates the pill's cached flag too")
    func conflictUpdatesTheCachedFlag() async throws {
        let h = try await makeHarness()
        defer { hide(h) }
        let metrics = SettingsCatalog.serverMetricsEnabled
        let store = h.root.coordinator.settings(for: serverId)
        _ = store.read(metrics)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { store.read(metrics).current != nil })
        // Another device turns sampling on after this one loaded; this one writes against the old revision.
        h.transport.beforeNextSave { h.transport.changeElsewhere(["enabled": true]) }

        let latest = await store.set(metrics, true).value

        #expect(latest == .failed(last: true, reason: "Changed on another device; showing the latest."))
        // The save itself was refused, so only the conflict's reload can have moved the flag.
        #expect(h.transport.saves.map(\.baseRevision) == [4])
        #expect(h.root.coordinator.connection(for: serverId)?.serverMetricsEnabled == true)
    }

    @Test("Server Settings' switch saves through the store too: a failure puts it back and says why")
    func serverSettingsFailureRollsBack() async throws {
        let h = try await makeHarness()
        defer { hide(h) }
        let (settings, window) = try makeServerSettings(h.root, serverId: serverId)
        defer { window.isHidden = true; window.rootViewController = nil }
        h.transport.failNextSave(with: SettingsTestError())

        try await flipMetricsSwitch(on: settings, to: true)

        // The reason is in a row under the switch (the list may not render it on screen), and the switch is back.
        let metrics = SettingsCatalog.serverMetricsEnabled
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            settings.view.layoutIfNeeded()
            return settings.shownItems.contains(.settingFailure(metrics.id))
                && Self.metricsSwitch(in: settings.view)?.isOn == false
        })
        #expect(h.root.coordinator.settings(for: serverId).failureReason(id: metrics.id) == "The server said no.")
        #expect(h.root.coordinator.connection(for: serverId)?.serverMetricsEnabled == false)
        #expect(h.root.coordinator.settings(for: serverId).read(SettingsCatalog.serverMetricsEnabled).current == false)
    }

    // MARK: - Two servers, and the stores' lifecycle

    @MainActor
    private struct TwoServers {
        var root: AppRootEnvironment
        var a: FakeSettingsTransport
        var b: FakeSettingsTransport
        /// The app's own connected-server refreshes, answered for this test only.
        var routes: TestURLProtocol.RouteScope

        var coordinator: ConnectionCoordinator { root.coordinator }
    }

    private func makeTwoServers() async throws -> TwoServers {
        let routes = TestURLProtocol.routeScope(mockPageRoutes { _ in nil })
        let root = try await makeTestAppRoot(readyServers: ["server-a", "server-b"].map { id in
            TestReadyServer(
                id: id, name: id, host: "\(id).test",
                client: makeTestURLProtocolClient(host: "\(id).test")
            )
        })
        let a = FakeSettingsTransport(fields: ["enabled": false], revision: 1)
        let b = FakeSettingsTransport(fields: ["enabled": false], revision: 10)
        Self.useStores(on: root.coordinator) { id in id == "server-a" ? a : b }
        return TwoServers(root: root, a: a, b: b, routes: routes)
    }

    @Test("Two servers' Server Settings at once: B's save in flight while A saves; each page, store and pill cache is its own")
    func twoServersAtOnce() async throws {
        let two = try await makeTwoServers()
        defer { two.routes.end() }
        let coordinator = two.coordinator
        let root = two.root
        let (pageA, windowA) = try makeServerSettings(root, serverId: "server-a")
        let (pageB, windowB) = try makeServerSettings(root, serverId: "server-b")
        defer {
            for window in [windowA, windowB] { window.isHidden = true; window.rootViewController = nil }
        }

        let gate = SettingsGate()
        two.b.holdSaves(gate)
        try await flipMetricsSwitch(on: pageB, to: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { !two.b.saves.isEmpty })

        try await flipMetricsSwitch(on: pageA, to: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { coordinator.connection(for: "server-a")?.serverMetricsEnabled == true })
        // B has not finished: its cache says off, and its switch is on but cannot be changed.
        #expect(coordinator.connection(for: "server-b")?.serverMetricsEnabled != true)
        pageB.view.layoutIfNeeded()
        #expect(Self.metricsSwitch(in: pageB.view)?.isEnabled == false)

        await gate.open()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { coordinator.connection(for: "server-b")?.serverMetricsEnabled == true })
        #expect(coordinator.connection(for: "server-a")?.serverMetricsEnabled == true)

        #expect(two.a.saves == [.init(endpoint: .serverMetrics, fields: ["enabled": true], baseRevision: 1)])
        #expect(two.b.saves == [.init(endpoint: .serverMetrics, fields: ["enabled": true], baseRevision: 10)])
        // Each store holds its own server's document.
        let metrics = SettingsCatalog.serverMetricsEnabled
        #expect(await coordinator.settings(for: "server-a").reload(metrics) == .value(true, revision: 2))
        #expect(await coordinator.settings(for: "server-b").reload(metrics) == .value(true, revision: 11))
    }

    @Test("A server's store is made once, is its own, and a removed server's is dropped and never cached again")
    func storeLifecycle() async throws {
        let two = try await makeTwoServers()
        defer { two.routes.end() }
        let coordinator = two.coordinator

        let first = coordinator.settings(for: "server-a")
        #expect(coordinator.settings(for: "server-a") === first)
        #expect(coordinator.settings(for: "server-b") !== first)
        #expect(first.serverId == "server-a")
        #expect(coordinator.deviceSettings.serverId == nil)

        let second = coordinator.settings(for: "server-b")
        // A preview store refuses `remove(id:)` (it was never loaded), so the pairing list
        // loses the server first, as the real removal leaves it; the removal then drops the store.
        let remaining = try #require(coordinator.serverStore.servers.first { $0.id == "server-b" })
        coordinator.serverStore.replaceServersForPreview([remaining])
        await coordinator.removeServer(id: "server-a")

        // The other server keeps its store; the removed one's is gone, and asking for it
        // again hands out a store each time that the cache does not keep.
        #expect(coordinator.settings(for: "server-b") === second)
        let afterRemoval = coordinator.settings(for: "server-a")
        #expect(afterRemoval !== first)
        #expect(coordinator.settings(for: "server-a") !== afterRemoval)
        #expect(afterRemoval.serverId == "server-a")
    }

    @Test("A store for an id no paired server has is not kept, and the app's own finds no connection for it")
    func unknownServerGetsAnUnavailableStore() async {
        let coordinator = ConnectionCoordinator(serverStore: ServerStore())
        let ghost = coordinator.settings(for: "ghost")
        #expect(coordinator.settings(for: "ghost") !== ghost)
        #expect(await ghost.reload(SettingsCatalog.serverMetricsEnabled) == .failed(last: nil, reason: "The server is not reachable."))
    }
}
