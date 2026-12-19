import Foundation

/// An MCP server the host app runs in its own process and offers the session (`js/mcp.ts`). The session reaches it
/// as an MCP client reaches any server: it opens a connection, sends JSON-RPC messages and reads the server's, so the
/// package knows nothing of its tools; the app owns their definitions, their execution and any approval they need.
public struct PiMCPServer: Sendable {
    /// One open connection to the server.
    public struct Connection: Sendable {
        /// Delivers one JSON-RPC message (JSON text) to the server.
        public var send: @Sendable (_ message: String) -> Void
        /// Ends the connection: the session closed, or the runtime was torn down. A call still running is cancelled.
        public var close: @Sendable () -> Void

        public init(send: @escaping @Sendable (_ message: String) -> Void, close: @escaping @Sendable () -> Void) {
            self.send = send
            self.close = close
        }
    }

    /// Opens a connection; the server answers through `receive`, one JSON-RPC message (JSON text) per call, from any
    /// thread.
    public typealias Connect = @Sendable (_ receive: @escaping @Sendable (_ message: String) -> Void) -> Connection

    /// The server's name: its tools are `mcp__<name>__<tool>`.
    public var name: String
    /// How long a request waits for the server's answer.
    public var requestTimeout: Duration
    /// After a restart, rerun a call the restart cut off only when its tool is read-only; when false, a read-only or
    /// idempotent tool reruns.
    public var replayReadOnly: Bool
    public var connect: Connect

    public init(name: String, requestTimeout: Duration, replayReadOnly: Bool, connect: @escaping Connect) {
        self.name = name
        self.requestTimeout = requestTimeout
        self.replayReadOnly = replayReadOnly
        self.connect = connect
    }
}
