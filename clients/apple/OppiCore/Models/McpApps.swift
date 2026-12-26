import Foundation

// MCP Apps: the views MCP servers have for their tools, whose host the app is (`server/src/shared/types/mcp-apps.ts`).
// All of a page, and all a server says of it, is a stranger's.

/// `capabilities["io.modelcontextprotocol/ui"]`: without it a server gives no views.
struct McpAppsCapability: Codable, Equatable, Sendable {
    struct ViewState: Codable, Equatable, Sendable {
        let maxBytes: Int
    }

    static let key = "io.modelcontextprotocol/ui"

    /// Of the protocol.
    let version: String
    let mimeTypes: [String]
    /// The server keeps a view's state (`ui/set-view-state`); nil: it doesn't.
    let viewState: ViewState?

    /// This, when it is what this app hosts: the protocol's version of 2026-01-26 and its HTML pages.
    var known: Self? { version == Self.hosted && mimeTypes.contains(Self.mimeType) ? self : nil }
    static let hosted = "2026-01-26"
    static let mimeType = "text/html;profile=mcp-app"
}

/// One call whose tool has a view (`toolResult.apps`).
struct McpAppRef: Codable, Equatable, Hashable, Sendable {
    struct Server: Codable, Equatable, Hashable, Sendable {
        /// The same while the person's settings name the same server at the same address.
        let id: String
        /// Only what the settings call it: anybody who writes there can choose it.
        let name: String
        /// Of its address, with a port where it has one. Nil: a server that doesn't say.
        var host: String?
    }

    /// Names the call in this chat; safe in a path.
    let id: String
    let server: Server
    let tool: String
    /// `ui://…`, the page of the view.
    let resourceUri: String
}

/// `GET /sessions/<id>/mcp-apps/<app>`: what a view starts from.
struct McpAppOpened: Decodable, Equatable, Sendable {
    let server: McpAppRef.Server
    /// The tool as its server lists it.
    let tool: JSONValue
    let arguments: JSONValue
    /// The `CallToolResult`.
    let result: JSONValue
    /// What the view had kept last for this person, or null.
    let viewState: JSONValue
    /// Whether the view may ask for anything but its page. False: its host offers it no tools or resources, and its state only
    /// to read. Nil: a server that doesn't say.
    let mayAsk: Bool?
}

/// The body of `POST /sessions/<id>/mcp-apps/<app>/mcp`, one request as JSON-RPC.
struct McpAppRequest: Encodable, Equatable, Sendable {
    let jsonrpc = "2.0"
    let id: Int
    let method: String
    let params: JSONValue

    private enum CodingKeys: String, CodingKey { case jsonrpc, id, method, params }
}

/// Its answer: a result, or an error with words for the person.
struct McpAppAnswer: Decodable, Equatable, Sendable {
    struct Failure: Error, Decodable, Equatable, Sendable {
        let code: Int
        let message: String
    }

    let result: Result<JSONValue, Failure>

    private enum CodingKeys: String, CodingKey { case result, error }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let failure = try container.decodeIfPresent(Failure.self, forKey: .error) {
            result = .failure(failure)
        } else {
            result = .success(try container.decode(JSONValue.self, forKey: .result))
        }
    }
}
