import Foundation
import os
import Testing
@testable import Oppi

/// The session behind the guided entries, as the server sees it: an ordinary workspace
/// session through the normal create path, then its first message.
@MainActor
@Suite("Edit with Session", .serialized)
struct EditWithSessionTests {
    @Test("starts a session in the workspace through the normal create path, then sends its first message")
    func startsAWorkspaceSession() async throws {
        let server = EditSessionServer()
        defer { server.end() }
        let connection = makeConnection(server: server)

        let session = try await EditWithSession.start(request(), connection: connection)

        #expect(session.id == "s1")
        let requests = server.requests
        #expect(requests.map(\.route) == [
            "POST /workspaces/w1/sessions",
            "POST /workspaces/w1/sessions/s1/resume",
            "POST /workspaces/w1/sessions/s1/command",
            "GET /sessions/s1",
        ])
        let create = try #require(requests.first?.json)
        #expect(create["engine"] == nil, "the server's default engine, as any create that names none")
        #expect(create["name"] as? String == "Agent: A reviewer")
        #expect(create["model"] as? String == "anthropic/claude-sonnet-4")
        #expect(create["thinking"] as? String == "high")
        #expect(create["launchIdempotencyKey"] as? String == "launch-1")
        #expect(create["prompt"] == nil, "the message goes as a prompt command, with its comments")

        let prompt = try #require(requests.dropFirst(2).first?.json)
        #expect(prompt["type"] as? String == "prompt")
        #expect(prompt["message"] as? String == "Create the Agent.")
        #expect(prompt["requestId"] as? String == "launch-1")
        #expect(prompt["clientTurnId"] as? String == "launch-1")
        let context = try #require(prompt["context"] as? [[String: Any]])
        #expect(context.first?["note"] as? String == "Tighten this step.")
    }

    @Test("the session runs in the preferred host workspace, else the window's, else the last used, never a sandbox")
    func hostWorkspaceSkipsSandboxes() {
        var sandbox = makeTestWorkspace(id: "ews-sandbox", name: "Sandbox")
        sandbox.runtime = .sandbox
        let first = makeTestWorkspace(id: "ews-host-1", name: "First")
        let second = makeTestWorkspace(id: "ews-host-2", name: "Second")
        let all = [sandbox, first, second]

        #expect(EditWithSession.hostWorkspace(preferredId: "ews-host-2", windowWorkspaceId: "ews-host-1", in: all)?.id == "ews-host-2")
        #expect(EditWithSession.hostWorkspace(preferredId: "ews-sandbox", windowWorkspaceId: "ews-host-2", in: all)?.id == "ews-host-2")
        #expect(EditWithSession.hostWorkspace(preferredId: "ews-sandbox", windowWorkspaceId: nil, in: all) != nil)
        #expect(EditWithSession.hostWorkspace(preferredId: "ews-sandbox", windowWorkspaceId: nil, in: all)?.id != "ews-sandbox")
        #expect(EditWithSession.hostWorkspace(preferredId: "ews-sandbox", windowWorkspaceId: nil, in: [sandbox]) == nil)
    }

    // MARK: - Helpers

    private func request() -> EditWithSession.Request {
        let item = PromptContextItem(source: .file, path: "Agents/a1/Definition.md", quote: "Run the checks", note: "Tighten this step.")
        return EditWithSession.Request(
            workspaceId: "w1",
            name: "Agent: A reviewer",
            model: "anthropic/claude-sonnet-4",
            thinking: .high,
            text: "Create the Agent.",
            context: [item],
            key: "launch-1"
        )
    }

    private func makeConnection(server: EditSessionServer) -> ServerConnection {
        let connection = makeTestAppRoot().coordinator.activeConnection
        connection.setAPIClientForTesting(server.makeClient())
        connection.setSplitStreamCapabilitiesForTesting(promptContext: true)
        return connection
    }
}

/// A server for Edit with Session starts that answers only the running test's requests
/// (`TestURLProtocol`, since suites run in parallel): it creates `s1` in `w1`, resumes it,
/// takes its prompt (or refuses it while `refusesPrompt` is set), and reads it back. The
/// app's own background refreshes answer as an unreachable server; `end()` fails the test
/// for any other route.
final class EditSessionServer: Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let body: Data

        var route: String { "\(method) \(path)" }
        var json: [String: Any]? { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] }
    }

    private struct State: Sendable {
        var requests: [Request] = []
        var refusesPrompt = false
    }

    private let state: OSAllocatedUnfairLock<State>
    private let routes: TestURLProtocol.RouteScope

    init() {
        let state = OSAllocatedUnfairLock(initialState: State())
        self.state = state
        routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            try Self.answer(request, state: state)
        })
    }

    var requests: [Request] { state.withLock { $0.requests } }

    var refusesPrompt: Bool {
        get { state.withLock { $0.refusesPrompt } }
        set { state.withLock { $0.refusesPrompt = newValue } }
    }

    /// A client whose requests reach this test's server; build it inside the test.
    func makeClient() -> APIClient {
        makeTestURLProtocolClient(host: "edit-with-session.test")
    }

    func end() {
        routes.end()
    }

    private static func answer(
        _ request: URLRequest,
        state: OSAllocatedUnfairLock<State>
    ) throws -> (Data, HTTPURLResponse)? {
        guard let url = request.url else { return nil }
        let method = request.httpMethod ?? "GET"
        let refuses = state.withLock { state in
            state.requests.append(Request(method: method, path: url.path, body: bodyData(request)))
            return state.refusesPrompt
        }
        let session = #"{"id":"s1","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":0,"#
            + #""messageCount":0,"tokens":{"input":0,"output":0},"cost":0,"engine":"durable"}"#
        switch (method, url.path) {
        case ("POST", "/workspaces/w1/sessions"), ("POST", "/workspaces/w1/sessions/s1/resume"),
             ("GET", "/sessions/s1"):
            return try mockJSONResponse(json: #"{"session":\#(session)}"#, for: request)
        case ("POST", "/workspaces/w1/sessions/s1/command"):
            return try mockJSONResponse(
                json: refuses
                    ? #"{"messages":[{"type":"command_result","command":"prompt","requestId":"r","success":false,"error":"busy"}]}"#
                    : #"{"messages":[]}"#,
                for: request
            )
        default:
            return nil
        }
    }

    /// URLSession hands a protocol a request body as a stream.
    private static func bodyData(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
