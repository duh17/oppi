import Foundation
import Testing
import UIKit
@testable import Oppi

/// The lock of a project, from the menu of its page and of its sidebar row.
@Suite("Project lock", .serialized)
@MainActor
struct ProjectLockTests {
    private static let serverId = "sha256:project-lock"
    private static let tree = #"""
    {"places":[{"id":"global","title":"Global","symbol":"globe"},{"id":"o","title":"Orchard"},{"id":"g","parent":"o","title":"Greenhouse"}]}
    """#
    private static let page = #"""
    {"title":"Greenhouse","sections":[{"id":"sessions","header":"Sessions","rows":[{"kind":"session","id":"s","title":"Seedlings","at":2000,"place":"g"}]}]}
    """#
    private let greenhouse = ServerPlaceNavTarget(serverId: serverId, placeId: "g")
    private var scope: ScopedLockScope { greenhouse.lockTarget.scope }

    private struct Fixture {
        let root: AppRootEnvironment
        let places: ScriptedPlaces
        let window: UIWindow
        let routes: TestURLProtocol.RouteScope

        @MainActor func show(_ screen: UIViewController) {
            window.rootViewController = UINavigationController(rootViewController: screen)
            window.makeKeyAndVisible()
        }

        @MainActor func end() {
            hideTestWindow(window)
            window.rootViewController = nil
            routes.end()
            ScopedLockService.shared.forgetServer(ProjectLockTests.serverId)
        }
    }

    private func open() async throws -> Fixture {
        let routes = TestURLProtocol.routeScope { request in
            guard let place = request.url?.lastPathComponent.split(separator: "in-").first, request.url?.path.hasPrefix("/things/in-") == true else {
                return try mockJSONResponse(status: 404, json: "{}", for: request)
            }
            return try mockJSONResponse(
                status: 200, json: #"{"id":"in-\#(place)","type":"Board","home":{"session":null,"workspace":"\#(place)"}}"#, for: request
            )
        }
        let root = try await makeTestAppRoot(readyServerId: Self.serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        connection.serverCapabilities?.things = .init(version: 1, origins: [])
        let places = ScriptedPlaces(on: connection)
        try places.set(ServerPlaces.treeEntry, ServerPlaces.treePage, Self.tree)
        for id in ["g", "global"] { try places.set(ServerPlaces.placeEntry, id, Self.page) }
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = root
        return Fixture(root: root, places: places, window: window, routes: routes)
    }

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10), predicate)
    }

    private func actions(_ element: UIMenuElement?) -> [UIAction] {
        (element as? UIMenu)?.children.flatMap(actions) ?? [element as? UIAction].compactMap(\.self)
    }

    private func menu(of screen: UIViewController) -> [UIAction] {
        actions((screen.navigationItem.titleView as? UIButton)?.menu)
    }

    private func pick(_ title: String, on screen: UIViewController) throws {
        try #require(menu(of: screen).first { $0.title == title }).performWithSender(nil, target: nil)
    }

    @Test(arguments: ["g", "global"])
    func lockingFromThePagesMenuCoversItAtOnceWithItsSessionsAndThings(place: String) async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let locks = ScopedLockService.shared
        let target = ServerPlaceNavTarget(serverId: Self.serverId, placeId: place)
        let screen = ServerPlaceViewController(target: target, root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { screen.content is PluginScreenViewController && menu(of: screen).last?.title == "Lock" })

        try pick("Lock", on: screen)
        #expect(await eventually { screen.content is ScopedLockCoverViewController })
        #expect(await eventually { !fixture.places.watched.contains("\(ServerPlaces.placeEntry)/\(place)") })
        #expect(await eventually { screen.toolbarItems?.isEmpty == true })
        // Nothing of the page is left in the menu: not where it is, nor its icon.
        #expect(menu(of: screen).map(\.title) == ["Unlock for Now", "Remove Lock"])
        #expect(screen.navigationItem.titleView?.accessibilityValue == "Locked")
        #expect(locks.isLocked(.session(serverId: Self.serverId, workspaceId: place, sessionId: "s", isIncognito: false)))
        // A link to a thing in it (the server says its home is `place`).
        let thing = ServerItemViewController(thing: "in-\(place)", on: Self.serverId, root: fixture.root)
        let stack = try #require(screen.navigationController)
        stack.pushViewController(thing, animated: false)
        #expect(await eventually { thing.content is ScopedLockCoverViewController })
        #expect(thing.place.lockTarget == target.lockTarget)
        #expect(!fixture.places.watched.contains { $0.hasPrefix(ServerPlaces.itemEntry) })
        stack.popViewController(animated: false)

        // What a device authentication records: open again, and still locked for the next time.
        locks.noteCreated(target.lockTarget)
        #expect(await eventually { screen.content is PluginScreenViewController && menu(of: screen).last?.title == "Remove Lock" })
        #expect(!menu(of: screen).contains { $0.title == "Unlock for Now" })
        #expect(screen.navigationItem.titleView?.accessibilityValue == "Unlocked")
    }

    /// A lock from before the menu had one, on a page opened locked.
    @Test func anOlderLockIsInReachOnAPageThatOpensLocked() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let locks = ScopedLockService.shared
        locks.lock(scope)
        let screen = ServerPlaceViewController(target: greenhouse, root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { menu(of: screen).map(\.title) == ["Unlock for Now", "Remove Lock"] })
        let title = try #require(screen.navigationItem.titleView)
        #expect(title.intrinsicContentSize.width > 44, "a name to tap, also before the tree says which")
        #expect(!fixture.places.watched.contains("\(ServerPlaces.placeEntry)/g"))
        let tree = try #require(fixture.root.coordinator.connection(for: Self.serverId)).placeTree
        tree.resume()
        #expect(await eventually { tree.value != nil })
        screen.setNeedsUpdateProperties()
        #expect(await eventually { title.accessibilityLabel == "Greenhouse" })
        #expect((screen.content as? ScopedLockCoverViewController)?.coverTitle == "Greenhouse")
    }

    @Test func removingAsksAndACancelKeepsTheLock() async throws {
        final class Answers {
            var next: [DeviceOwnerAuthentication.Outcome] = [.cancelled, .success, .success]
            var asked = 0
        }
        let answers = Answers()
        let defaults = testDefaults(suite: "ProjectLockTests-\(UUID().uuidString)")
        let appLock = AppLockService(
            defaults: defaults, availability: { .available }, method: { .faceID },
            authenticator: { _, _ in answers.asked += 1; return answers.next.removeFirst() }, didTurnOn: {}
        )
        let locks = ScopedLockService(defaults: defaults, appLock: appLock, didLock: { _ in })
        func run(_ title: String) throws {
            try #require(ProjectLock.items(greenhouse, locks: locks).first { $0.title == title }).run()
        }
        try run("Lock")
        #expect(answers.asked == 0 && locks.isLocked(greenhouse.lockTarget))

        try run("Remove Lock")
        #expect(await eventually { answers.asked == 1 && !locks.isAuthenticating })
        #expect(locks.isFlagged(scope))

        try run("Unlock for Now")
        #expect(await eventually { !locks.isLocked(greenhouse.lockTarget) })
        #expect(answers.asked == 2 && locks.isFlagged(scope))

        try run("Remove Lock")
        #expect(await eventually { !locks.isFlagged(scope) })
        #expect(answers.asked == 3)
        #expect(ProjectLock.items(greenhouse, locks: locks).map(\.title) == ["Lock"])
    }

    @Test func aSidebarRowHasTheSameLockAndShowsItAndAnOppiServersRowHasNone() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let connection = try #require(fixture.root.coordinator.connection(for: Self.serverId))
        fixture.show(WorkspaceSidebarViewController(root: fixture.root))
        func rows(_ prefix: String) -> [SidebarRowElement] {
            func all(_ view: UIView) -> [UIView] { view.isHidden ? [] : [view] + view.subviews.flatMap(all) }
            return all(fixture.window).compactMap { $0 as? SidebarRowElement }.filter { $0.accessibilityIdentifier?.hasPrefix(prefix) == true }
        }
        func orchard() -> SidebarRowElement? { rows("workspace.project.o").first }
        #expect(await eventually { orchard()?.paneItems?().map(\.title) == ["Lock"] })
        #expect(rows("workspace.project.global").first?.paneItems?().map(\.title) == ["Lock"])

        orchard()?.paneItems?().first?.run()
        #expect(ScopedLockService.shared.isFlagged(.workspace(serverId: Self.serverId, workspaceId: "o")))
        #expect(await eventually { orchard()?.accessibilityValue == "Collapsed, Locked" })
        #expect(orchard()?.paneItems?().map(\.title) == ["Unlock for Now", "Remove Lock"])

        connection.serverCapabilities?.places = nil
        connection.workspaceStore.workspaces = [makeTestWorkspace(id: "w", name: "Website")]
        connection.workspaceStore.isLoaded = true
        let website = WorkspaceHomeView.workspaceOpenAccessibilityIdentifier(workspaceName: "Website")
        #expect(await eventually { !rows(website).isEmpty })
        #expect(rows(website).first?.paneItems?().isEmpty == true)
    }
}
