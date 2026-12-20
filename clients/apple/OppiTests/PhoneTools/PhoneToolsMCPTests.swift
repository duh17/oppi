import Foundation
import MCP
import Testing
@testable import Oppi

/// The phone's `phone` MCP server as its peers drive it: raw JSON-RPC in, raw JSON-RPC out, through the MCP SDK's
/// `Server`, for a paired server over the app-event transport and for This iPhone in process. Each call asks the
/// owner, names the caller from the connection, never the payload, and a cancelled call takes its sheet away.
@MainActor
@Suite("Phone tools MCP server", .serialized)
struct PhoneToolsMCPTests {
    private final class Outbox: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [[String: Any]] = []

        func append(_ data: Data) {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            lock.withLock { messages.append(object) }
        }

        func response(_ id: Int) -> [String: Any]? {
            lock.withLock { messages.first { ($0["id"] as? Int) == id } }
        }
    }

    private static func send(_ session: PhoneToolsMCPSession, _ object: [String: Any]) throws {
        session.receive(try JSONSerialization.data(withJSONObject: object))
    }

    private static func response(_ outbox: Outbox, _ id: Int) async throws -> [String: Any] {
        for _ in 0..<2_000 {
            if let response = outbox.response(id) { return response }
            try await Task.sleep(for: .milliseconds(2))
        }
        throw CancellationError()
    }

    @Test("initialize, tools/list with schemas and annotations, and an approved tools/call with structuredContent")
    func servesTheTools() async throws {
        let harness = PhoneToolsServiceTests.Harness()
        let outbox = Outbox()
        let session = PhoneToolsMCPSession(peer: .server(id: "studio-id", name: "studio"), service: harness.service) { data in
            outbox.append(data)
            return true
        }
        defer { session.close() }
        try Self.send(session, [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "oppi-server", "version": "1"]],
        ])
        let initialized = try await Self.response(outbox, 1)
        let info = (initialized["result"] as? [String: Any])?["serverInfo"] as? [String: Any]
        #expect(info?["name"] as? String == "phone", "\(initialized)")
        try Self.send(session, ["jsonrpc": "2.0", "method": "notifications/initialized"])

        try Self.send(session, ["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]])
        let listed = try await Self.response(outbox, 2)
        let tools = try #require((listed["result"] as? [String: Any])?["tools"] as? [[String: Any]], "\(listed)")
        #expect(tools.compactMap { $0["name"] as? String } == PhoneTool.allCases.map(\.name))
        for tool in tools {
            #expect(tool["inputSchema"] != nil && tool["outputSchema"] != nil, "\(tool)")
            let annotations = tool["annotations"] as? [String: Any]
            #expect((annotations?["readOnlyHint"] as? Bool) == (tool["name"] as? String != "calendar_create_event"), "\(tool)")
            #expect(annotations?["destructiveHint"] as? Bool == false, "\(tool)")
        }

        try Self.send(session, [
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": [
                "name": "calendar_list", "arguments": [:],
                "_meta": ["oppi/caller": [
                    "sessionId": "s1", "sessionName": "Plan the week", "agent": "Planner",
                    "model": ["provider": "anthropic", "id": "claude-sonnet-5-5"],
                    "machine": "not the server's name to give",
                ]],
            ],
        ])
        let request = try await harness.presented()
        #expect(request.caller == PhoneToolCaller(
            kind: .server, machine: "studio", sessionId: "s1", sessionName: "Plan the week",
            agent: "Planner", model: .init(provider: "anthropic", id: "claude-sonnet-5-5"), serverId: "studio-id"
        ))
        harness.approvals.answer(request.id, .allowOnce)
        let called = try await Self.response(outbox, 3)
        let result = try #require(called["result"] as? [String: Any], "\(called)")
        #expect(result["isError"] as? Bool != true)
        let calendars = (result["structuredContent"] as? [String: Any])?["calendars"] as? [[String: Any]]
        #expect(calendars?.compactMap { $0["id"] as? String } == ["home", "holidays"], "\(result)")
        // The text is the summary alone: the data goes once, in structuredContent.
        #expect((result["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String } == ["2 calendars."], "\(result)")

        // A refusal is a tool error with the typed code.
        try Self.send(session, ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "calendar_events", "arguments": ["start": "2026-12-18"]]])
        let refused = try #require(try await Self.response(outbox, 4)["result"] as? [String: Any])
        #expect(refused["isError"] as? Bool == true)
        let error = (refused["structuredContent"] as? [String: Any])?["error"] as? [String: Any]
        #expect(error?["code"] as? String == "invalid_args", "\(refused)")
    }

    @Test("a paired server's local MCP client call is its own kind, named by its label and the server, with no session")
    func localClientCaller() {
        var meta = Metadata()
        meta["oppi/caller"] = PhoneToolsMCPSession.value(["kind": "local_client", "client": "Pi\u{202E} Roam\n", "sessionName": "Plan the week"])
        let caller = PhoneToolsMCPCaller.read(meta, peer: .server(id: "studio-id", name: "studio"))
        #expect(caller == PhoneToolCaller(kind: .localClient, machine: "studio", serverId: "studio-id", client: "Pi Roam"))
        #expect(PhoneToolsApprovalViewController.callerTitle(caller) == "Pi Roam")
        #expect(PhoneToolsApprovalViewController.callerLine(caller) == "Local MCP client on studio")
        // Only a paired server's connection has local clients: This iPhone's payload cannot claim one.
        #expect(PhoneToolsMCPCaller.read(meta, peer: .thisIPhone(machine: "iPhone")).kind == .thisIPhone)
    }

    @Test("This iPhone's in-process connection serves the same tools and names this device, whatever the payload says")
    func inProcessCallerIsThisIPhone() async throws {
        let harness = PhoneToolsServiceTests.Harness()
        let outbox = Outbox()
        let server = try #require(harness.service.inProcessMCPServers().first)
        #expect(server.name == "phone")
        let connection = server.connect { message in outbox.append(Data(message.utf8)) }
        defer { connection.close() }
        func send(_ object: [String: Any]) throws {
            connection.send(String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self))
        }
        try send([
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "oppi-device", "version": "1"]],
        ])
        _ = try await Self.response(outbox, 1)
        try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        try send(["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]])
        let tools = (try await Self.response(outbox, 2)["result"] as? [String: Any])?["tools"] as? [[String: Any]]
        #expect(tools?.compactMap { $0["name"] as? String } == PhoneTool.allCases.map(\.name))
        try send([
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": [
                "name": "calendar_list", "arguments": [:],
                "_meta": ["oppi/caller": ["sessionName": "Plan the week", "model": ["provider": "faux", "id": "faux-1"], "machine": "studio"]],
            ],
        ])
        let request = try await harness.presented()
        #expect(request.caller.kind == .thisIPhone)
        #expect(request.caller.machine == DeviceHostIdentity.displayName(deviceModel: DeviceHostIdentity.currentDeviceModel()))
        #expect(request.caller.sessionName == "Plan the week" && request.caller.model == .init(provider: "faux", id: "faux-1"))
        #expect(request.caller.serverId == nil)
        harness.approvals.answer(request.id, .allowOnce)
        let result = try #require(try await Self.response(outbox, 3)["result"] as? [String: Any])
        #expect(((result["structuredContent"] as? [String: Any])?["calendars"] as? [Any])?.count == 2, "\(result)")
    }

    @Test("notifications/cancelled takes the call's sheet away")
    func cancelledDismissesTheSheet() async throws {
        let harness = PhoneToolsServiceTests.Harness()
        let outbox = Outbox()
        let session = PhoneToolsMCPSession(peer: .server(id: "studio-id", name: "studio"), service: harness.service) { data in
            outbox.append(data)
            return true
        }
        defer { session.close() }
        try Self.send(session, [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "oppi-server", "version": "1"]],
        ])
        _ = try await Self.response(outbox, 1)
        try Self.send(session, ["jsonrpc": "2.0", "method": "notifications/initialized"])
        try Self.send(session, ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "calendar_list", "arguments": [:]]])
        _ = try await harness.presented()
        try Self.send(session, ["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 2, "reason": "turn stopped"]])
        for _ in 0..<2_000 where harness.approvals.presented != nil {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(harness.approvals.presented == nil)
    }

    @Test("a session closed before its server started never answers")
    func closedBeforeStartStaysClosed() async throws {
        let harness = PhoneToolsServiceTests.Harness()
        let outbox = Outbox()
        let session = PhoneToolsMCPSession(peer: .server(id: "studio-id", name: "studio"), service: harness.service) { data in
            outbox.append(data)
            return true
        }
        session.close()
        try Self.send(session, [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "oppi-server", "version": "1"]],
        ])
        try await Task.sleep(for: .milliseconds(300))
        #expect(outbox.response(1) == nil)
    }

    @Test("server-sent caller names show as one capped line without hidden characters")
    func callerLabelsAreOneLine() {
        #expect(PhoneToolsMCPCaller.label("Plan\nthe\u{200B} week\n\non This iPhone") == "Plan the week on This iPhone")
        #expect(PhoneToolsMCPCaller.label(" \n\u{202E} ") == nil)
        let long = PhoneToolsMCPCaller.label(String(repeating: "a", count: 200))
        #expect(long?.count == PhoneToolsMCPCaller.maxLabelCharacters)
        #expect(long?.hasSuffix("…") == true)
    }
}
