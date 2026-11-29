import Foundation
import Testing
import UIKit
@testable import Oppi

/// Usage is the server's live document where the server says it serves that page, and the app's
/// own page on any other server; the route decides for each server it shows, so a switch between
/// servers of either kind shows the right one.
@Suite("Usage route", .serialized)
@MainActor
struct UsageRouteTests {
    /// Plugin screens in this app's vocabulary, the Usage page among them.
    private static let servesUsage = ServerInfo.ScreensCapability(
        v: PluginScreens.version, entries: ["oppi.skills", HostSwitcherDestination.usageScreen]
    )

    private func makeServer(_ id: String, order: Int) throws -> PairedServer {
        try #require(PairedServer(
            from: ServerCredentials(host: "\(id).usage.test", port: 7749, token: "sk_test", name: id, scheme: .https, serverFingerprint: id),
            sortOrder: order
        ))
    }

    /// The root over servers `server-a` (the window's) and `server-b`, with every request
    /// refused (a native page's own loads must end). `routes` is the scope the test ends.
    private func makeRoot() async throws -> (root: AppRootEnvironment, routes: TestURLProtocol.RouteScope) {
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            try mockJSONResponse(status: 500, json: #"{"error":"refused"}"#, for: request)
        })
        let servers = [try makeServer("server-a", order: 0), try makeServer("server-b", order: 1)]
        let serverStore = ServerStore()
        serverStore.replaceServersForPreview(servers)
        let coordinator = ConnectionCoordinator(serverStore: serverStore)
        for server in servers {
            await coordinator.ensureTestConnectionReady(for: server).setAPIClientForTesting(
                makeTestURLProtocolClient(host: "\(server.id).usage.test")
            )
        }
        #expect(coordinator.restoreActiveServer("server-a"))
        return (makeTestAppRoot(coordinator: coordinator), routes)
    }

    /// What `server` advertises from now on.
    private func advertise(_ screens: ServerInfo.ScreensCapability?, on server: String, in root: AppRootEnvironment) throws {
        try #require(root.coordinator.connection(for: server)).setSplitStreamCapabilitiesForTesting(screens: screens)
    }

    /// The shell's Usage route, with its page made for the window's server.
    private func openUsage(_ root: AppRootEnvironment) -> UsageRouteViewController {
        let route = ShellRouteScreens.make(.utility(.manageServers), root: root)
        guard let usage = route as? UsageRouteViewController else {
            Issue.record("Usage opened \(type(of: route))")
            return UsageRouteViewController(root: root)
        }
        usage.loadViewIfNeeded()
        return usage
    }

    /// The route shows `server`'s Usage document, embedded under the route's bar.
    private func showsDocument(_ route: UsageRouteViewController, of server: String) -> Bool {
        guard let page = route.page as? PluginScreenViewController else { return false }
        return page.entry == HostSwitcherDestination.usageScreen && page.page == "list" && page.serverMenu == .usage
            && page.parent === route && route.pinnedServerId == server
    }

    @Test func opensTheDocumentWhereTheServerServesItsPage() async throws {
        let (root, routes) = try await makeRoot()
        defer { routes.end() }
        try advertise(Self.servesUsage, on: "server-a", in: root)
        let route = openUsage(root)
        #expect(showsDocument(route, of: "server-a"))
    }

    @Test func opensTheNativePageWhereTheServerDoesNot() async throws {
        // Plugin screens without the Usage page; a server from before `entries`; another
        // vocabulary; a server with no plugin screens at all.
        let others: [ServerInfo.ScreensCapability?] = [
            .init(v: PluginScreens.version, entries: ["oppi.skills", "oppi.server-metrics"]),
            .init(v: PluginScreens.version),
            .init(v: PluginScreens.version + 1, entries: [HostSwitcherDestination.usageScreen]),
            nil,
        ]
        for screens in others {
            let (root, routes) = try await makeRoot()
            defer { routes.end() }
            try advertise(screens, on: "server-a", in: root)
            let route = openUsage(root)
            #expect(route.page is UsageViewController, "\(String(describing: screens))")
        }
    }

    @Test func aServerSwitchShowsWhatEachServerGets() async throws {
        let (root, routes) = try await makeRoot()
        defer { routes.end() }
        try advertise(Self.servesUsage, on: "server-a", in: root)
        try advertise(.init(v: PluginScreens.version, entries: ["oppi.skills"]), on: "server-b", in: root)
        let route = openUsage(root)
        #expect(showsDocument(route, of: "server-a"))

        // To a server without the page: its own native Usage, not "does not have this page".
        _ = root.coordinator.restoreActiveServer("server-b")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { route.pinnedServerId == "server-b" })
        let native = try #require(route.page as? UsageViewController)
        #expect(native.model.serverId == "server-b")
        #expect(route.children == [native])

        // And back: the document again.
        _ = root.coordinator.restoreActiveServer("server-a")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { route.pinnedServerId == "server-a" })
        #expect(showsDocument(route, of: "server-a"))
        #expect(route.children.count == 1)
    }

    @Test func aServerThatStartsServingThePageGetsTheDocument() async throws {
        let (root, routes) = try await makeRoot()
        defer { routes.end() }
        // Capabilities not loaded yet: the native page, until the server says what it serves.
        let route = openUsage(root)
        #expect(route.page is UsageViewController)
        try advertise(Self.servesUsage, on: "server-a", in: root)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { showsDocument(route, of: "server-a") })
        #expect(route.children.count == 1)
    }
}
