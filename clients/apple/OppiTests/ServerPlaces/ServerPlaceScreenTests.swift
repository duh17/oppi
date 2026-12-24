import Foundation
import Testing
import UIKit
@testable import Oppi

/// A place's page and the sidebar's tree over a scripted server.
@Suite("Server places on screen", .serialized)
@MainActor
struct ServerPlaceScreenTests {
    private static let serverId = "sha256:tree"
    private static let tree = #"{"places":[{"id":"o","title":"Orchard"},{"id":"g","parent":"o","title":"Greenhouse"},{"id":"w","title":"Website"}]}"#

    /// A page with `things` and `sessions`, as rows.
    private static func page(_ title: String, things: Int = 0, sessions: Int = 1) -> String {
        let things = (0..<things).map { #"{"kind":"item","id":"i\#($0)","title":"Thing \#($0)","place":"g","placeItem":"i\#($0)"}"# }
        let sessions = (0..<sessions).map { #"{"kind":"session","id":"s\#($0)","title":"Session \#($0)","at":\#(2000 + $0),"place":"g"}"# }
        return #"{"title":"\#(title)","sections":[{"id":"things","rows":[\#(things.joined(separator: ","))]},"#
            + #"{"id":"sessions","header":"Sessions","rows":[\#(sessions.joined(separator: ","))]}]}"#
    }

    private struct Fixture {
        let root: AppRootEnvironment
        let places: ScriptedPlaces
        let window: UIWindow
        let scope: TestURLProtocol.RouteScope

        @MainActor func show(_ screen: UIViewController) {
            window.rootViewController = UINavigationController(rootViewController: screen)
            window.makeKeyAndVisible()
        }

        @MainActor func end() {
            hideTestWindow(window)
            window.rootViewController = nil
            scope.end()
            UserDefaults.standard.removeObject(forKey: PluginScreenDeviceMemory.key(
                "folds", server: ServerPlaceScreenTests.serverId, entry: ServerPlaces.treeEntry, scope: "server"
            ))
        }
    }

    private func open(places offered: Bool = true) async throws -> Fixture {
        let scope = TestURLProtocol.routeScope { try mockJSONResponse(status: 404, json: "{}", for: $0) }
        let root = try await makeTestAppRoot(readyServerId: Self.serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        let places = ScriptedPlaces(on: connection)
        try places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.tree)
        if !offered { connection.serverCapabilities?.places = nil }
        let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        return Fixture(root: root, places: places, window: window, scope: scope)
    }

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10), predicate)
    }

    /// What shows: a list keeps the cells it took away, hidden.
    private static func views(in view: UIView) -> [UIView] {
        view.isHidden || view.alpha == 0 ? [] : [view] + view.subviews.flatMap(views)
    }

    /// The labels of what `prefix` names, from the top of the screen down.
    private func labels(_ prefix: String, in fixture: Fixture) -> [String] {
        Self.views(in: fixture.window)
            .filter { $0.accessibilityIdentifier?.hasPrefix(prefix) == true && !($0.accessibilityIdentifier?.hasSuffix(".fold") ?? false) }
            .sorted { $0.convert(CGPoint.zero, to: nil).y < $1.convert(CGPoint.zero, to: nil).y }
            .compactMap(\.accessibilityLabel)
    }

    @Test func theTreeStandsInForTheWorkspacesAndFollowsTheServer() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        fixture.show(WorkspaceSidebarViewController(root: fixture.root))
        #expect(await eventually { labels("workspace.project.", in: fixture) == ["Orchard", "Greenhouse", "Website"] })
        #expect(labels("workspace.sidebar.disclosure", in: fixture).isEmpty)
        #expect(labels("workspace.create", in: fixture) == ["Create New Project"])

        try fixture.places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, #"""
        {"places":[{"id":"w","title":"Website"},{"id":"g","parent":"w","title":"Glasshouse"},{"id":"o","title":"Orchard","archived":true}]}
        """#)
        #expect(await eventually { labels("workspace.project.", in: fixture) == ["Website", "Glasshouse"] })
        #expect(labels("workspace.archive", in: fixture) == ["Archived Projects"])
        // VoiceOver reaches the row and its fold.
        let spoken = Self.views(in: fixture.window).compactMap { ($0 as? SidebarListCell)?.accessibilityElements as? [UIView] }
            .map { $0.map(\.accessibilityIdentifier) }
        #expect(spoken.contains(["workspace.project.w", "workspace.project.w.fold"]))

        // An archived place opens too: its page says where it is.
        func row(_ id: String) -> SidebarRowElement? {
            Self.views(in: fixture.window).compactMap { $0 as? SidebarRowElement }.first { $0.accessibilityIdentifier == id }
        }
        row("workspace.archive")?.onActivate?()
        #expect(await eventually { row("workspace.project.o") != nil })
        row("workspace.project.o")?.sendActions(for: .touchUpInside)
        #expect(fixture.root.navigation.currentPlace == .utility(.serverPlace(.init(serverId: Self.serverId, placeId: "o"))))

        fixture.root.coordinator.connection(for: Self.serverId)?.serverCapabilities?.places = nil
        #expect(await eventually { labels("workspace.sidebar.disclosure", in: fixture) == ["Workspaces"] })
        #expect(labels("workspace.project.", in: fixture).isEmpty)
        #expect(labels("workspace.create", in: fixture) == ["Create New Workspace"])
        #expect(await eventually { fixture.places.watched.isEmpty })
    }

    @Test func aServerWithoutPlacesShowsWorkspacesAndAsksForNoTree() async throws {
        let fixture = try await open(places: false)
        defer { fixture.end() }
        fixture.show(WorkspaceSidebarViewController(root: fixture.root))
        #expect(await eventually { labels("workspace.sidebar.disclosure", in: fixture) == ["Workspaces"] })
        #expect(labels("workspace.create", in: fixture) == ["Create New Workspace"])
        #expect(fixture.places.watched.isEmpty)
    }

    private static let row = "screen.oppi.place.page.g."

    @Test func anOpenPlaceFollowsItsNameAndPlaceAndSaysWhenItIsGone() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Greenhouse", things: 3))
        let screen = ServerPlaceViewController(target: .init(serverId: Self.serverId, placeId: "g"), root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { screen.navigationItem.titleView?.accessibilityLabel == "Greenhouse, inside Orchard" })
        func things() -> [String] { labels(Self.row + "things.", in: fixture) }
        #expect(await eventually { things() == ["Thing 0", "Thing 1", "Thing 2"] })
        let drawn = screen.content

        try fixture.places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, #"{"places":[{"id":"w","title":"Website"},{"id":"g","parent":"w","title":"Glasshouse"}]}"#)
        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Glasshouse", things: 2))
        #expect(await eventually { screen.navigationItem.titleView?.accessibilityLabel == "Glasshouse, inside Website" && things().count == 2 })
        #expect(screen.content === drawn, "a new value is drawn in place")
        try fixture.places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, #"{"places":[{"id":"g","title":"Glasshouse"}]}"#)
        #expect(await eventually { screen.navigationItem.titleView == nil && screen.navigationItem.title == "Glasshouse" })

        fixture.places.end(ServerPlaces.placeEntry, "g")
        #expect(await eventually {
            let state = screen.contentUnavailableConfiguration as? UIContentUnavailableConfiguration
            return state?.text == "No Longer Here" && state?.button.title == "Go Back"
        })
        #expect(screen.toolbarItems?.isEmpty == true)

        // Archived, not deleted: it says so, and restoring it brings the page back by itself.
        try fixture.places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, #"{"places":[{"id":"g","title":"Glasshouse","archived":true}]}"#)
        #expect(await eventually {
            let state = screen.contentUnavailableConfiguration as? UIContentUnavailableConfiguration
            return state?.text == "In the Archive" && state?.secondaryText == ServerPlaceWords.archived
        })
        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Glasshouse", things: 1))
        try fixture.places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.tree)
        #expect(await eventually { screen.contentUnavailableConfiguration == nil && things().count == 1 })
        #expect(screen.toolbarItems?.isEmpty == false)
    }

    /// The page keeps what it showed and says so; coming back to it asks the server again.
    @Test func aRefusedPageIsWatchedAgainAfterAScreenAboveItWent() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        fixture.root.coordinator.connection(for: Self.serverId)?.appEventStreamTransportState = .connected
        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Greenhouse", things: 1))
        let screen = ServerPlaceViewController(target: .init(serverId: Self.serverId, placeId: "g"), root: fixture.root)
        fixture.show(screen)
        func things() -> Int { labels(Self.row + "things.", in: fixture).count }
        #expect(await eventually { things() == 1 && labels("serverPlace.notice", in: fixture).isEmpty })
        fixture.places.refuse(ServerPlaces.placeEntry, "g", "Reloading")
        let stack = try #require(screen.navigationController)
        #expect(await eventually { labels("serverPlace.notice", in: fixture).first?.contains("Tap to retry.") == true })
        #expect(things() == 1)
        #expect(await eventually { screen.content?.additionalSafeAreaInsets.bottom ?? 0 > 30 }, "the last row scrolls clear of the line")
        stack.pushViewController(UIViewController(), animated: false)
        #expect(await eventually { !fixture.places.watched.contains("oppi.place.page/g") })
        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Greenhouse", things: 3))
        stack.popViewController(animated: false)
        #expect(await eventually { things() == 3 && labels("serverPlace.notice", in: fixture).isEmpty })
        #expect(await eventually { screen.content?.additionalSafeAreaInsets.bottom == 0 })
    }

    /// It has the tree, and calls the page it does not know gone.
    @Test func aComputerFromBeforeThePageIsAskedToUpdate() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let connection = try #require(fixture.root.coordinator.connection(for: Self.serverId))
        connection.serverCapabilities?.places = .init(version: 1)
        let screen = ServerPlaceViewController(target: .init(serverId: Self.serverId, placeId: "g"), root: fixture.root)
        fixture.show(screen)
        #expect(await eventually {
            (screen.contentUnavailableConfiguration as? UIContentUnavailableConfiguration)?.text == "Update Oppi on Your Computer"
        })
        #expect(!fixture.places.watched.contains("oppi.place.page/g"))
        // Updated, it draws the page by itself.
        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Greenhouse", things: 2))
        connection.serverCapabilities?.places = .init(version: 2)
        #expect(await eventually { screen.contentUnavailableConfiguration == nil && labels(Self.row + "things.", in: fixture).count == 2 })
    }

    /// The rows stay, under the line that leads to pairing again.
    @Test func aRefusedPairingKeepsTheRowsAndSaysSo() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Greenhouse", things: 2))
        fixture.show(ServerPlaceViewController(target: .init(serverId: Self.serverId, placeId: "g"), root: fixture.root))
        #expect(await eventually { labels(Self.row + "things.", in: fixture).count == 2 })
        fixture.root.coordinator.connection(for: Self.serverId)?.devicePairing = .rejected
        #expect(await eventually { labels("serverPlace.notice", in: fixture) == [DevicePairingState.unpairedTitle(serverName: "Ready")] })
        #expect(labels(Self.row + "things.", in: fixture).count == 2)
    }

    /// The server restores by listing the session as new; a late word about a deleted one stays unheard.
    @Test func aSessionRestoredFromTheArchiveIsListedAgain() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let connection = try #require(fixture.root.coordinator.connection(for: Self.serverId))
        func hear(_ type: String) throws {
            let summary = #"{"id":"s","workspaceId":"g","name":"S","status":"ready","createdAt":1000,"lastActivity":2000,"messageCount":1,"tokens":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0},"cost":0}"#
            let event = #"{"type":"\#(type)","sessionId":"s","workspaceId":"g","emittedAt":1,"summary":\#(summary)}"#
            connection.handleAppEvent(try JSONDecoder().decode(AppEventMessage.self, from: Data(event.utf8)))
        }
        try hear("session_created")
        #expect(connection.sessionStore.session(id: "s") != nil)
        try hear("session_deleted")
        try hear("session_summary")
        #expect(connection.sessionStore.session(id: "s") == nil)
        try hear("session_created")
        #expect(connection.sessionStore.session(id: "s") != nil)
    }

    @Test func aWorkspacesOwnListArchivesWhereTheServerHasPlaces() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let list = WorkspaceDetailViewController(
            root: fixture.root, target: .init(serverId: Self.serverId, workspace: makeTestWorkspace(id: "g", name: "Greenhouse"))
        )
        list.connection = fixture.root.coordinator.connection(for: Self.serverId)
        #expect(list.rowActions.archive(makeTestSession(id: "s")) != nil)
        list.connection?.serverCapabilities?.places = nil
        #expect(list.rowActions.archive(makeTestSession(id: "s")) == nil)
    }

    @Test func aSessionWhereTheServerHasPlacesIsArchivedNotStoppedOrDeleted() {
        func titles(_ actions: SessionListRowActions, _ session: Session) -> [String] {
            func leaves(_ element: UIMenuElement) -> [String] { (element as? UIMenu)?.children.flatMap(leaves) ?? [element.title] }
            return leaves(SessionListRowMenus.menu(for: session, actions: actions, in: UIView()))
        }
        for status in [SessionStatus.ready, .busy, .stopped] {
            let session = makeTestSession(id: "s", name: "S", status: status)
            var actions = SessionListRowActions(open: { _ in }, delete: { _ in {} }, lockTarget: { _ in nil })
            #expect(!titles(actions, session).contains("Archive"))
            actions.archive = { _ in {} }
            #expect(titles(actions, session) == ["Open", "Copy Session ID", "Archive"])
            let swipe = SessionListRowMenus.trailingSwipe(for: session, actions: actions, palette: ThemeID.dark.palette)
            #expect(swipe.actions.first?.title == "Archive" && !swipe.performsFirstActionWithFullSwipe)
        }
    }

    /// A last role lost ends the pages; given back, nothing says so.
    @Test func whatIsGoneIsAskedForAgainAsTheAppComesToTheFront() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        fixture.show(WorkspaceSidebarViewController(root: fixture.root))
        #expect(await eventually { !labels("workspace.project.", in: fixture).isEmpty })
        fixture.places.end(ServerPlaces.treeEntry, ServerPlaces.treePage)
        #expect(await eventually { labels("workspace.project.", in: fixture).isEmpty })
        try fixture.places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.tree)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        #expect(await eventually { labels("workspace.project.", in: fixture) == ["Orchard", "Greenhouse", "Website"] })
    }

    @Test func aPlaceStartsItsSessionsInItself() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Greenhouse"))
        let screen = ServerPlaceViewController(target: .init(serverId: Self.serverId, placeId: "g"), root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { screen.toolbarItems?.isEmpty == false })
        let capsule = try #require(screen.toolbarItems?.compactMap { $0.customView as? SessionInboxMessageCapsule }.first)
        capsule.sendActions(for: .touchUpInside)
        let start = try #require(fixture.root.navigation.pendingQuickSessionStart)
        #expect(start.context?.workspaceId == "g" && start.context?.serverId == Self.serverId)
    }

    @Test func aPlaceShowsAndHidesFilesAndGitButtonsBySurfaceFlags() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let connection = try #require(fixture.root.coordinator.connection(for: Self.serverId))
        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Greenhouse"))

        // Start with files=false, hostFiles=false, git=false (neither button shown).
        connection.serverCapabilities?.surfaces = .init(
            version: 1, agents: false, extensions: false, pairingApprovals: true,
            git: false, serverSettings: false, files: false, hostFiles: false
        )
        let screen = ServerPlaceViewController(target: .init(serverId: Self.serverId, placeId: "g"), root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { screen.toolbarItems?.isEmpty == false })

        func hasFilesButton() -> Bool {
            screen.toolbarItems?.contains { $0.accessibilityIdentifier == "workspace.files.open" } == true
        }
        func hasGitButton() -> Bool {
            let navItems = screen.navigationItem.trailingItemGroups.flatMap(\.barButtonItems)
            return navItems.contains { $0.accessibilityIdentifier == "serverPlace.git" }
        }
        #expect(!hasFilesButton())
        #expect(!hasGitButton())
        #expect(!connection.offersHostFiles)

        // Turn files=true while keeping hostFiles=false and git=false (Pi Roam step 1):
        // Files shows, Git stays hidden, and host files stay off.
        connection.serverCapabilities?.surfaces?.files = true
        #expect(await eventually { hasFilesButton() })
        #expect(!hasGitButton())
        #expect(!connection.offersHostFiles)

        // Tapping Files opens the project's file browser.
        let filesItem = try #require(screen.toolbarItems?.first { $0.accessibilityIdentifier == "workspace.files.open" })
        if let action = filesItem.primaryAction {
            action.performWithSender(filesItem, target: nil)
        } else if let target = filesItem.target, let sel = filesItem.action {
            _ = target.perform(sel, with: filesItem)
        }
        let openedBrowser = fixture.root.navigation.workspaceStackRouteElements.compactMap { element -> FileBrowserNavTarget? in
            if case .fileBrowser(let target) = element { return target }
            return nil
        }.last
        #expect(openedBrowser == FileBrowserNavTarget(serverId: Self.serverId, workspaceId: "g", path: ""))

        // Turn git=true: Git button appears.
        connection.serverCapabilities?.surfaces = .init(
            version: 1, agents: false, extensions: false, pairingApprovals: true,
            git: true, serverSettings: false, files: true, hostFiles: false
        )
        #expect(await eventually { hasGitButton() })
    }
}
