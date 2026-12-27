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

    enum Over: CaseIterable { case git, icon, picture, livePage }

    private struct Planner: LivePageSubject {
        var page: LivePageID { LivePageID(app: "planner", session: "c", server: nil) }
        var title: String { "Planner" }
        var icon: IconRole { .fileCode }
        var size: MarkdownEmbedSize? { nil }
        func currentRevision() async -> Int? { nil }
        func makeHost() async throws -> LivePageHost {
            LivePageHost(content: LivePageContent(html: "<p>Beds</p>", context: .entryOnly(filePath: nil)), title: title)
        }
    }

    /// What the page presents lies over the window, so over the lock's cover too.
    @Test(arguments: Over.allCases)
    func theFallingLockTakesAwayWhatThePagePresented(over: Over) async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let screen = ServerPlaceViewController(target: greenhouse, root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { screen.content is PluginScreenViewController && screen.isFrontOfNavigationStack })
        switch over {
        case .git:
            func git() -> UIBarButtonItem? {
                screen.navigationItem.trailingItemGroups.flatMap(\.barButtonItems).first { $0.accessibilityIdentifier == "serverPlace.git" }
            }
            #expect(await eventually { git() != nil })
            git()?.primaryAction?.performWithSender(nil, target: nil)
        case .icon: IconPickerViewController.chooseIcon(ofProject: greenhouse, from: screen, root: fixture.root)
        case .picture: FullScreenImageViewController.present(image: UIImage(systemName: "leaf")!, from: try #require(screen.content))
        case .livePage:
            let page = LivePageView(), content = try #require(screen.content)
            content.view.addSubview(page)
            NSLayoutConstraint.activate([page.leadingAnchor.constraint(equalTo: content.view.leadingAnchor), page.topAnchor.constraint(equalTo: content.view.topAnchor), page.widthAnchor.constraint(equalToConstant: 320)])
            page.apply(Planner(), name: "Planner", open: nil, isWriting: false, themeID: .dark, preferredDisplayWidth: 320)
            page.descendants(of: UIButton.self).first { $0.accessibilityIdentifier == "livePage.fullScreen" }?.sendActions(for: .primaryActionTriggered)
        }
        func sheet() -> UIViewController? { fixture.window.rootViewController?.presentedViewController }
        #expect(await eventually { sheet().map { !$0.isBeingPresented } == true })
        ScopedLockService.shared.lock(scope)
        #expect(await eventually { screen.content is ScopedLockCoverViewController && sheet() == nil })
    }

    /// The lock's cover lies over all of `presented`, its bars too, and takes every touch.
    private static func isCovered(_ presented: UIViewController) -> Bool {
        let view: UIView = presented.view
        guard let cover = view.subviews.first(where: { $0.accessibilityIdentifier == "scopedLock.cover" }), cover.accessibilityViewIsModal else { return false }
        let points = [40, view.bounds.midY, view.bounds.maxY - 40].flatMap { y in [30, view.bounds.maxX - 30].map { CGPoint(x: $0, y: y) } }
        return cover.frame == view.bounds && view.subviews.allSatisfy { $0 === cover || $0.layer.zPosition < cover.layer.zPosition }
            && points.allSatisfy { view.hitTest($0, with: nil)?.isDescendant(of: cover) == true }
    }

    enum Work: CaseIterable { case comment, changedComment, drawing }

    /// Where somebody writes or draws nothing closes: the cover comes over it, and after the unlock it is all there.
    @Test(arguments: Work.allCases)
    func whatIsBeingWrittenOverThePageIsCoveredAndKept(work: Work) async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let screen = ServerPlaceViewController(target: greenhouse, root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { screen.content is PluginScreenViewController })
        let page = try #require(screen.content)
        func sheet() -> UIViewController? { fixture.window.rootViewController?.presentedViewController }
        func isOpen() -> Bool { sheet().map { !$0.isBeingPresented && !$0.isBeingDismissed } == true }
        func words() -> [String] { sheet()?.view.descendants(of: UITextView.self).filter(\.isEditable).map(\.text) ?? [] }
        let comments = try makeIsolatedReviewComments(stagedCount: 1)
        switch work {
        case .comment:
            let file = UIViewController()
            Router.present(file, presentation: .sheet.inNavigation(), from: page, theme: fixture.root.themeStore)
            #expect(await eventually(isOpen))
            ReviewCommentInlineDraftPresenter.present(
                sourceView: file.view, request: .init(selectedText: "beds", source: .init(sessionId: "s", surface: .fullScreenCode)),
                router: ReviewCommentSelectionRouter(dispatch: { _ in }, inlineSave: { _, _ in true }, stash: comments)
            )
            let input = try #require(file.view.descendants(of: UITextView.self).first { $0.accessibilityIdentifier == "review-comment.inline-input" })
            input.text = "Half a thought"
        case .changedComment:
            let list = ReviewCommentStashViewController(stash: comments, editing: try #require(comments.stagedComments.first), onClose: {})
            Router.present(list, presentation: .sheet.inNavigation(), from: page, theme: fixture.root.themeStore)
            #expect(await eventually { isOpen() && !words().isEmpty })
            list.view.descendants(of: UITextView.self).first(where: \.isEditable)?.text = "Half a thought"
        case .drawing:
            let picture = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { _ in }
            PaperMarkupCanvasHostController.present(image: picture, from: page)
        }
        #expect(await eventually(isOpen))
        let kept = try #require(sheet())
        func isCovered() -> Bool { Self.isCovered(kept) }

        ScopedLockService.shared.lock(scope)
        #expect(await eventually(isCovered))
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) { sheet() === kept && isOpen() && isCovered() })
        // As the unlock from its button records it.
        ScopedLockService.shared.noteCreated(greenhouse.lockTarget)
        #expect(await eventually { !isCovered() })
        #expect(sheet() === kept && isOpen() && (work == .drawing || words() == ["Half a thought"]))
    }

    @Test func aLockedPagesPictureCanvasIsCoveredWhenTheLockFalls() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let page = LockedPictureTestPage(lock: greenhouse.lockTarget)
        let navigation = UINavigationController(rootViewController: page)
        fixture.window.rootViewController = navigation
        fixture.window.makeKeyAndVisible()
        let image = try #require(UIImage(systemName: "leaf"))
        let viewer = FullScreenImageViewController(image: image)
        page.addChild(viewer)
        page.view.addSubview(viewer.view)
        viewer.view.frame = page.view.bounds
        viewer.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        viewer.didMove(toParent: page)
        viewer.loadViewIfNeeded()
        viewer.debugAnnotateForTesting()
        func canvas() -> UIViewController? { navigation.presentedViewController }
        #expect(await eventually { canvas().map { !$0.isBeingPresented } == true })

        ScopedLockService.shared.lock(scope)
        #expect(await eventually {
            fixture.window.layoutIfNeeded()
            guard let canvas = canvas() else { return true }
            return Self.isCovered(canvas)
        })
    }

    @Test func aSheetOfTheWindowsAboveOneOfThePagesStays() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let screen = ServerPlaceViewController(target: greenhouse, root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { screen.content is PluginScreenViewController })
        IconPickerViewController.chooseIcon(ofProject: greenhouse, from: screen, root: fixture.root)
        func picker() -> UIViewController? { fixture.window.rootViewController?.presentedViewController }
        #expect(await eventually { picker().map { !$0.isBeingPresented } == true })
        Router.present(UIViewController(), presentation: .sheet.inNavigation(), from: try #require(fixture.window.rootViewController), theme: fixture.root.themeStore)
        #expect(await eventually { picker()?.presentedViewController.map { !$0.isBeingPresented } == true })
        ScopedLockService.shared.lock(scope)
        #expect(await eventually { picker().map(Self.isCovered) == true })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) { picker()?.presentedViewController?.isBeingDismissed == false })
    }

    @Test func aSheetOfAnotherScreenStays() async throws {
        let fixture = try await open()
        defer { fixture.end() }
        let screen = ServerPlaceViewController(target: greenhouse, root: fixture.root)
        fixture.show(screen)
        #expect(await eventually { screen.content is PluginScreenViewController })
        // As the window's own sheets are: a quick session with what was typed in it.
        Router.present(UIViewController(), presentation: .sheet.inNavigation(), from: try #require(fixture.window.rootViewController), theme: fixture.root.themeStore)
        func sheet() -> UIViewController? { fixture.window.rootViewController?.presentedViewController }
        #expect(await eventually { sheet().map { !$0.isBeingPresented } == true })
        ScopedLockService.shared.lock(scope)
        #expect(await eventually { screen.content is ScopedLockCoverViewController })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) { sheet()?.isBeingDismissed == false })
    }

    /// A lock from before the menu had one, on a page that comes back locked with the app: nothing else follows
    /// the tree yet.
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
        #expect(await eventually { title.accessibilityLabel == "Greenhouse" })
        #expect((screen.content as? ScopedLockCoverViewController)?.coverTitle == "Greenhouse")
        #expect(!fixture.places.watched.contains("\(ServerPlaces.placeEntry)/g"), "the locked page is not read")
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
            try #require(ProjectLock.items(greenhouse, tree: nil, server: nil, locks: locks).first { $0.title == title }).run()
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
        #expect(ProjectLock.items(greenhouse, tree: nil, server: nil, locks: locks).map(\.title) == ["Lock"])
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

@MainActor
private final class LockedPictureTestPage: UIViewController, LockedPage {
    let pageLock: ScopedLockTarget?

    init(lock: ScopedLockTarget) {
        pageLock = lock
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}
