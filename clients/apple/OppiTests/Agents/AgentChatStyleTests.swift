import Foundation
import Testing
@testable import Oppi

// swiftlint:disable force_unwrapping

/// The Agent's own chat style: where it is read from, how Edit Agent writes it,
/// and the one-time move of the styles an older build kept on this device.
@Suite("Agent chat style", .serialized)
struct AgentChatStyleTests {
    private func makeClient() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: config)
        return APIClient(
            baseURL: URL(string: "http://localhost:7749")!,
            token: "sk_test",
            configuration: config
        )
    }

    private func mockResponse(json: String) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(
            url: URL(string: "http://localhost:7749")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        return (Data(json.utf8), response)
    }

    private func requestBodyData(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(contentsOf: buffer.prefix(read))
        }
        return data
    }

    private func definitionResponse(chatStyle: String) -> String {
        """
        {"agent":{"id":"agent-1","name":"Reviewer","status":"active","version":2,\
        "definition":{"name":"Reviewer","chatStyle":"\(chatStyle)"},"createdAt":1000,"updatedAt":2000}}
        """
    }

    // MARK: - The definition's field

    @Test func definitionCarriesTheChatStyleAndOmitsItWhenUnset() throws {
        let withStyle = try JSONDecoder().decode(
            AgentDefinition.self,
            from: Data(#"{"name":"Reviewer","chatStyle":"chat"}"#.utf8)
        )
        #expect(withStyle.chatStyle == .chat)

        let without = try JSONDecoder().decode(
            AgentDefinition.self,
            from: Data(#"{"name":"Reviewer"}"#.utf8)
        )
        #expect(without.chatStyle == nil)

        // Omitted, never null, so an old server reads the definition it knew.
        let encoded = try JSONEncoder().encode(AgentDefinition(name: "Reviewer"))
        let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(json["chatStyle"] == nil)
    }

    @Test func summaryCarriesTheChatStyle() throws {
        let summary = try JSONDecoder().decode(
            AgentDefinitionSummary.self,
            from: Data(
                """
                {"id":"agent-1","name":"Reviewer","status":"active","version":3,\
                "chatStyle":"full","createdAt":1000,"updatedAt":2000}
                """.utf8
            )
        )
        #expect(summary.chatStyle == .full)
    }

    // MARK: - Edit Agent → Chat Style

    @Test func editingSendsTheChatStyleOnlyWhenTheAgentHasOrGetsOne() async throws {
        let client = makeClient()
        defer { TestURLProtocol.handler = nil }
        var bodies: [[String: Any]] = []
        TestURLProtocol.handler = { request in
            #expect(request.httpMethod == "PATCH")
            #expect(request.url?.path == "/agents/agent-1")
            bodies.append(try #require(
                JSONSerialization.jsonObject(with: requestBodyData(request)) as? [String: Any]
            ))
            return mockResponse(json: """
            {"agent":{"id":"agent-1","name":"Reviewer","status":"active","version":2,\
            "definition":{"name":"Reviewer"},"createdAt":1000,"updatedAt":2000}}
            """)
        }

        _ = try await client.updateAgentNative(
            agentId: "agent-1", name: "Reviewer", description: nil, instructions: nil,
            capabilities: nil, context: nil, model: nil, thinkingLevel: nil, chatStyle: .chat
        )
        _ = try await client.updateAgentNative(
            agentId: "agent-1", name: "Reviewer", description: nil, instructions: nil,
            capabilities: nil, context: nil, model: nil, thinkingLevel: nil, chatStyle: nil,
            previouslyHadChatStyle: true
        )
        _ = try await client.updateAgentNative(
            agentId: "agent-1", name: "Reviewer", description: nil, instructions: nil,
            capabilities: nil, context: nil, model: nil, thinkingLevel: nil, chatStyle: nil
        )

        #expect(bodies.count == 3)
        #expect(bodies[0]["chatStyle"] as? String == "chat")
        // Back to following the app setting: an explicit null clears it.
        #expect(bodies[1]["chatStyle"] is NSNull)
        // Never had one: the field stays out, so a server that predates it takes the edit.
        #expect(bodies[2].keys.contains("chatStyle") == false)
    }

    @Test func settingOneAgentsStyleChangesNothingElse() async throws {
        let client = makeClient()
        defer { TestURLProtocol.handler = nil }
        TestURLProtocol.handler = { request in
            #expect(request.url?.path == "/agents/agent-1")
            #expect(request.url?.query == "expectedVersion=4")
            let json = try #require(
                JSONSerialization.jsonObject(with: requestBodyData(request)) as? [String: Any]
            )
            #expect(Set(json.keys) == ["chatStyle"])
            #expect(json["chatStyle"] as? String == "full")
            return mockResponse(json: self.definitionResponse(chatStyle: "full"))
        }

        let updated = try await client.setAgentChatStyle(
            agentId: "agent-1", chatStyle: .full, expectedVersion: 4
        )
        #expect(updated.definition.chatStyle == .full)
    }

    // MARK: - Where the chat reads it

    @Test @MainActor func directoryAnswersOnlyForTheAgentOnThatServer() {
        // The directory is app-wide: a server id of its own keeps this test apart.
        let serverId = "server-agent-chat-style-\(UUID().uuidString)"
        let saved = StoredAgentDefinition(
            id: "agent-1",
            name: "Reviewer",
            icon: .defaultValue,
            description: nil,
            status: .active,
            version: 2,
            definition: AgentDefinition(name: "Reviewer", chatStyle: .chat),
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 2),
            archivedAt: nil
        )
        #expect(AgentChatStyleDirectory.style(serverId: serverId, agentId: "agent-1") == nil)

        AgentChatStyleDirectory.remember(saved, serverId: serverId)
        #expect(AgentChatStyleDirectory.style(serverId: serverId, agentId: "agent-1") == .chat)
        #expect(AgentChatStyleDirectory.style(serverId: serverId, agentId: "agent-2") == nil)
        #expect(AgentChatStyleDirectory.style(serverId: "another-server", agentId: "agent-1") == nil)

        // Cleared on the Agent: it follows the app setting again.
        var cleared = saved
        cleared.definition.chatStyle = nil
        AgentChatStyleDirectory.remember(cleared, serverId: serverId)
        #expect(AgentChatStyleDirectory.style(serverId: serverId, agentId: "agent-1") == nil)
    }

    // MARK: - The move off this device

    private func storeLegacyChoices(_ choices: [String: [String: String]]) {
        UserDefaults.standard.set(choices, forKey: LegacyAgentChatStyles.key)
    }

    private func clearLegacyChoices() {
        UserDefaults.standard.removeObject(forKey: LegacyAgentChatStyles.key)
    }

    @Test func storedChoicesReadAsChatStylesWithCompactAsChat() {
        clearLegacyChoices()
        defer { clearLegacyChoices() }
        storeLegacyChoices([
            "server-a": ["agent-1": "compact", "agent-2": "full", "agent-3": "strips"],
            "server-b": ["agent-1": "chat"],
        ])

        #expect(LegacyAgentChatStyles.hasStoredChoices)
        #expect(LegacyAgentChatStyles.stored(serverId: "server-a") == [
            "agent-1": .chat,
            "agent-2": .full,
        ])
        #expect(LegacyAgentChatStyles.stored(serverId: "server-b") == ["agent-1": .chat])
        #expect(LegacyAgentChatStyles.stored(serverId: "server-c").isEmpty)
    }

    @Test @MainActor func uploadFillsOnlyTheAgentsThatHaveNoStyleAndKeepsWhatFailed() async throws {
        let client = makeClient()
        let serverId = "server-legacy-upload"
        defer {
            TestURLProtocol.handler = nil
            clearLegacyChoices()
        }
        clearLegacyChoices()
        storeLegacyChoices([
            serverId: [
                "agent-1": "compact", "agent-2": "chat", "agent-3": "full",
                "archived": "chat", "gone": "full",
            ],
            "server-other": ["agent-1": "full"],
        ])
        var patched: [String] = []
        TestURLProtocol.handler = { request in
            let path = try #require(request.url?.path)
            patched.append(path)
            // The version the list showed, so a style set since then is not overwritten.
            #expect(request.url?.query == "expectedVersion=1")
            let json = try #require(
                JSONSerialization.jsonObject(with: requestBodyData(request)) as? [String: Any]
            )
            #expect(Set(json.keys) == ["chatStyle"])
            if path == "/agents/agent-3" {
                let refused = HTTPURLResponse(
                    url: request.url!, statusCode: 409, httpVersion: nil, headerFields: nil
                )!
                return (Data(#"{"error":"version conflict"}"#.utf8), refused)
            }
            #expect(json["chatStyle"] as? String == "chat")
            return mockResponse(json: self.definitionResponse(chatStyle: "chat"))
        }
        func agent(_ id: String, _ style: AgentChatStyle?, status: AgentDefinitionStatus = .active) -> AgentDefinitionSummary {
            AgentDefinitionSummary(
                id: id, name: id, icon: .defaultValue, description: nil,
                chatStyle: style, status: status, version: 1,
                createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1)
            )
        }
        let agents = [
            agent("agent-1", nil),
            // Already states its own style: the local choice yields to it.
            agent("agent-2", .full),
            agent("agent-3", nil),
            // An archived Agent cannot be written: its choice is dropped unsent.
            agent("archived", nil, status: .archived),
        ]

        let uploaded = await LegacyAgentChatStyles.upload(serverId: serverId, agents: agents, api: client)

        #expect(patched == ["/agents/agent-1", "/agents/agent-3"])
        #expect(uploaded == ["agent-1": .chat])
        // The refused write stays for the next read; the settled ones and the other
        // server's choices are untouched or gone as they should be.
        let all = UserDefaults.standard.dictionary(forKey: LegacyAgentChatStyles.key) as? [String: [String: String]]
        #expect(all == [serverId: ["agent-3": "full"], "server-other": ["agent-1": "full"]])

        // The next read finds agent-3 written by then and settles the last choice.
        patched = []
        let settled = await LegacyAgentChatStyles.upload(
            serverId: serverId, agents: [agent("agent-3", .chat)], api: client
        )
        #expect(patched.isEmpty)
        #expect(settled.isEmpty)
        let after = UserDefaults.standard.dictionary(forKey: LegacyAgentChatStyles.key) as? [String: [String: String]]
        #expect(after == ["server-other": ["agent-1": "full"]])
    }
}
