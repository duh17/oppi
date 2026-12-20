import Foundation

/// This device's explicit permission for Oppi to send a person's content through a paired
/// server to an AI service: the model provider that answers prompts, or the speech or voice
/// backend that hears dictation and Live Voice (App Review guideline 5.1.2(i)).
///
/// One owner for the grants and the one gating decision every send path asks before user
/// content leaves the device: the composer, Quick Session, server dictation, and
/// Live Voice ask in-app and may show the consent sheet; Siri, Shortcuts, and the Share
/// extension cannot, so they refuse and say to open Oppi.
///
/// **Scope: per device, per paired server, per recipient.** A model provider is a key in that
/// server's Pi configuration, sent with that server's credentials, and a custom provider name
/// can point anywhere, so a grant on one server never covers another. A voice backend is a
/// server setting too, and its identity includes where it sends audio, so switching backends
/// asks again. Grants live in the App Group defaults so the Share extension and Siri read the
/// same answer; they are never sent anywhere. Removing a server drops its grants.
struct AISharingConsent {
    /// Structured destination metadata carried from `GET /models` or `/provider-auth/status`
    /// (`destination { kind, name, forwardsTo? }`). Display-only: the consent gate never skips
    /// consent based on `kind`.
    struct Destination: Hashable, Codable, Sendable {
        let kind: String
        let name: String
        let forwardsTo: String?

        init(kind: String, name: String, forwardsTo: String? = nil) {
            self.kind = kind
            self.name = name
            self.forwardsTo = forwardsTo
        }

        /// Trimmed copy, or `nil` when `kind` or `name` is blank.
        var normalized: Self? {
            let cleanKind = kind.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanKind.isEmpty, !cleanName.isEmpty else { return nil }
            let trimmedForwards = forwardsTo?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanForwards = (trimmedForwards?.isEmpty == false) ? trimmedForwards : nil
            return Self(kind: cleanKind, name: cleanName, forwardsTo: cleanForwards)
        }

        var forwardsToModelHost: Bool {
            forwardsTo == "modelHost"
        }
    }

    /// Who receives the content, as the person is told.
    struct Recipient: Hashable, Codable, Sendable {
        enum Kind: String, Codable, Sendable, CaseIterable {
            /// The model provider of the session's model: prompts, conversation context,
            /// attachments, and tool results.
            case modelProvider
            /// The server's speech-to-text backend for server dictation: microphone audio.
            case dictation
            /// The server's Live Voice backend: microphone audio during a call.
            case liveVoice
            /// A network MCP server This iPhone's sessions call: tool arguments, which can hold workspace
            /// content and the conversation. Kept under This iPhone's id (`DeviceHostIdentity.serverId`).
            case mcpServer
        }

        let kind: Kind
        /// Identity within a server: a Pi provider key, or a voice backend's target
        /// (`xAI`, an endpoint origin, or `server` when the server does not say).
        let id: String
        /// What the sheet and Settings call it: "Anthropic", "xAI", "a speech service on your
        /// server's computer".
        let name: String
        /// A voice backend or model provider on the host's own machine (`authKind == "local"`),
        /// not a third party. Never derived from `destination.kind`.
        var isOnServerComputer: Bool = false
        /// Whether the host reports a stored credential (`authKind != nil`) for this provider.
        /// `false` for keyless custom endpoints; `nil` when not known (legacy grants / direct id).
        var hasCredential: Bool? = nil
        /// Host-supplied destination parts from `ModelInfo.destination` or
        /// `ProviderAuthProviderStatus.destination`, when the host provides them.
        var destination: Destination? = nil

        /// The model provider `providerKey` names (`anthropic`, `openrouter`), or nil for none.
        /// `isOnServerComputer` marks one whose models run on the host's own machine
        /// (`authKind == "local"`).
        static func modelProvider(
            _ providerKey: String?,
            isOnServerComputer: Bool = false,
            hasCredential: Bool? = nil,
            destination: Destination? = nil
        ) -> Self? {
            guard let key = normalizedProviderKey(providerKey) else { return nil }
            return Self(
                kind: .modelProvider,
                id: key,
                name: providerDisplayLabel(key),
                isOnServerComputer: isOnServerComputer,
                hasCredential: hasCredential,
                destination: destination?.normalized
            )
        }

