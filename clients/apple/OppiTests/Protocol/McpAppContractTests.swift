import Foundation
import Testing
@testable import Oppi

/// `protocol/mcp-apps.json`, and the reference in `conversation-stream.json`.
@Suite("MCP Apps contract")
struct McpAppContractTests {
    private static let map = McpAppRef(
        id: "c0nXq2mJ8y_Lr4-Tz9wVbA", server: .init(id: "h7Kd0s_Pq3vN1xYw-Rt5Mg", name: "maps", host: "maps.example.org"),
        tool: "show_map", resourceUri: "ui://maps/map.html"
    )

    private static func example(_ name: String) throws -> Data {
        let fixture = try #require(try JSONSerialization.jsonObject(with: ProtocolFixtures.data("mcp-apps.json")) as? [String: Any])
        let examples = try #require(fixture["examples"] as? [String: Any])
        return try JSONSerialization.data(withJSONObject: #require(examples[name]))
    }

    private static func answer(_ name: String) throws -> Result<JSONValue, McpAppAnswer.Failure> {
        try JSONDecoder().decode(McpAppAnswer.self, from: example(name)).result
    }

    @Test func decodesTheCapabilityAndWhatAViewStartsFrom() throws {
        let capability = try JSONDecoder().decode(McpAppsCapability.self, from: Self.example("capability"))
        #expect(capability.version == "2026-01-26")
        #expect(capability.mimeTypes == ["text/html;profile=mcp-app"])
        #expect(capability.viewState?.maxBytes == 65_536)
        let opened = try JSONDecoder().decode(McpAppOpened.self, from: Self.example("opened"))
        #expect(opened.server == Self.map.server)
        #expect(opened.tool.objectValue?["name"]?.stringValue == "show_map")
        #expect(opened.arguments == .object(["place": .string("Fern Hill")]))
        #expect(opened.result.objectValue?["structuredContent"] != nil)
        #expect(opened.mayAsk == true)
        #expect(opened.viewState == .object(["zoom": .number(3)]))
    }

    @Test func sendsRequestsAsTheProtocolHasThem() throws {
        for (name, request) in [
            ("read", McpAppRequest(id: 1, method: "resources/read", params: .object(["uri": .string("ui://maps/map.html")]))),
            ("call", McpAppRequest(id: 2, method: "tools/call", params: .object([
                "name": .string("read_place"), "arguments": .object(["place": .string("Fern Hill")]),
            ]))),
            ("save", McpAppRequest(id: 3, method: "ui/set-view-state", params: .object(["state": .object(["zoom": .number(4)])]))),
        ] {
            let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? NSDictionary
            #expect(sent == (try JSONSerialization.jsonObject(with: Self.example(name)) as? NSDictionary), "\(name)")
        }
    }

    @Test func decodesAnswersAndARefusal() throws {
        let page = try Self.answer("read_answer").get().objectValue?["contents"]?.arrayValue?.first?.objectValue
        #expect(page?["mimeType"]?.stringValue == "text/html;profile=mcp-app")
        #expect(try Self.answer("call_answer").get().objectValue?["content"] != nil)
        #expect(try Self.answer("save_answer").get() == .object([:]))
        guard case .failure(let refusal) = try Self.answer("refusal") else { Issue.record("not refused"); return }
        #expect(refusal.code == -32_000)
        #expect(refusal.message.contains("may only read"))
    }

    @Test func decodesTheReferenceInAChat() throws {
        let fixture = try #require(try JSONSerialization.jsonObject(with: ProtocolFixtures.data("conversation-stream.json")) as? [String: Any])
        let messages = try #require(fixture["messages"] as? [String: Any])
        let data = try JSONSerialization.data(withJSONObject: #require(messages["server.older_mcp_apps"]))
        guard case .older(let page) = try JSONDecoder().decode(ConversationStreamServerMessage.self, from: data) else {
            Issue.record("not an older page"); return
        }
        #expect(page.entries.first?.toolResult?.apps == [Self.map])
    }
}
