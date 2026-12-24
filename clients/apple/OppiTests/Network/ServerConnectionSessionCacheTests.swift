import Foundation
import Testing
@testable import Oppi

@Suite("ServerConnection Session Cache", .serialized)
@MainActor
struct ServerConnectionSessionCacheTests {
    private struct Kept {
        let connection: ServerConnection
        let cache: TimelineCache
        let locks: ScopedLockService
        let serverId: String
        let base: URL
    }

    private static let locked = makeTestSession(id: "locked", workspaceId: "w", name: "Private")
    private static let words = TraceEvent(
        id: "e1", type: .assistant, timestamp: "2026-02-11T00:00:00Z", text: "secret", tool: nil,
        args: nil, output: nil, toolCallId: nil, toolName: nil, isError: nil, thinking: nil
    )

    /// A server with a locked chat and another one, both in the stored list, the locked one's words too.
    private func keepALockedChat(places: Bool) async throws -> Kept {
        let base = FileManager.default.temporaryDirectory.appending(path: "deleted-session-\(UUID().uuidString)")
        let cache = TimelineCache(rootURL: base.appending(path: "cache-root"))
        let serverId = "sha256:deleted-\(UUID().uuidString)"
        let connection = ServerConnection()
        #expect(await configureTestConnection(connection, credentials: makeTestCredentials(fingerprint: serverId)))
        connection.setSplitStreamCapabilitiesForTesting()
        if places { connection.serverCapabilities?.places = .init(version: 2) }
        connection._cacheForTesting = cache
        let defaults = try #require(UserDefaults(suiteName: "deleted-session-\(UUID().uuidString)"))
        let locks = ScopedLockService(
            defaults: defaults, appLock: AppLockService(defaults: defaults, didTurnOn: {}), didLock: { _ in }
        )
        connection.scopedLocks = locks
        let sessions = [Self.locked, makeTestSession(id: "open", workspaceId: "w", name: "Open")]
        for session in sessions { connection.sessionStore.upsert(session) }
        locks.lock(.session(serverId: serverId, sessionId: Self.locked.id))
        await cache.saveSessionList(sessions, serverId: serverId)
        await cache.saveTrace(Self.locked.id, serverId: serverId, events: [Self.words])
        return Kept(connection: connection, cache: cache, locks: locks, serverId: serverId, base: base)
    }

    /// What a start without the server shows is the stored list: a deleted chat there would stand
    /// without its lock.
    @Test func aDeletedLockedChatIsOffTheDiskBeforeItsLockGoes() async throws {
        let kept = try await keepALockedChat(places: false)
        defer { try? FileManager.default.removeItem(at: kept.base) }
        let lock = ScopedLockScope.session(serverId: kept.serverId, sessionId: "locked")
        let before = Date()
        kept.connection.handleAppEvent(.sessionDeleted(sessionId: "locked", workspaceId: "w", emittedAt: 1))
        #expect(kept.locks.isFlagged(lock), "locked while its row is stored")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { !kept.locks.isFlagged(lock) })
        #expect(await kept.cache.loadSessionList(serverId: kept.serverId)?.map(\.id) == ["open"])
        #expect(await kept.cache.loadTrace("locked", serverId: kept.serverId) == nil)

        // Saves that were already on their way: a list read before, and the closing chat's words.
        await kept.cache.saveSessionList([Self.locked], serverId: kept.serverId, asOf: before)
        await kept.cache.saveTrace("locked", serverId: kept.serverId, events: [Self.words])
        #expect(await kept.cache.loadSessionList(serverId: kept.serverId)?.isEmpty == true)
        #expect(await kept.cache.loadTrace("locked", serverId: kept.serverId) == nil)
    }

    /// Archived it may come back: its lock and words stay, its row leaves the stored list, and a list
    /// read after the restore stores it again.
    @Test func anArchivedChatLeavesTheStoredListAndKeepsItsLock() async throws {
        let kept = try await keepALockedChat(places: true)
        defer { try? FileManager.default.removeItem(at: kept.base) }
        await kept.connection.forgetDeletedSession("locked", record: Self.locked, serverId: kept.serverId).value
        #expect(await kept.cache.loadSessionList(serverId: kept.serverId)?.map(\.id) == ["open"])
        #expect(await kept.cache.loadTrace("locked", serverId: kept.serverId) != nil)
        #expect(kept.locks.isFlagged(.session(serverId: kept.serverId, sessionId: "locked")))
        await kept.cache.saveSessionList([Self.locked], serverId: kept.serverId)
        #expect(await kept.cache.loadSessionList(serverId: kept.serverId)?.map(\.id) == ["locked"])
    }

