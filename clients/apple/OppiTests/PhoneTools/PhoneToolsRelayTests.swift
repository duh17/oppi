import Foundation
import Testing
@testable import Oppi

/// Phone tools as a paired server reaches them: the `phone_tools_provider` offer on each socket and phase change,
/// and the socket's MCP session answering `phone_mcp` messages with `phone_mcp` client frames.
@MainActor
@Suite("Phone tools relay")
struct PhoneToolsRelayTests {
    @MainActor
    final class Server: PhoneToolsServer {
        var offersPhoneTools = true
        private(set) var frames: [[String: Any]] = []

        func sendPhoneToolsFrame(_ text: String) async -> Bool {
            if let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] { frames.append(object) }
            return true
        }

        func frames(ofType type: String) -> [[String: Any]] { frames.filter { $0["type"] as? String == type } }
    }

    private static func settle(until condition: @MainActor () -> Bool) async throws {
        for _ in 0..<2_000 where !condition() { try await Task.sleep(for: .milliseconds(2)) }
    }

    @Test("a socket that comes up hears the offer, and its MCP session answers over phone_mcp frames")
    func offerAndSession() async throws {
        let harness = PhoneToolsServiceTests.Harness()
        let relay = PhoneToolsRelay(service: harness.service)
        let server = Server()
        let unsupported = Server()
        unsupported.offersPhoneTools = false
        relay.attach(servers: { ["s1": server, "old": unsupported] }, name: { $0 == "s1" ? "studio" : "?" })

        relay.streamConnected(serverId: "s1")
        relay.streamConnected(serverId: "old")
        try await Self.settle { !server.frames.isEmpty }
        #expect(server.frames(ofType: "phone_tools_provider").first?["enabled"] as? Bool == true)
        #expect(server.frames(ofType: "phone_tools_provider").first?["phase"] as? String == "inactive")
        #expect(unsupported.frames.isEmpty)

        relay.received(serverId: "s1", message: [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "oppi", "version": "1"]],
        ])
        try await Self.settle { !server.frames(ofType: "phone_mcp").isEmpty }
        let answer = try #require(server.frames(ofType: "phone_mcp").first?["message"] as? [String: Any])
        #expect(answer["id"] as? Int == 1 && answer["result"] != nil, "\(answer)")

        relay.scenePhaseChanged(.active)
        try await Self.settle { server.frames(ofType: "phone_tools_provider").count >= 2 }
        #expect(server.frames(ofType: "phone_tools_provider").last?["phase"] as? String == "active")
    }

    @Test("the caller's machine on the sheet is the app's own name for the server")
    func machineNameIsTheAppsRecord() async throws {
        let harness = PhoneToolsServiceTests.Harness()
        let relay = PhoneToolsRelay(service: harness.service)
        let server = Server()
        var name = "pi"
        relay.attach(servers: { ["s1": server] }, name: { _ in name })
        relay.streamConnected(serverId: "s1")
        // Renamed while its session is open.
        name = "studio"
        relay.received(serverId: "s1", message: [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "oppi", "version": "1"]],
        ])
        try await Self.settle { !server.frames(ofType: "phone_mcp").isEmpty }
        relay.received(serverId: "s1", message: ["jsonrpc": "2.0", "method": "notifications/initialized"])
        relay.received(serverId: "s1", message: [
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": ["name": "calendar_list", "arguments": [:], "_meta": ["oppi/caller": ["sessionId": "x", "sessionName": "Plan"]]],
        ])
        let request = try await harness.presented()
        #expect(request.caller.machine == "studio" && request.caller.kind == .server && request.caller.sessionName == "Plan")
        harness.approvals.answer(request.id, .deny)
        try await Self.settle { server.frames(ofType: "phone_mcp").count >= 2 }
        let denied = try #require(server.frames(ofType: "phone_mcp").last?["message"] as? [String: Any])
        let result = try #require(denied["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == true)
        #expect(((result["structuredContent"] as? [String: Any])?["error"] as? [String: Any])?["code"] as? String == "not_approved")
    }
}
