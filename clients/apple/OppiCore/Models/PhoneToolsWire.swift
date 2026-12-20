import Foundation

// Phone tools' wire between this app and the server (`protocol/phone-tools.json`,
// v1). The app serves tools as an MCP server; the server is its MCP client and
// durable sessions call the tools as `mcp__phone__<tool>`. The JSON-RPC
// messages ride the app-event stream: the server sends `phone_mcp` app events
// (`AppEventMessage.phoneMCP`) to this socket alone, and the app answers with
// `phone_mcp` client frames. Only a server whose `/server/info` says
// `capabilities.phoneTools` v1 is sent anything.

/// `phone_tools_provider`: whether this app serves phone tools now. Sent on the
/// app-event stream when it opens and again on every change (the experiment
/// switch, the app's phase); the server keeps the last one, and a closed socket
/// withdraws it. Fits the stream's 1,024-byte client frame. `localClients` says this app
/// tells a local MCP client's call (`oppi/caller` `kind: "local_client"`) apart from a
/// session's; the server sends such calls to no app that leaves it out.
struct PhoneToolsProviderFrame: Codable, Equatable, Sendable {
    var type = "phone_tools_provider"
    var enabled: Bool
    var phase: Phase
    var localClients = true

    enum Phase: String, Codable, Sendable {
        case active, inactive, background
    }
}

/// `phone_mcp`: one JSON-RPC 2.0 message from this app's MCP server (an answer
/// or a notification). At most 256 KiB as sent: the server fails the request a
/// larger answer belongs to.
struct PhoneMCPClientFrame: Codable, Equatable, Sendable {
    var type = "phone_mcp"
    var message: JSONValue
}
