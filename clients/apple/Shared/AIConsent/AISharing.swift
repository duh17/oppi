import Foundation

/// This device's permissions for one server, on every message that carries a person's words or
/// voice (`sharing`). The server checks them against the address it would use now, before it
/// stores anything. An older server and Pi Roam ignore the field.
struct AISharing: Encodable, Equatable, Sendable {
    struct Provider: Encodable, Equatable, Sendable {
        let id: String
        /// The hosts allowed; nil when the provider alone was allowed.
        let hosts: [String]?
    }

    let providers: [Provider]
    /// Allowed voice services by `voiceBackends[].target`.
    let dictation: [String]?
    let liveVoice: [String]?
    /// Read aloud, which gives the service a message's text.
    var speech: [String]?
}

/// Who the server says has to be allowed first: `sharingRequired` beside the code
/// `ai_sharing_required`. Nothing was stored or sent on.
struct AISharingRequired: Codable, Equatable, Sendable {
    static let code = "ai_sharing_required"

    /// A model provider's id, or nil for a voice service.
    let provider: String?
    /// `dictation`, `liveVoice` or `speech`, with its `target`.
    let feature: String?
    let target: String?
    let host: String?
    let destination: AISharingConsent.Destination?
    /// What the server's person calls the provider; nil where the app's own name for it stands.
    var providerName: String?

    /// The one the sheet asks about; nil for a kind this build does not know.
    var recipient: AISharingConsent.Recipient? {
        if let provider {
            return .modelProvider(provider, name: providerName, host: host, destination: destination)
        }
        return feature.flatMap(AISharingConsent.Recipient.Kind.init(rawValue:)).map { .voice($0, target: target) }
    }
}

/// A message that takes this device's permissions had none to carry. The server would read it as
/// an older app's and check nothing, so it does not go.
struct AISharingMissingError: LocalizedError {
    var errorDescription: String? {
        String(localized: "Oppi doesn\u{2019}t know which server would get this. Nothing was sent.")
    }
}

/// A send the server refused because this device has not allowed who would get it.
struct AISharingRequiredError: LocalizedError, Equatable {
    let required: AISharingRequired
    /// The person had just allowed it, so this is a failure and not their Not Now.
    var afterAllow = false

    var errorDescription: String? {
        guard let recipient = required.recipient else { return AISharingConsent.unknownProviderMessage }
        return String(localized: "\(recipient.name) isn\u{2019}t allowed to get your content yet. Nothing was sent.")
    }
}

/// How a send to one server is made: with this device's permissions, and when the server refuses
/// it, with a question and the same send again.
struct AISharingGate: Sendable {
    /// This device's permissions for the server, read at each send.
    let sharing: @Sendable () -> AISharing
    /// Shows the sheet and keeps a yes. Nil where no sheet can show (Siri, Shortcuts, Share).
    var ask: (@MainActor @Sendable (AISharingConsent.Recipient) async -> Bool)?

    init(serverId: String, ask: (@MainActor @Sendable (AISharingConsent.Recipient) async -> Bool)? = nil) {
        sharing = { AISharingConsent.device.sharing(serverId: serverId) }
        self.ask = ask
    }

    /// True once the person allowed who the server named. A server that refuses what they
    /// `allowed` just before is not asked about again.
    @MainActor
    func allows(_ required: AISharingRequired, after allowed: AISharingRequired? = nil) async -> Bool {
        guard required != allowed, let ask, let recipient = required.recipient else { return false }
        return await ask(recipient)
    }

    /// Runs `send`, and again after each yes.
    static func sending<T: Sendable>(
        with gate: Self?,
        isolation: isolated (any Actor)? = #isolation,
        _ send: () async throws -> T
    ) async throws -> T {
        var allowed: AISharingRequired?
        while true {
            do {
                return try await send()
            } catch var refusal as AISharingRequiredError {
                refusal.afterAllow = refusal.required == allowed
                guard let gate, await gate.allows(refusal.required, after: allowed) else { throw refusal }
                allowed = refusal.required
            }
        }
    }
}
