import Foundation
import os
import Testing
@testable import Oppi

/// A workspace deleted on another device or from the CLI reaches this device
/// as `workspaces_changed`; the catalog read that follows reports it, and the
/// window leaves it (`SceneNavigation.leaveDeletedWorkspace`). Only a
/// successful list that lacks a workspace held before the read counts: a
/// failed read, or one already in flight when this device made a workspace,
/// never ejects anyone.
@MainActor
@Suite("Workspace deleted elsewhere", .serialized)
struct WorkspaceDeletedElsewhereTests {
    private enum Catalog { case both, failing, keptOnly }

    @Test func onlyASuccessfulListWithoutTheWorkspaceReportsItDeleted() async throws {
        let catalog = OSAllocatedUnfairLock(initialState: Catalog.both)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let scope = Self.catalogScope(catalog: catalog, reads: reads)
        defer { scope.end() }
        let serverId = "sha256:workspace-deleted-elsewhere-\(UUID().uuidString)"
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: serverId))
        let reported = Self.reports(serverId: serverId)
        defer { NotificationCenter.default.removeObserver(reported.observer) }

        await connection.refreshWorkspaceCatalog(force: true)
        try #require(Set(connection.workspaceStore.workspaces.map(\.id)) == ["ws-keep", "ws-gone"])

        // A list that still holds the workspace reports nothing.
        await connection.refreshWorkspaceCatalog(force: true)
        #expect(reported.ids.withLock { $0 }.isEmpty)

        // A failed read (offline, server error) keeps the catalog and reports nothing.
        catalog.withLock { $0 = .failing }
        await connection.refreshWorkspaceCatalog(force: true)
        #expect(connection.workspaceStore.lastSyncFailed)
        #expect(reported.ids.withLock { $0 }.isEmpty, "a failed read never ejects")

        // Deleted elsewhere: the app event's read reports that workspace alone.
        catalog.withLock { $0 = .keptOnly }
        let readsBefore = reads.withLock { $0 }
        let frame = Data(#"{"type":"workspaces_changed","emittedAt":1791650100000}"#.utf8)
        connection.handleAppEvent(try JSONDecoder().decode(AppEventMessage.self, from: frame))
        let left = await waitForMainActorCondition(timeout: .seconds(3)) {
            !reported.ids.withLock { $0 }.isEmpty
        }
        #expect(left, "the deleted workspace is reported after workspaces_changed")
        #expect(reported.ids.withLock { $0 } == ["ws-gone"])
        #expect(reads.withLock { $0 } == readsBefore + 1)
        _ = await scope.settle()
    }

    /// Deleting a workspace on another device emits only `workspaces_changed` (no
    /// `session_deleted` per session). A resumed reconnect skips `/sessions/recent`, so
    /// `refreshWorkspaceCatalog` itself drops the deleted workspace's sessions from
    /// `sessionStore` so All Sessions never keeps orphans.
    @Test func deletingAWorkspaceElsewhereRemovesItsSessionsFromSessionStore() async throws {
        let catalog = OSAllocatedUnfairLock(initialState: Catalog.both)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let scope = Self.catalogScope(catalog: catalog, reads: reads)
        defer { scope.end() }
        let serverId = "sha256:workspace-deleted-sessions-\(UUID().uuidString)"
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: serverId))
        let reported = Self.reports(serverId: serverId)
        defer { NotificationCenter.default.removeObserver(reported.observer) }

        await connection.refreshWorkspaceCatalog(force: true)
        try #require(Set(connection.workspaceStore.workspaces.map(\.id)) == ["ws-keep", "ws-gone"])

        connection.sessionStore.upsert(makeTestSession(id: "s-keep", workspaceId: "ws-keep"))
        connection.sessionStore.upsert(makeTestSession(id: "s-gone-1", workspaceId: "ws-gone"))
        connection.sessionStore.upsert(makeTestSession(id: "s-gone-2", workspaceId: "ws-gone"))
        connection.sessionStore.cacheSessionForNavigation(
            makeTestSession(id: "s-keep-cached", workspaceId: "ws-keep")
        )
        connection.sessionStore.activeSessionId = "s-gone-1"

        // A failed catalog read must not prune sessions.
        catalog.withLock { $0 = .failing }
        await connection.refreshWorkspaceCatalog(force: true)
        #expect(connection.workspaceStore.lastSyncFailed)
        #expect(Set(connection.sessionStore.listProjectionSessions.map(\.id)) == ["s-keep", "s-gone-1", "s-gone-2"])

        // Deleted elsewhere: `workspaces_changed` reloads the catalog and prunes the
        // deleted workspace's sessions without an extra `/sessions/recent` read.
        catalog.withLock { $0 = .keptOnly }
        let frame = Data(#"{"type":"workspaces_changed","emittedAt":1791650100001}"#.utf8)
        connection.handleAppEvent(try JSONDecoder().decode(AppEventMessage.self, from: frame))
        let left = await waitForMainActorCondition(timeout: .seconds(3)) {
            reported.ids.withLock { $0 } == ["ws-gone"]
        }
        #expect(left, "the deleted workspace is reported after workspaces_changed")
        #expect(connection.sessionStore.session(id: "s-gone-1") == nil)
        #expect(connection.sessionStore.session(id: "s-gone-2") == nil)
        #expect(connection.sessionStore.listProjectionSessions.map(\.id) == ["s-keep"])
        #expect(Set(connection.sessionStore.sessions.map(\.id)) == ["s-keep", "s-keep-cached"])
        #expect(connection.sessionStore.activeSessionId == nil)
        // Tombstoned against stale in-flight snapshots or summary events.
        #expect(!connection.sessionStore.upsert(makeTestSession(id: "s-gone-1", workspaceId: "ws-gone")))
        #expect(connection.sessionStore.session(id: "s-gone-1") == nil)
        _ = await scope.settle()
    }

    /// The server answers a read with the list it took before this device
    /// made a workspace (it probes git summaries after listing, so seconds
    /// can pass). The workspace just made is not deleted.
    @Test func aReadInFlightDuringACreateDoesNotReportTheNewWorkspace() async throws {
        let catalog = OSAllocatedUnfairLock(initialState: Catalog.both)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let arrived = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        let hold = OSAllocatedUnfairLock(initialState: false)
        let scope = Self.catalogScope(catalog: catalog, reads: reads) {
            guard hold.withLock({ $0 }) else { return }
            arrived.withLock { $0 = true }
            release.wait()
        }
        defer { scope.end() }
        let serverId = "sha256:workspace-created-mid-read-\(UUID().uuidString)"
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: serverId))
        let reported = Self.reports(serverId: serverId)
        defer { NotificationCenter.default.removeObserver(reported.observer) }
        await connection.refreshWorkspaceCatalog(force: true)
        try #require(Set(connection.workspaceStore.workspaces.map(\.id)) == ["ws-keep", "ws-gone"])

        hold.withLock { $0 = true }
        let read = Task { await connection.refreshWorkspaceCatalog(force: true) }
        let didArrive = await waitForMainActorCondition(timeout: .seconds(3)) { arrived.withLock { $0 } }
        try #require(didArrive, "the read reached the server")
        // This device makes a workspace while the server is still answering.
        connection.workspaceStore.upsert(makeTestWorkspace(id: "ws-made"), serverId: serverId)
        hold.withLock { $0 = false }
        release.signal()
        await read.value

        #expect(!connection.workspaceStore.lastSyncFailed)
        #expect(reported.ids.withLock { $0 }.isEmpty, "saw \(reported.ids.withLock { $0 })")
        _ = await scope.settle()
    }

    /// The workspace ids reported deleted on `serverId`.
    private static func reports(
        serverId: String
    ) -> (ids: OSAllocatedUnfairLock<[String]>, observer: NSObjectProtocol) {
        let ids = OSAllocatedUnfairLock(initialState: [String]())
        let observer = NotificationCenter.default.addObserver(
            forName: ServerConnection.workspaceDeletedNotification, object: nil, queue: nil
        ) { notification in
            guard notification.userInfo?["serverId"] as? String == serverId,
                  let id = notification.userInfo?["workspaceId"] as? String else { return }
            ids.withLock { $0.append(id) }
        }
        return (ids, observer)
    }

    /// The server's catalog: `ws-keep`, and `ws-gone` unless `catalog` says
    /// it is deleted. `beforeCatalog` runs on the request's queue first.
    private static func catalogScope(
        catalog: OSAllocatedUnfairLock<Catalog>,
        reads: OSAllocatedUnfairLock<Int>,
        beforeCatalog: @escaping @Sendable () -> Void = {}
    ) -> TestURLProtocol.RouteScope {
        TestURLProtocol.routeScope { request in
            let url = try #require(request.url)
            let state = catalog.withLock { $0 }
            var status = 200
            let body: String
            switch url.path {
            case "/workspaces":
                reads.withLock { $0 += 1 }
                beforeCatalog()
                switch state {
                case .failing:
                    status = 500
                    body = #"{"error":"Unavailable"}"#
                case .both, .keptOnly:
                    var workspaces = [Self.workspaceJSON(id: "ws-keep", name: "garden-site")]
                    if state == .both { workspaces.append(Self.workspaceJSON(id: "ws-gone", name: "field-notes")) }
                    body = #"{"serverNow":1700000000000,"workspaces":[\#(workspaces.joined(separator: ","))],"summaries":[]}"#
                }
            case "/skills":
                body = #"{"skills":[]}"#
            default:
                status = 404
                body = #"{"error":"Not found"}"#
            }
            let response = try #require(HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            ))
            return (Data(body.utf8), response)
        }
    }

    nonisolated private static func workspaceJSON(id: String, name: String) -> String {
        #"{"id":"\#(id)","name":"\#(name)","skills":[],"systemPromptMode":"append","gitStatusEnabled":true,"createdAt":1700000000000,"updatedAt":1700000000000}"#
    }
}
