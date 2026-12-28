import Testing
import UIKit
@testable import Oppi

/// The chat route's lock gate reads the session's workspace from the store,
/// live. A refreshed record can move a session into a locked workspace after
/// its route was pushed; what is on screen must follow the store, not the
/// workspace the route was pushed with.
@MainActor
@Suite("Chat route lock gate")
struct ChatRouteLockGateTests {
    private struct Fixture {
        let serverId: String
        let root: AppRootEnvironment
        let connection: ServerConnection
        let window: UIWindow
        let navigation: UINavigationController
        let locks: ScopedLockService
        let restoreLookup: @MainActor (_ serverId: String, _ sessionId: String) -> Session?
        /// The chat route's own refreshes (git status, the file index, the trace page), answered
        /// for this test only.
        let routes: TestURLProtocol.RouteScope
    }

    private func makeFixture() async throws -> Fixture {
        let serverId = "sha256:chat-route-lock-\(UUID().uuidString)"
        // The chat route starts the app's own refreshes (git status, the file index, the
        // session's trace page); they answer as an unreachable server does, and a route the
        // test did not plan fails it.
        let routes = TestURLProtocol.routeScope(mockPageRoutes { _ in nil })
        let client = makeTestURLProtocolClient(host: "ready-server.test")
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: client)
        let connection = try #require(root.coordinator.connection(for: serverId))
        let locks = ScopedLockService.shared
        let restoreLookup = locks.sessionLookup
        locks.sessionLookup = { [coordinator = root.coordinator] serverId, sessionId in
            coordinator.connection(for: serverId)?.sessionStore.session(id: sessionId)
        }
        let window = makeSceneWindow()
        let navigation = UINavigationController(rootViewController: UIViewController())
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        return Fixture(
            serverId: serverId,
            root: root,
            connection: connection,
            window: window,
            navigation: navigation,
            locks: locks,
            restoreLookup: restoreLookup,
            routes: routes
        )
    }

    private func tearDown(_ fixture: Fixture) {
        fixture.window.rootViewController = UIViewController()
        fixture.window.isHidden = true
        fixture.locks.sessionLookup = fixture.restoreLookup
        fixture.locks.forgetServer(fixture.serverId)
        fixture.routes.end()
    }

    private func push(_ sessionId: String, workspaceId: String, in fixture: Fixture) -> ChatRouteViewController {
        let session = fixture.connection.sessionStore.session(id: sessionId)
        let route = ChatRouteViewController(
            target: WorkspaceSessionNavTarget(
                serverId: fixture.serverId,
                sessionId: sessionId,
                workspaceId: workspaceId,
                routeScope: session?.routeScope
            ),
            root: fixture.root
        )
        fixture.navigation.pushViewController(route, animated: false)
        fixture.navigation.view.layoutIfNeeded()
        route.updatePropertiesIfNeeded()
        return route
    }

    private func hasLockCover(_ route: ChatRouteViewController) -> Bool {
        route.children.contains { $0 is ScopedLockCoverViewController }
    }

    @Test("a question's large sheet closes when the lock falls on its chat")
    func theQuestionsSheetGoesWithTheChat() async throws {
        let fixture = try await makeFixture()
        defer { tearDown(fixture) }
        fixture.connection.sessionStore.upsert(makeTestSession(id: "asking", workspaceId: "w1", status: .busy))
        let route = push("asking", workspaceId: "w1", in: fixture)
        fixture.connection.storeAskRequest(
            AskRequest(
                id: "a1", sessionId: "asking",
                questions: [AskQuestion(id: "q", question: "Paint the shed?", options: [AskOption(value: "y", label: "Yes")], multiSelect: false)],
                allowCustom: true, timeout: nil, workspaceId: "w1"
            ),
            for: "asking", isFocusedSession: true
        )
        var expand: UIButton?
        let asked = await waitForMainActorCondition(timeout: .seconds(5)) {
            fixture.navigation.view.layoutIfNeeded()
            expand = route.chat?.composer.bar.askCard?.view.descendants(of: UIButton.self).first { $0.accessibilityIdentifier == "ask.expand" }
            return expand != nil
        }
        #expect(asked, "the chat shows no question")
        try #require(expand).sendActions(for: .touchUpInside)
        func sheet() -> UIViewController? { fixture.window.rootViewController?.presentedViewController }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { sheet().map { $0 is AskCardExpandedViewController && !$0.isBeingPresented } == true })

        fixture.locks.lock(.workspace(serverId: fixture.serverId, workspaceId: "w1"))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            fixture.navigation.view.layoutIfNeeded()
            return hasLockCover(route) && sheet() == nil
        }, "the sheet stayed over the locked chat")
    }

    @Test("a sheet opened from a chat closes when the lock falls on it")
    func aSheetGoesWithTheChat() async throws {
        let fixture = try await makeFixture()
        defer { tearDown(fixture) }
        fixture.connection.sessionStore.upsert(makeTestSession(id: "painter", workspaceId: "w1", status: .stopped))
        let route = push("painter", workspaceId: "w1", in: fixture)
        Router.present(UIViewController(), presentation: .sheet.inNavigation(), from: try #require(route.chat), theme: fixture.root.themeStore)
        func sheet() -> UIViewController? { fixture.window.rootViewController?.presentedViewController }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { sheet().map { !$0.isBeingPresented } == true })
        fixture.locks.lock(.workspace(serverId: fixture.serverId, workspaceId: "w1"))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            fixture.navigation.view.layoutIfNeeded()
            return hasLockCover(route) && sheet() == nil
        })
    }

    @Test("a session that moves into a locked workspace is covered at once, stays covered on Back, and reveals its chat when unlocked")
    func movedSessionFollowsTheLockAcrossCoverBackAndUnlock() async throws {
        let fixture = try await makeFixture()
        defer { tearDown(fixture) }
        fixture.connection.sessionStore.upsert(makeTestSession(id: "child", workspaceId: "w1", status: .stopped))
        let moved = push("child", workspaceId: "w1", in: fixture)
        let chat = try #require(moved.chat, "an unlocked session shows its chat")
        #expect(!hasLockCover(moved))

        // The refreshed record puts the session in w2, which is locked. The route was pushed with w1.
        fixture.locks.lock(.workspace(serverId: fixture.serverId, workspaceId: "w2"))
        fixture.connection.sessionStore.upsert(makeTestSession(id: "child", workspaceId: "w2", status: .stopped))

        let covered = await waitForMainActorCondition(timeout: .seconds(3)) {
            fixture.navigation.view.layoutIfNeeded()
            return moved.chat == nil && hasLockCover(moved)
        }
        #expect(covered, "the chat stayed up (or no cover showed) for a session in a locked workspace")
        #expect(chat.viewIfLoaded?.superview == nil, "the chat's content is still in the hierarchy")

        // Unlocking the new workspace brings the chat back.
        fixture.locks.noteCreated(.workspace(serverId: fixture.serverId, workspaceId: "w2"))
        let revealed = await waitForMainActorCondition(timeout: .seconds(3)) {
            fixture.navigation.view.layoutIfNeeded()
            return moved.chat != nil && !hasLockCover(moved)
        }
        #expect(revealed, "unlocking the new workspace did not bring the chat back")

        // A route under a newer one never updated while hidden must come up covered on Back.
        fixture.connection.sessionStore.upsert(makeTestSession(id: "under", workspaceId: "w1", status: .stopped))
        fixture.connection.sessionStore.upsert(makeTestSession(id: "top", workspaceId: "w1", status: .stopped))
        let under = push("under", workspaceId: "w1", in: fixture)
        #expect(under.chat != nil)
        _ = push("top", workspaceId: "w1", in: fixture)

        fixture.locks.lock(.workspace(serverId: fixture.serverId, workspaceId: "w4"))
        fixture.connection.sessionStore.upsert(makeTestSession(id: "under", workspaceId: "w4", status: .stopped))
        fixture.navigation.popViewController(animated: false)
        fixture.navigation.view.layoutIfNeeded()

        #expect(fixture.navigation.topViewController === under)
        let coveredOnBack = await waitForMainActorCondition(timeout: .seconds(3)) {
            fixture.navigation.view.layoutIfNeeded()
            return under.chat == nil && hasLockCover(under)
        }
        #expect(coveredOnBack, "Back revealed the chat of a session in a locked workspace")

        // A mounted chat retries its own loads; releasing it first means the requests it still
        // had running end with this test, not after the handler that answers them.
        fixture.navigation.setViewControllers([], animated: false)
        #expect(await fixture.routes.settle(), "a request outlived the test that answered it")
    }

    @Test("an already-open subagent chat is covered as soon as its parent session's lock comes back")
    func openSubagentChatIsCoveredWhenParentLockComesBack() async throws {
        let fixture = try await makeFixture()
        defer { tearDown(fixture) }
        let parent = makeTestSession(id: "sess-parent", workspaceId: "w1", status: .stopped)
        var subagent = makeTestSession(id: "sess-parent.7", workspaceId: "w1", status: .stopped)
        subagent.parentSessionId = parent.id
        fixture.connection.sessionStore.upsert(parent)
        fixture.connection.sessionStore.upsert(subagent)

        // Parent is locked, then unlocked for the current generation so the subagent chat opens.
        fixture.locks.lock(.session(serverId: fixture.serverId, sessionId: parent.id), unlockedForNow: true)
        let route = push(subagent.id, workspaceId: "w1", in: fixture)
        let openChat = try #require(route.chat, "an unlocked parent lets its subagent chat open")
        #expect(!hasLockCover(route))

        // App leaves foreground and returns: the temporary unlock ends and the parent lock returns.
        AppLockService.shared.appDidEnterBackground()
        AppLockService.shared.sceneDidBecomeActive()

        let covered = await waitForMainActorCondition(timeout: .seconds(3)) {
            fixture.navigation.view.layoutIfNeeded()
            return route.chat == nil && hasLockCover(route)
        }
        #expect(covered, "the open subagent chat stayed visible after its parent lock returned")
        #expect(openChat.viewIfLoaded?.superview == nil, "the subagent chat's view stayed in the hierarchy")

        fixture.navigation.setViewControllers([], animated: false)
        #expect(await fixture.routes.settle(), "a request outlived the test that answered it")
    }

    @Test("a busy subagent stays locked after a recent-list refresh prunes it from the session store")
    func busySubagentStaysCoveredAfterRecentListRefreshPrunesIt() async throws {
        let fixture = try await makeFixture()
        defer { tearDown(fixture) }
        let oldCreatedAt = Date().addingTimeInterval(-600)
        let parent = makeTestSession(id: "sess-parent", workspaceId: "w1", status: .ready)
        var subagent = Session(
            id: "sess-parent.9",
            workspaceId: "w1",
            name: "Worker",
            status: .busy,
            createdAt: oldCreatedAt,
            lastActivity: Date(),
            messageCount: 2,
            tokens: .init(input: 10, output: 10),
            cost: 0
        )
        subagent.parentSessionId = parent.id
        fixture.connection.sessionStore.upsert(parent)
        fixture.connection.sessionStore.upsert(subagent)

        fixture.locks.lock(.session(serverId: fixture.serverId, sessionId: parent.id), unlockedForNow: true)
        let route = push(subagent.id, workspaceId: "w1", in: fixture)
        let openChat = try #require(route.chat, "an unlocked parent lets its busy subagent chat open")
        #expect(!hasLockCover(route))

        // Mirror Pi Roam's /sessions/recent refresh on connect: omits subagents, pruning the >180s busy record.
        fixture.connection.sessionStore.applyRecentWorkspaceSummaryProjection(
            workspaceIds: ["w1"],
            summaries: [SessionSummary(from: parent)]
        )
        #expect(fixture.connection.sessionStore.session(id: subagent.id) == nil)

        // Ask notification redaction must still know this subagent belongs to the locked parent.
        let ask = AskRequest(
            id: "ask-sub-1",
            sessionId: subagent.id,
            questions: [AskQuestion(id: "q1", question: "Secret?", options: [], multiSelect: false)],
            allowCustom: true,
            timeout: nil,
            workspaceId: "w1"
        )
        #expect(fixture.connection.askTextIsLocked(ask)(), "askTextIsLocked lost the parent lock after list refresh pruned the subagent")

        // Leaving and returning to the app ends the temporary unlock: the subagent chat must be covered.
        AppLockService.shared.appDidEnterBackground()
        AppLockService.shared.sceneDidBecomeActive()

        let covered = await waitForMainActorCondition(timeout: .seconds(3)) {
            fixture.navigation.view.layoutIfNeeded()
            return route.chat == nil && hasLockCover(route)
        }
        #expect(covered, "the busy subagent chat stayed visible after list refresh pruned it and the lock returned")
        #expect(openChat.viewIfLoaded?.superview == nil)

        fixture.navigation.setViewControllers([], animated: false)
        #expect(await fixture.routes.settle(), "a request outlived the test that answered it")
    }

    @Test("parent links load beside the refresh without mutating lists, blocking slow servers, retrying 404s, or running without a lock")
    func listRefreshLoadsUnloadedMiddleAncestorsWhenSessionLockExists() async throws {
        let serverId = "sha256:refresh-ancestors-\(UUID().uuidString)"
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let recentJSON = """
        {"sessions":[
          {"id":"grandchild-r","workspaceId":"w1","name":"Grandchild","status":"ready","createdAt":\(nowMs),"lastActivity":\(nowMs),"messageCount":1,"tokens":{"input":0,"output":0},"cost":0,"parentSessionId":"middle-r"},
          {"id":"orphan-r","workspaceId":"w1","name":"Orphan","status":"ready","createdAt":\(nowMs),"lastActivity":\(nowMs),"messageCount":1,"tokens":{"input":0,"output":0},"cost":0,"parentSessionId":"deleted-parent"}
        ]}
        """
        let routes = TestURLProtocol.routeScope { request in
            if request.url?.path == "/sessions/recent" {
                return try mockJSONResponse(status: 200, json: recentJSON, for: request)
            }
            if request.url?.path == "/workspaces" {
                return try mockJSONResponse(
                    status: 200,
                    json: #"{"workspaces":[{"id":"w1","name":"W1","skills":[],"createdAt":1,"updatedAt":1}],"summaries":[]}"#,
                    for: request
                )
            }
            return try mockJSONResponse(status: 200, json: "{}", for: request)
        }
        defer { routes.end() }

        let client = makeTestURLProtocolClient(host: "refresh-ancestors.test")
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: client)
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.workspaceStore.workspaces = [makeTestWorkspace(id: "w1", name: "W1")]

        let locks = ScopedLockService.shared
        let restoreLookup = locks.sessionLookup
        locks.sessionLookup = { [coordinator = root.coordinator] sId, sessId in
            coordinator.connection(for: sId)?.sessionStore.session(id: sessId)
        }
        defer {
            locks.sessionLookup = restoreLookup
            locks.forgetServer(serverId)
        }

        // 1. No lock on this server => zero ancestor record requests.
        var asked: [String] = []
        connection._getSessionRecordForTesting = { id in
            asked.append(id)
            throw APIError.server(status: 404, message: "Not found")
        }
        await connection.refreshSessionList(force: true)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(asked.isEmpty, "list refresh requested ancestors even though no session lock existed")

        // 2. With a session lock: a slow server does NOT hold up refreshSessionList;
        //    the lists stay unchanged (old middle-r is NOT inserted into sessionStore);
        //    a 404 is asked only once across refreshes, and a locked parent deleted while the
        //    phone was away (its own parent known) hands its lock to its child.
        locks.lock(.session(serverId: serverId, sessionId: "root-r"))
        locks.lock(.session(serverId: serverId, sessionId: "deleted-parent"))
        locks.rememberParent(serverId: serverId, childSessionId: "deleted-parent", parentSessionId: "elder-r")
        var releaseMiddle: CheckedContinuation<Void, Never>?
        connection._getSessionRecordForTesting = { id in
            asked.append(id)
            if id == "deleted-parent" {
                throw APIError.server(status: 404, message: "Not found")
            }
            if id == "middle-r" {
                await withCheckedContinuation { continuation in
                    releaseMiddle = continuation
                }
                var middle = makeTestSession(id: id, workspaceId: "w1", status: .stopped)
                middle.parentSessionId = "root-r"
                return middle
            }
            return makeTestSession(id: id, workspaceId: "w1", status: .stopped)
        }

        await connection.refreshSessionList(force: true)
        // Refresh already completed while middle-r is still in flight!
        #expect(!connection.sessionStore.lastSyncFailed)
        #expect(Set(connection.sessionStore.listProjectionSessions.map(\.id)) == ["grandchild-r", "orphan-r"])
        #expect(connection.sessionStore.session(id: "middle-r") == nil)

        let startedSlowFetch = await waitForMainActorCondition(timeout: .seconds(2)) {
            releaseMiddle != nil
        }
        #expect(startedSlowFetch, "background ancestor task did not start for middle-r")
        releaseMiddle?.resume()
        releaseMiddle = nil

        let lockedGrandchild = await waitForMainActorCondition(timeout: .seconds(2)) {
            locks.isLocked(locks.sessionTarget(serverId: serverId, sessionId: "grandchild-r"))
        }
        #expect(lockedGrandchild, "grandchild-r was not locked by root-r after background ancestor link load")
        let handedOver = await waitForMainActorCondition(timeout: .seconds(2)) {
            locks.isFlagged(.session(serverId: serverId, sessionId: "orphan-r"))
        }
        #expect(handedOver, "the child of a deleted locked parent got no lock of its own to remove")
        #expect(!locks.isFlagged(.session(serverId: serverId, sessionId: "deleted-parent")))
        // Session lists stayed unchanged: middle-r was NOT upserted into sessionStore or list projection.
        #expect(connection.sessionStore.session(id: "middle-r") == nil)
        #expect(Set(connection.sessionStore.listProjectionSessions.map(\.id)) == ["grandchild-r", "orphan-r"])

        // A second refresh must NOT re-ask for the 404 deleted-parent (or already-learned middle-r).
        let deletedCountAfterFirst = asked.filter { $0 == "deleted-parent" }.count
        #expect(deletedCountAfterFirst == 1)
        await connection.refreshSessionList(force: true)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(asked.filter { $0 == "deleted-parent" }.count == 1, "404 ancestor was asked more than once")
        #expect(asked.filter { $0 == "middle-r" }.count == 1, "already-learned ancestor was asked again")
    }

    // MARK: - A lock landing as a chat arrives or returns

    enum LateLockMoment: String, CaseIterable, Sendable {
        case pushing, appearing, popping
    }

    /// A project's lock can land while its chat is being pushed, right after
    /// the chat appears, or while it is being popped back to. The chat's side
    /// panel (Files) goes with the chat, never stays beside the lock cover
    /// taking touches, and leaves when the chat is left. Half-written words
    /// in the panel come back after the unlock.
    @Test(arguments: [
        (LateLockMoment.pushing, false, ChatTabsSwitch.Level.off),
        (LateLockMoment.pushing, true, ChatTabsSwitch.Level.off),
        (LateLockMoment.appearing, false, ChatTabsSwitch.Level.off),
        (LateLockMoment.appearing, true, ChatTabsSwitch.Level.off),
        (LateLockMoment.popping, false, ChatTabsSwitch.Level.off),
        (LateLockMoment.popping, true, ChatTabsSwitch.Level.off),
        (LateLockMoment.pushing, false, ChatTabsSwitch.Level.beside),
        (LateLockMoment.pushing, true, ChatTabsSwitch.Level.beside),
        (LateLockMoment.appearing, false, ChatTabsSwitch.Level.beside),
        (LateLockMoment.appearing, true, ChatTabsSwitch.Level.beside),
        (LateLockMoment.popping, false, ChatTabsSwitch.Level.beside),
        (LateLockMoment.popping, true, ChatTabsSwitch.Level.beside),
    ])
    func aLockLandingAsTheChatArrivesClosesItsSidePanel(
        moment: LateLockMoment, words: Bool, level: ChatTabsSwitch.Level
    ) async throws {
        ChatTabsSwitch.override = level
        defer { ChatTabsSwitch.override = nil }
        let serverId = "sha256:late-lock-\(UUID().uuidString)"
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
        })
        defer { routes.end() }
        let root = try await makeTestAppRoot(
            readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "ready-server.test")
        )
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.sessionStore.upsert(makeTestSession(id: "s", workspaceId: "w", status: .stopped))
        let locks = ScopedLockService.shared
        let project = ScopedLockTarget.workspace(serverId: serverId, workspaceId: "w")
        let restoreLookup = locks.sessionLookup
        locks.sessionLookup = { [coordinator = root.coordinator] serverId, sessionId in
            coordinator.connection(for: serverId)?.sessionStore.session(id: sessionId)
        }
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 1133, height: 744)
        window.traitOverrides.appRootEnvironment = root
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .regular
        let route = ChatRouteViewController(
            target: .init(serverId: serverId, sessionId: "s", workspaceId: "w"), root: root
        )
        let stack = UINavigationController(rootViewController: UIViewController())
        if moment != .pushing { stack.pushViewController(route, animated: false) }
        let panes = PaneHostController(primary: stack, panes: root.navigation.panes)
        panes.traitOverrides.appRootEnvironment = root
        root.navigation.paneArea = panes
        window.rootViewController = panes
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
            locks.sessionLookup = restoreLookup
            locks.forgetServer(serverId)
        }
        func eventually(_ seconds: Int = 5, _ predicate: () -> Bool) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(seconds)) {
                window.layoutIfNeeded()
                return predicate()
            }
        }
        var written: UITextView?
        func write() {
            guard words, let view = route.chat?.attachedLeaf.frontScreen?.view else { return }
            let field = UITextView(frame: CGRect(x: 20, y: 300, width: 300, height: 80))
            field.text = "Half a thought"
            view.addSubview(field)
            written = field
        }
        if moment == .pushing {
            try await Task.sleep(for: .seconds(1))
            stack.pushViewController(route, animated: true)
        }
        #expect(await eventually { route.chat?.opensPanelsBeside == true })
        route.chat?.showPanel(.files)
        #expect(await eventually { panes.shownCompanion != nil })
        write()
        switch moment {
        case .appearing, .pushing:
            break
        case .popping:
            try await Task.sleep(for: .seconds(1))
            stack.pushViewController(UIViewController(), animated: false)
            #expect(await eventually { route.view.window == nil && panes.shownCompanion == nil })
            try await Task.sleep(for: .milliseconds(200))
            stack.popViewController(animated: true)
            #expect(await eventually { panes.shownCompanion != nil })
        }
        weak var before = route.chat
        locks.lock(project.scope)
        let covered = await eventually {
            route.chat == nil && route.children.contains { $0 is ScopedLockCoverViewController }
        }
        let panelGone = await eventually(4) { panes.shownCompanion == nil }
        #expect(covered, "the lock cover did not replace the chat")
        #expect(panelGone, "the chat's side panel stayed beside the lock cover")
        #expect(
            panes.children.filter { $0 !== stack && !$0.view.isHidden }.isEmpty,
            "a panel stays visible and takes touches beside the lock"
        )
        locks.noteCreated(project)
        #expect(await eventually { route.chat != nil }, "the chat did not come back after unlock")
        if words {
            #expect(route.chat === before, "the chat with half-written words was replaced")
            #expect(
                await eventually { panes.shownCompanion != nil && written?.window != nil },
                "the panel with half-written words stayed hidden after the unlock"
            )
            #expect(written?.text == "Half a thought")
        } else if level == .off {
            #expect(
                await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { panes.shownCompanion == nil },
                "a panel stayed after the unlock with nothing being typed"
            )
        }
        stack.popViewController(animated: false)
        #expect(
            await eventually {
                panes.shownCompanion == nil
                    && panes.children.filter { $0 !== stack && !$0.view.isHidden }.isEmpty
            },
            "the side panel stayed after leaving the chat"
        )
    }

    /// A chat covered with half-written words in Files comes back held as a
    /// link unlocks its project and pushes a page at once. Its panel waits
    /// for the chat to be on screen again: it never stands beside the pushed
    /// page, where a later lock would not cover it.
    @Test(arguments: [ChatTabsSwitch.Level.off, .beside], [true, false])
    func aHeldPanelWaitsForItsChatWhenTheUnlockPushesAPage(level: ChatTabsSwitch.Level, unlocksFirst: Bool) async throws {
        ChatTabsSwitch.override = level
        defer { ChatTabsSwitch.override = nil }
        let serverId = "sha256:unlock-push-\(UUID().uuidString)"
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
        })
        defer { routes.end() }
        let root = try await makeTestAppRoot(
            readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "ready-server.test")
        )
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.sessionStore.upsert(makeTestSession(id: "s", workspaceId: "w", status: .stopped))
        let locks = ScopedLockService.shared
        let project = ScopedLockTarget.workspace(serverId: serverId, workspaceId: "w")
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 1133, height: 744)
        window.traitOverrides.appRootEnvironment = root
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .regular
        let route = ChatRouteViewController(
            target: .init(serverId: serverId, sessionId: "s", workspaceId: "w"), root: root
        )
        let stack = UINavigationController(rootViewController: UIViewController())
        stack.pushViewController(route, animated: false)
        let panes = PaneHostController(primary: stack, panes: root.navigation.panes)
        panes.traitOverrides.appRootEnvironment = root
        root.navigation.paneArea = panes
        window.rootViewController = panes
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
            locks.forgetServer(serverId)
        }
        func eventually(_ predicate: () -> Bool) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return predicate()
            }
        }
        func panelShows() -> Bool { panes.children.contains { $0 !== stack && !$0.view.isHidden } }
        func lock() {
            locks.forgetServer(serverId)
            locks.lock(project.scope)
        }
        #expect(await eventually { route.chat?.opensPanelsBeside == true })
        let chat = try #require(route.chat)
        chat.showPanel(.files)
        #expect(await eventually { panes.shownCompanion != nil })
        let panel = try #require(chat.attachedLeaf.frontScreen?.view)
        let field = UITextView(frame: CGRect(x: 20, y: 300, width: 300, height: 80))
        field.text = "Half a thought"
        panel.addSubview(field)

        lock()
        #expect(await eventually { route.chat == nil && !panelShows() })
        if unlocksFirst { locks.noteCreated(project) }
        stack.pushViewController(UIViewController(), animated: true)
        if !unlocksFirst { locks.noteCreated(project) }
        #expect(await eventually { route.chat === chat && stack.transitionCoordinator == nil && route.view.window == nil })
        #expect(!panelShows(), "the chat's panel stands beside the pushed page")

        // Locked again, and once more, while the chat is away.
        for _ in 0..<2 {
            lock()
            #expect(
                await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { !panelShows() },
                "the panel is readable while its project is locked"
            )
            locks.noteCreated(project)
            #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { !panelShows() })
        }
        lock()
        stack.popViewController(animated: true)
        #expect(await eventually { route.chat == nil && route.view.window != nil && stack.transitionCoordinator == nil })
        #expect(!panelShows(), "the panel came back beside the cover")
        locks.noteCreated(project)
        #expect(
            await eventually { route.chat === chat && panes.shownCompanion != nil && field.window != nil },
            "the half-written words did not come back with their chat"
        )
        #expect(field.text == "Half a thought")
    }

    /// While a back swipe is under way the chat's screen has left its stack, and the swipe can still be called off:
    /// an update then leaves the panel and what is written in it alone.
    @Test(arguments: [ChatTabsSwitch.Level.off, .beside])
    func aBackSwipeCalledOffKeepsThePanelAndItsWords(level: ChatTabsSwitch.Level) async throws {
        ChatTabsSwitch.override = level
        defer { ChatTabsSwitch.override = nil }
        let fixture = try await makeFixture()
        defer { tearDown(fixture) }
        // Files is asked for here too.
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
        })
        defer { routes.end() }
        fixture.connection.sessionStore.upsert(makeTestSession(id: "s", workspaceId: "w1", status: .stopped))
        fixture.window.frame = CGRect(x: 0, y: 0, width: 1133, height: 744)
        fixture.window.traitOverrides.horizontalSizeClass = .regular
        fixture.window.traitOverrides.verticalSizeClass = .regular
        fixture.window.rootViewController = nil
        let panes = PaneHostController(primary: fixture.navigation, panes: fixture.root.navigation.panes)
        panes.traitOverrides.appRootEnvironment = fixture.root
        fixture.window.rootViewController = panes
        let route = push("s", workspaceId: "w1", in: fixture)
        func eventually(_ predicate: () -> Bool) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(5)) {
                fixture.window.layoutIfNeeded()
                return predicate()
            }
        }
        #expect(await eventually { route.chat?.opensPanelsBeside == true })
        let chat = try #require(route.chat)
        chat.showPanel(.files)
        #expect(await eventually { panes.shownCompanion != nil && chat.attachedLeaf.frontScreen != nil })
        let field = UITextView(frame: CGRect(x: 20, y: 300, width: 300, height: 80))
        field.text = "Half a thought"
        try #require(chat.attachedLeaf.frontScreen?.view).addSubview(field)

        let swipe = HeldPop()
        let delegate = fixture.navigation.delegate
        fixture.navigation.delegate = swipe
        defer { fixture.navigation.delegate = delegate }
        fixture.navigation.popViewController(animated: true)
        #expect(await eventually { fixture.navigation.transitionCoordinator?.isInteractive == true })
        swipe.interaction.update(0.3)
        for _ in 0..<5 {
            chat.setNeedsUpdateProperties()
            chat.updatePropertiesIfNeeded()
            await Task.yield()
        }
        #expect(chat.model.panel == .files)
        swipe.interaction.cancel()
        #expect(await eventually { fixture.navigation.transitionCoordinator == nil })
        #expect(fixture.navigation.topViewController === route)
        #expect(await eventually { panes.shownCompanion != nil && field.window != nil }, "the panel's words were lost")
        #expect(field.text == "Half a thought")
    }

    /// The cover takes the keyboard from the panel's search field too, which
    /// holds no words that would keep the chat.
    @Test func theCoverEndsAPanelsSearchKeyboard() async throws {
        ChatTabsSwitch.override = .off
        defer { ChatTabsSwitch.override = nil }
        let fixture = try await makeFixture()
        defer { tearDown(fixture) }
        fixture.connection.sessionStore.upsert(makeTestSession(id: "s", workspaceId: "w1", status: .stopped))
        fixture.window.frame = CGRect(x: 0, y: 0, width: 1133, height: 744)
        fixture.window.traitOverrides.horizontalSizeClass = .regular
        fixture.window.traitOverrides.verticalSizeClass = .regular
        fixture.window.rootViewController = nil
        let panes = PaneHostController(primary: fixture.navigation, panes: fixture.root.navigation.panes)
        panes.traitOverrides.appRootEnvironment = fixture.root
        fixture.window.rootViewController = panes
        let route = push("s", workspaceId: "w1", in: fixture)
        func eventually(_ predicate: () -> Bool) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(5)) {
                fixture.window.layoutIfNeeded()
                return predicate()
            }
        }
        #expect(await eventually { route.chat?.opensPanelsBeside == true })
        route.chat?.showPanel(.files)
        #expect(await eventually { panes.shownCompanion != nil && route.chat?.attachedLeaf.frontScreen != nil })
        let search = UISearchTextField(frame: CGRect(x: 20, y: 300, width: 300, height: 40))
        try #require(route.chat?.attachedLeaf.frontScreen?.view).addSubview(search)
        #expect(await eventually { search.isFirstResponder || search.becomeFirstResponder() })

        fixture.locks.lock(.workspace(serverId: fixture.serverId, workspaceId: "w1"))
        #expect(await eventually { hasLockCover(route) })
        #expect(!search.isFirstResponder, "the search field kept the keyboard under the cover")
    }
}

