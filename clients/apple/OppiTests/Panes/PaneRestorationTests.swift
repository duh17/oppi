import Foundation
import Testing
import UIKit
@testable import Oppi

/// A window's panes across a relaunch (build plan §1.8): written per scene,
/// read back into a fresh window against the stores, each entry resolving on
/// its own; what is gone shows its leaf state.
@MainActor
@Suite("Pane restoration", .serialized)
struct PaneRestorationTests: PaneFixtureBuilding {
    private let serverId = "sha256:pane-restore"
    private let workspace = makeTestWorkspace(id: "ws-1", name: "Oppi")

    /// A phone-sized window in the test host's scene.
    private func makeWindow() throws -> UIWindow {
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "leaf state tests need the test host's window scene"
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        return window
    }

    private func makeStore() throws -> PaneTreeStore {
        let suite = "PaneRestorationTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return PaneTreeStore(defaults: defaults)
    }

    /// A paired, connected server holding `sessions` in workspace `ws-1`.
    private func makeRoot(sessions: [Session]) async throws -> AppRootEnvironment {
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.workspaceStore.upsert(workspace, serverId: serverId)
        for session in sessions { _ = connection.sessionStore.upsert(session) }
        return root
    }

    private func session(_ id: String, ephemeral: Bool = false) -> Session {
        var session = makeTestSession(id: id, workspaceId: "ws-1")
        session.ephemeral = ephemeral ? true : nil
        return session
    }

    private func chatInWorkspace(_ sessionId: String) -> [WorkspaceStackRouteElement] {
        [
            .workspace(WorkspaceNavTarget(serverId: serverId, workspace: workspace)),
            .session(WorkspaceSessionNavTarget(serverId: serverId, sessionId: sessionId, workspaceId: "ws-1")),
        ]
    }

    /// The window's main leaf showing the chat `sessionId`, as a relaunch's
    /// restore leaves it: the chat on its workspace's list.
    private func showChat(_ sessionId: String, in navigation: SceneNavigation) {
        navigation.mainPaneRoute = PaneStack(
            place: .sessions(WorkspaceNavTarget(serverId: serverId, workspace: workspace)),
            stack: [.session(WorkspaceSessionNavTarget(serverId: serverId, sessionId: sessionId, workspaceId: "ws-1"))]
        )
    }

    /// Writes `panes`' tree for `scene` as the app does when it settles.
    private func save(_ panes: ScenePanes, scene: String, store: PaneTreeStore) {
        store.save(PaneLayoutArchive(restorable: panes.layout(rootServerId: serverId)), scene: scene)
    }

    @Test func aRelaunchRestoresTheChatItsGitPanelWidthAndFocus() async throws {
        let store = try makeStore()
        let before = try await makeRoot(sessions: [session("s-1")])
        showChat("s-1", in: before.navigation)
        let panes = before.navigation.panes
        let git = PaneStackEntry(serverId: serverId, route: .git(workspace: "ws-1", worktree: nil))
        panes.companionDidOpen(git, pairing: Self.gitPairing)
        panes.setCompanionShare(0.4)
        panes.focusCompanion(true)
        panes.setCompanionZoomed(true)
        save(panes, scene: "scene-a", store: store)

        let after = try await makeRoot(sessions: [session("s-1")])
        after.navigation.panes.connect(scene: "scene-a", store: store)
        after.navigation.panes.restore(navigation: after.navigation, coordinator: after.coordinator)

        #expect(after.navigation.workspaceStackRouteElements == chatInWorkspace("s-1"))
        #expect(after.navigation.panes.takePendingPanel(for: "s-1") == .git(workspace: "ws-1", worktree: nil))
        // The chat opens its Git panel again, at the share it had.
        after.navigation.panes.companionDidOpen(git, pairing: Self.gitPairing)
        #expect(abs((after.navigation.panes.companionShare ?? 0) - 0.4) < 1e-9)
        let restored = after.navigation.panes.takeRestoredCompanionState()
        #expect(restored.focused)
        #expect(restored.zoomed)
    }

    /// The host takes the restored companion as it mounts: the saved share of
    /// the window, not the panel's own ideal width, and the focus.
    @Test func aRestoredCompanionMountsAtItsSavedShareWithFocus() async throws {
        let store = try makeStore()
        let before = try await makeRoot(sessions: [session("s-1")])
        showChat("s-1", in: before.navigation)
        let saved = before.navigation.panes
        // An extension panel, the pairing the test host's panel shows.
        saved.companionDidOpen(PaneStackEntry(serverId: serverId, route: .panel(session: "s-1", id: "jobs")), pairing: PaneTestHost.pairing)
        saved.setCompanionShare(0.45)
        saved.focusCompanion(true)
        save(saved, scene: "scene-host", store: store)

        let after = try await makeRoot(sessions: [session("s-1")])
        after.navigation.panes.connect(scene: "scene-host", store: store)
        after.navigation.panes.restore(navigation: after.navigation, coordinator: after.coordinator)
        let host = PaneTestHost(width: 1000, scenePanes: after.navigation.panes)
        defer { host.hide() }
        host.showPanel(minWidth: 320, idealWidth: 400, maxWidth: 640)

        #expect(host.companionWidth == 450, "0.45 of the window, not the ideal 400")
        #expect(abs(host.screenWidth - 550) < 0.5)
        #expect(host.panes.focusedLeaf == .companion)
        #expect(!host.panes.primary.view.accessibilityElementsHidden, "both leaves show")
    }

    /// Relaunched while its panel filled the window: the panel mounts full,
    /// over its chat, with the covered chat out of VoiceOver.
    @Test func aRestoredPanelMountsFullWhenTheRelaunchLeftItFull() async throws {
        let store = try makeStore()
        let before = try await makeRoot(sessions: [session("s-1")])
        showChat("s-1", in: before.navigation)
        let saved = before.navigation.panes
        saved.companionDidOpen(
            PaneStackEntry(serverId: serverId, route: .panel(session: "s-1", id: "jobs")), pairing: PaneTestHost.pairing
        )
        saved.setCompanionShare(0.45)
        saved.setCompanionZoomed(true)
        save(saved, scene: "scene-panel-full", store: store)

        let after = try await makeRoot(sessions: [session("s-1")])
        after.navigation.panes.connect(scene: "scene-panel-full", store: store)
        after.navigation.panes.restore(navigation: after.navigation, coordinator: after.coordinator)
        let host = PaneTestHost(width: 1000, scenePanes: after.navigation.panes)
        defer { host.hide() }
        host.showPanel(minWidth: 320, idealWidth: 400, maxWidth: 640)

        #expect(host.screen.leaf.fillsWindow == true, "the panel comes back full, as it was left")
        #expect(host.companionWidth == 1000 - PaneWidthPolicy.fullWindowGrabEdge)
        #expect(host.panes.primary.view.accessibilityElementsHidden, "the covered chat leaves VoiceOver")
    }

    /// Relaunched while a pane filled the window: it comes back zoomed with
    /// its grip shown, whose menu leads with Restore, and Restore brings the
    /// chat back beside it.
    @Test func aRelaunchWhileZoomedComesBackWithItsGripsRestore() async throws {
        let store = try makeStore()
        let before = try await makeRoot(sessions: [session("s-1")])
        showChat("s-1", in: before.navigation)
        let saved = before.navigation.panes
        let files = try #require(saved.split(saved.mainLeafID, axis: .row))
        saved.show(PaneStackEntry(serverId: serverId, route: .files(workspace: "ws-1", path: nil)), in: files)
        saved.zoom(files)
        save(saved, scene: "scene-zoomed", store: store)

        let after = try await makeRoot(sessions: [session("s-1")])
        after.navigation.panes.connect(scene: "scene-zoomed", store: store)
        after.navigation.panes.restore(navigation: after.navigation, coordinator: after.coordinator)
        #expect(after.navigation.panes.zoomedCell == files)
        let host = PaneTestHost(width: 1133, height: 744, inNavigation: true, scenePanes: after.navigation.panes)
        defer { host.hide() }
        let leaf = try #require(host.panes.view.subviews.first { $0.accessibilityIdentifier == "pane.leaf.\(files.raw)" })
        #expect(leaf.frame == host.panes.view.bounds, "the pane still fills the window")
        #expect(host.panes.primary.view.isHidden)

        let capsule = try #require(host.panes.view.subviews.lazy.compactMap { $0 as? PaneGripView }.first { $0.leafID == files })
        #expect(!capsule.isHidden)
        #expect(capsule.accessibilityValue == "Zoomed")
        let restore = try #require(capsule.accessibilityCustomActions?.first)
        #expect(restore.name == "Restore")
        host.act { _ = restore.actionHandler?(restore) }
        #expect(after.navigation.panes.zoomedCell == nil)
        #expect(!host.panes.primary.view.isHidden, "the chat is back")
        #expect(leaf.frame.width < 1133)
    }

