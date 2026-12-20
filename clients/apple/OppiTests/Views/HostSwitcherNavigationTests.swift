import Foundation
import Testing
@testable import Oppi

@Suite("Host switcher destinations")
struct HostSwitcherDestinationTests {
    /// Views as a server lists them in its `serverMenu`.
    private static func view(_ id: String, _ title: String, order: Double, icon: String = "chart.bar") -> PluginScreenSidebarEntry {
        PluginScreenSidebarEntry(id: id, title: title, icon: icon, order: order, scopes: ["server"], at: "serverMenu")
    }

    private static let usage = view("acme.usage", "Usage", order: 80)
    private static let gauges = view("acme.gauges", "Gauges", order: 90, icon: "gauge.with.dots.needle.50percent")

    @Test func aServerListsItsViewsBetweenModelProvidersAndServerSettingsByOrder() {
        // The server sends them in any order; the menu sorts them.
        #expect(HostSwitcherDestination.menuItems(serverMenu: [Self.gauges, Self.usage]) == [
            .modelProviders, .view(Self.usage), .view(Self.gauges), .serverSettings,
        ])
    }

    @Test func aViewTheServerUnlistsIsNotInTheMenu() {
        // Server Metrics while sampling is off: the server lists Usage alone.
        #expect(HostSwitcherDestination.menuItems(serverMenu: [Self.usage]) == [
            .modelProviders, .view(Self.usage), .serverSettings,
        ])
        #expect(HostSwitcherDestination.menuItems(serverMenu: []) == [.modelProviders, .serverSettings])
    }

    @Test func serverSettingsIsHiddenWhenTheServerDoesNotServeIt() {
        #expect(HostSwitcherDestination.menuItems(serverMenu: [Self.usage], offersServerSettings: false) == [
            .modelProviders, .view(Self.usage),
        ])
    }

    @Test func modelsFollowsModelProvidersOnlyOnAHostThatServesIt() {
        #expect(HostSwitcherDestination.menuItems(serverMenu: [Self.usage], offersModels: true) == [
            .modelProviders, .models, .view(Self.usage), .serverSettings,
        ])
        #expect(!HostSwitcherDestination.menuItems(serverMenu: [Self.usage]).contains(.models))
    }

    @Test func aServerWithoutPlacementsListsOnlyTheNativeItems() {
        // A server from before 0.57 sends no `serverMenu` (nor does any before `/server/info` arrives).
        #expect(HostSwitcherDestination.menuItems(serverMenu: nil) == [.modelProviders, .serverSettings])
    }

    @Test func aViewsOrderPlacesItAmongTheNativeItems() {
        let first = Self.view("acme.first", "First", order: 5)
        let tied = Self.view("acme.tied", "Tied", order: 10)
        let last = Self.view("acme.last", "Last", order: 100)
        #expect(HostSwitcherDestination.menuItems(serverMenu: [last, tied, first]) == [
            .view(first), .modelProviders, .view(tied), .serverSettings, .view(last),
        ])
    }

    @Test func aViewReadsAsTheServerWordsIt() {
        let item = HostSwitcherDestination.view(Self.gauges)
        #expect(item.menuTitle == "Gauges")
        #expect(item.systemImage == "gauge.with.dots.needle.50percent")
        #expect(item.accessibilityIdentifier == "hostSwitcher.view.acme.gauges")
    }

    @Test func tappingCurrentDestinationDoesNotNavigate() {
        #expect(!HostSwitcherDestination.modelProviders.shouldNavigate(from: .modelProviders))
        #expect(!HostSwitcherDestination.serverSettings.shouldNavigate(from: .serverSettings))
        #expect(HostSwitcherDestination.view(Self.usage).shouldNavigate(from: .inbox))
        #expect(HostSwitcherDestination.serverSettings.shouldNavigate(from: .view(Self.usage)))
        // A view is the one shown by its id, however the server words it since.
        let renamed = Self.view(Self.usage.id, "Spend", order: Self.usage.order)
        #expect(!HostSwitcherDestination.view(renamed).shouldNavigate(from: .view(Self.usage)))
        #expect(HostSwitcherDestination.view(Self.gauges).shouldNavigate(from: .view(Self.usage)))
    }
}

@Suite("Host-scoped server follow")
struct HostScopedServerFollowTests {
    @Test func visibleServerPrefersActiveHostOverFrozenTarget() throws {
        let servers = try makeServers("sha256:aaa", "sha256:bbb")
        let result = ServerSelection.resolveVisible(
            activeId: "sha256:bbb",
            frozenId: "sha256:aaa",
            from: servers
        )
        #expect(result?.id == "sha256:bbb")
    }

    @Test func visibleServerFallsBackToFrozenTargetWhenActiveMissing() throws {
        let servers = try makeServers("sha256:aaa", "sha256:bbb")
        let result = ServerSelection.resolveVisible(
            activeId: nil,
            frozenId: "sha256:aaa",
            from: servers
        )
        #expect(result?.id == "sha256:aaa")
    }

    @Test func visibleServerFallsBackToFirstWhenBothMissing() throws {
        let servers = try makeServers("sha256:aaa", "sha256:bbb")
        let result = ServerSelection.resolveVisible(
            activeId: "sha256:gone",
            frozenId: "sha256:missing",
            from: servers
        )
        #expect(result?.id == "sha256:aaa")
    }

    private func makeServers(_ ids: String...) throws -> [PairedServer] {
        try ids.enumerated().map { index, id in
            try #require(PairedServer(
                from: ServerCredentials(
                    host: "host-\(index).local",
                    port: 7749,
                    token: "sk_test",
                    name: "Server \(index)",
                    serverFingerprint: id
                ),
                sortOrder: index
            ))
        }
    }
}

@Suite("Inbox host-change local state")
@MainActor
struct SessionInboxHostChangeTests {
    @Test func hostChangeClearsSearchTextStoreAndExpansion() {
        defer { TestURLProtocol.handler = nil }
        TestURLProtocol.handler = { _ in
            throw URLError(.timedOut)
        }

        var searchText = "usage from host A"
        var expanded: Set<String> = ["today"]
        var collapsed: Set<String> = ["yesterday"]
        let store = SessionSearchStore()
        store.search(query: "usage-query", workspaceId: "ws-1", apiClient: makeSearchClient())

        #expect(store.isSearching)
        #expect(store.activeServerQuery == "usage-query")

        let reset = SessionInboxHostChange.reset(
            searchText: searchText,
            expandedStoppedGroupIDs: expanded,
            collapsedStoppedGroupIDs: collapsed,
            searchStore: store
        )
        searchText = reset.searchText
        expanded = reset.expandedStoppedGroupIDs
        collapsed = reset.collapsedStoppedGroupIDs

        #expect(searchText.isEmpty)
        #expect(expanded.isEmpty)
        #expect(collapsed.isEmpty)
        #expect(!store.isSearching)
        #expect(store.results.isEmpty)
        #expect(store.activeServerQuery == nil)
        #expect(store.completedServerQuery == nil)
    }

    private func makeSearchClient() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: config)
        return APIClient(
            baseURL: URL(string: "http://localhost:7749")!,
            token: "sk_test",
            configuration: config
        )
    }
}
