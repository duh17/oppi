import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// Deleting a session from a list asks the server first. The device drops the
/// session only once the server no longer has it.
@Suite("Session list delete", .serialized)
@MainActor
struct SessionListLifecycleDeleteTests {
    private let serverId = "delete-server"
    private let workspaceId = "w1"

    private func makeConnection(sessions: [Session]) async -> ServerConnection {
        let config = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: config)
        let client = APIClient(
            environment: OppiClientEnvironment(baseURL: URL(string: "http://localhost:7749")!, bearerToken: "sk_test"),
            configuration: config
        )
        let connection = ServerConnection()
        await configureTestConnection(connection, credentials: makeTestCredentials(fingerprint: serverId))
        connection.setAPIClientForTesting(client)
        for session in sessions { connection.sessionStore.upsert(session) }
        return connection
    }

    private func response(status: Int, json: String) -> (Data, HTTPURLResponse) {
        (
            Data(json.utf8),
            testUnwrap(HTTPURLResponse(
                url: testUnwrap(URL(string: "http://localhost:7749")),
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            ))
        )
    }

    /// What the device keeps for a session: its draft and its cached timeline.
    private struct Seeded {
        let session: Session
        let draftKey: ComposerDraftKey
        let drafts: ComposerDraftStore
    }

    private func seed(_ connection: ServerConnection, sessionId: String) async -> Seeded {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "session-delete-\(UUID().uuidString).json", directoryHint: .notDirectory)
        let drafts = ComposerDraftStore(fileURL: url, saveDelay: .seconds(60))
        await drafts.load()
        let session = makeTestSession(id: sessionId, workspaceId: workspaceId)
        connection.sessionStore.upsert(session)
        let key = testUnwrap(ComposerDraftKey(
            serverID: serverId,
            workspaceID: SessionRouteScope.workspace(workspaceId).composerDraftScopeID,
            sessionID: sessionId
        ))
        drafts.setDraft(ComposerDraftPayload(text: "unsent words", repoPointers: []), for: key)
        await TimelineCache.shared.saveTrace(sessionId, serverId: serverId, events: [
            TraceEvent(
                id: "cached-1", type: .assistant, timestamp: "2026-02-11T00:00:00Z", text: "cached", tool: nil,
                args: nil, output: nil, toolCallId: nil, toolName: nil, isError: nil, thinking: nil
            ),
        ])
        return Seeded(session: session, draftKey: key, drafts: drafts)
    }

    private func delete(_ seeded: Seeded, on connection: ServerConnection) async -> (deleted: Bool, errors: [String]) {
        var errors: [String] = []
        let deleted = await SessionListLifecycle.delete(
            seeded.session,
            scope: .workspace(workspaceId),
            serverId: serverId,
            connection: connection,
            drafts: seeded.drafts,
            onError: { errors.append($0) }
        )
        return (deleted, errors)
    }

    private func keepsEverything(_ seeded: Seeded, _ connection: ServerConnection) async -> Bool {
        let cached = await TimelineCache.shared.loadTrace(seeded.session.id, serverId: serverId)
        return connection.sessionStore.sessions.map(\.id) == [seeded.session.id]
            && seeded.drafts.record(for: seeded.draftKey)?.payload.text == "unsent words"
            && cached != nil
    }

    private func keepsNothing(_ seeded: Seeded, _ connection: ServerConnection) async -> Bool {
        let cached = await TimelineCache.shared.loadTrace(seeded.session.id, serverId: serverId)
        return connection.sessionStore.sessions.isEmpty
            && seeded.drafts.record(for: seeded.draftKey) == nil
            && cached == nil
    }

    @Test func aRefusedDeleteKeepsTheSessionItsDraftAndItsCachedTimeline() async {
        defer { TestURLProtocol.handler = nil }
        let connection = await makeConnection(sessions: [])
        let seeded = await seed(connection, sessionId: "refused-\(UUID().uuidString)")
        defer { Task { await TimelineCache.shared.removeTrace(seeded.session.id, serverId: serverId) } }
        TestURLProtocol.handler = { _ in self.response(status: 500, json: "{\"error\":\"disk full\"}") }

        let result = await delete(seeded, on: connection)

        #expect(!result.deleted)
        #expect(result.errors == ["Delete failed: disk full"])
        #expect(await keepsEverything(seeded, connection))
    }

    @Test func aDeleteTheServerAcceptsDropsTheSessionItsDraftAndItsCachedTimeline() async {
        defer { TestURLProtocol.handler = nil }
        let connection = await makeConnection(sessions: [])
        let seeded = await seed(connection, sessionId: "deleted-\(UUID().uuidString)")
        TestURLProtocol.handler = { _ in self.response(status: 200, json: "{}") }

        let result = await delete(seeded, on: connection)

        #expect(result.deleted)
        #expect(result.errors.isEmpty)
        #expect(await keepsNothing(seeded, connection))
    }

    @Test func aSessionTheServerAlreadyLostIsDroppedWithItsDraftAndItsCachedTimeline() async {
        defer { TestURLProtocol.handler = nil }
        let connection = await makeConnection(sessions: [])
        let seeded = await seed(connection, sessionId: "gone-\(UUID().uuidString)")
        TestURLProtocol.handler = { _ in self.response(status: 404, json: "{\"error\":\"not found\"}") }

        let result = await delete(seeded, on: connection)

        #expect(result.deleted)
        #expect(result.errors.isEmpty)
        #expect(await keepsNothing(seeded, connection))
    }

    @Test func deletingALockedRootOrMiddleSessionThroughLifecycleKeepsLoadedChildrenLocked() async {
        defer { TestURLProtocol.handler = nil }
        let locks = ScopedLockService.shared
        let restoreLookup = locks.sessionLookup
        let serverId = "delete-lock-\(UUID().uuidString)"
        let config = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: config)
        let client = APIClient(
            environment: OppiClientEnvironment(baseURL: URL(string: "http://localhost:7749")!, bearerToken: "sk_test"),
            configuration: config
        )
        let connection = ServerConnection()
        await configureTestConnection(connection, credentials: makeTestCredentials(fingerprint: serverId))
        connection.setAPIClientForTesting(client)
        connection.setSplitStreamCapabilitiesForTesting()
        locks.sessionLookup = { sId, sessId in
            sId == serverId ? connection.sessionStore.session(id: sessId) : nil
        }
        defer {
            locks.sessionLookup = restoreLookup
            locks.forgetServer(serverId)
        }

        let root = makeTestSession(id: "root-del", workspaceId: workspaceId, status: .stopped)
        var child = makeTestSession(id: "child-del", workspaceId: workspaceId, status: .ready)
        child.parentSessionId = root.id
        var middle = makeTestSession(id: "middle-del", workspaceId: workspaceId, status: .stopped)
        middle.parentSessionId = root.id
        var grandchild = makeTestSession(id: "grandchild-del", workspaceId: workspaceId, status: .ready)
        grandchild.parentSessionId = middle.id
        for session in [root, child, middle, grandchild] {
            connection.sessionStore.upsert(session)
        }
        locks.lock(.session(serverId: serverId, sessionId: root.id))

        let url = FileManager.default.temporaryDirectory
            .appending(path: "session-delete-lock-\(UUID().uuidString).json", directoryHint: .notDirectory)
        let drafts = ComposerDraftStore(fileURL: url, saveDelay: .seconds(60))
        await drafts.load()
        TestURLProtocol.handler = { _ in self.response(status: 200, json: "{}") }

        // Delete middle: server deletes only middle; loaded grandchild gets its own lock flag and middle's link goes.
        let deletedMiddle = await SessionListLifecycle.delete(
            middle, scope: .workspace(workspaceId), serverId: serverId,
            connection: connection, drafts: drafts, onError: { _ in }
        )
        #expect(deletedMiddle)
        #expect(!locks.isFlagged(.session(serverId: serverId, sessionId: middle.id)))
        #expect(locks.isFlagged(.session(serverId: serverId, sessionId: grandchild.id)))
        #expect(locks.isLocked(.session(grandchild, serverId: serverId)))
        #expect(locks.isLocked(locks.sessionTarget(serverId: serverId, sessionId: grandchild.id)))

        // Delete locked root: server deletes only root; root's flag goes, loaded child gets its own lock flag and Unlock menu.
        let deletedRoot = await SessionListLifecycle.delete(
            root, scope: .workspace(workspaceId), serverId: serverId,
            connection: connection, drafts: drafts, onError: { _ in }
        )
        #expect(deletedRoot)
        #expect(!locks.isFlagged(.session(serverId: serverId, sessionId: root.id)))
        #expect(locks.isFlagged(.session(serverId: serverId, sessionId: child.id)))
        #expect(locks.isLocked(.session(child, serverId: serverId)))
        #expect(locks.isLocked(locks.sessionTarget(serverId: serverId, sessionId: child.id)))
        #expect(locks.isLocked(.session(grandchild, serverId: serverId)))

        // Child's own row menu offers Unlock (so its lock can be removed).
        let menu = SessionListRowMenus.menu(
            for: child,
            actions: SessionListRowActions(open: { _ in }, lockTarget: { .session($0, serverId: serverId) }),
            in: UIView(),
            locks: locks
        )
        #expect(SessionListRowMenusLockGateTests.findAction("Unlock", in: menu) != nil)
    }
}