/// A pop held as a finger holds it, until told to go on or back.
private final class HeldPop: NSObject, UINavigationControllerDelegate, UIViewControllerAnimatedTransitioning {
    let interaction = UIPercentDrivenInteractiveTransition()

    func navigationController(
        _ navigationController: UINavigationController, animationControllerFor operation: UINavigationController.Operation,
        from fromVC: UIViewController, to toVC: UIViewController
    ) -> (any UIViewControllerAnimatedTransitioning)? { self }

    func navigationController(
        _ navigationController: UINavigationController,
        interactionControllerFor animationController: any UIViewControllerAnimatedTransitioning
    ) -> (any UIViewControllerInteractiveTransitioning)? { interaction }

    func transitionDuration(using context: (any UIViewControllerContextTransitioning)?) -> TimeInterval { 0.2 }

    func animateTransition(using context: any UIViewControllerContextTransitioning) {
        guard let from = context.view(forKey: .from), let to = context.view(forKey: .to) else {
            return context.completeTransition(false)
        }
        context.containerView.insertSubview(to, belowSubview: from)
        UIView.animate(withDuration: 0.2) {
            from.transform = CGAffineTransform(translationX: 300, y: 0)
        } completion: { _ in
            from.transform = .identity
            context.completeTransition(!context.transitionWasCancelled)
        }
    }
}
