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

        let session = try await EditWithSession.start(request(), connection: connection) { _, _ in
            Issue.record("The message went out")
        }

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

    @Test("a server with places gets one request: the create, with the message and its comments in it")
    func oneRequestOnAServerWithPlaces() async throws {
        let server = EditSessionServer()
        defer { server.end() }
        server.prompted = true
        let connection = makeConnection(server: server, hasPlaces: true)

        let session = try await EditWithSession.start(request(), connection: connection) { _, _ in
            Issue.record("The message went out")
        }

        #expect(session.id == "s1")
        #expect(server.requests.map(\.route) == ["POST /workspaces/w1/sessions"])
        let create = try #require(server.requests.first?.json)
        #expect(create["name"] as? String == "Agent: A reviewer")
        #expect(create["model"] as? String == "anthropic/claude-sonnet-4")
        #expect(create["thinking"] as? String == "high")
        #expect(create["context"] == nil)
        let prompt = try #require(create["prompt"] as? String)
        #expect(prompt.hasPrefix("Create the Agent.\n\n"))
        #expect(prompt.contains("Run the checks") && prompt.contains("> Tighten this step."), "The comments go in the words")
    }

    @Test("a message the server with places did not send is handed back whole")
    func anUnsentMessageIsHandedBack() async throws {
        let server = EditSessionServer()
        defer { server.end() }
        server.prompted = false
        var kept: [String] = []
        _ = try await EditWithSession.start(request(), connection: makeConnection(server: server, hasPlaces: true)) { session, text in
            kept.append("\(session.id): \(text)")
        }
        #expect(kept.count == 1)
        #expect(kept.first?.hasPrefix("s1: Create the Agent.") == true && kept.first?.contains("> Tighten this step.") == true)
        #expect(server.requests.count == 1)
    }

    @Test("a create that fails on a server with places is not sent again, and says to look first")
    func aFailedCreateIsNotRepeated() async throws {
        let server = EditSessionServer()
        defer { server.end() }
        server.refusesCreate = true
        let connection = makeConnection(server: server, hasPlaces: true)
        do {
            _ = try await EditWithSession.start(request(), connection: connection) { _, _ in }
            Issue.record("The create was refused")
        } catch {
            #expect(error.localizedDescription.contains("Choose a model first."))
            #expect(error.localizedDescription.contains("Look in your sessions before you send again"))
        }
        #expect(server.requests.count == 1)
    }

    /// The create carries the message, so a server that checks permissions refuses the create.
    @Test("a create refused for a permission asks: Allow creates it again, Not Now says nothing was sent", arguments: [true, false])
    func aCreateRefusedForAPermissionAsks(allows: Bool) async throws {
        let server = EditSessionServer()
        defer { server.end() }
        server.prompted = true
        server.asksForPermission = true
        let connection = makeConnection(server: server, hasPlaces: true)
        var asked: [String] = []
        connection.apiClient?.aiSharing = AISharingGate(serverId: "sha256:edit-with-session") { recipient in
            asked.append(recipient.name)
            server.asksForPermission = !allows
            return allows
        }
        do {
            let session = try await EditWithSession.start(request(), connection: connection) { _, _ in }
            #expect(allows && session.id == "s1")
        } catch {
            #expect(!allows && error is AISharingRequiredError, "\(error)")
        }
        #expect(asked == ["Lab"])
        #expect(server.requests.count == (allows ? 2 : 1))
        #expect(server.requests.allSatisfy { $0.json?["sharing"] != nil })
    }

    @Test("on a server with places only schedules are offered, and no domain's words send the agent to Oppi", arguments: [
        ControlSessionDomain.agents, .extensions, .schedules, .skills, .themes, .workspaces,
    ])
    func wordsOnAServerWithPlaces(domain: ControlSessionDomain) {
        let connection = makeTestAppRoot().coordinator.activeConnection
        connection.setSplitStreamCapabilitiesForTesting()
        #expect(EditWithSession.offers(domain, on: connection))
        connection.serverCapabilities?.places = .init(version: 2)
        #expect(EditWithSession.offers(domain, on: connection) == (domain == .schedules))

        for intent in [ControlSessionIntent.create, .revise] {
            for id in ["pi", "x1", nil] {
                let text = EditWithSession.prompt(
                    domain: domain, intent: intent, targetId: id, targetName: "Mine",
                    targetPath: "~/.pi/agent/SYSTEM.md", workspaceId: "w1", workspaceName: "Garden",
                    hasComments: true, hasPlaces: true, request: "Make it shorter"
                )
                #expect(!text.contains("oppi ") && !text.contains("~/.pi/agent") && !text.contains(".config/oppi"), "\(text)")
                #expect(text.hasSuffix("My request:\nMake it shorter"))
            }
        }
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

    private func makeConnection(server: EditSessionServer, hasPlaces: Bool = false) -> ServerConnection {
        let connection = makeTestAppRoot().coordinator.activeConnection
        connection.setPreviewServerId("sha256:edit-with-session")
        connection.setAPIClientForTesting(server.makeClient())
        connection.setSplitStreamCapabilitiesForTesting(promptContext: !hasPlaces)
        if hasPlaces { connection.serverCapabilities?.places = .init(version: 2) }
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
        var refusesCreate = false
        var asksForPermission = false
        var prompted: Bool?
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

    /// Refuses the create itself.
    var refusesCreate: Bool {
        get { state.withLock { $0.refusesCreate } }
        set { state.withLock { $0.refusesCreate = newValue } }
    }

    /// Refuses the create for a permission this device has not given.
    var asksForPermission: Bool {
        get { state.withLock { $0.asksForPermission } }
        set { state.withLock { $0.asksForPermission = newValue } }
    }

    /// What the create says of its prompt; nil leaves the word out.
    var prompted: Bool? {
        get { state.withLock { $0.prompted } }
        set { state.withLock { $0.prompted = newValue } }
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
        let current = state.withLock { state in
            state.requests.append(Request(method: method, path: url.path, body: bodyData(request)))
            return state
        }
        let session = #"{"id":"s1","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":0,"#
            + #""messageCount":0,"tokens":{"input":0,"output":0},"cost":0,"engine":"durable"}"#
        switch (method, url.path) {
        case ("POST", "/workspaces/w1/sessions") where current.refusesCreate:
            return try mockJSONResponse(status: 400, json: #"{"error":"Choose a model first."}"#, for: request)
        case ("POST", "/workspaces/w1/sessions") where current.asksForPermission:
            return try mockJSONResponse(status: 409, json: #"""
            {"error":"no","code":"ai_sharing_required","sharingRequired":{"provider":"lab","name":"Lab","host":"b.example.com"}}
            """#, for: request)
        case ("POST", "/workspaces/w1/sessions"):
            let word = current.prompted.map { #","prompted":\#($0)"# } ?? ""
            return try mockJSONResponse(json: #"{"session":\#(session)\#(word)}"#, for: request)
        case ("POST", "/workspaces/w1/sessions/s1/resume"), ("GET", "/sessions/s1"):
            return try mockJSONResponse(json: #"{"session":\#(session)}"#, for: request)
        case ("POST", "/workspaces/w1/sessions/s1/command"):
            return try mockJSONResponse(
                json: current.refusesPrompt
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