    /// The main leaf behind another pane's zoom: the restored route showing
    /// keeps the restored zoom, and the person opening a session there (a
    /// sidebar tap) brings the main leaf back, focused.
    @Test func navigatingTheHiddenMainLeafRevealsItButTheRestoreDoesNot() async throws {
        let store = try makeStore()
        let before = try await makeRoot(sessions: [session("s-1"), session("s-2")])
        showChat("s-1", in: before.navigation)
        let saved = before.navigation.panes
        let files = try #require(saved.split(saved.mainLeafID, axis: .row))
        saved.show(PaneStackEntry(serverId: serverId, route: .files(workspace: "ws-1", path: nil)), in: files)
        saved.zoom(files)
        save(saved, scene: "scene-reveal", store: store)

        let after = try await makeRoot(sessions: [session("s-1"), session("s-2")])
        let panes = after.navigation.panes
        panes.connect(scene: "scene-reveal", store: store)
        panes.restore(navigation: after.navigation, coordinator: after.coordinator)
        let host = PaneTestHost(width: 1133, height: 744, inNavigation: true, scenePanes: panes)
        defer { host.hide() }
        host.act { host.panes.mainLeafWillShowScreen() }
        #expect(panes.zoomedCell == files, "the restored stack showing is not navigation")
        #expect(host.panes.primary.view.isHidden)

        after.navigation.open(.chat(WorkspaceSessionNavTarget(serverId: serverId, sessionId: "s-2", workspaceId: "ws-1")))
        host.act { host.panes.mainLeafWillShowScreen() }
        #expect(panes.zoomedCell == nil, "the zoom ends")
        #expect(host.panes.focusedLeaf == .primary)
        #expect(!host.panes.primary.view.isHidden)

        // Collapsed, it expands the same way.
        host.act { host.panes.collapse(panes.mainLeafID) }
        #expect(panes.collapsedCells.contains(panes.mainLeafID))
        after.navigation.open(.chat(WorkspaceSessionNavTarget(serverId: serverId, sessionId: "s-1", workspaceId: "ws-1")))
        host.act { host.panes.mainLeafWillShowScreen() }
        #expect(!panes.collapsedCells.contains(panes.mainLeafID))
    }

    /// The tree is written once it has rested: a burst of changes writes
    /// only its last state, 500 ms after it.
    @Test func aBurstOfChangesIsWrittenOnceItRests() async throws {
        let store = try makeStore()
        let root = try await makeRoot(sessions: [session("s-1"), session("s-2")])
        root.navigation.panes.connect(scene: "scene-burst", store: store)
        root.navigation.panes.restore(navigation: root.navigation, coordinator: root.coordinator)
        showChat("s-1", in: root.navigation)
        try await Task.sleep(for: .milliseconds(100))
        showChat("s-2", in: root.navigation)
        try await Task.sleep(for: .milliseconds(100))
        #expect(store.load(scene: "scene-burst") == nil, "nothing is written while the changes keep coming")

        let written = await waitForMainActorCondition(timeout: .seconds(2)) {
            store.load(scene: "scene-burst") != nil
        }
        #expect(written)
        let routes = store.load(scene: "scene-burst")?.layout.leaves.first?.stack.map(\.route)
        #expect(routes == [.sessions(workspace: "ws-1"), .session("s-2")], "the last state, not the first")
    }

    /// O1: relaunched offline, the chat is a leaf state until its server
    /// answers, so its extension panel and reading position wait. A save
    /// meanwhile keeps both, and the next launch still has them.
    @Test func aSaveBeforeTheChatShowsKeepsItsWaitingPanelAndPosition() async throws {
        let store = try makeStore()
        let chat = PaneLeaf(
            id: id("main"), name: nil,
            stack: [
                PaneStackEntry(serverId: serverId, route: .sessions(workspace: nil)),
                PaneStackEntry(serverId: serverId, route: .session("s-offline")),
            ],
            attachedTo: nil, origin: .split
        )
        let panel = PaneStackEntry(serverId: serverId, route: .panel(session: "s-offline", id: "jobs"))
        let side = PaneLeaf(id: id("side"), name: nil, stack: [panel], attachedTo: chat.id, origin: .attached)
        let scroll = PaneChatScroll(sessionId: "s-offline", itemId: "item-9", relativeY: 0.25)
        store.save(PaneLayoutArchive(
            restorable: PaneLayout(
                root: .split(axis: .row, children: [.leaf(chat), .leaf(side)], weights: [0.6, 0.4]),
                focus: chat.id, recency: [chat.id, side.id]
            ),
            chatScroll: [chat.id: scroll],
            companionShares: [PaneTestHost.pairing: 0.4]
        ), scene: "scene-offline")

        let root = try await makeRoot(sessions: [])
        root.navigation.panes.connect(scene: "scene-offline", store: store)
        root.navigation.panes.restore(navigation: root.navigation, coordinator: root.coordinator)
        #expect(root.navigation.workspaceStackRouteElements == [.entry(PaneStackEntry(serverId: serverId, route: .session("s-offline")))])
        root.navigation.panes.flush()

        let saved = try #require(store.load(scene: "scene-offline"))
        #expect(saved.layout.leaves.first { $0.attachedTo != nil }?.stack == [panel])
        #expect(saved.chatScroll[chat.id] == scroll)
    }