        /// The model provider a send reaches: `modelId`'s (a `provider/id` string or a catalog
        /// id), or with no model the server's catalog.
        ///
        /// With no model chosen, a listed default (`isDefault`) names the answer. A server that
        /// lists no default is still unambiguous when every model it offers is one company's:
        /// whichever model answers, that company receives the content.
        ///
        /// Nil when that names no single provider. A short id that several providers serve
        /// (`claude-sonnet-5` from Anthropic and GitHub Copilot) could go to either, so it is
        /// unknown rather than the first match: the sheet must name who really gets the content.
        static func modelProvider(modelId: String?, catalog: [CatalogModel]) -> Self? {
            let requested = modelId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !requested.isEmpty else {
                let defaults = catalog.filter(\.isDefault)
                return servingProvider(defaults.isEmpty ? catalog : defaults).flatMap { $0 }
            }
            // A full id names its provider. Only when none matches is it read as a short id,
            // which is how the server resolves it too.
            for matches in [catalog.filter { $0.fullId == requested }, catalog.filter { $0.shortId == requested }] {
                if let recipient = servingProvider(matches) { return recipient }
            }
            guard let slash = requested.firstIndex(of: "/"), slash != requested.startIndex else { return nil }
            return modelProvider(String(requested[..<slash]))
        }

        /// The provider every model in `matches` belongs to: nil for no match (try another
        /// way), `.some(nil)` when they belong to more than one (ambiguous, so unknown).
        private static func servingProvider(_ matches: [CatalogModel]) -> Self?? {
            guard let first = matches.first else { return nil }
            guard matches.allSatisfy({ $0.provider == first.provider }) else { return .some(nil) }
            let uniformDestination: Destination? = if let firstDest = first.destination?.normalized,
                                                      matches.allSatisfy({ $0.destination?.normalized == firstDest }) {
                firstDest
            } else {
                nil
            }
            let hasCredential: Bool? = if matches.allSatisfy({ $0.hasCredential == true }) {
                true
            } else if matches.allSatisfy({ $0.hasCredential == false }) {
                false
            } else {
                nil
            }
            return .some(modelProvider(
                first.provider,
                isOnServerComputer: matches.allSatisfy(\.isLocal),
                hasCredential: hasCredential,
                destination: uniformDestination
            ))
        }

        /// A voice feature's backend from `/server/info` `voiceBackends[].target`: a provider
        /// name such as `xAI`, the origin of an HTTP endpoint or model provider, nil when the
        /// server does not report it.
        static func voice(_ kind: Kind, target: String?) -> Self {
            let trimmed = target?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else {
                return Self(kind: kind, id: "server", name: String(localized: "your server's voice service"))
            }
            guard let host = URL(string: trimmed)?.host(percentEncoded: false)?.lowercased() else {
                // A provider name, such as `xAI`.
                return Self(kind: kind, id: trimmed, name: trimmed)
            }
            if ["localhost", "::1"].contains(host) || Self.isIPv4Loopback(host) {
                return Self(
                    kind: kind,
                    id: trimmed,
                    name: String(localized: "a speech service on your server's computer"),
                    isOnServerComputer: true
                )
            }
            return Self(kind: kind, id: trimmed, name: host)
        }

        /// The MCP server at `url`, identified by its origin (scheme, host and port): a grant covers every server
        /// the owner adds on that origin, and is named by its host.
        static func mcpServer(_ url: URL) -> Self? {
            guard let scheme = url.scheme?.lowercased(), let host = url.host(percentEncoded: false)?.lowercased(),
                  !host.isEmpty else { return nil }
            let origin = url.port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)"
            return Self(kind: .mcpServer, id: origin, name: host)
        }