@Suite("Session list row menu lock gate", .serialized)
@MainActor
struct SessionListRowMenusLockGateTests {
    static func findAction(_ title: String, in element: UIMenuElement) -> UIAction? {
        if let action = element as? UIAction, action.title == title { return action }
        if let menu = element as? UIMenu {
            for child in menu.children {
                if let found = findAction(title, in: child) { return found }
            }
        }
        return nil
    }

    @Test func lockedSessionRowActionsDoNotRunWithoutUnlockGate() throws {
        let serverId = "row-menu-gate-\(UUID().uuidString)"
        let locks = ScopedLockService.shared
        locks.lock(.session(serverId: serverId, sessionId: "locked-s"))
        defer { locks.forgetServer(serverId) }

        var stopped = 0
        var resumed = 0
        var deleted = 0
        var archived = 0
        var dismissed = 0

        let running = makeTestSession(id: "locked-s", workspaceId: "w1", status: .busy)
        var stoppedWithError = makeTestSession(id: "locked-s", workspaceId: "w1", status: .stopped)
        stoppedWithError.programStatus = ProgramStatus(state: .error, message: "model failed", since: Date())

        let ordinaryActions = SessionListRowActions(
            open: { _ in },
            stop: { _ in stopped += 1 },
            resume: { _ in resumed += 1 },
            delete: { _ in { deleted += 1 } },
            dismiss: { _ in { dismissed += 1 } },
            lockTarget: { session in .session(session, serverId: serverId) }
        )
        let placesActions = SessionListRowActions(
            open: { _ in },
            archive: { _ in { archived += 1 } },
            lockTarget: { session in .session(session, serverId: serverId) }
        )

        // Swipe Stop (including full swipe) on locked running session must not run immediately without gating.
        let runningSwipe = SessionListRowMenus.trailingSwipe(for: running, actions: ordinaryActions, palette: ThemeID.dark.palette)
        let stopSwipe = try #require(runningSwipe.actions.first { $0.title == "Stop" })
        stopSwipe.handler(stopSwipe, UIView()) { _ in }
        #expect(stopped == 0, "Stop swipe ran without lock gate on a locked session")

        // Swipe Dismiss / Resume / Delete on locked stopped session must not run immediately without gating.
        let stoppedSwipe = SessionListRowMenus.trailingSwipe(for: stoppedWithError, actions: ordinaryActions, palette: ThemeID.dark.palette)
        for title in ["Dismiss", "Resume", "Delete"] {
            let button = try #require(stoppedSwipe.actions.first { $0.title == title })
            button.handler(button, UIView()) { _ in }
        }
        #expect(dismissed == 0, "Dismiss swipe ran without lock gate")
        #expect(resumed == 0, "Resume swipe ran without lock gate")
        #expect(deleted == 0, "Delete swipe ran without lock gate")

        // Menu Archive on locked places session must not run immediately without gating.
        let placesMenu = SessionListRowMenus.menu(for: running, actions: placesActions, in: UIView())
        Self.findAction("Archive", in: placesMenu)?.performWithSender(nil, target: nil)
        #expect(archived == 0, "Archive menu ran without lock gate")
    }

