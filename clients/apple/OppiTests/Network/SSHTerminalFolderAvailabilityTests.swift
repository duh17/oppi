import Foundation
import Testing
import UIKit
@testable import Oppi

/// Folder-terminal entry points on a server whose host has no shell a device can reach
/// (`capabilities.host.shell`): the chat …/top bar Terminal, the workspace bar Terminal, and
/// iPad New Pane → Terminal hide, unless a saved SSH host already serves the server. A server
/// that does not say, and no server choice at all, keep offering them.
@Suite("Folder terminal entry points", .serialized)
@MainActor
struct SSHTerminalFolderAvailabilityTests {
    /// The server's host name every fixture pairs with, so a saved host matches it.
    private static let serverHost = "localhost"

    private func connection(hostShell: Bool?) async -> ServerConnection {
        let (connection, _) = await makeTestConnection()
        if let hostShell {
            connection.setHostCapabilityForTesting(
                ServerInfo.HostCapability(version: 1, sandbox: true, shell: hostShell)
            )
        }
        return connection
    }

    /// Runs `body` with a store of this test's own, so nothing touches the app's saved-host
    /// list: one configured host when `host` is given, an empty list otherwise. Puts the shared
    /// store back afterwards.
    private func withSavedHost(
        _ host: String? = nil,
        _ body: () async throws -> Void
    ) async throws {
        try await withSavedHostStore { store in
            if let host {
                let profile = SSHTerminalProfile(host: host, username: "alex", authentication: .deviceKey)
                try store.save(profile)
            }
            try await body()
        }
    }

    /// Runs `body` with a store of this test's own, so a test can save a host after a screen
    /// opened. Puts the shared store back afterwards.
    private func withSavedHostStore(
        _ body: (SSHTerminalProfileStore) async throws -> Void
    ) async throws {
        let suite = "SSHTerminalFolderAvailabilityTests.\(UUID().uuidString)"
        let defaults = testDefaults(suite: suite)
        defer {
            SSHTerminalFolderAvailability.profileStore = { SSHTerminalProfileStore() }
            defaults.removePersistentDomain(forName: suite)
        }
        let store = SSHTerminalProfileStore(defaults: defaults, keychain: MemoryKeychain())
        SSHTerminalFolderAvailability.profileStore = { store }
        try await body(store)
    }

    // MARK: Chat

    private func chat(hostShell: Bool?) async -> ChatViewController {
        let sessionId = "folder-terminal-\(UUID().uuidString)"
        let connection = await connection(hostShell: hostShell)
        connection.workspaceStore.workspaces = [
            makeTestWorkspace(id: "w1", name: "Project", hostMount: "/Users/alex/project"),
        ]
        connection.sessionStore.upsert(makeTestSession(
            id: sessionId, workspaceId: "w1", name: "Folder terminal", status: .ready
        ))
        return ChatViewController(
            sessionId: sessionId, connection: connection, navigation: SceneNavigation()
        )
    }

    @Test("Chat …/top bar Terminal hides on a host without a reachable shell, unless a saved host serves it")
    func chatTerminalFollowsTheHostShell() async throws {
        try await withSavedHost {
            let unreachable = await chat(hostShell: false)
            #expect(!unreachable.hasUsableTerminalFolder)
        }
        #expect(await chat(hostShell: nil).hasUsableTerminalFolder, "a server that does not say keeps it")
        #expect(await chat(hostShell: true).hasUsableTerminalFolder)
        try await withSavedHost(Self.serverHost) {
            let matched = await chat(hostShell: false)
            #expect(matched.hasUsableTerminalFolder, "a saved host serves the server")
        }
        try await withSavedHost("other-machine.invalid") {
            let other = await chat(hostShell: false)
            #expect(!other.hasUsableTerminalFolder, "another host does not")
        }
    }

    // MARK: Workspace bar

    private func workspaceTerminalShown(hostShell: Bool?) async -> Bool {
        let root = makeTestAppRoot()
        let workspace = makeTestWorkspace(id: "w1", name: "Project", hostMount: "/Users/alex/project")
        let list = WorkspaceDetailViewController(
            root: root,
            target: WorkspaceNavTarget(serverId: "folder-terminal", workspace: workspace)
        )
        let connection = ServerConnection()
        await configureTestConnection(
            connection, credentials: makeTestCredentials(host: Self.serverHost)
        )
        if let hostShell {
            connection.setHostCapabilityForTesting(
                ServerInfo.HostCapability(version: 1, sandbox: true, shell: hostShell)
            )
        }
        list.connection = connection
        list.syncBars(WorkspaceDetailViewController.DetailState(
            connection: connection,
            workspace: workspace,
            sessions: [],
            search: .init(),
            hasSearchQuery: false,
            hasActivePlayback: false,
            toolbar: .searchField,
            lockBadge: .unlocked,
            // A covered list draws no bottom bar, so the state reads without a window.
            isNavigatingDeeper: true,
            gitStatus: nil
        ))
        return list.barState?.showsTerminal == true
    }

    @Test("Workspace bar Terminal hides on a host without a reachable shell, unless a saved host serves it")
    func workspaceBarTerminalFollowsTheHostShell() async throws {
        try await withSavedHost {
            let unreachable = await workspaceTerminalShown(hostShell: false)
            #expect(!unreachable)
        }
        #expect(await workspaceTerminalShown(hostShell: nil), "a server that does not say keeps it")
        #expect(await workspaceTerminalShown(hostShell: true))
        try await withSavedHost(Self.serverHost) {
            let matched = await workspaceTerminalShown(hostShell: false)
            #expect(matched, "a saved host serves the server")
        }
        try await withSavedHost("other-machine.invalid") {
            let other = await workspaceTerminalShown(hostShell: false)
            #expect(!other, "another host does not")
        }
    }

