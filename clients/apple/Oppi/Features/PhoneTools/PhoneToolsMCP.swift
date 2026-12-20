import Foundation
import Logging
import MCP

/// The phone's `phone` MCP server for one caller: the MCP SDK's `Server` with the phone tools, over one connection
/// (`PhoneToolsMCPTransport`). Its peer opens the session (`initialize`), lists the tools and calls them; each call
/// runs through `PhoneToolsService`, so it asks the owner like any other caller. Two peers reach it the same way:
///
/// - **A paired server**, over its app-event socket (`PhoneToolsRelay`). The machine the sheet names is the app's
///   own record of that server, never a name from the payload.
/// - **This iPhone's sessions**, in process (`PhoneToolsService.inProcessMCPServers`): PiDeviceKit's MCP client, one
///   connection per session. The sheet names this device.
nonisolated final class PhoneToolsMCPSession: Sendable {
    /// Sends one JSON-RPC message to the peer; false once the connection is down.
    typealias Send = @Sendable (_ message: Data) async -> Bool

    /// Who the session's calls come from.
    enum Peer: Sendable {
        /// A paired server: its id, and its name as this app records it.
        case server(id: String, name: String)
        /// This iPhone's own sessions; `machine` is this device's name.
        case thisIPhone(machine: String)
    }

    static let serverName = "phone"

    private let transport: PhoneToolsMCPTransport
    private let server: Server
    private let run: Task<Void, Never>

    init(peer: Peer, service: PhoneToolsService, send: @escaping Send) {
        let transport = PhoneToolsMCPTransport(send: send)
        let server = Server(name: Self.serverName, version: "1", instructions: Self.instructions)
        self.transport = transport
        self.server = server
        run = Task { @MainActor in
            for tool in PhoneTool.allCases {
                await server.addTool(Self.mcpTool(tool)) { arguments, context in
                    let caller = PhoneToolsMCPCaller.read(context.meta, peer: peer)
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

    /// One JSON-RPC message from the peer, in the order they arrive.
    func receive(_ message: Data) {
        transport.deliver(message)
    }

    /// The connection closed: the session ends, and a call still waiting is cancelled (its sheet goes away). The
    /// transport closes first, so a `start` that has not run yet fails instead of serving a closed connection.
    func close() {
        let server = server
        let transport = transport
        run.cancel()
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

/// Who calls, from a `tools/call`'s `_meta["oppi/caller"]`: a session's
/// `{ sessionId?, sessionName?, workspaceId?, workspaceName?, agent?, model?: { provider, id } }`, or a local MCP
/// client's `{ kind: "local_client", client? }`. The machine comes from the connection, never from the payload, and
/// only a paired server's connection may say `local_client`.
enum PhoneToolsMCPCaller {
    nonisolated static func read(_ meta: Metadata?, peer: PhoneToolsMCPSession.Peer) -> PhoneToolCaller {
        let caller = meta?["oppi/caller"].map(PhoneToolsMCPSession.json)?.objectValue ?? [:]
        let model = caller["model"]?.objectValue.flatMap { model -> PhoneToolCaller.Model? in
            guard let provider = label(model["provider"]?.stringValue), let id = label(model["id"]?.stringValue) else { return nil }
            return PhoneToolCaller.Model(provider: provider, id: id)
        }
        let kind: PhoneToolCallerKind
        let machine: String
        let serverId: String?
        switch peer {
        case let .server(id, name):
            let local = caller["kind"]?.stringValue == "local_client"
            (kind, machine, serverId) = (local ? .localClient : .server, name, id)
        case let .thisIPhone(name): (kind, machine, serverId) = (.thisIPhone, name, nil)
        }
        if kind == .localClient {
            return PhoneToolCaller(kind: kind, machine: machine, serverId: serverId, client: label(caller["client"]?.stringValue))
        }
        return PhoneToolCaller(
            kind: kind,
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

/// The MCP SDK's transport over one connection: the peer's messages arrive through `deliver`, the phone's leave
/// through `send` (an app-event frame to a paired server, or a message to This iPhone's session in process). One
/// connection; a closed one stays closed.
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
