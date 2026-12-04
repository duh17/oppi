import Foundation
import Testing
@testable import Oppi

/// The server's feature switches (`features` in `/server/info`) as each surface that hides a
/// feature reads them.
@Suite("Server feature switches")
@MainActor
struct ServerFeatureTests {
    private static func capabilities(features: [String: Bool]?) -> ServerInfo.Capabilities {
        var capabilities = ServerInfo.Capabilities(
            sessionStream: .init(version: 1), dictationStream: nil, appEventStream: .init(version: 1)
        )
        capabilities.features = features
        return capabilities
    }

    @Test("A server without switches offers every feature that is on by default, and no opt-in one")
    func serversWithoutSwitchesOfferEverything() {
        let older = Self.capabilities(features: nil)
        #expect(ServerFeature.allCases.filter(older.offers) == ServerFeature.allCases.filter(\.isOnByDefault))
        #expect(!older.offers(.liveStreams))
        // A server that lists the opt-in switch on offers it.
        #expect(Self.capabilities(features: [ServerFeature.liveStreams.rawValue: true]).offers(.liveStreams))
        // A switch this app does not know about (or a retired one an older server still lists)
        // changes nothing it reads.
        #expect(Self.capabilities(features: ["voice": false, "terminal": false]).offers(.mcp))
    }

    @Test("The sidebar lists All Sessions first, then the places the server offers and its plugin entries by order")
    func sidebarFollowsTheSwitches() {
        let plugins = [
            PluginScreenSidebarEntry(id: "acme.things", title: "Things", icon: "network", order: 50, scopes: ["server", "workspace"]),
            // An entry ordered before every built-in place still comes after All Sessions.
            PluginScreenSidebarEntry(id: "acme.early", title: "Early", icon: "network", order: -5, scopes: ["server"]),
            // A workspace-only entry opens from Workspace Settings, never the sidebar.
            PluginScreenSidebarEntry(id: "acme.local", title: "Local", icon: "network", order: 15, scopes: ["workspace"]),
        ]
        let pinned = PluginScreenSidebarEntry(
            id: "oppi.pinned", title: "Pinned", icon: "pin", order: 0, scopes: ["server"], at: "place", place: "pinned"
        )
        let all = WorkspaceSidebarPlaces.items(plugins: plugins, places: [pinned], layout: .defaultValue) { _ in true }
        #expect(all.map(\.place) == [
            .allSessions, .utility(.pluginScreen("acme.early")), .utility(.pinned), .utility(.agents), .utility(.schedules),
            .utility(.extensions), .utility(.pluginScreen("acme.things")), .utility(.sshTerminal), .utility(.rex),
        ])
        #expect(all.first { $0.place == .utility(.pluginScreen("acme.things")) }?.title == "Things")
        // Schedules off on the server leaves its place; every other place stays. A server
        // that lists no view for the Pinned place has no Pinned.
        let off = Self.capabilities(features: [ServerFeature.schedules.rawValue: false])
        let noSchedules = WorkspaceSidebarPlaces.items(plugins: [], places: [], layout: .defaultValue, offers: off.offers)
        #expect(noSchedules.map(\.place) == [
            .allSessions, .utility(.agents), .utility(.extensions), .utility(.sshTerminal), .utility(.rex),
        ])
    }

    @Test("A switch saved from this device applies to the connection's capabilities at once")
    func aSaveUpdatesTheConnection() {
        let connection = ServerConnection()
        // Before capabilities load everything reads on, so a restored pane waits for them.
        #expect(ServerFeature.allCases.allSatisfy(connection.offers))
        connection.setSplitStreamCapabilitiesForTesting()
        #expect(connection.offers(.schedules))
        connection.noteFeature(.schedules, on: false)
        #expect(!connection.offers(.schedules))
        #expect(connection.offers(.mcp))
    }
}