    /// A panel link whose chat is not on screen stands as "Chat not shown";
    /// Open Chat puts the chat in its place and hands the chat its panel.
    @Test func aPanelWithoutItsChatOpensTheChatWithThePanelBesideIt() async throws {
        let root = try await makeRoot(sessions: [session("s-1")])
        let entry = PaneStackEntry(serverId: serverId, route: .panel(session: "s-1", id: "jobs"))
        root.navigation.open(.page(.entry(entry)))
        let screen = PaneLeafStateViewController(entry: entry, root: root)
        let window = try makeWindow()
        window.rootViewController = screen
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        screen.updatePropertiesIfNeeded()
        #expect(screen.shownState == .chatNotShown)
        #expect(screen.view.accessibilityIdentifier == "pane.state.chatNotShown")

        let config = try #require(screen.stateConfigurationForTesting)
        config.buttonProperties.primaryAction?.performWithSender(nil, target: nil)
        #expect(root.navigation.workspaceStackRouteElements == [
            .session(WorkspaceSessionNavTarget(serverId: serverId, sessionId: "s-1", workspaceId: "ws-1")),
        ])
        #expect(root.navigation.panes.pendingPanel(for: "s-1") == entry.route)
    }

    /// X1, X3: each entry resolves on its own. A session the stores do not
    /// hold, or a server no longer paired, comes back as its leaf state.
    @Test func entriesThatCannotOpenComeBackAsTheirLeafStates() async throws {
        let store = try makeStore()
        let removedServer = "sha256:removed"
        let gone = PaneStackEntry(serverId: serverId, route: .session("s-gone"))
        let unpaired = PaneStackEntry(serverId: removedServer, route: .file(.host, path: "/srv/notes.md", line: nil))
        let leaf = PaneLeaf(
            id: id("main"), name: nil,
            stack: [PaneStackEntry(serverId: serverId, route: .sessions(workspace: nil)), gone, unpaired],
            attachedTo: nil, origin: .split
        )
        store.save(PaneLayoutArchive(restorable: PaneLayout(single: leaf)), scene: "scene-b")

        let root = try await makeRoot(sessions: [])
        root.navigation.panes.connect(scene: "scene-b", store: store)
        root.navigation.panes.restore(navigation: root.navigation, coordinator: root.coordinator)

        #expect(root.navigation.workspaceStackRouteElements == [.entry(gone), .entry(unpaired)])
        #expect(PaneEntries.state(of: unpaired, coordinator: root.coordinator) == .missing(.server))
        // Before any connect attempt fails, a session not yet in the stores stays connecting (never "Is Offline").
        #expect(PaneEntries.state(of: gone, coordinator: root.coordinator) == .connecting)
        // Once a connect attempt actually fails, it reports unreachable(.retry) — never "missing" while unverified.
        root.coordinator.connection(for: serverId)?.failTransportTerminallyForTesting()
        #expect(PaneEntries.state(of: gone, coordinator: root.coordinator) == .unreachable(.retry))
        #expect(PaneEntries.state(of: gone, coordinator: root.coordinator, lookedUp: .absent) == .missing(.session))
    }

    @Test func restoredSessionLeafShowsConnectingUntilAConnectAttemptFails() async throws {
        let root = try await makeRoot(sessions: [])
        let entry = PaneStackEntry(serverId: serverId, route: .session("s-relaunch"))
        root.navigation.open(.page(.entry(entry)))
        // Hold session lookup open so the leaf renders its connection state while startup runs.
        let gate = AsyncStream<Void>.makeStream()
        root.coordinator._getSessionRecordForTesting = { _, _ in
            for await _ in gate.stream {}
            throw URLError(.cannotConnectToHost)
        }
        defer { gate.continuation.finish() }

        let screen = PaneLeafStateViewController(entry: entry, root: root)
        let window = try makeWindow()
        window.rootViewController = screen
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        // 1. Before any failure (even when apiClient is up and stream sync hasn't finished),
        // the leaf shows connecting — never "Is Offline".
        screen.updatePropertiesIfNeeded()
        #expect(screen.shownState == .connecting)
        #expect(screen.view.accessibilityIdentifier == "pane.state.connecting")

        // 2. Once a real connect attempt fails, the leaf switches to unreachable(.retry) ("Is Offline").
        root.coordinator.connection(for: serverId)?.failTransportTerminallyForTesting()
        screen.setNeedsUpdateProperties()
        screen.updatePropertiesIfNeeded()
        #expect(screen.shownState == .unreachable(.retry))
        #expect(screen.view.accessibilityIdentifier == "pane.state.unreachable")
    }

    @Test func unansweredLookupWhileTransportHasNoClientDoesNotFlashOfflineDuringReconnect() async throws {
        let root = try await makeRoot(sessions: [])
        let connection = try #require(root.coordinator.connection(for: serverId))
        // Simulate a connection with no API client yet while still connecting (e.g. cold-launch / waking / reconnecting).
        connection.setAPIClientForTesting(nil)
        connection.attemptIsPlanned = { true }
        let entry = PaneStackEntry(serverId: serverId, route: .session("s-cold-lookup"))
        root.navigation.open(.page(.entry(entry)))
        root.coordinator._getSessionRecordForTesting = { _, _ in
            throw URLError(.timedOut)
        }

        let screen = PaneLeafStateViewController(entry: entry, root: root)
        let window = try makeWindow()
        window.rootViewController = screen
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        screen.updatePropertiesIfNeeded()
        // Wait for the lookup task to finish returning .unreachable.
        try await Task.sleep(for: .milliseconds(150))
        screen.updatePropertiesIfNeeded()
        // Because the transport has no API client yet and hasn't given up, stay in .connecting rather than flashing "Is Offline".
        #expect(screen.shownState == .connecting)
        #expect(screen.view.accessibilityIdentifier == "pane.state.connecting")
    }

    @Test func timedOutTransportAttemptStaysConnectingWhileWakingThenShowsOfflineWithRetry() async throws {
        let root = try await makeRoot(sessions: [])
        let connection = try #require(root.coordinator.connection(for: serverId))
        let credentials = try #require(connection.credentials)
        connection.setAPIClientForTesting(nil)
        connection.route.wake.sceneIsActive = true
        var wakeExpiry: CheckedContinuation<Void, any Error>?
        connection.route.wake.sleep = { _ in
            try await withCheckedThrowingContinuation { wakeExpiry = $0 }
        }
        defer { wakeExpiry?.resume(throwing: CancellationError()) }

        let entry = PaneStackEntry(serverId: serverId, route: .session("s-sleep-timeout"))
        root.navigation.open(.page(.entry(entry)))
        root.coordinator._getSessionRecordForTesting = { _, _ in
            throw URLError(.timedOut)
        }

        let screen = PaneLeafStateViewController(entry: entry, root: root)
        let window = try makeWindow()
        window.rootViewController = screen
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        // First setup attempt times out and is retried on timer (not a terminal failure).
        let configured = await connection.route.configureForUse(
            credentials: credentials,
            serverInfoBootstrap: { _, _ in throw URLError(.timedOut) }
        )
        #expect(!configured)
        #expect(connection.apiClient == nil)
        #expect(connection.route.hasFailed)
        #expect(connection.route.canRetryInitialTransportOnTimer)
        #expect(connection.isWakingServer)

        screen.updatePropertiesIfNeeded()
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            screen.updatePropertiesIfNeeded()
            return screen.shownState == .connecting
        })
        try await Task.sleep(for: .milliseconds(150))
        screen.updatePropertiesIfNeeded()
        // While the server is in its wake window, stay in "Connecting…".
        #expect(screen.shownState == .connecting)
        #expect(screen.view.accessibilityIdentifier == "pane.state.connecting")

        // Once the wake window ends and retries keep running with no client, show "Is Offline" and Retry.
        let expiry = try #require(wakeExpiry)
        wakeExpiry = nil
        expiry.resume()
        let becameOffline = await waitForMainActorCondition(timeout: .seconds(2)) {
            screen.updatePropertiesIfNeeded()
            return !connection.isWakingServer && screen.shownState == .unreachable(.retry)
        }
        #expect(becameOffline, "expected .unreachable(.retry) after wake window ended, got \(String(describing: screen.shownState))")
        #expect(screen.view.accessibilityIdentifier == "pane.state.unreachable")
        let config = try #require(screen.stateConfigurationForTesting)
        #expect(config.text?.contains("Is Offline") == true)
        #expect(config.button.title == String(localized: "Retry"))
    }

    @Test func leftoverPanesForTheOldLocalHostRestoreAsTheirLeafStates() async throws {
        let store = try makeStore()
        let staleHost = "device-host-local"
        let entry = PaneStackEntry(serverId: staleHost, route: .session("s-leftover"))
        let leaf = PaneLeaf(
            id: id("main"), name: nil,
            stack: [PaneStackEntry(serverId: serverId, route: .sessions(workspace: nil)), entry],
            attachedTo: nil, origin: .split
        )
        store.save(PaneLayoutArchive(restorable: PaneLayout(single: leaf)), scene: "scene-leftover")

        let root = try await makeRoot(sessions: [])
        root.navigation.panes.connect(scene: "scene-leftover", store: store)
        root.navigation.panes.restore(navigation: root.navigation, coordinator: root.coordinator)

        #expect(root.navigation.workspaceStackRouteElements == [.entry(entry)])
        #expect(PaneEntries.state(of: entry, coordinator: root.coordinator) == .missing(.server))
    }

    /// The leaf state screen of an entry on a removed server shows it as
    /// missing; Close Pane takes the entry and what was above it off the stack.
    @Test func aRemovedServersLeafOffersCloseAndLeavesTheStack() async throws {
        let root = try await makeRoot(sessions: [])
        let entry = PaneStackEntry(serverId: "sha256:removed", route: .session("s-1"))
        root.navigation.open(.page(.entry(entry)))
        let screen = PaneLeafStateViewController(entry: entry, root: root)
        let window = try makeWindow()
        window.rootViewController = screen
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        screen.updatePropertiesIfNeeded()
        #expect(screen.shownState == .missing(.server))
        #expect(screen.view.accessibilityIdentifier == "pane.state.missing.server")

        root.navigation.closePaneEntry(entry)
        #expect(root.navigation.workspaceStackRouteElements.isEmpty)
    }

    /// The leaf state turns into the content once the stores hold it (a
    /// session the server reported after a reconnect, X4).
    @Test func anEntryOpensItsContentOnceTheStoresHoldIt() async throws {
        let root = try await makeRoot(sessions: [])
        let entry = PaneStackEntry(serverId: serverId, route: .session("s-late"))
        root.navigation.open(.page(.entry(entry)))
        let screen = PaneLeafStateViewController(entry: entry, root: root)
        let window = try makeWindow()
        window.rootViewController = screen
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        screen.updatePropertiesIfNeeded()
        #expect(screen.shownState != .content)

        _ = try #require(root.coordinator.connection(for: serverId)).sessionStore.upsert(session("s-late"))
        screen.updatePropertiesIfNeeded()
        await Task.yield()
        #expect(root.navigation.workspaceStackRouteElements == [
            .session(WorkspaceSessionNavTarget(serverId: serverId, sessionId: "s-late", workspaceId: "ws-1")),
        ])
    }

    /// SD3: an Incognito chat leaves nothing behind; SD1: a deleted session's
    /// leaf state leaves the stack with it.
    @Test func incognitoChatsAreNotSavedAndDeletedSessionsLeaveEveryEntry() async throws {
        let store = try makeStore()
        let root = try await makeRoot(sessions: [session("s-1"), session("s-incognito", ephemeral: true)])
        root.navigation.panes.connect(scene: "scene-c", store: store)
        root.navigation.panes.restore(navigation: root.navigation, coordinator: root.coordinator)
        showChat("s-incognito", in: root.navigation)
        // Its extension panel goes with it.
        root.navigation.panes.companionDidOpen(
            PaneStackEntry(serverId: serverId, route: .panel(session: "s-incognito", id: "jobs")), pairing: PaneTestHost.pairing
        )
        root.navigation.panes.flush()
        let saved = try #require(store.load(scene: "scene-c"))
        #expect(saved.layout.leaves.flatMap(\.stack).map(\.route) == [.sessions(workspace: "ws-1")])

        let placeholder = PaneStackEntry(serverId: serverId, route: .session("s-1"))
        root.navigation.mainPaneRoute = PaneStack(place: .allSessions, stack: [.entry(placeholder)])
        root.navigation.removeSessionRoute(serverId: serverId, sessionId: "s-1")
        #expect(root.navigation.workspaceStackRouteElements.isEmpty)
    }

    /// So does a web page opened from one; another chat's keeps its place.
    @Test func aWebPageOpenedFromAnIncognitoChatIsNotSaved() async throws {
        let store = try makeStore()
        let root = try await makeRoot(sessions: [session("s-1"), session("s-incognito", ephemeral: true)])
        let panes = root.navigation.panes
        panes.connect(scene: "scene-web", store: store)
        panes.restore(navigation: root.navigation, coordinator: root.coordinator)
        func page(_ name: String, from sessions: [String]) throws -> PaneStackEntry {
            PaneStackEntry(
                serverId: serverId, route: .browser(try #require(URL(string: "https://example.com/\(name)"))),
                openedIn: sessions.map { PaneLinkSource(serverId: serverId, workspaceId: "ws-1", sessionId: $0) }
            )
        }
        let kept = try page("kept", from: ["s-1"])
        for entry in [kept, try page("incognito", from: ["s-incognito"]), try page("both", from: ["s-1", "s-incognito"])] {
            #expect(panes.split(panes.mainLeafID, edge: .right, showing: .entry(entry)) != nil)
        }
        panes.flush()
        let saved = try #require(store.load(scene: "scene-web")).layout.leaves.flatMap(\.stack)
        #expect(saved.filter { !$0.openedIn.isEmpty } == [kept])
        #expect(!saved.contains { if case .browser = $0.route { $0 != kept } else { false } })
    }

    @Test func eachSceneKeepsItsOwnTreeAndANewSceneStartsFromTheNewest() throws {
        let store = try makeStore()
        func layout(_ session: String) -> PaneLayoutArchive? {
            PaneLayoutArchive(restorable: PaneLayout(single: PaneLeaf(
                id: id("main"), name: nil,
                stack: [PaneStackEntry(serverId: serverId, route: .session(session))],
                attachedTo: nil, origin: .split
            )))
        }
        store.save(layout("first"), scene: "scene-1")
        store.save(layout("second"), scene: "scene-2")
        #expect(store.load(scene: "scene-1") == layout("first"))

        // A force-quit the system answered by discarding the scene: the next
        // scene has no entry of its own and takes the newest tree.
        store.discard(scenes: ["scene-1", "scene-2"])
        #expect(store.load(scene: "scene-3") == layout("second"))
    }

    /// A saved tree that names a page this build no longer has (Models): over a
    /// list the list opens, a side pane of only that page is gone, and a window
    /// of only that page opens All Sessions.
    @Test func aRemovedPageIsLeftOutOfARestore() async throws {
        let page = #"{"link":"oppi://models","server":"\#(serverId)"}"#
        let list = #"{"link":"oppi://sessions?workspace=ws-1","server":"\#(serverId)"}"#
        func leaf(_ id: String, _ stack: String) -> String {
            #"{"leaf":{"id":"\#(id)","origin":"split","stack":[\#(stack)]}}"#
        }
        func archive(_ root: String, recency: String) -> Data {
            Data(#"{"chatScroll":{},"collapsed":{},"focus":"leaf-1","recency":[\#(recency)],"root":\#(root),"v":1}"#.utf8)
        }
        let split = #"{"axis":"row","children":[\#(leaf("leaf-1", list + "," + page)),\#(leaf("leaf-2", page))],"weights":[0.5,0.5]}"#
        let store = try makeStore()
        store.defaults.set(archive(split, recency: #""leaf-1","leaf-2""#), forKey: PaneTreeStore.key(forScene: "scene-page"))
        store.defaults.set(archive(leaf("leaf-1", page), recency: #""leaf-1""#), forKey: PaneTreeStore.key(forScene: "scene-only-page"))

        let listed = try await makeRoot(sessions: [])
        listed.navigation.panes.connect(scene: "scene-page", store: store)
        listed.navigation.panes.restore(navigation: listed.navigation, coordinator: listed.coordinator)
        #expect(listed.navigation.mainPaneRoute == PaneStack(
            place: .sessions(WorkspaceNavTarget(serverId: serverId, workspace: workspace))
        ))
        #expect(listed.navigation.panes.tree.leaves.map(\.id) == [id("leaf-1")])

        let empty = try await makeRoot(sessions: [])
        empty.navigation.panes.connect(scene: "scene-only-page", store: store)
        empty.navigation.panes.restore(navigation: empty.navigation, coordinator: empty.coordinator)
        #expect(empty.navigation.showsAllSessionsRoot)
        #expect(empty.navigation.panes.tree.leaves.count == 1)
    }

    /// A restore the app did not survive (the mark is still set at launch)
    /// is not tried again: the window starts on the list, and the trees go.
    @Test func aRestoreTheAppDidNotSurviveIsNotTriedAgain() async throws {
        let store = try makeStore()
        let root = try await makeRoot(sessions: [session("s-1")])
        showChat("s-1", in: root.navigation)
        save(root.navigation.panes, scene: "scene-d", store: store)
        store.markRestoring(true, scene: "scene-d")

        let after = try await makeRoot(sessions: [session("s-1")])
        after.navigation.panes.connect(scene: "scene-d", store: store)
        after.navigation.panes.restore(navigation: after.navigation, coordinator: after.coordinator)
        #expect(after.navigation.workspaceStackRouteElements.isEmpty)
        #expect(store.load(scene: "scene-d") == nil)
        #expect(!store.lastRestoreWasInterrupted(scene: "scene-d"))
    }

    /// The crash mark is one window's: a restore that did not survive in one
    /// scene costs another scene nothing, and a discarded scene leaves no mark.
    @Test func aRestoreTheAppDidNotSurviveCostsOnlyItsOwnScene() async throws {
        let store = try makeStore()
        let root = try await makeRoot(sessions: [session("s-1"), session("s-2")])
        showChat("s-1", in: root.navigation)
        save(root.navigation.panes, scene: "scene-crashed", store: store)
        showChat("s-2", in: root.navigation)
        save(root.navigation.panes, scene: "scene-other", store: store)
        store.markRestoring(true, scene: "scene-crashed")

        let after = try await makeRoot(sessions: [session("s-1"), session("s-2")])
        after.navigation.panes.connect(scene: "scene-other", store: store)
        after.navigation.panes.restore(navigation: after.navigation, coordinator: after.coordinator)
        #expect(after.navigation.workspaceStackRouteElements == chatInWorkspace("s-2"))
        #expect(store.lastRestoreWasInterrupted(scene: "scene-crashed"))

        store.discard(scenes: ["scene-crashed"])
        #expect(!store.lastRestoreWasInterrupted(scene: "scene-crashed"))
    }

    /// B2: under App Lock a restore mounts nothing behind the cover; the saved
    /// screens open once the app unlocks.
    @Test func aRestoreUnderAppLockWaitsForUnlock() async throws {
        let store = try makeStore()
        let before = try await makeRoot(sessions: [session("s-1")])
        showChat("s-1", in: before.navigation)
        save(before.navigation.panes, scene: "scene-locked", store: store)

        let lockSuite = "PaneRestorationTests.lock.\(UUID().uuidString)"
        let lockDefaults = try #require(UserDefaults(suiteName: lockSuite))
        defer { lockDefaults.removePersistentDomain(forName: lockSuite) }
        AppLockSettings.setTimeout(.immediately, in: lockDefaults)
        let appLock = AppLockService(
            defaults: lockDefaults,
            availability: { .available },
            method: { .faceID },
            authenticator: { _, _ in .success },
            didTurnOn: {},
            isProtectedDataAvailable: { true }
        )
        #expect(appLock.isLocked, "App Lock on starts locked, as a cold launch does")

        let after = try await makeRoot(sessions: [session("s-1")])
        after.navigation.panes.connect(scene: "scene-locked", store: store)
        after.navigation.panes.restore(navigation: after.navigation, coordinator: after.coordinator, appLock: appLock)
        let mountedWhileLocked = await waitForMainActorCondition(timeout: .milliseconds(300)) {
            !after.navigation.workspaceStackRouteElements.isEmpty
        }
        #expect(!mountedWhileLocked, "nothing mounts behind the cover")

        #expect(await appLock.unlock())
        let restored = await waitForMainActorCondition(timeout: .seconds(3)) {
            after.navigation.workspaceStackRouteElements == chatInWorkspace("s-1")
        }
        #expect(restored, "the saved chat opens once unlocked")
    }

    /// X1 against X4: a session on a second, non-active server is asked of
    /// that server, not the active one, so the active server's "not found"
    /// never calls it missing; it opens once its own server answers.
    @Test func aSessionIsLookedUpOnItsOwnServer() async throws {
        let root = try await makeTestTwoServerRoot(firstId: "sha256:first", otherId: "sha256:other")
        var asked: [String] = []
        root.coordinator._getSessionRecordForTesting = { serverId, id in
            asked.append(serverId)
            guard serverId == "sha256:other" else { throw APIError.server(status: 404, message: "not found") }
            return makeTestSession(id: id, workspaceId: "ws-other")
        }
        let entry = PaneStackEntry(serverId: "sha256:other", route: .session("s-elsewhere"))
        root.navigation.open(.page(.entry(entry)))
        let screen = PaneLeafStateViewController(entry: entry, root: root)
        let window = try makeWindow()
        window.rootViewController = screen
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        screen.updatePropertiesIfNeeded()

        let opened = await waitForMainActorCondition(timeout: .seconds(3)) {
            screen.updatePropertiesIfNeeded()
            return root.navigation.workspaceStackRouteElements == [
                .session(WorkspaceSessionNavTarget(serverId: "sha256:other", sessionId: "s-elsewhere", workspaceId: "ws-other")),
            ]
        }
        #expect(opened, "the session on its own server opened; shown: \(String(describing: screen.shownState))")
        #expect(asked == ["sha256:other"], "only the entry's server was asked")
    }

    /// X8: every server a window newly chooses is recorded, for launch and
    /// App Intents; a leaf bringing its own server forward is not a choice.
    @Test func eachServerTheWindowChoosesIsRecorded() async throws {
        let root = try await makeTestTwoServerRoot(firstId: "sha256:first", otherId: "sha256:other")
        var recorded: [String] = []
        root.navigation.app.onServerChosen = { recorded.append($0) }
        #expect(root.navigation.chooseServer("sha256:other", coordinator: root.coordinator))
        #expect(root.navigation.chooseServer("sha256:other", coordinator: root.coordinator))
        #expect(root.coordinator.restoreActiveServer("sha256:first"))
        #expect(recorded == ["sha256:other"])
    }

    /// X8: launch opens the server last made active, as the preference holds
    /// it; once that server is removed, the first paired one.
    @Test func launchPicksTheLastActiveServer() async throws {
        let suite = "PaneRestorationTests.lastActive.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = try await makeTestTwoServerRoot(firstId: "sha256:first", otherId: "sha256:other")
        root.navigation.app.onServerChosen = { AppPreferences.LastActiveServer.set($0, in: defaults) }
        #expect(root.navigation.chooseServer("sha256:other", coordinator: root.coordinator))

        let servers = root.coordinator.serverStore.servers
        let lastActive = AppPreferences.LastActiveServer.id(in: defaults)
        #expect(AppLaunchPairingPolicy.launchServer(lastActiveId: lastActive, servers: servers)?.id == "sha256:other")

        let remaining = servers.filter { $0.id != "sha256:other" }
        #expect(AppLaunchPairingPolicy.launchServer(lastActiveId: lastActive, servers: remaining)?.id == "sha256:first")
        #expect(AppLaunchPairingPolicy.launchServer(lastActiveId: lastActive, servers: []) == nil)
    }

    /// Every leaf has a route: the main leaf's place and screens in `stacks`,
    /// which the shell shows, and a split leaf's entry in `tree`, which its
    /// own screen builds from. Saving writes each leaf's stack from its route,
    /// and a utility place keeps `.local("screen")` in both `entries(of:)` and
    /// `topEntry(of:)`.
    @Test func everyLeafSavesItsOwnRoute() async throws {
        let root = try await makeRoot(sessions: [session("s-1")])
        showChat("s-1", in: root.navigation)
        let panes = root.navigation.panes
        let files = PaneStackEntry(serverId: serverId, route: .files(workspace: "ws-1", path: "Sources"))
        let side = try #require(panes.split(panes.mainLeafID, edge: .right, showing: .entry(files)))

        let expectedMain = PaneStack(
            place: .sessions(WorkspaceNavTarget(serverId: serverId, workspace: workspace)),
            stack: [.session(WorkspaceSessionNavTarget(serverId: serverId, sessionId: "s-1", workspaceId: "ws-1"))]
        )
        #expect(panes.stacks[panes.mainLeafID] == expectedMain)
        #expect(root.navigation.mainPaneRoute == expectedMain)
        #expect(panes.topEntry(of: side) == files)

        let saved = panes.layout(rootServerId: serverId)
        #expect(saved.leaf(panes.mainLeafID)?.stack.map(\.route) == [.sessions(workspace: "ws-1"), .session("s-1")])
        #expect(saved.leaf(side)?.stack == [files])

        // A utility place ends in `.local("screen")` in both `layout` and `topEntry`.
        panes.restore(navigation: root.navigation, coordinator: root.coordinator, applying: false)
        root.navigation.mainPaneRoute = PaneStack(place: .utility(.appSettings))
        let utilityLayout = panes.layout(rootServerId: serverId)
        let expectedLocal = PaneStackEntry(serverId: serverId, route: .local(PaneLocalToken(raw: "screen")))
        #expect(panes.topEntry(of: panes.mainLeafID) == expectedLocal)
        #expect(utilityLayout.leaf(panes.mainLeafID)?.stack.last == expectedLocal)
    }

    /// Restoring scrubs the main leaf's restored stack out of `tree` so `tree`
    /// never carries a stale copy after navigating away: `PaneOpenChoices.takesFile`
    /// still targets the main pane.
    @Test func restoringScrubsMainLeafStackFromTree() async throws {
        let browser = PaneStackEntry(serverId: serverId, route: .browser(try #require(URL(string: "https://example.com"))))
        let sideEntry = PaneStackEntry(serverId: serverId, route: .files(workspace: "ws-1", path: nil))

        for (name, restoredEntry) in [("browser", browser)] {
            let store = try makeStore()
            let main = PaneLeaf(
                id: id("leaf-1"), name: nil,
                stack: [PaneStackEntry(serverId: serverId, route: .sessions(workspace: "ws-1")), restoredEntry],
                attachedTo: nil, origin: .split
            )
            let side = PaneLeaf(id: id("leaf-2"), name: nil, stack: [sideEntry], attachedTo: nil, origin: .split)
            let layout = PaneLayout(
                root: .split(axis: .row, children: [.leaf(main), .leaf(side)], weights: [0.5, 0.5]),
                focus: main.id, recency: [main.id, side.id]
            )
            store.save(PaneLayoutArchive(restorable: layout), scene: "scene-scrub-\(name)")

            let root = try await makeRoot(sessions: [])
            let panes = root.navigation.panes
            let prefSuite = "PaneRestorationTests.scrub.\(UUID().uuidString)"
            let prefDefaults = try #require(UserDefaults(suiteName: prefSuite))
            defer { prefDefaults.removePersistentDomain(forName: prefSuite) }
            panes.preferences = prefDefaults
            panes.connect(scene: "scene-scrub-\(name)", store: store)
            panes.restore(navigation: root.navigation, coordinator: root.coordinator)

            // Navigate away on the main pane.
            root.navigation.open(.place(.allSessions))
            let mainLeaf = try #require(panes.cellLayout.leaf(panes.mainLeafID))
            #expect(mainLeaf.stack.last?.route == .sessions(workspace: nil), "main.stack was scrubbed for \(name)")
            #expect(PaneOpenChoices.takesFile(panes.stack(of: panes.mainLeafID)?.top), "takesFile targets the main pane after \(name)")

            let host = PaneTestHost(width: 1133, height: 744, inNavigation: true, scenePanes: panes)
            defer { host.hide() }
            let choices = try #require(host.panes.openChoices(from: side.id))
            #expect(choices.targets.map(\.id).contains(panes.mainLeafID), "Open in Pane targets main after \(name)")
        }
    }

    /// A deferred restore (after App Lock unlock) writes the main route through
    /// `SceneNavigation.mainPaneRoute`. The sidebar choice made on All Sessions
    /// belongs to that screen, so the restored place derives its own.
    @Test func aDeferredRestoreClearsPreExistingSidebarChoice() async throws {
        let store = try makeStore()
        let before = try await makeRoot(sessions: [])
        before.navigation.mainPaneRoute = PaneStack(
            place: .sessions(WorkspaceNavTarget(serverId: serverId, workspace: workspace))
        )
        save(before.navigation.panes, scene: "scene-deferred-sidebar", store: store)

        let lockSuite = "PaneRestorationTests.lockSidebar.\(UUID().uuidString)"
        let lockDefaults = try #require(UserDefaults(suiteName: lockSuite))
        defer { lockDefaults.removePersistentDomain(forName: lockSuite) }
        AppLockSettings.setTimeout(.immediately, in: lockDefaults)
        let appLock = AppLockService(
            defaults: lockDefaults,
            availability: { .available },
            method: { .faceID },
            authenticator: { _, _ in .success },
            didTurnOn: {},
            isProtectedDataAvailable: { true }
        )
        #expect(appLock.isLocked)

        let after = try await makeRoot(sessions: [])
        after.navigation.setWorkspaceNavigationPresentation(.split)
        after.navigation.splitColumnVisibility = .detailOnly
        #expect(after.navigation.splitColumnVisibility == .detailOnly, "pre-existing sidebarChoice overrides .allSessions")

        after.navigation.panes.connect(scene: "scene-deferred-sidebar", store: store)
        after.navigation.panes.restore(navigation: after.navigation, coordinator: after.coordinator, appLock: appLock)
        #expect(await appLock.unlock())

        let restored = await waitForMainActorCondition(timeout: .seconds(3)) {
            after.navigation.workspaceStackRouteElements == [
                .workspace(WorkspaceNavTarget(serverId: serverId, workspace: workspace)),
            ]
        }
        #expect(restored)
        #expect(after.navigation.splitColumnVisibility == .all, "deferred restore cleared sidebarChoice")
    }

    /// The tree `main` (98d8ead12) wrote for a workspace list with a Files
    /// pane beside it still restores here and saves back as the same bytes:
    /// a tree on a device survives the change to per-leaf routes, and nothing
    /// an older build decodes moves. The fixture is an archive that commit's
    /// own save path produced.
    @Test func anArchiveWrittenBeforePerLeafRoutesSavesBackUnchanged() async throws {
        let written = try Data(contentsOf: TestFixtures.url("pane-archive-split-panes.json"))
        #expect(PaneLayoutArchive.decode(written) != nil, "the fixture decodes")

        let store = try makeStore()
        store.defaults.set(written, forKey: PaneTreeStore.key(forScene: "scene-archive"))
        let root = try await makeRoot(sessions: [])
        root.navigation.panes.connect(scene: "scene-archive", store: store)
        root.navigation.panes.restore(navigation: root.navigation, coordinator: root.coordinator)
        #expect(root.navigation.workspaceStackRouteElements == [
            .workspace(WorkspaceNavTarget(serverId: serverId, workspace: workspace)),
        ])

        root.navigation.panes.flush()
        let saved = try #require(store.defaults.data(forKey: PaneTreeStore.key(forScene: "scene-archive")))
        #expect(saved == written, """
            re-saved as \(String(decoding: saved, as: UTF8.self))
            instead of \(String(decoding: written, as: UTF8.self))
            """)
    }

    /// The tree `main` (98d8ead12) wrote with pushed screens on the main leaf
    /// (a workspace file, an unresolvable session entry, and a live chat with
    /// scroll state) plus a collapsed split pane restores its full stack and
    /// saves back byte-for-byte unchanged.
    @Test func anArchiveWithAPushedMainStackSavesBackUnchanged() async throws {
        let written = try Data(contentsOf: TestFixtures.url("pane-archive-main-stack.json"))
        #expect(PaneLayoutArchive.decode(written) != nil, "the fixture decodes")

        let store = try makeStore()
        store.defaults.set(written, forKey: PaneTreeStore.key(forScene: "scene-main-stack"))
        let root = try await makeRoot(sessions: [session("s-1")])
        root.navigation.panes.connect(scene: "scene-main-stack", store: store)
        root.navigation.panes.restore(navigation: root.navigation, coordinator: root.coordinator)

        #expect(root.navigation.panes.mainLeafID == id("leaf-1"))
        #expect(root.navigation.mainPaneRoute == PaneStack(
            place: .sessions(WorkspaceNavTarget(serverId: serverId, workspace: workspace)),
            stack: [
                .linkedFile(.workspaceFile(
                    serverId: serverId, workspaceId: "ws-1", worktreeId: nil,
                    path: "Sources/App.swift", lineAnchor: SourceLineAnchor(startLine: 12, endLine: 12)
                )),
                .entry(PaneStackEntry(serverId: serverId, route: .session("s-offline"))),
                .session(WorkspaceSessionNavTarget(serverId: serverId, sessionId: "s-1", workspaceId: "ws-1")),
            ]
        ))
        #expect(root.navigation.panes.collapsedCells == [id("leaf-2")])

        root.navigation.panes.flush()
        let saved = try #require(store.defaults.data(forKey: PaneTreeStore.key(forScene: "scene-main-stack")))
        #expect(saved == written, """
            re-saved as \(String(decoding: saved, as: UTF8.self))
            instead of \(String(decoding: written, as: UTF8.self))
            """)
        #expect(root.navigation.panes.takeRestoredScroll(for: "s-1") == PaneChatScroll(sessionId: "s-1", itemId: "item-9", relativeY: 0.25))
    }

    /// The tree `main` (34c3ee195) wrote for three leaves: a workspace's list
    /// with a folder page and its chat, the folder a file was pushed from, and
    /// the workspace's Git a commit was pushed from. A side pane saved only the
    /// page it was opened with, because what was pushed inside it lived in UIKit
    /// alone. This build makes each side pane a route, restores all three, and
    /// saves the same bytes back.
    ///
    /// The bytes are the encoder's own, not hand-written: `PaneLayoutArchive`
    /// and `PaneLayout` are byte-identical to `34c3ee195`
    /// (`git diff 34c3ee195 -- OppiCore/Panes` is empty), so the file is
    /// generated by running this suite with `OPPI_PRINT_PANE_FIXTURE=1` and
    /// saving the printed JSON, which
    /// `theSidePanesFixtureIsWhatTheEncoderWrites` checks on every run.
    @Test func anArchiveMainWroteForSidePanesSavesBackUnchanged() async throws {
        let written = try Data(contentsOf: TestFixtures.url("pane-archive-side-panes.json"))
        #expect(PaneLayoutArchive.decode(written) != nil, "the fixture decodes")

        let store = try makeStore()
        store.defaults.set(written, forKey: PaneTreeStore.key(forScene: "scene-side-panes"))
        let root = try await makeRoot(sessions: [session("s-1")])
        let panes = root.navigation.panes
        panes.connect(scene: "scene-side-panes", store: store)
        panes.restore(navigation: root.navigation, coordinator: root.coordinator)

        #expect(panes.mainLeafID == id("leaf-1"))
        #expect(root.navigation.mainPaneRoute == PaneStack(
            place: .sessions(WorkspaceNavTarget(serverId: serverId, workspace: workspace)),
            stack: [
                .fileBrowser(FileBrowserNavTarget(serverId: serverId, workspaceId: "ws-1", path: "Sources/")),
                .session(WorkspaceSessionNavTarget(serverId: serverId, sessionId: "s-1", workspaceId: "ws-1")),
            ]
        ))
        #expect(panes.stack(of: id("leaf-2"))?.top == .fileBrowser(FileBrowserNavTarget(
            serverId: serverId, workspaceId: "ws-1", path: "Sources/"
        )))
        #expect(panes.stack(of: id("leaf-3"))?.top == .entry(PaneStackEntry(
            serverId: serverId, route: .git(workspace: "ws-1", worktree: nil)
        )))

        panes.flush()
        let saved = try #require(store.defaults.data(forKey: PaneTreeStore.key(forScene: "scene-side-panes")))
        #expect(saved == written, """
            re-saved as \(String(decoding: saved, as: UTF8.self))
            instead of \(String(decoding: written, as: UTF8.self))
            """)
    }

    /// A leaf state's content takes that entry's own place in the leaf's route:
    /// the pages under it stay, and so do the pages over it (`ScenePanes.replace`).
    @Test func aLeavesEntryTakesItsOwnPlaceInTheRoute() async throws {
        let root = try await makeRoot(sessions: [])
        let panes = root.navigation.panes
        let folder = PaneStackEntry(serverId: serverId, route: .files(workspace: "ws-1", path: "Sources"))
        let late = PaneStackEntry(serverId: serverId, route: .session("s-late"))
        let over = PaneStackEntry(serverId: serverId, route: .file(.workspace(id: "ws-1", worktree: nil), path: "README.md", line: nil))
        let side = try #require(panes.split(panes.mainLeafID, edge: .right, showing: .entry(folder)))
        panes.setStack(PaneStack(stack: [.entry(folder), .entry(late), .entry(over)]), for: side)

        let opened = WorkspaceStackRouteElement.session(
            WorkspaceSessionNavTarget(serverId: serverId, sessionId: "s-late", workspaceId: "ws-1")
        )
        panes.replace(late, with: opened, in: side)

        #expect(panes.stack(of: side)?.stack == [.entry(folder), opened, .entry(over)], """
            the entry's place is its own: \(String(describing: panes.stack(of: side)))
            """)
    }

    /// Close on a page pushed over a side pane's root pops that page, and only a
    /// root's Close closes the pane.
    @Test func closeOnAPushedPagePopsItInsteadOfClosingThePane() async throws {
        let root = try await makeRoot(sessions: [])
        let panes = root.navigation.panes
        let folder = PaneStackEntry(serverId: serverId, route: .files(workspace: "ws-1", path: nil))
        let side = try #require(panes.split(panes.mainLeafID, edge: .right, showing: .entry(folder)))
        let missing = PaneStackEntry(serverId: serverId, route: .session("s-gone"))
        panes.show(PaneStackEntry(serverId: serverId, route: .files(workspace: "ws-1", path: "Sources")), in: side)
        panes.setStack(PaneStack(stack: [.entry(folder), .entry(missing)]), for: side)
        let host = PaneTestHost(width: 1133, height: 744, inNavigation: true, scenePanes: panes)
        defer { host.hide() }

        let leaf = try #require(host.panes.splitLeaves[side]?.controller)
        let state = try #require(leaf.viewControllers.compactMap { $0 as? PaneLeafStateViewController }
            .first { $0.entry == missing })
        host.act { state.onClose?() }

        #expect(panes.stack(of: side)?.stack == [.entry(folder)], "the pushed page popped: \(String(describing: panes.stack(of: side)))")
    }

    /// A restored browser side pane mounts paused with no web view and its
    /// state view showing `paused`. Tapping Load Page unpauses it in place
    /// (keeping the same screen) and builds the web view.
    @Test func aRestoredBrowserPaneMountsPausedAndUnpausesInPlaceOnTap() async throws {
        let store = try makeStore()
        let url = try #require(URL(string: "https://pane-browser.invalid/restored"))
        let before = try await makeRoot(sessions: [session("s-1")])
        showChat("s-1", in: before.navigation)
        let saved = before.navigation.panes
        let page = try #require(saved.split(saved.mainLeafID, axis: .row))
        saved.show(PaneStackEntry(serverId: serverId, route: .browser(url)), in: page)
        save(saved, scene: "scene-browser-paused", store: store)

        let after = try await makeRoot(sessions: [session("s-1")])
        after.navigation.panes.connect(scene: "scene-browser-paused", store: store)
        after.navigation.panes.restore(navigation: after.navigation, coordinator: after.coordinator)
        let host = PaneTestHost(width: 1133, height: 744, inNavigation: true, scenePanes: after.navigation.panes)
        defer { host.hide() }

        let browser = try #require(host.panes.frontScreen(ofCell: page) as? BrowserPaneViewController)
        browser.updatePropertiesIfNeeded()
        let stateView = try #require(browser.view.subviews.first { $0.accessibilityIdentifier == "browser.state" } as? UIContentUnavailableView)
        #expect(browser.isPaused, "a restored browser pane starts paused")
        #expect(browser.webView == nil, "nothing loads until tapped")
        #expect(!stateView.isHidden)
        #expect(stateView.accessibilityValue == "paused")

        let config = try #require(stateView.configuration as? UIContentUnavailableConfiguration)
        host.act { config.buttonProperties.primaryAction?.performWithSender(nil, target: nil) }
        browser.updatePropertiesIfNeeded()

        #expect(host.panes.frontScreen(ofCell: page) === browser, "unpausing keeps the same browser screen")
        #expect(!browser.isPaused, "tapping Load Page unpauses the pane")
        #expect(browser.webView != nil, "the web view is created to load the page")
        #expect(after.navigation.panes.stack(of: page)?.top == .entry(PaneStackEntry(serverId: serverId, route: .browser(url))))
    }

    /// The side-panes fixture is what `PaneLayoutArchive.encoded()` writes for
    /// its window: the same encoder `34c3ee195` has, so the file is that build's
    /// archive and not a hand-written guess. With `OPPI_PRINT_PANE_FIXTURE=1` it
    /// prints the bytes to save.
    @Test func theSidePanesFixtureIsWhatTheEncoderWrites() throws {
        let workspace = makeTestWorkspace(id: "ws-1", name: "Oppi")
        func entry(_ route: PaneRoute) -> PaneStackEntry { PaneStackEntry(serverId: serverId, route: route) }
        func leaf(_ id: PaneID, _ stack: [PaneStackEntry]) -> PaneNode {
            .leaf(PaneLeaf(id: id, name: nil, stack: stack, attachedTo: nil, origin: .split))
        }
        let layout = PaneLayout(
            root: .split(axis: .row, children: [
                leaf(id("leaf-1"), [
                    entry(.sessions(workspace: workspace.id)),
                    entry(.files(workspace: workspace.id, path: "Sources")),
                    entry(.session("s-1")),
                ]),
                .split(axis: .column, children: [
                    leaf(id("leaf-2"), [entry(.files(workspace: workspace.id, path: "Sources"))]),
                    leaf(id("leaf-3"), [entry(.git(workspace: workspace.id, worktree: nil))]),
                ], weights: [0.5, 0.5]),
            ], weights: [0.6, 0.4]),
            focus: id("leaf-2"),
            recency: [id("leaf-2"), id("leaf-1"), id("leaf-3")]
        )
        let written = try #require(PaneLayoutArchive(restorable: layout)).encoded()
        if ProcessInfo.processInfo.environment["OPPI_PRINT_PANE_FIXTURE"] == "1" {
            print("PANE-FIXTURE:" + String(decoding: written, as: UTF8.self))
        }
        let tracked = try Data(contentsOf: TestFixtures.url("pane-archive-side-panes.json"))
        #expect(written == tracked, """
            the fixture is not what the encoder writes:
            \(String(decoding: written, as: UTF8.self))
            """)
    }

    /// A page opened over a side pane's own screen is part of the leaf's route,
    /// so it comes back after a relaunch with the page under it.
    @Test func aSidePanesPushedPageComesBackAfterRelaunch() async throws {
        let store = try makeStore()
        let before = try await makeRoot(sessions: [session("s-1")])
        let panes = before.navigation.panes
        panes.connect(scene: "scene-side-push", store: store)
        panes.restore(navigation: before.navigation, coordinator: before.coordinator)
        let folder = FileBrowserNavTarget(serverId: serverId, workspaceId: "ws-1", path: "Sources/")
        let side = try #require(panes.split(panes.mainLeafID, edge: .right, showing: .fileBrowser(folder)))
        let file = WorkspaceLinkedFileNavTarget.workspaceFile(
            serverId: serverId, workspaceId: "ws-1", path: "Sources/App.swift"
        )
        before.navigation.open(.page(.linkedFile(file)), from: .row(side))
        #expect(panes.stack(of: side)?.stack == [.fileBrowser(folder), .linkedFile(file)], "the file over the folder")
        panes.flush()

        let after = try await makeRoot(sessions: [session("s-1")])
        let restored = after.navigation.panes
        restored.connect(scene: "scene-side-push", store: store)
        restored.restore(navigation: after.navigation, coordinator: after.coordinator)
        #expect(restored.stack(of: side)?.stack == [.fileBrowser(folder), .linkedFile(file)], """
            restored \(String(describing: restored.stack(of: side)))
            """)
    }

    /// The tree `main` wrote for a chat with its Git panel beside it restores
    /// its chat, its panel, the panel's share and the chat's reading position,
    /// and saves back the same tree. The waiting panel returns with the lowest
    /// free leaf id (`leaf-0`: `ScenePanes.layout`), matching pre-N7a behavior,
    /// so only the waiting companion's id is normalised when comparing.
    @Test func anArchiveWrittenBeforePerLeafRoutesRestoresItsChatAndPanel() async throws {
        let written = try Data(contentsOf: TestFixtures.url("pane-archive-chat-and-panel.json"))
        let archive = try #require(PaneLayoutArchive.decode(written), "the fixture decodes")

        let store = try makeStore()
        store.defaults.set(written, forKey: PaneTreeStore.key(forScene: "scene-panel"))
        let root = try await makeRoot(sessions: [session("s-1")])
        root.navigation.panes.connect(scene: "scene-panel", store: store)
        root.navigation.panes.restore(navigation: root.navigation, coordinator: root.coordinator)

        #expect(root.navigation.workspaceStackRouteElements == chatInWorkspace("s-1"))
        #expect(root.navigation.panes.mainLeafID == id("leaf-1"))

        root.navigation.panes.flush()
        let savedData = try #require(store.defaults.data(forKey: PaneTreeStore.key(forScene: "scene-panel")))
        let saved = try #require(PaneLayoutArchive.decode(savedData))
        #expect(saved.chatScroll[id("leaf-1")] == PaneChatScroll(sessionId: "s-1", itemId: "item-9", relativeY: 0.25))
        #expect(try #require(saved.layout.leaves.first { $0.attachedTo != nil }).id == id("leaf-0"))
        #expect(try normalisingWaitingCompanion(saved, to: id("leaf-2")) == archive)
        // The chat opens its panel and its reading position as it shows.
        #expect(root.navigation.panes.takePendingPanel(for: "s-1") == .git(workspace: "ws-1", worktree: nil))
        #expect(root.navigation.panes.takeRestoredScroll(for: "s-1")?.itemId == "item-9")
    }

    /// `archive` with only its waiting attached companion renamed to `target`,
    /// keeping `mainLeafID` and `chatScroll` keys exact.
    private func normalisingWaitingCompanion(
        _ archive: PaneLayoutArchive,
        to target: PaneID
    ) throws -> PaneLayoutArchive {
        let layout = archive.layout
        let companion = try #require(layout.leaves.first { $0.attachedTo != nil })
        let from = companion.id
        func map(_ leafID: PaneID) -> PaneID { leafID == from ? target : leafID }
        var renamed = layout
        renamed.root = layout.root.mapLeaves { leaf in
            PaneLeaf(
                id: map(leaf.id), name: leaf.name, stack: leaf.stack,
                attachedTo: leaf.attachedTo, origin: leaf.origin
            )
        }
        renamed.focus = map(layout.focus)
        renamed.recency = layout.recency.map(map)
        renamed.zoomed = layout.zoomed.map(map)
        renamed.collapsed = Dictionary(uniqueKeysWithValues: layout.collapsed.map { (map($0.key), $0.value) })
        return try #require(PaneLayoutArchive(
            restorable: renamed,
            chatScroll: archive.chatScroll,
            companionShares: archive.companionShares
        ))
    }
}