        /// An IPv4 literal in 127.0.0.0/8; a DNS name such as `127.example.com` is not one.
        private static func isIPv4Loopback(_ host: String) -> Bool {
            let octets = host.split(separator: ".", omittingEmptySubsequences: false)
            return octets.count == 4
                && octets.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isASCII) && UInt8($0) != nil }
                && octets[0] == "127"
        }

        /// The same recipient, whatever it is called now: a name is display only.
        func matches(_ other: Self) -> Bool {
            kind == other.kind && id == other.id
        }
    }

    struct Grant: Codable, Equatable, Sendable {
        let serverId: String
        let recipient: Recipient
        let grantedAt: Date
    }

    /// What a send path does now.
    enum Decision: Equatable, Sendable {
        /// Every recipient is allowed: send.
        case send
        /// Show the consent sheet for this recipient, then decide again.
        case ask(Recipient)
        /// Send nothing and show this message.
        case refuse(String)
    }

    /// A model in `GET /models`, as the decision needs it. The Share extension decodes it
    /// straight from the server's list; the app maps `ModelInfo`.
    struct CatalogModel: Decodable, Equatable, Sendable {
        let id: String
        let provider: String
        var isDefault: Bool = false
        /// The host reports the model runs on its own machine (`authKind: "local"`), not at a
        /// third party. Never inferred from `destination.kind`.
        var isLocal: Bool = false
        /// Whether the host reports a stored credential (`authKind != nil`).
        var hasCredential: Bool? = nil
        /// Host-supplied destination metadata from `GET /models`, when present.
        var destination: Destination? = nil

        init(
            id: String,
            provider: String,
            isDefault: Bool = false,
            isLocal: Bool = false,
            hasCredential: Bool? = nil,
            destination: Destination? = nil
        ) {
            self.id = id
            self.provider = provider
            self.isDefault = isDefault
            self.isLocal = isLocal
            self.hasCredential = hasCredential
            self.destination = destination
        }

        private enum CodingKeys: String, CodingKey { case id, provider, isDefault, authKind, destination }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            provider = try c.decode(String.self, forKey: .provider)
            isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
            destination = try c.decodeIfPresent(Destination.self, forKey: .destination)
            let authKind = try c.decodeIfPresent(String.self, forKey: .authKind)
            isLocal = authKind == "local"
            hasCredential = authKind != nil
        }

        /// `provider/id`. Current servers list ids that way already; older ones list the short id.
        var fullId: String {
            id.hasPrefix("\(provider)/") ? id : "\(provider)/\(id)"
        }

        /// The id within its provider, which another provider can share.
        var shortId: String {
            String(fullId.dropFirst(provider.count + 1))
        }
    }

    static let storageKey = "aiSharingConsent.grants"

    let defaults: UserDefaults

    /// This device's grants, shared with the app's extensions.
    static var device: Self { Self(defaults: SharedConstants.sharedDefaults) }

    // MARK: - Grants

    var grants: [Grant] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let grants = try? JSONDecoder().decode([Grant].self, from: data) else { return [] }
        return grants
    }

    func isGranted(_ recipient: Recipient, serverId: String) -> Bool {
        grants.contains { $0.serverId == serverId && $0.recipient.matches(recipient) }
    }

    /// Allow: kept until withdrawn or the server is removed.
    func grant(_ recipient: Recipient, serverId: String, at date: Date = Date()) {
        var next = grants.filter { !($0.serverId == serverId && $0.recipient.matches(recipient)) }
        next.append(Grant(serverId: serverId, recipient: recipient, grantedAt: date))
        save(next)
    }

    /// Withdraw: the next send to this recipient asks again.
    func withdraw(_ recipient: Recipient, serverId: String) {
        save(grants.filter { !($0.serverId == serverId && $0.recipient.matches(recipient)) })
    }

    /// Withdraws consent for a model provider id on `serverId` (for example, when a custom
    /// endpoint's host changes or the endpoint is deleted).
    func withdrawModelProvider(_ providerKey: String, serverId: String) {
        guard let recipient = Recipient.modelProvider(providerKey) else { return }
        withdraw(recipient, serverId: serverId)
    }

    /// The server was removed from this device.
    func withdrawAll(serverId: String) {
        save(grants.filter { $0.serverId != serverId })
    }

    private func save(_ grants: [Grant]) {
        if grants.isEmpty {
            defaults.removeObject(forKey: Self.storageKey)
        } else if let data = try? JSONEncoder().encode(grants) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    // MARK: - The decision

    /// Whether content may go to every recipient now. A nil recipient is a model provider Oppi
    /// could not name (no model chosen and a catalog that lists several companies' models, or an
    /// id several providers serve), which is refused: the person must know who gets it. `canAsk`
    /// is false where no sheet can show (Siri, Shortcuts, the Share extension), which refuses
    /// instead of asking.
    func decide(_ recipients: [Recipient?], serverId: String, canAsk: Bool) -> Decision {
        for recipient in recipients {
            guard let recipient else { return .refuse(Self.unknownProviderMessage) }
            guard !isGranted(recipient, serverId: serverId) else { continue }
            return canAsk ? .ask(recipient) : .refuse(Self.openAppMessage(for: recipient))
        }
        return .send
    }

    static let unknownProviderMessage = String(
        localized: "Oppi can't tell which model provider would get this. Choose a model, then send again. Nothing was sent."
    )

    static func openAppMessage(for recipient: Recipient) -> String {
        String(
            localized: "Oppi hasn't been allowed to send your content to \(recipient.name) on this server. Open Oppi and send a message there to allow it. Nothing was sent."
        )
    }
}
