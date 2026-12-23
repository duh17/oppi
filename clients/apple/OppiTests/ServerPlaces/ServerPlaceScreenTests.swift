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

    /// `idle` sessions that finished long ago, and one that works.
    private static func page(_ title: String, path: [String], items: Int = 0, idle: Int = 0, places: String = "", more: String = "") -> String {
        let sessions = (0...idle).filter { _ in idle > 0 }.map { index in
            let status = index == 0 ? "busy" : "ready"
            return #"{"id":"s\#(index)","workspaceId":"g","name":"Session \#(index)","status":"\#(status)","createdAt":1000,"lastActivity":\#(2000 + index),"messageCount":3,"tokens":{"input":1,"output":1,"cacheRead":0,"cacheWrite":0},"cost":0,"engine":"durable"}"#
        }.joined(separator: ",")
        let items = (0..<items).map { #"{"id":"i\#($0)","title":"Item \#($0)","symbol":"doc","type":"Document"}"# }.joined(separator: ",")
        return #"{"title":"\#(title)","path":[\#(path.map { "\"\($0)\"" }.joined(separator: ","))],"items":[\#(items)],"sessions":[\#(sessions)],"places":[\#(places)]\#(more)}"#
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
            UserDefaults.standard.removeObject(forKey: AppPreferenceStore.Experiments.projectTreeKey)
            UserDefaults.standard.removeObject(forKey: PluginScreenDeviceMemory.key(
                "folds", server: ServerPlaceScreenTests.serverId, entry: ServerPlaces.treeEntry, scope: "server"
            ))
        }
    }

    private func open(experiment: Bool = true) async throws -> Fixture {
        let scope = TestURLProtocol.routeScope { try mockJSONResponse(status: 404, json: "{}", for: $0) }
        let root = try await makeTestAppRoot(readyServerId: Self.serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        let places = ScriptedPlaces(on: connection)
        try places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.tree)
        _ = await root.settings.set(SettingsCatalog.experimentProjectTree, experiment).value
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
            .compactMap { view in
                // A system row speaks its text, which it makes only as VoiceOver asks.
                view.accessibilityLabel ?? ((view as? UICollectionViewListCell)?.contentConfiguration as? UIListContentConfiguration)?.text
            }
    }

    @Test func theTreeStandsInForTheWorkspacesAndFollowsTheServer() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        fixture.show(WorkspaceSidebarViewController(root: fixture.root))
        #expect(await eventually { labels("workspace.project.", in: fixture) == ["Orchard", "Greenhouse", "Website"] })
        #expect(labels("workspace.sidebar.disclosure", in: fixture).isEmpty)
        #expect(labels("workspace.create", in: fixture).isEmpty)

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

        _ = await fixture.root.settings.set(SettingsCatalog.experimentProjectTree, false).value
        #expect(await eventually { labels("workspace.sidebar.disclosure", in: fixture) == ["Workspaces"] })
        #expect(labels("workspace.project.", in: fixture).isEmpty)
        #expect(await eventually { fixture.places.watched.isEmpty })
    }

    @Test func withTheExperimentOffTheSidebarAsksForNoTree() async throws {
        let fixture = try await open(experiment: false)
        defer { fixture.end() }
        fixture.show(WorkspaceSidebarViewController(root: fixture.root))
        #expect(await eventually { labels("workspace.sidebar.disclosure", in: fixture) == ["Workspaces"] })
        #expect(fixture.places.watched.isEmpty)
    }

    @Test func anOpenPlaceFollowsItsNameAndPathAndSaysWhenItIsGone() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Greenhouse", path: ["Orchard"], items: 6))
        let screen = ServerPlaceViewController(target: .init(serverId: Self.serverId, placeId: "g"), root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { screen.navigationItem.titleView?.accessibilityLabel == "Greenhouse, inside Orchard" })
        func items() -> Int { Self.views(in: screen.view).count { $0.accessibilityIdentifier?.hasPrefix("serverPlace.item.") == true } }
        #expect(await eventually { items() == 4 })

        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Glasshouse", path: ["Website"], items: 2))
        #expect(await eventually { screen.navigationItem.titleView?.accessibilityLabel == "Glasshouse, inside Website" && items() == 2 })
        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Glasshouse", path: []))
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
        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Glasshouse", path: [], items: 1))
        try fixture.places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.tree)
        #expect(await eventually { screen.contentUnavailableConfiguration == nil && items() == 1 })
    }

    @Test func sessionsAreOneListWithTheirMarksAndLoadMoreShowsTheRest() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        // A list makes only the cells that fit.
        fixture.window.frame.size.height = 1600
        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Greenhouse", path: [], idle: 8, more: #","olderSessions":true"#))
        let screen = ServerPlaceViewController(target: .init(serverId: Self.serverId, placeId: "g"), root: fixture.root)
        fixture.show(screen)
        func sessions() -> [String] { labels("session.nav.", in: fixture).map { $0.components(separatedBy: ", ").prefix(2).joined(separator: ", ") } }
        #expect(await eventually { sessions().count == 6 }, "\(sessions())")
        #expect(sessions().first == "Session 0, Working")
        #expect(!sessions().contains { $0.hasPrefix("Session 3") })
        #expect(labels("serverPlace.loadMore", in: fixture) == ["Load more"])
        let list = try #require(Self.views(in: screen.view).compactMap { $0 as? UICollectionView }.first)
        list.delegate?.collectionView?(list, didSelectItemAt: IndexPath(item: 6, section: list.numberOfSections - 1))
        #expect(await eventually { sessions().count == 9 && labels("serverPlace.loadMore", in: fixture).isEmpty })
        #expect(labels("serverPlace.olderSessions", in: fixture) == ["Older sessions are in Pi Roam on your computer."])
    }

    /// A name uses the width up to the time, two lines of it, and every line at the accessibility text sizes.
    @Test func aSessionsLongNameWrapsInTheWidthItHas() throws {
        func name(_ title: String, large: Bool) throws -> UILabel {
            let row = ServerPlaceRows.session(
                .init(id: "s", title: title, time: "44m ago", mark: .needsYou, reason: nil, lock: .none), large: large, palette: ThemeID.dark.palette
            )
            row.translatesAutoresizingMaskIntoConstraints = false
            row.widthAnchor.constraint(equalToConstant: 370).isActive = true
            let host = UIView(frame: CGRect(x: 0, y: 0, width: 370, height: 400))
            host.addSubview(row)
            NSLayoutConstraint.activate([row.topAnchor.constraint(equalTo: host.topAnchor), row.leadingAnchor.constraint(equalTo: host.leadingAnchor)])
            host.layoutIfNeeded()
            return try #require(Self.views(in: row).compactMap { $0 as? UILabel }.first { $0.text == title })
        }
        let line = try name("Pump", large: false).bounds.height
        #expect(try name("Order the new float switch", large: false).bounds.height == line)
        let long = "Which rows were left unfinished last winter and why, and who prunes them"
        #expect(try abs(name(long, large: false).bounds.height - 2 * line) < 2)
        #expect(try name(long, large: true).bounds.height > 1.5 * line)
    }

    /// The page keeps what it showed and says so; coming back to it asks the server again.
    @Test func aRefusedPageIsWatchedAgainAfterAScreenAboveItWent() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Greenhouse", path: [], items: 1))
        let screen = ServerPlaceViewController(target: .init(serverId: Self.serverId, placeId: "g"), root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { labels("serverPlace.item.", in: fixture).count == 1 })
        fixture.places.refuse(ServerPlaces.placeEntry, "g", "Reloading")
        let stack = try #require(screen.navigationController)
        #expect(await eventually { !labels("serverPlace.notice", in: fixture).isEmpty })
        stack.pushViewController(UIViewController(), animated: false)
        #expect(await eventually { !fixture.places.watched.contains("oppi.place/g") })
        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Greenhouse", path: [], items: 3))
        stack.popViewController(animated: false)
        #expect(await eventually { labels("serverPlace.item.", in: fixture).count == 3 })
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
        _ = await fixture.root.settings.set(SettingsCatalog.experimentProjectTree, false).value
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
        try fixture.places.set(ServerPlaces.placeEntry, "g", Self.page("Greenhouse", path: ["Orchard"]))
        let screen = ServerPlaceViewController(target: .init(serverId: Self.serverId, placeId: "g"), root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { screen.toolbarItems?.isEmpty == false })
        let capsule = try #require(screen.toolbarItems?.compactMap { $0.customView as? SessionInboxMessageCapsule }.first)
        capsule.sendActions(for: .touchUpInside)
        let start = try #require(fixture.root.navigation.pendingQuickSessionStart)
        #expect(start.context?.workspaceId == "g" && start.context?.serverId == Self.serverId)
    }
}
