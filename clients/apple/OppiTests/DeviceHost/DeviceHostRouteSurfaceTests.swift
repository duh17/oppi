import Foundation
import PiDeviceKit
import Testing
@testable import Oppi

/// The on-phone host answers only the protocol subset it declares. The route table is the
/// dispatcher's own match list; this test pins it, so adding or removing a phone route edits
/// this list too. Server-only routes stay refused with 404.
@MainActor
@Suite("Device Host route surface")
struct DeviceHostRouteSurfaceTests {
    /// Every HTTP method and path pattern `DeviceHostServer` answers today, in table order.
    private static let expectedHTTPRoutes: [String] = [
        "GET /health",
        "GET /server/info",
        "GET /server/provider-quotas",
        "GET /workspaces",
        "POST /workspaces",
        "PUT /workspaces/:wid",
        "DELETE /workspaces/:wid",
        "PUT /server/resources/pi/default-model",
        "GET /skills",
        "GET /host/directories",
        "GET /host/path/status",
        "GET /sessions/recent",
        "GET /sessions/:sid",
        "GET /sessions/:sid/dialogs",
        "GET /workspaces/:wid/worktrees",
        "GET /workspaces/:wid/attention",
        "GET /workspaces/:wid/session-buckets",
        "GET /workspaces/:wid/sessions",
        "POST /workspaces/:wid/sessions",
        "GET /workspaces/:wid/sessions/:sid",
        "DELETE /workspaces/:wid/sessions/:sid",
        "GET /workspaces/:wid/sessions/:sid/trace-page",
        "GET /workspaces/:wid/sessions/:sid/events",
        "POST /workspaces/:wid/sessions/:sid/stop",
        "POST /workspaces/:wid/sessions/:sid/command",
        "GET /workspaces/:wid/contents/*",
        "GET /workspaces/:wid/paths",
        "GET /files/current",
        "HEAD /files/current",
        "GET /files/current/sidecars",
        "GET /server/resources/extensions",
        "GET /server/resources/extensions/:id",
        "PUT /server/resources/extensions/:id/enabled",
        "ANY /provider-auth/*",
        "GET /models",
        "ANY /model-jobs/*",
        "GET /model-endpoints",
        "POST /model-endpoints/probe",
        "PUT /model-endpoints/:id",
        "DELETE /model-endpoints/:id",
    ]

    /// Every WebSocket path pattern `DeviceHostServer` accepts today, in table order.
    private static let expectedWebSocketRoutes: [String] = [
        "/app/events/stream",
        "/workspaces/:wid/sessions/:sid/stream",
    ]

    @Test("The route table matches the checked-in list of answered routes")
    func routeTableMatchesCheckedInList() {
        let http = DeviceHostServer.routeTable
            .filter { $0.transport == .http }
            .map { "\($0.method.label) \($0.pattern)" }
        #expect(http == Self.expectedHTTPRoutes)

        let webSockets = DeviceHostServer.routeTable
            .filter { $0.transport == .webSocket }
            .map(\.pattern)
        #expect(webSockets == Self.expectedWebSocketRoutes)
    }

    @Test("Server-only routes answer 404 on the device host")
    func serverOnlyRoutesAnswer404() async throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("oppi-device-host-routes-\(UUID().uuidString)", isDirectory: true)
        let documents = rootDir.appendingPathComponent("Documents", isDirectory: true)
        let stores = rootDir.appendingPathComponent("AppSupport/stores", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stores, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let credentials = RouteSurfaceCredentialStore()
        let server = DeviceHostServer(
            storage: DeviceHostStorage(workspacesRootURL: documents, storesRootURL: stores),
            runtime: RouteSurfaceRuntime(),
            providerCredentialStore: credentials,
            credentials: PiCredentialStore(backing: credentials)
        )
        do {
            let serverOnlyRoutes: [(method: String, path: String)] = [
                ("GET", "/workspaces/\(DeviceHostIdentity.defaultWorkspaceId)/git/status"),
                ("GET", "/agents"),
                ("GET", "/schedules"),
                ("GET", "/server/settings"),
                ("GET", "/extensions?workspaceId=\(DeviceHostIdentity.defaultWorkspaceId)"),
                ("POST", "/server/resources/extensions/reload"),
                ("GET", "/pairing"),
                ("GET", "/auth/pairing-approvals"),
            ]
            for route in serverOnlyRoutes {
                let url = try #require(URL(
                    string: "https://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)\(route.path)"
                ))
                let response = await server.handleHTTP(DeviceHostHTTPRequest(
                    method: route.method,
                    url: url,
                    headers: [:],
                    body: nil
                ))
                #expect(response.statusCode == 404, "Expected 404 for \(route.method) \(route.path), got \(response.statusCode)")
            }
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }
}

private final class RouteSurfaceCredentialStore: DeviceProviderCredentialStoring, @unchecked Sendable {
    func save(_ credential: DeviceProviderCredential, for providerId: String) throws {}
    func read(for providerId: String) throws -> DeviceProviderCredential? { nil }
    func delete(for providerId: String) throws {}
    func list() throws -> [DeviceProviderCredentialMetadata] { [] }
}

private actor RouteSurfaceRuntime: DeviceSessionRuntime {
    nonisolated var runtimeCommands: Set<String> { [] }

    nonisolated func events() -> AsyncStream<DeviceRuntimeEvent> {
        AsyncStream { $0.finish() }
    }

    func openWorkspace(_ config: DeviceRuntimeWorkspaceConfig) async throws {}
    func closeWorkspace(workspaceId: String) async {}
    func setWorkspaceSystemPrompt(workspaceId: String, systemPrompt: String?) async {}
    func listSessions(workspaceId: String?) async throws -> [DeviceRuntimeSessionSummary] { [] }
    func sessionSummary(id: String) async throws -> DeviceRuntimeSessionSummary? { nil }
    func sessionTranscript(id: String) async throws -> DeviceRuntimeSessionTranscript? { nil }
    func queue(sessionId: String) async throws -> JSONValue? { nil }
    func createSession(workspaceId: String, name: String?, model: String?) async throws -> DeviceRuntimeSessionSummary {
        throw CancellationError()
    }
    func renameSession(id: String, name: String) async throws -> DeviceRuntimeSessionSummary? { nil }
    func nameSessionIfUnnamed(id: String, name: String) async throws -> DeviceRuntimeSessionSummary? { nil }
    func setModel(sessionId: String, model: String) async throws -> DeviceRuntimeSessionSummary? { nil }
    func setThinkingLevel(sessionId: String, level: String) async throws -> DeviceRuntimeSessionSummary? { nil }
    func deleteSession(id: String) async throws -> Bool { false }
    func prompt(sessionId: String, text: String, requestId: String, whenBusy: String?) async throws {}
    func abort(sessionId: String) async throws {}
    func attach(sessionId: String, socketId: String, generation: Int, frame: String) async throws -> JSONValue? { nil }
    func detach(sessionId: String, socketId: String) async {}
    func older(sessionId: String, socketId: String, frame: String) async throws -> JSONValue {
        throw CancellationError()
    }
    func suggest(sessionId: String, items: [String], after: Int) async throws -> Bool { false }
    func resumeInterruptedSessions(workspaceId: String) async throws {}
    func runCommand(sessionId: String, frame: String) async throws -> JSONValue {
        throw CancellationError()
    }
    func close() async {}
}