    private func makeIsolatedLocks(
        outcomes: [DeviceOwnerAuthentication.Outcome]
    ) throws -> (locks: ScopedLockService, appLock: AppLockService, prompts: () -> Int) {
        let defaults = try #require(UserDefaults(suiteName: "SessionListRowMenusLockGate-\(UUID().uuidString)"))
        AppLockSettings.setTimeout(.off, in: defaults)
        let queue = OSAllocatedUnfairLock(initialState: outcomes)
        let promptCount = OSAllocatedUnfairLock(initialState: 0)
        let appLock = AppLockService(
            defaults: defaults,
            availability: { .available },
            method: { .faceID },
            authenticator: { _, _ in
                promptCount.withLock { $0 += 1 }
                return queue.withLock { list in list.isEmpty ? .cancelled : list.removeFirst() }
            },
            didTurnOn: {}
        )
        let locks = ScopedLockService(defaults: defaults, appLock: appLock, didLock: { _ in })
        return (locks, appLock, { promptCount.withLock { $0 } })
    }

    @Test func lockedAndChildSessionLifecycleActionsAskToUnlockAcrossSwipeMenuAndVoiceOver() async throws {
        let serverId = "row-gate-iso-\(UUID().uuidString)"
        let (locks, appLock, prompts) = try makeIsolatedLocks(outcomes: [
            // Direct lock: cancelled for Stop swipe, Stop menu, Stop VO, Dismiss swipe, Resume menu, Delete VO, Archive swipe, Archive menu, Archive VO
            .cancelled, .cancelled, .cancelled, .cancelled, .cancelled, .cancelled, .cancelled, .cancelled, .cancelled,
            // Parent lock: cancelled for child Stop full swipe + child Archive VO
            .cancelled, .cancelled,
            // Approved: unlocks and runs Stop, then relock -> Delete, then relock -> Resume, then relock -> Dismiss, then relock -> Archive
            .success, .success, .success, .success, .success,
        ])

        let parent = makeTestSession(id: "parent-locked", workspaceId: "w1", status: .busy)
        var child = makeTestSession(id: "child-of-locked", workspaceId: "w1", status: .busy)
        child.parentSessionId = parent.id
        var stoppedWithError = makeTestSession(id: "parent-locked", workspaceId: "w1", status: .stopped)
        stoppedWithError.programStatus = ProgramStatus(state: .error, message: "provider timed out", since: Date())
        locks.sessionLookup = { sId, sessId in
            guard sId == serverId else { return nil }
            if sessId == parent.id { return parent }
            if sessId == child.id { return child }
            return nil
        }
        locks.lock(.session(serverId: serverId, sessionId: parent.id))

        var stopped = 0
        var resumed = 0
        var deleted = 0
        var archived = 0
        var dismissed = 0
        var pinned = 0
        var opened = 0

        let ordinaryActions = SessionListRowActions(
            open: { _ in opened += 1 },
            stop: { _ in stopped += 1 },
            resume: { _ in resumed += 1 },
            delete: { _ in { deleted += 1 } },
            dismiss: { _ in { dismissed += 1 } },
            lockTarget: { session in .session(session, serverId: serverId) },
            pin: { _ in PinMenu.Toggle(title: "Pin", symbol: "pin", identifier: "pin") { pinned += 1 } }
        )
        let placesActions = SessionListRowActions(
            open: { _ in opened += 1 },
            archive: { _ in { archived += 1 } },
            lockTarget: { session in .session(session, serverId: serverId) },
            pin: { _ in PinMenu.Toggle(title: "Pin", symbol: "pin", identifier: "pin") { pinned += 1 } }
        )

        func invokeSwipe(_ config: UISwipeActionsConfiguration, title: String) throws {
            let button = try #require(config.actions.first { $0.title == title })
            button.handler(button, UIView()) { _ in }
        }
        func invokeVO(_ actions: [UIAccessibilityCustomAction], name: String) throws {
            let action = try #require(actions.first { $0.name == name })
            _ = action.actionHandler?(action)
        }

        // 1. Cancelled auth: nothing runs across swipe, menu, and VoiceOver for all 5 actions.
        let runSwipe = SessionListRowMenus.trailingSwipe(for: parent, actions: ordinaryActions, palette: ThemeID.dark.palette, locks: locks)
        #expect(runSwipe.performsFirstActionWithFullSwipe, "Stop stays the full-swipe action")
        try invokeSwipe(runSwipe, title: "Stop")
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { prompts() == 1 })

