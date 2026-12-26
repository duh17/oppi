import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// What a project's page offers beside its rows: a search of its own sessions, a terminal in its folder, and
/// Cmd-N and Cmd-F in it.
@Suite("Project page ways", .serialized)
@MainActor
struct ProjectPageWaysTests {
    private static let serverId = "sha256:project-ways"
    private static let host = "ready-server.test"
    private static let tree = #"{"places":[{"id":"global","title":"Global","symbol":"globe"},{"id":"g","title":"Greenhouse"},{"id":"o","title":"Orchard"}]}"#
    private static let page = #"""
    {"title":"Greenhouse","sections":[{"id":"sessions","header":"Sessions","rows":[{"kind":"session","id":"s","title":"Seedlings","at":2000,"place":"g"}]}]}
    """#

    private struct Fixture {
        let root: AppRootEnvironment
        let connection: ServerConnection
        /// The server's side: nothing else holds it, and a page opened later asks it too.
        let places: ScriptedPlaces
        let screen: ServerPlaceViewController
        let window: UIWindow
        let routes: TestURLProtocol.RouteScope
        /// The `workspaceId` of each search the server was asked.
        let asked: OSAllocatedUnfairLock<[String?]>

        @MainActor func end() {
            hideTestWindow(window)
            window.rootViewController = nil
            routes.end()
            ScopedLockService.shared.forgetServer(ProjectPageWaysTests.serverId)
        }
    }

    /// Runs off the main actor.
    private nonisolated static func answer(
        _ request: URLRequest, hits: [String: String], asked: OSAllocatedUnfairLock<[String?]>
    ) throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, url.path == "/sessions/search" else {
            return try mockJSONResponse(status: 404, json: "{}", for: request)
        }
        let within = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "workspaceId" }?.value
        asked.withLock { $0.append(within) }
        let found = hits.filter { within == nil || $0.key == within }.map { id, session in
            #"{"sessionId":"hit-\#(id)","workspaceId":"\#(id)","title":"Fence","snippet":"the <b>walnut</b> posts","rank":1,"session":\#(session)}"#
        }
        return try mockJSONResponse(
            status: 200, json: #"{"query":"walnut","totalResults":\#(found.count),"results":[\#(found.joined(separator: ","))]}"#, for: request
        )
    }

    /// The page of `place` on a server that finds "walnut" in one archived chat of whichever project it is asked for.
    private func open(_ place: String = "g") async throws -> Fixture {
        let asked = OSAllocatedUnfairLock<[String?]>(initialState: [])
        let hits = try Dictionary(uniqueKeysWithValues: ["g", "o", "global"].map { (id: String) in
            (id, String(decoding: try JSONEncoder().encode(
                makeTestSession(id: "hit-\(id)", workspaceId: id, name: "Fence of \(id) · Archived")
            ), as: UTF8.self))
        })
        let routes = TestURLProtocol.routeScope { try Self.answer($0, hits: hits, asked: asked) }
        let root = try await makeTestAppRoot(readyServerId: Self.serverId, apiClient: makeTestURLProtocolClient(host: Self.host))
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        let places = ScriptedPlaces(on: connection)
        try places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.tree)
        for id in ["g", "o", "global"] { try places.set(ServerPlaces.placeEntry, id, Self.page) }
        let target = ServerPlaceNavTarget(serverId: Self.serverId, placeId: place)
        root.navigation.open(.place(.utility(.serverPlace(target))))
        let screen = ServerPlaceViewController(target: target, root: root)
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = root
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        let fixture = Fixture(root: root, connection: connection, places: places, screen: screen, window: window, routes: routes, asked: asked)
        #expect(await eventually { screen.content is PluginScreenViewController && screen.isFrontOfNavigationStack })
        return fixture
    }

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10), predicate)
    }

    private static func labels(in view: UIView) -> [String] {
        guard !view.isHidden, view.alpha > 0 else { return [] }
        return ((view as? UILabel)?.text.map { [$0] } ?? []) + view.subviews.flatMap(labels)
    }

    private func shown(_ fixture: Fixture) -> [String] {
        fixture.window.layoutIfNeeded()
        return Self.labels(in: fixture.screen.view)
    }

    private func type(_ text: String, in search: UISearchController) {
        search.searchBar.text = text
        search.searchResultsUpdater?.updateSearchResults(for: search)
    }

    private func menu(_ fixture: Fixture) -> [String] {
        func titles(_ element: UIMenuElement) -> [String] { (element as? UIMenu)?.children.flatMap(titles) ?? [element.title] }
        return (fixture.screen.navigationItem.titleView as? UIButton)?.menu.map(titles) ?? []
    }

    /// The page of `fixture` as the main pane of a wide window, with `route` in a pane beside it.
    private func pane(
        showing route: WorkspaceStackRouteElement, beside fixture: Fixture
    ) async throws -> (host: PaneHostController, side: PaneID) {
        let stack = try #require(fixture.screen.navigationController)
        let panes = fixture.root.navigation.panes
        fixture.window.rootViewController = nil
        let host = PaneHostController(primary: stack, panes: panes)
        host.traitOverrides.appRootEnvironment = fixture.root
        fixture.root.navigation.paneArea = host
        fixture.window.frame = CGRect(x: 0, y: 0, width: 1133, height: 744)
        fixture.window.traitOverrides.horizontalSizeClass = .regular
        fixture.window.rootViewController = host
        fixture.window.layoutIfNeeded()
        let side = try #require(panes.split(panes.mainLeafID, axis: .row))
        #expect(await eventually { host.frontScreen(ofCell: side) is PaneLauncherViewController })
        panes.show(route, in: side)
        #expect(await eventually {
            fixture.window.layoutIfNeeded()
            let front = host.frontScreen(ofCell: side)
            return front.map { !($0 is PaneLauncherViewController) && $0.isFrontOfNavigationStack } == true && fixture.screen.isFrontOfNavigationStack
        })
        return (host, side)
    }

    private func place(_ id: String) -> WorkspaceStackRouteElement {
        .utility(.serverPlace(ServerPlaceNavTarget(serverId: Self.serverId, placeId: id)))
    }

    // MARK: Providers

    @Test func theProvidersOfTheProjectOpenWhereASignInIsSignedForThere() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        #expect(!menu(fixture).contains("Providers"))
        fixture.connection.serverCapabilities?.providerSignIn = .init(version: 1)
        fixture.screen.setNeedsUpdateProperties()
        #expect(await eventually { menu(fixture).contains("Providers") })
        let item = (fixture.screen.navigationItem.titleView as? UIButton)?.menu.flatMap { Self.action("serverPlace.providers", in: $0) }
        try #require(item).performWithSender(nil, target: nil)
        #expect(fixture.root.navigation.mainPaneRoute.elements.last
            == .modelProviders(ModelProvidersNavTarget(serverId: Self.serverId, placeId: "g")))
    }

    private static func action(_ id: String, in menu: UIMenu) -> UIAction? {
        for child in menu.children {
            if let action = child as? UIAction, action.accessibilityIdentifier == id { return action }
            if let inner = child as? UIMenu, let found = action(id, in: inner) { return found }
        }
        return nil
    }

    // MARK: Search

    @Test(arguments: ["g", "global"])
    func theSearchAsksForThisProjectAndShowsItsHitsAlone(place: String) async throws {
        let fixture = try await open(place)
        defer { fixture.end() }
        let other = place == "g" ? "o" : "g"
        // Both are named so; only one is of this project.
        fixture.connection.sessionStore.upsert(makeTestSession(id: "mine", workspaceId: place, name: "Walnut oil"))
        fixture.connection.sessionStore.upsert(makeTestSession(id: "theirs", workspaceId: other, name: "Walnut cake"))
        let search = try #require(fixture.screen.navigationItem.searchController)
        type("walnut", in: search)
        #expect(await eventually { shown(fixture).contains("Fence of \(place) · Archived") })
        #expect(fixture.asked.withLock { $0 } == [place])
        let results = shown(fixture)
        #expect(results.contains("Walnut oil"))
        #expect(results.contains { $0.contains("the walnut posts") })
        #expect(!results.contains("Walnut cake") && !results.contains("Fence of \(other) · Archived"))
        #expect(!results.contains("Seedlings"), "the page is under its results")

        type("", in: search)
        #expect(await eventually { shown(fixture).contains("Seedlings") && !shown(fixture).contains("Walnut oil") })
    }

    @Test func aHitLockedByItselfShowsNothingItSaidAndItsActionsAskFirst() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        fixture.connection.sessionStore.upsert(makeTestSession(id: "mine", workspaceId: "g", name: "Walnut oil"))
        type("walnut", in: try #require(fixture.screen.navigationItem.searchController))
        #expect(await eventually { shown(fixture).contains { $0.contains("the walnut posts") } })

        let locks = ScopedLockService.shared
        for id in ["hit-g", "mine"] { locks.lock(.session(serverId: Self.serverId, sessionId: id)) }
        #expect(await eventually { !shown(fixture).contains { $0.contains("the walnut posts") } })
        #expect(shown(fixture).contains("Walnut oil"), "Found by its name, which a lock leaves")
        let page = try #require(fixture.screen.content as? PluginScreenViewController)
        let actions = page.sessionRowActions { _ in }
        for (id, isLocked) in [("hit-g", true), ("mine", true), ("other", false)] {
            let target = try #require(actions.lockTarget(makeTestSession(id: id, workspaceId: "g")))
            #expect(locks.isLocked(target) == isLocked, "\(id)")
        }
    }

    @Test func aResultOpensItsChatAndBackFindsTheResults() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        type("walnut", in: try #require(fixture.screen.navigationItem.searchController))
        func results() -> UICollectionView? {
            fixture.screen.view.subviews.compactMap { $0 as? UICollectionView }.first { !$0.isHidden }
        }
        func hit() -> IndexPath? {
            fixture.window.layoutIfNeeded()
            return results()?.visibleCells.first { Self.labels(in: $0).contains("Fence of g · Archived") }.flatMap { results()?.indexPath(for: $0) }
        }
        #expect(await eventually { hit() != nil })
        let list = try #require(results())
        list.delegate?.collectionView?(list, didSelectItemAt: try #require(hit()))
        guard case .session(let chat)? = fixture.root.navigation.workspaceStackRouteElements.last else {
            Issue.record("the result opened no chat")
            return
        }
        #expect(chat.sessionId == "hit-g" && chat.workspaceId == "g")
        #expect(fixture.connection.sessionStore.session(id: "hit-g")?.name == "Fence of g · Archived")

        let stack = try #require(fixture.screen.navigationController)
        stack.pushViewController(UIViewController(), animated: false)
        #expect(await eventually { fixture.screen.view.window == nil })
        fixture.root.navigation.open(.place(.utility(.serverPlace(fixture.screen.place))))
        stack.popViewController(animated: false)
        #expect(await eventually { hit() != nil })
        #expect(fixture.screen.navigationItem.searchController?.searchBar.text == "walnut")
    }

    /// A result opened once must not hold the query for good: cleared, it stays cleared.
    @Test func aSidePanesSearchClearsAfterAResultWasOpened() async throws {
        let fixture = try await open("o")
        defer { fixture.end() }
        let (host, side) = try await pane(showing: place("g"), beside: fixture)
        let screen = try #require(host.frontScreen(ofCell: side) as? ServerPlaceViewController)
        #expect(await eventually { screen.navigationItem.searchController != nil })
        let search = try #require(screen.navigationItem.searchController)
        type("walnut", in: search)
        func results() -> UICollectionView? { screen.view.subviews.compactMap { $0 as? UICollectionView }.first { !$0.isHidden } }
        func hit() -> IndexPath? {
            fixture.window.layoutIfNeeded()
            return results()?.visibleCells.first { Self.labels(in: $0).contains("Fence of g · Archived") }.flatMap { results()?.indexPath(for: $0) }
        }
        #expect(await eventually { hit() != nil })
        let list = try #require(results())
        list.delegate?.collectionView?(list, didSelectItemAt: try #require(hit()))
        let stack = try #require(screen.navigationController)
        #expect(await eventually { stack.topViewController !== screen && stack.transitionCoordinator == nil && screen.view.window == nil })
        stack.popViewController(animated: false)
        #expect(await eventually { screen.isFrontOfNavigationStack && hit() != nil })
        #expect(search.searchBar.text == "walnut", "Back finds the results")

        type("", in: search)
        #expect(await eventually { shownIn(screen, fixture).contains("Seedlings") })
        #expect(search.searchBar.text?.isEmpty == true)
        // Cmd-F, or a tap into the field.
        search.delegate?.didPresentSearchController?(search)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { search.searchBar.text?.isEmpty == true })
        let kept = fixture.root.navigation.search(of: SessionListSearchKey(pane: side, workspaceId: "g", serverId: Self.serverId))
        #expect(kept.searchText.isEmpty && kept.heldQuery == nil)
    }

    private func shownIn(_ screen: UIViewController, _ fixture: Fixture) -> [String] {
        fixture.window.layoutIfNeeded()
        return Self.labels(in: screen.view)
    }

    @Test func aLockedProjectHasNoSearchAndNoTerminal() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        fixture.connection.workspaceStore.upsert(
            makeTestWorkspace(id: "g", name: "Greenhouse", hostMount: "~/projects/greenhouse"), serverId: Self.serverId
        )
        #expect(await eventually { menu(fixture).contains("Terminal") })
        type("walnut", in: try #require(fixture.screen.navigationItem.searchController))
        #expect(await eventually { shown(fixture).contains("Fence of g · Archived") })

        ScopedLockService.shared.lock(fixture.screen.place.lockTarget.scope)
        #expect(await eventually { fixture.screen.content is ScopedLockCoverViewController })
        #expect(fixture.screen.navigationItem.searchController == nil)
        #expect(!shown(fixture).contains("Fence of g · Archived"))
        #expect(menu(fixture) == ["Unlock for Now", "Remove Lock"])

        // Open again it starts with no query.
        ScopedLockService.shared.noteCreated(fixture.screen.place.lockTarget)
        #expect(await eventually { shown(fixture).contains("Seedlings") })
        #expect(fixture.screen.navigationItem.searchController?.searchBar.text?.isEmpty == true)
    }

    // MARK: Terminal

    /// Where a chat of the project offers it, and only there: a Pi Roam says its host has no shell for a device.
    @Test(arguments: ["g", "global"])
    func theMenuHasATerminalWhereAChatOfTheProjectHasOne(place: String) async throws {
        let suite = "ProjectPageWaysTests.\(UUID().uuidString)"
        let defaults = testDefaults(suite: suite)
        defer {
            SSHTerminalFolderAvailability.profileStore = { SSHTerminalProfileStore() }
            defaults.removePersistentDomain(forName: suite)
        }
        let saved = SSHTerminalProfileStore(defaults: defaults, keychain: MemoryKeychain())
        SSHTerminalFolderAvailability.profileStore = { saved }
        let fixture = try await open(place)
        defer { fixture.end() }
        let connection = fixture.connection
        connection.setHostCapabilityForTesting(.init(version: 1, sandbox: false, shell: false))
        connection.sessionStore.upsert(makeTestSession(id: "chat", workspaceId: place))
        let chat = ChatViewController(sessionId: "chat", connection: connection, navigation: SceneNavigation(), historyPort: FakeChatSessionHistory())
        func set(folder: String?) {
            connection.workspaceStore.upsert(makeTestWorkspace(id: place, name: "Greenhouse", hostMount: folder), serverId: Self.serverId)
            fixture.screen.setNeedsUpdateProperties()
            fixture.screen.updatePropertiesIfNeeded()
        }
        func offered() -> Bool { menu(fixture).contains("Terminal") }

        set(folder: "~/projects/greenhouse")
        #expect(!offered() && !chat.hasUsableTerminalFolder, "no saved host")
        try saved.save(SSHTerminalProfile(host: "other-machine.invalid", username: "alex", authentication: .deviceKey))
        set(folder: "~/projects/greenhouse")
        #expect(!offered() && !chat.hasUsableTerminalFolder, "another computer's host")
        try saved.save(SSHTerminalProfile(host: Self.host, username: "alex", authentication: .deviceKey))
        set(folder: "~/projects/greenhouse")
        #expect(offered() && chat.hasUsableTerminalFolder)
        set(folder: nil)
        #expect(!offered() && !chat.hasUsableTerminalFolder, "no folder on that computer")
    }

    // MARK: Keyboard

    @Test(arguments: ["g", "global"])
    func newSessionFromTheKeyboardNamesTheProject(place: String) async throws {
        let fixture = try await open(place)
        defer { fixture.end() }
        fixture.root.navigation.app.revealPairedServerShell()
        try #require(LiveKeyboardCommandSurface(root: fixture.root, window: fixture.window).resolve(.newSession)).run()
        let start = try #require(fixture.root.navigation.pendingQuickSessionStart)
        #expect(start.context?.serverId == Self.serverId && start.context?.workspaceId == place)
        #expect(start.mode == .message)
    }

    /// Each kind of page that starts sessions, focused or beside the focus; a focused chat starts as one alone does.
    @Test func newSessionFromTheKeyboardStartsInTheFocusedPane() async throws {
        let fixture = try await open("o")
        defer { fixture.end() }
        let navigation = fixture.root.navigation
        navigation.app.revealPairedServerShell()
        let (host, side) = try await pane(showing: place("g"), beside: fixture)
        let main = navigation.panes.mainLeafID
        func started(in pane: PaneID) throws -> QuickSessionLaunchContext? {
            host.focus(cell: pane)
            navigation.pendingQuickSessionStart = nil
            try #require(LiveKeyboardCommandSurface(root: fixture.root, window: fixture.window).resolve(.newSession)).run()
            navigation.showQuickSession = false
            return try #require(navigation.pendingQuickSessionStart).context
        }
        #expect(try started(in: side)?.workspaceId == "g")
        #expect(try started(in: main)?.workspaceId == "o")

        // A workspace's page, as an Oppi server has.
        navigation.panes.show(
            .workspace(WorkspaceNavTarget(serverId: Self.serverId, workspace: makeTestWorkspace(id: "w", name: "Notes"))), in: side
        )
        #expect(await eventually {
            fixture.window.layoutIfNeeded()
            return host.frontScreen(ofCell: side) is WorkspaceDetailViewController && host.frontScreen(ofCell: side)?.isFrontOfNavigationStack == true
        })
        #expect(try started(in: side)?.workspaceId == "w")
        #expect(try started(in: main)?.workspaceId == "o")

        // All Sessions names no project.
        navigation.panes.show(PaneStackEntry(serverId: Self.serverId, route: .sessions(workspace: nil)), in: side)
        #expect(await eventually {
            fixture.window.layoutIfNeeded()
            return host.frontScreen(ofCell: side) is SessionInboxViewController && host.frontScreen(ofCell: side)?.isFrontOfNavigationStack == true
        })
        let all = try started(in: side)
        #expect(all?.serverId == Self.serverId && all?.workspaceId == nil)

        fixture.connection.sessionStore.upsert(makeTestSession(id: "chat", workspaceId: "g", name: "Seedlings"))
        navigation.panes.show(
            .session(WorkspaceSessionNavTarget(serverId: Self.serverId, sessionId: "chat", workspaceId: "g")), in: side
        )
        #expect(await eventually { host.frontScreen(ofCell: side) is ChatRouteViewController })
        let chat = try started(in: side)
        #expect(chat?.serverId == Self.serverId && chat?.workspaceId == nil)
        #expect(try started(in: main)?.workspaceId == "o")
    }

    @Test func findFromTheKeyboardOpensTheProjectsSearch() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let search = try #require(fixture.screen.navigationItem.searchController)
        guard case .search(let found, let screen)? = LiveKeyboardCommandSurface.findTarget(in: FrontScreens.screens(in: fixture.window)) else {
            Issue.record("Find has nothing to open")
            return
        }
        #expect(found === search && screen === fixture.screen)
    }
}
