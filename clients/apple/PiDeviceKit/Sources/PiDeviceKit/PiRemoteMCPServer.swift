import Foundation

/// An MCP server on the network the owner added in the host app. The session reaches it over Streamable HTTP with the
/// runtime's own `fetch` (`js/mcp.ts`), as one more server of its list; its tools are script-only, and after a restart
/// a read-only or idempotent tool reruns.
///
/// Credentials stay in Swift: the runtime asks `authorization` for the headers of each request to the server's own
/// origin (scheme, host and port) as it starts it, and on a 401 or 403 lets it recover once (a refresh) and sends the
/// request again. No other origin gets them, a redirect to another origin drops them, and they never reach the
/// JavaScript context or a log.
public struct PiRemoteMCPServer: Sendable {
    /// The server's name: its tools are `mcp__<name>__<tool>`.
    public var name: String
    /// The Streamable HTTP endpoint.
    public var url: URL
    /// How long a request waits for the server's answer.
    public var requestTimeout: Duration
    /// How long opening a session waits for the server to connect and list its tools; past it the server is
    /// unavailable in that session, which opens without it.
    public var connectTimeout: Duration
    /// The server's credentials, or nil for a server that needs none.
    public var authorization: (any PiMCPAuthorization)?
    /// Asked before every call of one of its tools (`PiMCPToolCall.readOnly` says whether the server marks it
    /// read-only): nil lets it go out, a message refuses it and is the error the script sees.
    public var approve: @Sendable (_ call: PiMCPToolCall) async -> String?

    public init(
        name: String,
        url: URL,
        requestTimeout: Duration,
        connectTimeout: Duration = .seconds(10),
        authorization: (any PiMCPAuthorization)? = nil,
        approve: @escaping @Sendable (_ call: PiMCPToolCall) async -> String?
    ) {
        self.name = name
        self.url = url
        self.requestTimeout = requestTimeout
        self.connectTimeout = connectTimeout
        self.authorization = authorization
        self.approve = approve
    }
}

/// One tool call waiting for the host's answer.
public struct PiMCPToolCall: Sendable, Equatable {
    public var server: String
    public var tool: String
    /// The server marks the tool read-only (`annotations.readOnlyHint`).
    public var readOnly: Bool
    /// The arguments, as the script passed them (JSON text).
    public var argumentsJSON: String
    /// The host's name for the session, when it has one.
    public var sessionName: String?
    /// The conversation's model, `provider/id`.
    public var model: String?

    public init(server: String, tool: String, readOnly: Bool = false, argumentsJSON: String, sessionName: String? = nil, model: String? = nil) {
        self.server = server
        self.tool = tool
        self.readOnly = readOnly
        self.argumentsJSON = argumentsJSON
        self.sessionName = sessionName
        self.model = model
    }
}

/// A remote MCP server's credentials, held by the host app.
public protocol PiMCPAuthorization: Sendable {
    /// The headers that authorize a request to `url` (`Authorization`), empty when there is no usable credential.
    func headers(for url: URL, method: String) async throws -> [String: String]
    /// The server refused a request (401, or 403) that carried `sentAuthorization`: renew the credential (a refresh)
    /// and say whether to send the request again. It is sent again at most once.
    func recover(status: Int, headers: [String: String], url: URL, sentAuthorization: String?) async -> Bool
}
