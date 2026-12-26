import Foundation

/// Views of MCP servers' tools (`server/src/shared/types/mcp-apps.ts`).
extension APIClient {
    /// What a view starts from.
    func openMcpApp(sessionId: String, app: String) async throws -> McpAppOpened {
        try await get(url: makeURL(pathSegments: ["sessions", sessionId, "mcp-apps", app]), as: McpAppOpened.self)
    }

    /// One of the view's requests, passed on. A refusal is an answer too, also one of HTTP 429.
    func sendMcpApp(sessionId: String, app: String, request: McpAppRequest) async throws -> McpAppAnswer {
        let url = try makeURL(pathSegments: ["sessions", sessionId, "mcp-apps", app, "mcp"])
        let body = try JSONEncoder().encode(request)
        let (data, response) = try await performAuthorized {
            var asked = URLRequest(url: url)
            asked.httpMethod = "POST"
            asked.setValue("application/json", forHTTPHeaderField: "Content-Type")
            asked.httpBody = body
            return asked
        }
        if (response as? HTTPURLResponse)?.statusCode != 429 { try checkStatus(response, data: data) }
        return try JSONDecoder().decode(McpAppAnswer.self, from: data)
    }
}