    // MARK: New Pane

    /// An open New Pane launcher over a fresh server, with its connection and window; the
    /// caller hides the window.
    private func launcher(
        hostShell: Bool?, workspace: Workspace? = nil
    ) async throws -> (controller: PaneLauncherViewController, connection: ServerConnection, window: UIWindow) {
        let serverId = "sha256:folder-terminal-\(UUID().uuidString)"
        let root = try await makeTestAppRoot(
            readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "ready-server.test")
        )
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.workspaceStore.upsert(
            workspace ?? makeTestWorkspace(id: "w1", name: "Project", hostMount: "/Users/alex/project"),
            serverId: serverId
        )
        if let hostShell {
            connection.setHostCapabilityForTesting(
                ServerInfo.HostCapability(version: 1, sandbox: true, shell: hostShell)
            )
        }
        let launcher = PaneLauncherViewController(
            serverId: serverId, workspaceId: "w1", root: root
        ) { _ in }
        // A scene window: UIKit services the controller's `updateProperties()` only there, which
        // is what turns an arriving capability or saved host into a new `isEnabled`.
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 744, height: 1_133)
        window.rootViewController = launcher
        window.makeKeyAndVisible()
        launcher.view.layoutIfNeeded()
        return (launcher, connection, window)
    }

    private func terminalButton(in launcher: PaneLauncherViewController) -> UIButton? {
        Self.descendants(of: launcher.view)
            .compactMap { $0 as? UIButton }
            .first { $0.accessibilityIdentifier == "pane.launcher.terminal" }
    }

    private func launcherTerminalEnabled(hostShell: Bool?, workspace: Workspace? = nil) async throws -> Bool {
        let open = try await launcher(hostShell: hostShell, workspace: workspace)
        defer { hideTestWindow(open.window) }
        return terminalButton(in: open.controller)?.isEnabled == true
    }

    @Test("iPad New Pane → Terminal disables on a host without a reachable shell, unless a saved host serves it")
    func newPaneTerminalFollowsTheHostShell() async throws {
        try await withSavedHost {
            let unreachable = try await launcherTerminalEnabled(hostShell: false)
            #expect(!unreachable)
        }
        let withoutFlag = try await launcherTerminalEnabled(hostShell: nil)
        #expect(withoutFlag, "a server that does not say keeps it")
        let reachable = try await launcherTerminalEnabled(hostShell: true)
        #expect(reachable)
        try await withSavedHost("ready-server.test") {
            let matched = try await launcherTerminalEnabled(hostShell: false)
            #expect(matched, "a saved host serves the server")
        }
        try await withSavedHost("other-machine.invalid") {
            let other = try await launcherTerminalEnabled(hostShell: false)
            #expect(!other, "another host does not")
        }
    }

    @Test("iPad New Pane → Terminal follows a server's capabilities that arrive after it opened")
    func newPaneTerminalFollowsLaterCapabilities() async throws {
        try await withSavedHost {
            let open = try await launcher(hostShell: nil)
            defer { hideTestWindow(open.window) }
            #expect(terminalButton(in: open.controller)?.isEnabled == true, "offered until the server says")
            open.connection.setHostCapabilityForTesting(
                ServerInfo.HostCapability(version: 1, sandbox: true, shell: false)
            )
            open.controller.updatePropertiesIfNeeded()
            #expect(
                terminalButton(in: open.controller)?.isEnabled == false,
                "the capability that arrived after the buttons were built disables it"
            )
        }
    }

    @Test("iPad New Pane → Terminal enables when a matching saved host is added after it opened")
    func newPaneTerminalFollowsALaterSavedHost() async throws {
        try await withSavedHostStore { store in
            let open = try await launcher(hostShell: false)
            defer { hideTestWindow(open.window) }
            #expect(terminalButton(in: open.controller)?.isEnabled == false)
            try store.save(SSHTerminalProfile(host: "ready-server.test", username: "alex", authentication: .deviceKey))
            open.controller.viewIsAppearing(false)
            #expect(
                await waitForMainActorCondition { terminalButton(in: open.controller)?.isEnabled == true },
                "the saved host serves this server, and appearing again refreshes the button"
            )
        }
    }

    @Test("iPad New Pane → Terminal stays offered for a sandbox or relative workspace on a server that does not say")
    func newPaneTerminalKeepsWorkspacesWithoutAHostFolder() async throws {
        let sandbox = makeTestWorkspace(
            id: "w1", name: "Sandbox", hostMount: "/Users/alex/project", runtime: .sandbox
        )
        #expect(try await launcherTerminalEnabled(hostShell: nil, workspace: sandbox), "a sandbox workspace")
        let relative = makeTestWorkspace(id: "w1", name: "Relative", hostMount: "project")
        #expect(try await launcherTerminalEnabled(hostShell: nil, workspace: relative), "a relative mount")
    }

    @Test("A server whose host says it has a shell never reads the saved host list")
    func reachableHostDoesNotReadSavedHosts() async {
        let connection = await connection(hostShell: true)
        let suite = "SSHTerminalFolderAvailabilityTests.\(UUID().uuidString)"
        let defaults = testDefaults(suite: suite)
        var reads = 0
        defer {
            SSHTerminalFolderAvailability.profileStore = { SSHTerminalProfileStore() }
            defaults.removePersistentDomain(forName: suite)
        }
        let store = SSHTerminalProfileStore(defaults: defaults, keychain: MemoryKeychain())
        SSHTerminalFolderAvailability.profileStore = {
            reads += 1
            return store
        }
        let offered = SSHTerminalFolderAvailability.offers(connection: connection)
        #expect(offered)
        #expect(reads == 0)
    }

    private static func descendants(of view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }
}
