import Foundation
import Logging
import MCP

/// The phone as an MCP server for one paired server: the MCP SDK's `Server` with the phone tools, over one
/// app-event socket (`PhoneToolsMCPTransport`). The paired server opens the session (`initialize`), lists the tools
/// and calls them; each call runs through `PhoneToolsService`, so it asks the owner like any other caller. The
/// machine the sheet names is `serverName`, the app's own record of that server, never a name from the payload.
@MainActor
final class PhoneToolsMCPSession {
    /// Sends one JSON-RPC message to the paired server (a `phone_mcp` client frame); false while the socket is down.
    typealias Send = @Sendable (_ message: Data) async -> Bool

    private let transport: PhoneToolsMCPTransport
    private let server: Server
    private var run: Task<Void, Never>?

    init(serverId: String, serverName: String, service: PhoneToolsService, send: @escaping Send) {
        transport = PhoneToolsMCPTransport(send: send)
        server = Server(name: "phone", version: "1", instructions: Self.instructions)
        let server = server
        run = Task {
            for tool in PhoneTool.allCases {
                await server.addTool(Self.mcpTool(tool)) { arguments, context in
                    let caller = PhoneToolsMCPCaller.read(context.meta, serverId: serverId, machine: serverName)
                    let result = await service.call(tool.name, arguments: Self.json(.object(arguments)), caller: caller)
                    return CallTool.Result(
                        content: [.text(result.text)],
                        structuredContent: Self.value(result.structured),
                        isError: result.isError
                    )
                }
            }
            do {
                try await server.start(transport: transport)
            } catch {
                await transport.disconnect()
            }
        }
    }

    /// One JSON-RPC message from the paired server (a `phone_mcp` app event).
    func receive(_ message: Data) {
        transport.deliver(message)
    }

    /// The socket closed: the session ends, and a call still waiting is cancelled (its sheet goes away). The
    /// transport closes first, so a `start` that has not run yet fails instead of serving a closed socket.
    func close() {
        let server = server
        let transport = transport
        run?.cancel()
        run = nil
        Task {
            await transport.disconnect()
            await server.stop()
        }
    }

    private static let instructions = "The user's iPhone. Each call asks the owner on the phone, and fails with error code not_approved, permission_denied, invalid_args or phone_offline in structuredContent.error."

    static func mcpTool(_ tool: PhoneTool) -> Tool {
        let annotations = tool.annotations
        return Tool(
            name: tool.name,
            description: tool.description,
            inputSchema: value(tool.inputSchema) ?? ["type": "object"],
            title: tool.title,
            annotations: [
                .readOnly(annotations.readOnly),
                .destructive(annotations.destructive),
                .idempotent(annotations.idempotent),
                .openWorld(annotations.openWorld),
            ],
            outputSchema: value(tool.outputSchema)
        )
    }

    nonisolated static func value(_ json: JSONValue) -> Value? {
        guard let data = try? JSONEncoder().encode(json) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    nonisolated static func json(_ value: Value) -> JSONValue {
        guard let data = try? JSONEncoder().encode(value) else { return .null }
        return (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null
    }
}

/// Who calls, from a `tools/call`'s `_meta["oppi/caller"]`:
/// `{ sessionId, sessionName?, workspaceId?, workspaceName?, agent?, model?: { provider, id } }`.
enum PhoneToolsMCPCaller {
    nonisolated static func read(_ meta: Metadata?, serverId: String, machine: String) -> PhoneToolCaller {
        let caller = meta?["oppi/caller"].map(PhoneToolsMCPSession.json)?.objectValue ?? [:]
        let model = caller["model"]?.objectValue.flatMap { model -> PhoneToolCaller.Model? in
            guard let provider = label(model["provider"]?.stringValue), let id = label(model["id"]?.stringValue) else { return nil }
            return PhoneToolCaller.Model(provider: provider, id: id)
        }
        return PhoneToolCaller(
            kind: .server,
            machine: machine,
            sessionId: caller["sessionId"]?.stringValue,
            sessionName: label(caller["sessionName"]?.stringValue),
            workspaceName: label(caller["workspaceName"]?.stringValue),
            agent: label(caller["agent"]?.stringValue),
            model: model,
            serverId: serverId
        )
    }

    static let maxLabelCharacters = 80

    /// A server-sent name as the sheet shows it: one line with no invisible format characters, at most
    /// `maxLabelCharacters` long. Session names are often model-written, so one must not fake the sheet's layout.
    nonisolated static func label(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var visible = String.UnicodeScalarView()
        visible.append(contentsOf: raw.unicodeScalars.filter { $0.properties.generalCategory != .format })
        let line = String(visible)
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        guard !line.isEmpty else { return nil }
        return line.count > maxLabelCharacters ? String(line.prefix(maxLabelCharacters - 1)) + "…" : line
    }
}

/// The MCP SDK's transport over one app-event socket: the server's messages arrive through `deliver`, the phone's
/// leave through `send`. One connection; a closed one stays closed.
actor PhoneToolsMCPTransport: Transport {
    nonisolated let logger = Logger(label: "Oppi.PhoneTools.MCP")
    private let sendMessage: PhoneToolsMCPSession.Send
    nonisolated private let stream: AsyncThrowingStream<Data, Swift.Error>
    nonisolated private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private var state = State.idle

    private enum State { case idle, connected, closed }

    init(send: @escaping PhoneToolsMCPSession.Send) {
        sendMessage = send
        (stream, continuation) = AsyncThrowingStream.makeStream()
    }

    nonisolated func deliver(_ message: Data) {
        continuation.yield(message)
    }

    func connect() async throws {
        switch state {
        case .idle: state = .connected
        case .connected: throw MCPError.alreadyConnected
        case .closed: throw MCPError.connectionClosed
        }
    }

    func disconnect() async {
        state = .closed
        continuation.finish()
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        switch state {
        case .idle: throw MCPError.notConnected
        case .closed: throw MCPError.connectionClosed
        case .connected:
            guard await sendMessage(data) else {
                state = .closed
                continuation.finish()
                throw MCPError.connectionClosed
            }
        }
    }

    func receive() async -> AsyncThrowingStream<Data, Swift.Error> {
        stream
    }
}