    /// Deleting a locked workspace: its chats leave the lists at once and the disk before the lock goes, and
    /// neither a list asked for before nor a chat this device never held brings one back.
    @Test func aDeletedLockedWorkspaceTakesItsChatsAlong() async throws {
        let kept = try await keepALockedChat(places: false)
        defer { try? FileManager.default.removeItem(at: kept.base) }
        let store = kept.connection.sessionStore
        store.upsert(makeTestSession(id: "elsewhere", workspaceId: "w2", name: "Stays"))
        await kept.cache.saveSessionList(store.listProjectionSessions, serverId: kept.serverId)
        await kept.cache.saveTrace("older", serverId: kept.serverId, events: [Self.words])
        let lock = ScopedLockScope.workspace(serverId: kept.serverId, workspaceId: "w")
        kept.locks.lock(lock)
        let drafts = ComposerDraftStore(fileURL: kept.base.appending(path: "drafts.json"), saveDelay: .seconds(60))
        for (session, workspace) in [("older", "w"), ("elsewhere", "w2")] {
            let key = try #require(ComposerDraftKey(serverID: kept.serverId, workspaceID: workspace, sessionID: session))
            drafts.setDraft(ComposerDraftPayload(text: "unsent", repoPointers: []), for: key)
        }
        let before = Date()

        let forgetting = Task {
            await kept.connection.forgetDeletedWorkspace("w", serverId: kept.serverId, drafts: drafts, locks: kept.locks)
        }
        #expect(await waitForMainActorCondition { store.listProjectionSessions.map(\.id) == ["elsewhere"] || !kept.locks.isFlagged(lock) })
        #expect(store.listProjectionSessions.map(\.id) == ["elsewhere"], "gone from the lists before the lock goes")
        await forgetting.value
        #expect(!kept.locks.isFlagged(lock))

        let late = [Self.locked, makeTestSession(id: "unknown", workspaceId: "w", name: "Never loaded here")]
        store.applyRecentWorkspaceSummaryProjection(
            workspaceIds: ["w", "w2"], summaries: late.map { SessionSummary(from: $0) }, requestStartedAt: before
        )
        #expect(!store.listProjectionSessions.contains { $0.workspaceId == "w" })
        await kept.cache.saveSessionList(store.listProjectionSessions, serverId: kept.serverId)
        #expect(await kept.cache.loadSessionList(serverId: kept.serverId)?.contains { $0.workspaceId == "w" } == false)
        #expect(await kept.cache.loadTrace("older", serverId: kept.serverId) == nil, "an older chat's words go too")
        #expect(drafts.clearDrafts(serverID: kept.serverId, workspaceID: "w").isEmpty)
        #expect(drafts.clearDrafts(serverID: kept.serverId, workspaceID: "w2") == ["elsewhere"])
    }

    /// A chat locked in the workspace that moved to another one since: the disk and the lock still name the
    /// old one. It keeps its lock, words and draft; one that is not loaded counts as the workspace's.
    @Test func deletingAWorkspaceKeepsALockedChatThatMovedAway() async throws {
        let kept = try await keepALockedChat(places: false)
        defer { try? FileManager.default.removeItem(at: kept.base) }
        let store = kept.connection.sessionStore
        kept.locks.sessionLookup = { _, id in store.session(id: id) }
        func lock(_ id: String) -> ScopedLockScope { .session(serverId: kept.serverId, sessionId: id) }
        for id in ["moved", "unloaded"] { kept.locks.lock(lock(id), workspaceId: "w") }
        await kept.cache.saveSessionList([makeTestSession(id: "moved", workspaceId: "w", name: "Moved")], serverId: kept.serverId)
        await kept.cache.saveTrace("moved", serverId: kept.serverId, events: [Self.words])
        store.upsert(makeTestSession(id: "moved", workspaceId: "w2", name: "Moved"))
        let drafts = ComposerDraftStore(fileURL: kept.base.appending(path: "drafts.json"), saveDelay: .seconds(60))
        let key = try #require(ComposerDraftKey(serverID: kept.serverId, workspaceID: "w", sessionID: "moved"))
        drafts.setDraft(ComposerDraftPayload(text: "unsent", repoPointers: []), for: key)

        await kept.connection.forgetDeletedWorkspace("w", serverId: kept.serverId, drafts: drafts, locks: kept.locks)

        #expect(kept.locks.isFlagged(lock("moved")))
        #expect(!kept.locks.isFlagged(lock("unloaded")))
        #expect(store.listProjectionSessions.map(\.id) == ["moved"])
        #expect(await kept.cache.loadSessionList(serverId: kept.serverId)?.map(\.id) == ["moved"])
        #expect(await kept.cache.loadTrace("moved", serverId: kept.serverId) != nil)
        #expect(drafts.clearDrafts(serverID: kept.serverId, workspaceID: "w") == ["moved"], "the words were still there")
        #expect(kept.locks.lockedSessionIds(serverId: kept.serverId, workspaceId: "w2") == ["moved"], "its record moved along")
    }

