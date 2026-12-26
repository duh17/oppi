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
}