        let runMenu = SessionListRowMenus.menu(for: parent, actions: ordinaryActions, in: UIView(), locks: locks)
        try #require(Self.findAction("Stop", in: runMenu)).performWithSender(nil, target: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { prompts() == 2 })

        let runVO = SessionListRowMenus.accessibilityActions(for: parent, actions: ordinaryActions, locks: locks)
        try invokeVO(runVO, name: "Stop")
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { prompts() == 3 })

        let stopSwipe = SessionListRowMenus.trailingSwipe(for: stoppedWithError, actions: ordinaryActions, palette: ThemeID.dark.palette, locks: locks)
        try invokeSwipe(stopSwipe, title: "Dismiss")
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { prompts() == 4 })

        let stopMenu = SessionListRowMenus.menu(for: stoppedWithError, actions: ordinaryActions, in: UIView(), locks: locks)
        try #require(Self.findAction("Resume", in: stopMenu)).performWithSender(nil, target: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { prompts() == 5 })

        let stopVO = SessionListRowMenus.accessibilityActions(for: stoppedWithError, actions: ordinaryActions, locks: locks)
        try invokeVO(stopVO, name: "Delete")
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { prompts() == 6 })

        let placeSwipe = SessionListRowMenus.trailingSwipe(for: parent, actions: placesActions, palette: ThemeID.dark.palette, locks: locks)
        try invokeSwipe(placeSwipe, title: "Archive")
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { prompts() == 7 })

        let placeMenu = SessionListRowMenus.menu(for: parent, actions: placesActions, in: UIView(), locks: locks)
        try #require(Self.findAction("Archive", in: placeMenu)).performWithSender(nil, target: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { prompts() == 8 })

        let placeVO = SessionListRowMenus.accessibilityActions(for: parent, actions: placesActions, locks: locks)
        try invokeVO(placeVO, name: "Archive")
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { prompts() == 9 })

        // 2. Child session inheriting parent's lock asks to unlock on full-swipe Stop and VoiceOver Archive.
        let childSwipe = SessionListRowMenus.trailingSwipe(for: child, actions: ordinaryActions, palette: ThemeID.dark.palette, locks: locks)
        #expect(childSwipe.performsFirstActionWithFullSwipe)
        let firstSwipe = try #require(childSwipe.actions.first)
        #expect(firstSwipe.title == "Stop")
        firstSwipe.handler(firstSwipe, UIView()) { _ in }
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { prompts() == 10 })

        let childPlaceVO = SessionListRowMenus.accessibilityActions(for: child, actions: placesActions, locks: locks)
        try invokeVO(childPlaceVO, name: "Archive")
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { prompts() == 11 })

        #expect(stopped == 0 && resumed == 0 && deleted == 0 && archived == 0 && dismissed == 0)

        // 3. Unchanged actions (Pin, Open, Copy Session ID, Lock) do NOT add an unlock gate in SessionListRowMenus.
        try invokeSwipe(runSwipe, title: "Pin")
        try #require(Self.findAction("Open", in: runMenu)).performWithSender(nil, target: nil)
        try #require(Self.findAction("Copy Session ID", in: runMenu)).performWithSender(nil, target: nil)
        #expect(pinned == 1)
        #expect(opened == 1)
        #expect(UIPasteboard.general.string == parent.id)
        #expect(prompts() == 11, "Pin, Open, and Copy Session ID must not trigger extra menu prompts")

        // 4. Approved auth unlocks and runs each of the 5 actions (relocking between each).
        try invokeSwipe(runSwipe, title: "Stop")
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { stopped == 1 && prompts() == 12 })

        appLock.appDidEnterBackground()
        appLock.sceneDidBecomeActive()
        try invokeSwipe(stopSwipe, title: "Delete")
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { deleted == 1 && prompts() == 13 })

        appLock.appDidEnterBackground()
        appLock.sceneDidBecomeActive()
        try invokeSwipe(stopSwipe, title: "Resume")
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { resumed == 1 && prompts() == 14 })

        appLock.appDidEnterBackground()
        appLock.sceneDidBecomeActive()
        try invokeVO(stopVO, name: "Dismiss")
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { dismissed == 1 && prompts() == 15 })

        appLock.appDidEnterBackground()
        appLock.sceneDidBecomeActive()
        try invokeVO(placeVO, name: "Archive")
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { archived == 1 && prompts() == 16 })
    }

    @Test func pluginScreenSessionRowVoiceOverArchiveAsksToUnlockOnLockedSession() async throws {
        let serverId = "plugin-vo-gate-\(UUID().uuidString)"
        let (locks, _, prompts) = try makeIsolatedLocks(outcomes: [.cancelled, .success])
        let deleteCalls = OSAllocatedUnfairLock(initialState: 0)
        let routes = TestURLProtocol.routeScope { request in
            if request.httpMethod == "DELETE" {
                deleteCalls.withLock { $0 += 1 }
                return try mockJSONResponse(status: 200, json: "{}", for: request)
            }
            return try mockJSONResponse(status: 200, json: "{}", for: request)
        }
        defer { routes.end() }

        let client = makeTestURLProtocolClient(host: "plugin-vo-gate.test")
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: client)
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        connection.serverCapabilities?.places = ServerInfo.CapabilityVersion(version: 1)
        let session = makeTestSession(id: "s-vo-locked", workspaceId: "place-1", status: .ready)
        connection.sessionStore.upsert(session)
        locks.sessionLookup = { sId, sessId in
            sId == serverId ? connection.sessionStore.session(id: sessId) : nil
        }
        locks.lock(.session(serverId: serverId, sessionId: session.id))

        let page = try JSONDecoder().decode(PluginScreenPage.self, from: JSONEncoder().encode(JSONValue.object([
            "title": .string("Shop"),
            "sections": .array([.object([
                "id": .string("sessions"),
                "rows": .array([.object([
                    "kind": .string("session"),
                    "id": .string(session.id),
                    "title": .string("Locked Place Chat"),
                    "place": .string("place-1"),
                    "at": .number(1_766_394_000_000),
                ])]),
            ])]),
        ])))
        let screen = PluginScreenViewController(
            entry: "oppi.place.page", scope: "server", page: "place-1", title: "Shop",
            root: root, connection: connection, given: page
        )
        screen.scopedLocks = locks
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        defer {
            screen.sessionTallies.stopAll()
            hideTestWindow(window)
        }

        let cellReady = await waitForMainActorCondition(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            screen.updatePropertiesIfNeeded()
            screen.collectionView.layoutIfNeeded()
            return screen.collectionView.visibleCells.contains {
                $0.accessibilityCustomActions?.contains { $0.name == "Archive" } == true
            }
        }
        #expect(cellReady)
        let cell = try #require(screen.collectionView.visibleCells.first {
            $0.accessibilityCustomActions?.contains { $0.name == "Archive" } == true
        })
        let archiveAction = try #require(cell.accessibilityCustomActions?.first { $0.name == "Archive" })

        // Refused auth: nothing archived.
        _ = archiveAction.actionHandler?(archiveAction)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { prompts() == 1 })
        try await Task.sleep(for: .milliseconds(80))
        #expect(deleteCalls.withLock { $0 } == 0, "cancelled VoiceOver Archive still archived locked session")

        // Approved auth: archives the session.
        _ = archiveAction.actionHandler?(archiveAction)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { prompts() == 2 && deleteCalls.withLock { $0 } == 1 })
    }

    @Test func deleteConfirmedAfterLockClosedReauthenticatesInInboxAndWorkspaceDetail() async throws {
        let serverId = "confirm-reauth-\(UUID().uuidString)"
        // 1: initial unlock before confirmation; 2: cancelled on inbox confirm after lock closed;
        // 3: approved on inbox confirm; 4: cancelled on workspace detail confirm; 5: approved on workspace detail confirm.
        let (locks, appLock, prompts) = try makeIsolatedLocks(outcomes: [.success, .cancelled, .success, .cancelled, .success])
        let deleteCalls = OSAllocatedUnfairLock(initialState: 0)
        let routes = TestURLProtocol.routeScope { request in
            if request.httpMethod == "DELETE" {
                deleteCalls.withLock { $0 += 1 }
                return try mockJSONResponse(status: 200, json: "{}", for: request)
            }
            return try mockJSONResponse(status: 200, json: "{}", for: request)
        }
        defer { routes.end() }

        let client = makeTestURLProtocolClient(host: "confirm-reauth.test")
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: client)
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        connection.scopedLocks = locks

        let workspace = makeTestWorkspace(id: "w1", name: "Notes")
        connection.workspaceStore.upsert(workspace, serverId: serverId)
        let inboxSession = makeTestSession(id: "s-inbox-confirm", workspaceId: workspace.id, status: .stopped)
        let wsSession = makeTestSession(id: "s-ws-confirm", workspaceId: workspace.id, status: .stopped)
        connection.sessionStore.upsert(inboxSession)
        connection.sessionStore.upsert(wsSession)
        locks.lock(.session(serverId: serverId, sessionId: inboxSession.id))
        locks.lock(.session(serverId: serverId, sessionId: wsSession.id))

        // Unlock initially (simulating passing the menu/swipe gate before the confirmation sheet opened).
        #expect(await locks.authorize(.session(inboxSession, serverId: serverId)))
        #expect(prompts() == 1)

        // Lock closes while the confirmation sheet is still on screen.
        appLock.appDidEnterBackground()
        appLock.sceneDidBecomeActive()
        #expect(locks.isLocked(.session(inboxSession, serverId: serverId)))

        // 1. SessionInboxViewController: confirming Delete after lock closed asks again; cancel deletes nothing.
        let inbox = SessionInboxViewController(root: root)
        let pending = SessionInboxViewController.PendingDelete(
            serverId: serverId, routeScope: .workspace(workspace.id), session: inboxSession
        )
        await inbox.delete(pending)
        #expect(prompts() == 2)
        #expect(deleteCalls.withLock { $0 } == 0)
        #expect(connection.sessionStore.session(id: inboxSession.id) != nil)

        // Approving the confirmation prompt completes the delete.
        await inbox.delete(pending)
        #expect(prompts() == 3)
        #expect(deleteCalls.withLock { $0 } == 1)
        #expect(connection.sessionStore.session(id: inboxSession.id) == nil)

        // 2. WorkspaceDetailViewController: confirming Delete after lock closed asks again; cancel deletes nothing.
        appLock.appDidEnterBackground()
        appLock.sceneDidBecomeActive()
        let detail = WorkspaceDetailViewController(
            root: root, target: WorkspaceNavTarget(serverId: serverId, workspace: workspace)
        )
        detail.connection = connection
        await detail.deleteSession(wsSession)
        #expect(prompts() == 4)
        #expect(deleteCalls.withLock { $0 } == 1)
        #expect(connection.sessionStore.session(id: wsSession.id) != nil)

        // Approving completes the delete.
        await detail.deleteSession(wsSession)
        #expect(prompts() == 5)
        #expect(deleteCalls.withLock { $0 } == 2)
        #expect(connection.sessionStore.session(id: wsSession.id) == nil)
    }
}