    /// With the clock set back every answer looks older than the deletion.
    @Test func aRefusedRecordIsAskedForOnlyOnceMore() async throws {
        let kept = try await keepALockedChat(places: false)
        defer { try? FileManager.default.removeItem(at: kept.base) }
        var asked = 0
        kept.connection._getSessionRecordForTesting = { _ in
            asked += 1
            guard asked < 5 else { throw APIError.server(status: 500, message: "asked without end") }
            kept.connection.sessionStore.remove(id: "locked")
            return Self.locked
        }
        #expect(await kept.connection.loadSessionRecord(sessionId: "locked") == .failed)
        #expect(asked == 2)
    }

    /// An answer the deletion overtook says nothing about the session now, so it is asked again.
    @Test func aRecordOvertakenByTheDeletionIsAskedForAgain() async throws {
        let kept = try await keepALockedChat(places: true)
        defer { try? FileManager.default.removeItem(at: kept.base) }
        var asked = 0
        kept.connection._getSessionRecordForTesting = { _ in
            asked += 1
            guard asked == 1 else { throw APIError.server(status: 404, message: "Not found") }
            kept.connection.sessionStore.remove(id: "locked")
            return Self.locked
        }
        #expect(await kept.connection.loadSessionRecord(sessionId: "locked") == .notFound)
        #expect(asked == 2)
        #expect(await kept.cache.loadTrace("locked", serverId: kept.serverId) == nil, "gone for good, its words go too")
    }

    @Test func refreshSessionListDoesNotLoadAnotherServersCachedSessions() async throws {
        defer { TestURLProtocol.handler = nil }

        let fileManager = FileManager.default
        let base = fileManager.temporaryDirectory.appending(path: "server-connection-cache-tests-\(UUID().uuidString)")
        let root = base.appending(path: "cache-root")
        defer { try? fileManager.removeItem(at: base) }

        let cache = TimelineCache(rootURL: root)
        await cache.saveSessionList(
            [makeTestSession(id: "studio-session", workspaceId: "w-studio")],
            serverId: "sha256:studio"
        )

        let connection = ServerConnection()
        let serverId = "sha256:mini"
        let configured = await configureTestConnection(connection, credentials: ServerCredentials(
            host: "127.0.0.1",
            port: 7749,
            token: "sk_test",
            name: "Mac Mini",
            serverFingerprint: serverId
        ))
        #expect(configured)

        connection.sessionStore.switchServer(to: serverId)
        connection.workspaceStore.switchServer(to: serverId)
        connection.workspaceStore.workspaces = [makeTestWorkspace(id: "w-mini", name: "Mini")]
        connection.workspaceStore.isLoaded = true
        connection._cacheForTesting = cache
        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "127.0.0.1", scheme: "http"))

        TestURLProtocol.handler = { request in
            if request.url?.path == "/sessions/recent" {
                throw URLError(.notConnectedToInternet)
            }
            throw URLError(.unsupportedURL)
        }

        await connection.refreshSessionList(force: false)

        #expect(connection.sessionStore.sessions.isEmpty)
        #expect(connection.sessionStore.lastSyncFailed)
    }

    @Test func refreshSessionListClearsContaminatedProjectionAndPersistsEmptyScopedCache() async throws {
        defer { TestURLProtocol.handler = nil }

        let fileManager = FileManager.default
        let base = fileManager.temporaryDirectory.appending(path: "server-connection-cache-tests-\(UUID().uuidString)")
        let root = base.appending(path: "cache-root")
        defer { try? fileManager.removeItem(at: base) }

        let cache = TimelineCache(rootURL: root)
        let serverId = "sha256:mini"
        await cache.saveSessionList(
            [makeTestSession(id: "studio-session", workspaceId: "w-studio")],
            serverId: serverId
        )

        let connection = ServerConnection()
        let configured = await configureTestConnection(connection, credentials: ServerCredentials(
            host: "127.0.0.1",
            port: 7749,
            token: "sk_test",
            name: "Mac Mini",
            serverFingerprint: serverId
        ))
        #expect(configured)

        connection.sessionStore.switchServer(to: serverId)
        connection.workspaceStore.switchServer(to: serverId)
        connection.workspaceStore.workspaces = []
        connection.workspaceStore.isLoaded = true
        connection._cacheForTesting = cache
        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "127.0.0.1", scheme: "http"))

        TestURLProtocol.handler = { request in
            if request.url?.path == "/sessions/recent" {
                let sessions: [String: [String]] = ["sessions": []]
                return try mockJSONResponse(encoding: sessions, for: request)
            }
            throw URLError(.unsupportedURL)
        }

        await connection.refreshSessionList(force: true)

        let persisted = await cache.loadSessionList(serverId: serverId)
        #expect(connection.sessionStore.listProjectionSessions.isEmpty)
        #expect(connection.sessionStore.sessions.map(\.id) == ["studio-session"])
        #expect(persisted?.isEmpty == true)
    }
}
