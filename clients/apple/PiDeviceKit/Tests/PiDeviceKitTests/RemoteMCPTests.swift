import Foundation
import Testing
@testable import PiDeviceKit

/// A Streamable HTTP MCP server on loopback at `/mcp`, named `remote` in the session: `search` (read-only, structured
/// `{ hits }`) and `write_note` (text). `initialize` and `tools/call` answer as SSE, `tools/list` as JSON; GET (the
/// server-to-client stream) is 405, notifications 202. With `accepts`, a request whose `Authorization` it refuses gets
/// a 401 bearer challenge. `route` answers first; what it leaves (nil) outside `/mcp` is a 404. Records each call and
/// every request's `Authorization`.
final class MCPHTTPStub: @unchecked Sendable {
    struct Call: Sendable, Equatable {
        let name: String
        let arguments: String
    }

    let calls: Locked<[Call]>
    private let http: AnthropicStubServer

    var url: URL { URL(string: "\(http.baseURL)/mcp")! }
    var baseURL: String { http.baseURL }
    var requests: [AnthropicStubServer.RecordedRequest] { http.requests }

    init(
        accepts: (@Sendable (_ authorization: String?) -> Bool)? = nil,
        route: (@Sendable (AnthropicStubServer.RecordedRequest) -> AnthropicStubServer.ScriptedResponse?)? = nil
    ) throws {
        let calls = Locked<[Call]>([])
        self.calls = calls
        http = try AnthropicStubServer { request in
            if let routed = route?(request) { return routed }
            if !request.path.hasPrefix("/mcp") { return .json(status: 404, statusText: "Not Found", body: "") }
            if let accepts, !accepts(request.headers["authorization"]) {
                return AnthropicStubServer.ScriptedResponse(
                    statusCode: 401, statusText: "Unauthorized",
                    headers: [("WWW-Authenticate", #"Bearer error="invalid_token""#), ("Content-Type", "text/plain")],
                    chunks: ["unauthorized"], chunkDelayMs: 0, stallAfterChunks: false, onStalled: nil, onDisconnect: nil
                )
            }
            return Self.answer(request, calls: calls)
        }
    }

    func stop() { http.stop() }

    var server: PiRemoteMCPServer {
        PiRemoteMCPServer(name: "remote", url: url, requestTimeout: .seconds(30)) { _ in nil }
    }

    private static let tools = #"""
    {"tools":[
      {"name":"search","description":"Searches the docs.",
       "inputSchema":{"type":"object","properties":{"query":{"type":"string"}},"required":["query"]},
       "outputSchema":{"type":"object","properties":{"hits":{"type":"array","items":{"type":"string"}}},"required":["hits"]},
       "annotations":{"readOnlyHint":true}},
      {"name":"write_note","description":"Writes a note.",
       "inputSchema":{"type":"object","properties":{"title":{"type":"string"}},"required":["title"]}}
    ]}
    """#

    private static func answer(
        _ request: AnthropicStubServer.RecordedRequest,
        calls: Locked<[Call]>
    ) -> AnthropicStubServer.ScriptedResponse {
        switch request.method {
        case "GET": return .json(status: 405, statusText: "Method Not Allowed", body: "")
        case "DELETE": return .json(status: 200, statusText: "OK", body: "")
        default: break
        }
        guard let message = request.jsonBody, let method = message["method"] as? String else {
            return .json(status: 400, statusText: "Bad Request", body: "")
        }
        guard let rawId = message["id"] else { return .json(status: 202, statusText: "Accepted", body: "") }
        let id = String(decoding: try! JSONSerialization.data(withJSONObject: rawId, options: .fragmentsAllowed), as: UTF8.self)
        let params = message["params"] as? [String: Any] ?? [:]
        func reply(_ result: String) -> String { #"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"# }
        func sse(_ result: String) -> AnthropicStubServer.ScriptedResponse {
            .sse([": opening\n\n", "event: message\ndata: \(reply(result))\n\n"])
        }
        switch method {
        case "initialize":
            return sse(#"{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"remote","version":"1"},"instructions":"The test docs."}"#)
        case "tools/list":
            return .json(status: 200, statusText: "OK", body: reply(tools))
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = (params["arguments"] as? [String: Any]) ?? [:]
            let argumentsText = String(decoding: try! JSONSerialization.data(withJSONObject: arguments, options: .sortedKeys), as: UTF8.self)
            calls.mutate { $0.append(Call(name: name, arguments: argumentsText)) }
            if name == "search" {
                let query = arguments["query"] as? String ?? ""
                return sse(#"{"content":[{"type":"text","text":"1 hit"}],"structuredContent":{"hits":["Found \#(query)"]}}"#)
            }
            return sse(#"{"content":[{"type":"text","text":"Wrote \#(arguments["title"] as? String ?? "")"}]}"#)
        default:
            return .json(status: 200, statusText: "OK", body: #"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32601,"message":"no"}}"#)
        }
    }
}

/// Credentials as the host app holds them: a token it adds itself, which a refusal renews once.
final class StubAuthorization: PiMCPAuthorization, @unchecked Sendable {
    let token: Locked<String>
    let renewed: String
    let recoveries = Locked<[String?]>([])

    init(token: String, renewed: String) {
        self.token = Locked(token)
        self.renewed = renewed
    }

    func headers(for url: URL, method: String) async throws -> [String: String] {
        ["Authorization": "Bearer \(token.value)"]
    }

    func recover(status: Int, headers: [String: String], url: URL, sentAuthorization: String?) async -> Bool {
        recoveries.mutate { $0.append(sentAuthorization) }
        token.mutate { $0 = renewed }
        return true
    }
}

// Nested in CodemodeTests, so its scripts run one at a time with that suite's: code mode admits two scripts per
// process (`CodemodeAdmission`), and a third suite running scripts beside CodemodeTests and PiDeviceKitTests would
// have some of them refused.
extension CodemodeTests {
    @Suite(.serialized)
    struct RemoteMCPTests {
        /// A script calls a remote server's tools over Streamable HTTP (SSE and JSON answers): the read-only tool gives
        /// its structured value, the tools are listed under the server's namespace, and only scripts reach them.
        @Test func scriptCallsARemoteToolOverStreamableHTTP() async throws {
            let stub = try MCPHTTPStub()
            defer { stub.stop() }
            let session = try await CodemodeSession(steps: [
                codemodeCall("""
                const found = await tools.mcp__remote__search({ query: "workers" });
                const listed = ALL_TOOLS.filter((tool) => tool.name.startsWith("mcp__remote__")).map((tool) => tool.name).sort();
                return JSON.stringify({ hits: found.hits, listed });
                """, id: "remote-script"),
                ["type": "text", "text": "Done."],
            ], remoteMCPServers: [stub.server])
            defer { Task { await session.close() } }
            let settled = try await session.turn()
            #expect(settled["status"] as? String == "done", "\(settled)")
            let text = try #require(try await session.results().first?.text).replacingOccurrences(of: #"\""#, with: #"""#)
            #expect(text.contains(#""hits":["Found workers"]"#), "\(text)")
            #expect(text.contains(#""listed":["mcp__remote__search","mcp__remote__write_note"]"#), "\(text)")
            #expect(stub.calls.value == [.init(name: "search", arguments: #"{"query":"workers"}"#)])
            let codemode = try await session.runtime.call("command", #"{"type":"get_prompt_section","key":"codemode"}"#, "s")
            #expect(codemode.contains("mcp__remote") && codemode.contains("The test docs."), "\(codemode)")
        }

        /// The server's credentials go on requests to its exact origin only: never to another port of the same host,
        /// never past a redirect to another origin; the script's calls work with them, and the token reaches no log,
        /// transcript or snapshot of the JS context.
        @Test func credentialsGoOnlyToTheServersOrigin() async throws {
            let token = "tok-\(UUID().uuidString)"
            let other = try MCPHTTPStub()
            defer { other.stop() }
            let otherBase = other.baseURL
            let stub = try MCPHTTPStub(accepts: { $0 == "Bearer \(token)" }) { request in
                request.path == "/mcp/hop" ? .redirect(to: "\(otherBase)/landing") : nil
            }
            defer { stub.stop() }
            var server = stub.server
            server.authorization = StubAuthorization(token: token, renewed: token)
            let session = try await CodemodeSession(steps: [
                codemodeCall(#"return JSON.stringify(await tools.mcp__remote__search({ query: "kv" }));"#, id: "remote-auth"),
                ["type": "text", "text": "Done."],
            ], remoteMCPServers: [server])
            defer { Task { await session.close() } }
            let settled = try await session.turn()
            #expect(settled["status"] as? String == "done", "\(settled)")
            #expect(stub.calls.value.map(\.name) == ["search"])
            #expect(try await session.results().first?.text.contains("Found kv") == true)

            let statuses = try await session.runtime.evaluateAsync("""
            Promise.all([fetch("\(otherBase)/elsewhere"), fetch("\(stub.baseURL)/mcp/hop")]).then((r) => r.map((x) => x.status).join(","))
            """)
            #expect(statuses == "404,404", "\(statuses)")
            let mcp = stub.requests.filter { $0.path.hasPrefix("/mcp") }
            #expect(!mcp.isEmpty && mcp.allSatisfy { $0.headers["authorization"] == "Bearer \(token)" })
            #expect(stub.requests.first { $0.path == "/mcp/hop" }?.headers["authorization"] == "Bearer \(token)")
            let elsewhere = try #require(other.requests.first { $0.path == "/elsewhere" })
            let landing = try #require(other.requests.first { $0.path == "/landing" })
            #expect(elsewhere.headers["authorization"] == nil && landing.headers["authorization"] == nil)

            let transcript = try await session.runtime.call("transcript")
            let snapshot = try await session.runtime.call("snapshot")
            for text in [transcript, snapshot, session.recorder.warnings] {
                #expect(!text.contains(token))
            }
        }

        /// A 401 renews the credentials once and sends the request again with them; a server that refuses again gets no
        /// third request, and the refusal reaches JS.
        @Test func refusedCredentialsRenewOnceAndReplay() async throws {
            let stub = try MCPHTTPStub(accepts: { $0 == "Bearer fresh" }) { request in
                request.path == "/mcp/always" ? .json(status: 401, statusText: "Unauthorized", body: "no") : nil
            }
            defer { stub.stop() }
            let authorization = StubAuthorization(token: "stale", renewed: "fresh")
            var server = stub.server
            server.authorization = authorization
            let session = try await CodemodeSession(steps: [
                codemodeCall(#"return JSON.stringify(await tools.mcp__remote__search({ query: "d1" }));"#, id: "remote-refresh"),
                ["type": "text", "text": "Done."],
            ], remoteMCPServers: [server])
            defer { Task { await session.close() } }
            let settled = try await session.turn()
            #expect(settled["status"] as? String == "done", "\(settled)")
            #expect(try await session.results().first?.text.contains("Found d1") == true)
            // Only the first request carried the stale token; it was renewed once and sent again.
            #expect(authorization.recoveries.value == ["Bearer stale"])
            let sent = stub.requests.filter { $0.path.hasPrefix("/mcp") }.map { $0.headers["authorization"] ?? "" }
            #expect(sent.first == "Bearer stale" && sent.dropFirst().allSatisfy { $0 == "Bearer fresh" }, "\(sent)")

            let status = try await session.runtime.evaluateAsync(#"fetch("\#(stub.baseURL)/mcp/always").then((r) => String(r.status))"#)
            #expect(status == "401")
            #expect(stub.requests.filter { $0.path == "/mcp/always" }.count == 2)
            #expect(authorization.recoveries.value.count == 2)
        }

        /// Every call waits for the host's answer before it is sent, told whether the tool is read-only: a refusal is the
        /// error the script sees and the server never gets the call; an allowed one goes out.
        @Test func everyCallWaitsForTheHostsAnswer() async throws {
            let stub = try MCPHTTPStub()
            defer { stub.stop() }
            let asked = Locked<[PiMCPToolCall]>([])
            var server = stub.server
            server.approve = { call in
                asked.mutate { $0.append(call) }
                try? await Task.sleep(for: .milliseconds(200))
                return call.argumentsJSON.contains("Secret") ? "You denied this on the phone." : nil
            }
            let session = try await CodemodeSession(steps: [
                codemodeCall("""
                await tools.mcp__remote__search({ query: "r2" });
                let denied;
                try { await tools.mcp__remote__write_note({ title: "Secret" }); denied = "sent"; } catch (error) { denied = String(error.message); }
                const allowed = await tools.mcp__remote__write_note({ title: "Lunch" });
                return JSON.stringify({ denied, allowed });
                """, id: "remote-approve"),
                ["type": "text", "text": "Done."],
            ], remoteMCPServers: [server], sessionName: "Notes")
            defer { Task { await session.close() } }
            let settled = try await session.turn()
            #expect(settled["status"] as? String == "done", "\(settled)")
            let text = try #require(try await session.results().first?.text)
            #expect(text.contains("You denied this on the phone.") && text.contains("Wrote Lunch"), "\(text)")
            #expect(stub.calls.value.map(\.name) == ["search", "write_note"])
            #expect(stub.calls.value.last?.arguments == #"{"title":"Lunch"}"#)
            let calls = asked.value
            #expect(calls.map(\.tool) == ["search", "write_note", "write_note"] && calls.allSatisfy { $0.server == "remote" })
            #expect(calls.map(\.readOnly) == [true, false, false])
            #expect(calls[1].argumentsJSON == #"{"title":"Secret"}"# && calls[1].sessionName == "Notes")
            #expect(calls[1].model == "faux/faux-1")
        }

        /// A read-only call the host refuses (the server was turned off after the session opened) is never sent.
        @Test func aRefusedReadOnlyCallIsNotSent() async throws {
            let stub = try MCPHTTPStub()
            defer { stub.stop() }
            var server = stub.server
            server.approve = { call in call.readOnly ? "The MCP server remote is off." : nil }
            let session = try await CodemodeSession(steps: [
                codemodeCall("""
                try { await tools.mcp__remote__search({ query: "r2" }); return "sent"; } catch (error) { return String(error.message); }
                """, id: "remote-refused"),
                ["type": "text", "text": "Done."],
            ], remoteMCPServers: [server])
            defer { Task { await session.close() } }
            let settled = try await session.turn()
            #expect(settled["status"] as? String == "done", "\(settled)")
            #expect(try await session.results().first?.text.contains("The MCP server remote is off.") == true)
            #expect(stub.calls.value.isEmpty)
        }

        /// Credentials go only to the server whose endpoint covers the request by whole path segments, the longest one
        /// first: `/mcp-admin` is not under `/mcp`, and a path no server covers gets none, even on a shared origin.
        @Test func credentialsFollowTheEndpointPathBySegments() throws {
            let base = "https://host.test"
            func server(_ path: String, _ token: String?) -> PiRemoteMCPServer {
                var server = PiRemoteMCPServer(name: "s", url: URL(string: base + path)!, requestTimeout: .seconds(1)) { _ in nil }
                server.authorization = token.map { StubAuthorization(token: $0, renewed: $0) }
                return server
            }
            let servers = [server("/mcp", "plain"), server("/mcp-admin", "admin"), server("/mcp/deep/", "deep"), server("/open", nil)]
            func token(_ path: String) -> String? {
                (PiRuntime.remoteMCPAuthorization(for: URL(string: base + path)!, in: servers) as? StubAuthorization)?.token.value
            }
            #expect(token("/mcp") == "plain")
            #expect(token("/mcp/x") == "plain")
            #expect(token("/mcp-admin") == "admin")
            #expect(token("/mcp-adminx") == nil)
            #expect(token("/mcp/deep") == "deep" && token("/mcp/deep/more") == "deep")
            #expect(token("/open") == nil, "a server without credentials gets none of its neighbour's")
            #expect(token("/elsewhere") == nil && token("/") == nil)
            #expect(PiRuntime.remoteMCPAuthorization(for: URL(string: "https://host.test:8443/mcp")!, in: servers) == nil)
        }

        /// A server that never answers connecting holds the session's open only for its connect deadline, not its
        /// request timeout, and shows as unavailable.
        @Test func aSilentServerDoesNotStallTheSessionOpen() async throws {
            let silent = try AnthropicStubServer { _ in .sse([": opening\n\n"], stallAfterChunks: true) }
            defer { silent.stop() }
            let server = PiRemoteMCPServer(
                name: "silent", url: URL(string: "\(silent.baseURL)/mcp")!, requestTimeout: .seconds(120), connectTimeout: .milliseconds(500)
            ) { _ in nil }
            let started = ContinuousClock.now
            let session = try await CodemodeSession(steps: [
                codemodeCall(#"return "still running";"#, id: "remote-silent"),
                ["type": "text", "text": "Done."],
            ], remoteMCPServers: [server])
            defer { Task { await session.close() } }
            #expect(ContinuousClock.now - started < .seconds(10))
            let settled = try await session.turn()
            #expect(settled["status"] as? String == "done", "\(settled)")
            let codemode = try await session.runtime.call("command", #"{"type":"get_prompt_section","key":"codemode"}"#, "s")
            #expect(codemode.contains("mcp__silent") && codemode.contains("Unavailable") && codemode.contains("no answer within 0.5 s"), "\(codemode)")
        }

        /// A server that does not connect leaves the session running, listed as unavailable with no tools.
        @Test func unreachableServerShowsAsUnavailable() async throws {
            let stub = try MCPHTTPStub()
            let url = stub.url
            stub.stop()
            let session = try await CodemodeSession(steps: [
                codemodeCall(#"return "still running";"#, id: "remote-down"),
                ["type": "text", "text": "Done."],
            ], remoteMCPServers: [PiRemoteMCPServer(name: "down", url: url, requestTimeout: .seconds(5)) { _ in nil }])
            defer { Task { await session.close() } }
            let settled = try await session.turn()
            #expect(settled["status"] as? String == "done", "\(settled)")
            #expect(try await session.results().first?.text.contains("still running") == true)
            let codemode = try await session.runtime.call("command", #"{"type":"get_prompt_section","key":"codemode"}"#, "s")
            #expect(codemode.contains("mcp__down") && codemode.contains("Unavailable"), "\(codemode)")
        }
    }
}
