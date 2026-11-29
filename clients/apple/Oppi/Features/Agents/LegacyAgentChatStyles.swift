import Foundation

/// The one-time move of the per-Agent chat styles an older app build kept on this
/// device into the Agents themselves, so a style follows its Agent to every device
/// and can be set where the Agent is created.
///
/// The key is `[serverId: [agentId: rawValue]]`. A choice the server's Agent does
/// not already have is written to it; a choice stays stored until its write
/// succeeds or the server shows it is no longer needed, so a server that is
/// offline, or refuses the write, keeps its choices until a later read.
enum LegacyAgentChatStyles {
    static let key = "\(AppIdentifiers.subsystem).chatDisplay.agentStyles"

    /// The choices stored for `serverId`, with the removed Compact style read as
    /// Chat. Empty when there is nothing to move.
    static func stored(serverId: String) -> [String: AgentChatStyle] {
        let all = UserDefaults.standard.dictionary(forKey: key) as? [String: [String: String]] ?? [:]
        return (all[serverId] ?? [:]).compactMapValues(style(fromStored:))
    }

    /// True while any server still has choices here, so callers can skip the work.
    static var hasStoredChoices: Bool {
        let all = UserDefaults.standard.dictionary(forKey: key) as? [String: [String: String]] ?? [:]
        return all.values.contains { !$0.isEmpty }
    }

    /// Writes the choices `agents` does not already state, and drops the ones
    /// that are settled. Returns the styles it wrote, for the caller's own copy.
    ///
    /// Each write names the version the list showed, so a style another device
    /// set since then wins. A failed write keeps its choice for the next read; a
    /// choice is settled once written, once its Agent states a style of its own,
    /// or once its Agent is archived or no longer listed.
    static func upload(
        serverId: String,
        agents: [AgentDefinitionSummary],
        api: APIClient
    ) async -> [String: AgentChatStyle] {
        let stored = stored(serverId: serverId)
        let listed = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) })
        var uploaded: [String: AgentChatStyle] = [:]
        var unsettled: [String: AgentChatStyle] = [:]
        for (agentId, style) in stored.sorted(by: { $0.key < $1.key }) {
            // An archived Agent cannot be written, so its choice has nowhere to go.
            guard let agent = listed[agentId], agent.status == .active, agent.chatStyle == nil else { continue }
            if (try? await api.setAgentChatStyle(
                agentId: agentId, chatStyle: style, expectedVersion: agent.version
            )) != nil {
                uploaded[agentId] = style
            } else {
                unsettled[agentId] = style
            }
        }
        keep(unsettled, serverId: serverId)
        return uploaded
    }

    /// Replaces `serverId`'s part of the stored map with `choices`, keeping the
    /// other servers'; the key goes once no server has any.
    private static func keep(_ choices: [String: AgentChatStyle], serverId: String) {
        let defaults = UserDefaults.standard
        var all = defaults.dictionary(forKey: key) as? [String: [String: String]] ?? [:]
        all[serverId] = choices.isEmpty ? nil : choices.mapValues(\.rawValue)
        if all.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(all, forKey: key)
        }
    }

    private static func style(fromStored raw: String) -> AgentChatStyle? {
        if raw == AppPreferences.ChatDisplay.removedCompactValue { return .chat }
        return AgentChatStyle(rawValue: raw)
    }
}
