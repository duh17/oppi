import Foundation

/// One paired server as `PhoneToolsRelay` talks to it (`ServerConnection+PhoneTools`).
@MainActor
protocol PhoneToolsServer: AnyObject {
    /// `/server/info` offers phone tools v1: nothing is sent to a server without it.
    var offersPhoneTools: Bool { get }
    /// Sends one client frame (JSON) on the app-event stream; false while the stream is down.
    func sendPhoneToolsFrame(_ text: String) async -> Bool
}

/// Phone tools for paired servers: the app's one owner of the `phone` MCP server each server reaches over its
/// app-event socket.
///
/// - **Offer.** On every socket that comes up (`app_events_connected`) of a server offering phone tools v1, and on
///   every change of the Phone Tools switch or the scene's phase, it sends `phone_tools_provider`
///   (`enabled`, `phase`). Off on this device, it says `enabled: false`.
/// - **Session.** While enabled, each such socket has one MCP session (`PhoneToolsMCPSession`), made before the
///   frame that invites the server to open it, and replaced when the socket comes up again or closed when the
///   switch goes off. The server's `phone_mcp` app events reach it through `received`; its answers leave as
///   `phone_mcp` client frames on the same socket.
@MainActor
final class PhoneToolsRelay {
    static let shared = PhoneToolsRelay(service: .shared)

    private let service: PhoneToolsService
    private var servers: @MainActor () -> [String: any PhoneToolsServer] = { [:] }
    /// The server's name as this app records it, for the approval sheet; never a name the server sent.
    private var serverName: @MainActor (String) -> String = { _ in String(localized: "Server") }
    private var sessions: [String: PhoneToolsMCPSession] = [:]
    private var phase: PhoneToolsProviderFrame.Phase = .inactive

    init(service: PhoneToolsService) {
        self.service = service
    }

    func start(coordinator: ConnectionCoordinator) {
        servers = { [weak coordinator] in coordinator?.connections ?? [:] }
        serverName = { [weak coordinator] serverId in
            coordinator?.serverStore.server(for: serverId)?.name ?? String(localized: "Server")
        }
    }

    /// Tests hand their own servers and names.
    func attach(
        servers: @escaping @MainActor () -> [String: any PhoneToolsServer],
        name: @escaping @MainActor (String) -> String
    ) {
        self.servers = servers
        serverName = name
    }

    var providerFrame: PhoneToolsProviderFrame {
        PhoneToolsProviderFrame(enabled: service.isEnabled, phase: phase)
    }

    /// `serverId`'s app-event socket is up: a new socket gets a new MCP session, and the server hears the offer.
    func streamConnected(serverId: String) {
        sessions.removeValue(forKey: serverId)?.close()
        guard let server = servers()[serverId], server.offersPhoneTools else { return }
        declare(on: server, serverId: serverId)
    }

    /// The scene moved: every server hears the new phase.
    func scenePhaseChanged(_ next: PhoneToolsProviderFrame.Phase) {
        guard next != phase else { return }
        phase = next
        announce()
    }

    /// The Phone Tools switch flipped, or the servers changed: every server hears the offer again.
    func announce() {
        let current = servers()
        for (serverId, server) in current where server.offersPhoneTools {
            declare(on: server, serverId: serverId)
        }
        for serverId in sessions.keys where current[serverId] == nil {
            sessions.removeValue(forKey: serverId)?.close()
        }
    }

    /// A `phone_mcp` app event from `serverId`: one JSON-RPC message for that socket's session.
    func received(serverId: String, message: JSONValue) {
        guard let session = sessions[serverId], let data = try? JSONEncoder().encode(message) else { return }
        session.receive(data)
    }

    /// One JSON-RPC message of `serverId`'s session, as a `phone_mcp` client frame.
    private func send(_ data: Data, to serverId: String) async -> Bool {
        guard let server = servers()[serverId],
              let message = try? JSONDecoder().decode(JSONValue.self, from: data),
              let frame = try? JSONEncoder().encode(PhoneMCPClientFrame(message: message)) else { return false }
        return await server.sendPhoneToolsFrame(String(decoding: frame, as: UTF8.self))
    }

    private func declare(on server: any PhoneToolsServer, serverId: String) {
        let frame = providerFrame
        if frame.enabled {
            if sessions[serverId] == nil {
                let name = serverName
                sessions[serverId] = PhoneToolsMCPSession(peer: .server(id: serverId, name: name(serverId)), service: service) { [weak self] data in
                    await self?.send(data, to: serverId) ?? false
                }
            }
        } else {
            sessions.removeValue(forKey: serverId)?.close()
        }
        guard let text = try? String(decoding: JSONEncoder().encode(frame), as: UTF8.self) else { return }
        Task { _ = await server.sendPhoneToolsFrame(text) }
    }
}
