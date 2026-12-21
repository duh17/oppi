import Foundation
import Testing
import UIKit
@testable import Oppi

/// A host that serves no plugin screens (`capabilities.surfaces.pluginScreens` false) opens no
/// plugin page: a linked view finds nothing. A server that serves them keeps the plugin pages.
@MainActor
@Suite("Host plugin screen capability")
struct HostPluginScreenCapabilityTests {
    private static let panelId = "oppi.skills"

    private static func surfaces(pluginScreens: Bool) -> ServerInfo.ServerSurfacesCapability {
        .init(
            version: 1,
            agents: true,
            extensions: true,
            pairingApprovals: true,
            git: true,
            serverSettings: true,
            pluginScreens: pluginScreens
        )
    }

    private static func root(pluginScreens: Bool) async throws -> (root: AppRootEnvironment, serverId: String) {
        let serverId = "sha256:plugin-screens-\(UUID().uuidString)"
        let root = try await makeTestAppRoot(
            readyServerId: serverId,
            apiClient: makeTestURLProtocolClient(host: "plugin-screens.test"),
            serverInfo: makeTestServerInfo(surfaces: surfaces(pluginScreens: pluginScreens))
        )
        return (root, serverId)
    }

    @Test("Pane presence and linked plugin views follow the host's plugin screens surface")
    func linkedViewFollowsPluginScreensCapability() async throws {
        let (off, offId) = try await Self.root(pluginScreens: false)
        let offEntry = PaneStackEntry(
            serverId: offId, route: .panel(session: nil, id: Self.panelId, workspace: nil, page: "list")
        )
        #expect(PaneEntries.presence(of: offEntry, coordinator: off.coordinator, lookedUp: .unknown) == .absent)
        #expect(PluginViewScreens.screen(for: offEntry, root: off, close: nil) == nil)

        let (on, onId) = try await Self.root(pluginScreens: true)
        let onEntry = PaneStackEntry(
            serverId: onId, route: .panel(session: nil, id: Self.panelId, workspace: nil, page: "list")
        )
        #expect(PaneEntries.presence(of: onEntry, coordinator: on.coordinator, lookedUp: .unknown) == .present)
        let screen = try #require(PluginViewScreens.screen(for: onEntry, root: on, close: nil))
        #expect(screen is PluginScreenViewController)
    }
}
