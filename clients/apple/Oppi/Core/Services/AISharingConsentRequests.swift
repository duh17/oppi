import UIKit

/// The consent ask for a send on one server's connection: which AI services it reaches,
/// read from that connection's model catalog and voice backends, then the sheet.
extension AISharingConsentPrompt {
    /// The AI services a send on `connection`'s server reaches: the model provider of
    /// `modelId` (with none, the server's default) and, for a call, the Live Voice backend.
    static func modelSharingRecipients(
        modelId: String?,
        liveVoice: Bool = false,
        connection: ServerConnection
    ) -> [AISharingConsent.Recipient?] {
        let model = AISharingConsent.Recipient.modelProvider(modelId: modelId, catalog: connection.chatState.cachedModels)
        return liveVoice ? [model, .voice(.liveVoice, backends: connection.voiceBackends)] : [model]
    }

    /// Whether a send may go now, with nothing to ask first. The server checks it again at the
    /// address it uses (`AISharingGate`).
    static func allowsModelSharing(
        modelId: String?,
        liveVoice: Bool = false,
        serverId: String,
        connection: ServerConnection,
        consent: AISharingConsent = .device
    ) -> Bool {
        let recipients = modelSharingRecipients(modelId: modelId, liveVoice: liveVoice, connection: connection)
        return consent.decide(recipients, serverId: serverId, canAsk: true) == .send
            && consent.sideModelToAsk(connection.chatState.sideModels, serverId: serverId) == nil
    }

    /// The one ask before content goes to a session's model provider: every in-app send
    /// (prompts, extension answers, branch summaries, a card's Switch model, a schedule's Run
    /// Now, a call) comes here. A catalog that cannot name the provider yet loads once first.
    /// True once every recipient is allowed; false sends nothing, and the caller keeps what the
    /// person entered. The models for titles and suggestions come after, and never hold a send.
    static func requestModelSharing(
        modelId: String?,
        liveVoice: Bool = false,
        serverId: String?,
        connection: ServerConnection,
        from screen: UIViewController?,
        consent: AISharingConsent = .device
    ) async -> Bool {
        guard let serverId = serverId ?? connection.currentServerId else { return false }
        if modelSharingRecipients(modelId: modelId, liveVoice: liveVoice, connection: connection).contains(nil),
           let api = connection.apiClient {
            await connection.chatState.refreshModelCache(api: api)
        }
        // The server never said which models it has: choosing one could not help.
        if !connection.chatState.modelsCacheReady,
           modelSharingRecipients(modelId: modelId, liveVoice: liveVoice, connection: connection).contains(nil) {
            let name = connection.unpairedServerName
            showRefusal(String(localized: "\(name) isn\u{2019}t answering, so nothing was sent. Try again when it is back."), on: screen)
            return false
        }
        guard await request(
            modelSharingRecipients(modelId: modelId, liveVoice: liveVoice, connection: connection),
            serverId: serverId,
            from: screen,
            consent: consent
        ) else { return false }
        while let sideModel = consent.sideModelToAsk(connection.chatState.sideModels, serverId: serverId) {
            guard let allowed = await answer(about: sideModel, from: screen) else { break }
            if allowed {
                consent.grant(sideModel, serverId: serverId)
            } else {
                consent.declineSideModel(sideModel, serverId: serverId)
            }
        }
        return true
    }
}
