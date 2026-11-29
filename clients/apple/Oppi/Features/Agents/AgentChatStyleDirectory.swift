import Foundation

/// The chat style each Agent carries on the server, read once per server and kept
/// in memory for the one synchronous read a chat makes while it draws.
///
/// A chat needs the Agent's style on its first layout, where a request cannot
/// answer in time: until this app run has read the server's Agents, the app's
/// Settings → Chat → Style draws the chat. The read is also where this device
/// hands over the per-Agent styles an older build kept for itself
/// (`LegacyAgentChatStyles`).
@MainActor
enum AgentChatStyleDirectory {
    /// Posted after a read, so an open chat redraws in its Agent's style.
    static let didChangeNotification = Notification.Name("oppi.agentChatStyles.didChange")

    private static var styles: [String: [String: AgentChatStyle]] = [:]
    /// Servers whose Agents have been read in this app run.
    private static var readServers: Set<String> = []
    private static var reads: [String: Task<Void, Never>] = [:]

    /// The style the Agent's chats use, or nil while this run has not read it.
    static func style(serverId: String, agentId: String) -> AgentChatStyle? {
        styles[serverId]?[agentId]
    }

    /// Keeps what one Agent definition says, after Edit Agent saved it, so the
    /// open chats of that Agent follow without waiting for another read.
    static func remember(_ agent: StoredAgentDefinition, serverId: String) {
        var server = styles[serverId] ?? [:]
        server[agent.id] = agent.definition.chatStyle
        styles[serverId] = server
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    /// Reads this server's Agents once per app run: their styles, and the ones an
    /// older build kept on this device.
    static func load(serverId: String, api: APIClient?) {
        guard let api, !readServers.contains(serverId), reads[serverId] == nil else { return }
        reads[serverId] = Task { @MainActor in
            defer { reads[serverId] = nil }
            // Archived Agents too: their sessions still open in the Agent's style.
            guard let agents = try? await api.listAgents(includeArchived: true) else { return }
            let uploaded = await LegacyAgentChatStyles.upload(
                serverId: serverId, agents: agents, api: api
            )
            var server = Dictionary(
                uniqueKeysWithValues: agents.compactMap { agent in
                    agent.chatStyle.map { (agent.id, $0) }
                }
            )
            // An uploaded choice is the server's now, whatever the list said before it.
            server.merge(uploaded) { _, uploaded in uploaded }
            styles[serverId] = server
            readServers.insert(serverId)
            NotificationCenter.default.post(name: didChangeNotification, object: nil)
        }
    }
}
