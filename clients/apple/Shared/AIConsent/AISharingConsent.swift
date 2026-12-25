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
/// can point anywhere, so a grant on one server never covers another. A grant also names the
/// hosts the person allowed: the same provider at another host asks again, whoever changed it.
/// A path, port or scheme on the same host does not, since the same party gets the content. A
/// voice backend is a server setting too, and its identity includes where it sends audio, so
/// switching backends asks again. Grants live in the App Group defaults so the Share extension
/// and Siri read the same answer. Each send carries the server's own (`AISharing`), since only
/// the server knows the address it uses now. Removing a server drops its grants.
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
            /// The server's text-to-speech backend for read aloud: a message's text.
            case speech
            /// The transcription server the person set up in the app: microphone audio, sent
            /// straight from this device with no paired server in between.
            case dictationServer
        }

        let kind: Kind
        /// Identity within a server: a Pi provider key, or a voice backend's target
        /// (`xAI`, an endpoint origin, or `server` when the server does not say).
        let id: String
        /// What the sheet and Settings call it: "Anthropic", "xAI", "a speech service on your
        /// server's computer".
        let name: String
        /// A voice backend or model provider on the host's own machine (`CatalogModel.isLocal`, or
        /// the host a refusal names), not a third party. Never derived from `destination.kind`.
        var isOnServerComputer: Bool = false
        /// Host-supplied destination parts from `ModelInfo.destination` or
        /// `ProviderAuthProviderStatus.destination`, when the host provides them.
        var destination: Destination? = nil
        /// The hosts this send can reach (`serverComputer` for the server's own machine). Empty
        /// when the server does not say. The grant keeps the allowed ones, not the recipient.
        var hosts: [String] = []
        /// Every host the server lists for this provider now, for a grant from before grants
        /// named hosts.
        var providerHosts: [String] = []
        /// A model the server uses beside the chat's own, for titles and suggestions.
        var isSideModel = false
        /// The hosts the person allowed for this provider before it moved to `hosts`; the sheet
        /// says so. Empty when it did not move.
        var movedFrom: [String] = []

        static let serverComputer = "localhost"

        private enum CodingKeys: String, CodingKey { case kind, id, name, isOnServerComputer, destination }

        /// The model provider `providerKey` names (`anthropic`, `openrouter`), or nil for none.
        /// `isOnServerComputer` marks one whose models run on the host's own machine. `name` is what
        /// the server's person calls it, display only: a grant is bound to the key and the hosts.
        static func modelProvider(
            _ providerKey: String?,
            name: String? = nil,
            isOnServerComputer: Bool = false,
            destination: Destination? = nil
        ) -> Self? {
            guard let key = normalizedProviderKey(providerKey) else { return nil }
            let given = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return Self(
                kind: .modelProvider,
                id: key,
                name: given.isEmpty ? providerDisplayLabel(key) : given,
                isOnServerComputer: isOnServerComputer,
                destination: destination?.normalized
            )
        }

        /// The model provider the server names at one host, as it refuses a send or lists a side
        /// model.
        static func modelProvider(
            _ providerKey: String, name: String? = nil, host: String?, destination: Destination?
        ) -> Self? {
            var recipient = modelProvider(
                providerKey, name: name, isOnServerComputer: host == serverComputer, destination: destination
            )
            recipient?.hosts = host.map { [$0] } ?? []
            return recipient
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
                return servingProvider(defaults.isEmpty ? catalog : defaults, catalog: catalog).flatMap { $0 }
            }
            // A full id names its provider. Only when none matches is it read as a short id,
            // which is how the server resolves it too.
            for matches in [catalog.filter { $0.fullId == requested }, catalog.filter { $0.shortId == requested }] {
                if let recipient = servingProvider(matches, catalog: catalog) { return recipient }
            }
            guard let slash = requested.firstIndex(of: "/"), slash != requested.startIndex else { return nil }
            let key = String(requested[..<slash])
            // A model the server does not list (`enabledModels`): its provider's other models say
            // where it goes when they share one host. That is a guess, so the sheet does not
            // promise the server's own computer.
            if var listed = servingProvider(catalog.filter { $0.provider == key }, catalog: catalog).flatMap({ $0 }),
               listed.hosts.count == 1 {
                listed.isOnServerComputer = false
                return listed
            }
            return modelProvider(key)
        }

        /// The provider every model in `matches` belongs to: nil for no match (try another
        /// way), `.some(nil)` when they belong to more than one (ambiguous, so unknown).
        private static func servingProvider(_ matches: [CatalogModel], catalog: [CatalogModel]) -> Self?? {
            guard let first = matches.first else { return nil }
            guard matches.allSatisfy({ $0.provider == first.provider }) else { return .some(nil) }
            let uniformDestination: Destination? = if let firstDest = first.destination?.normalized,
                                                      matches.allSatisfy({ $0.destination?.normalized == firstDest }) {
                firstDest
            } else {
                nil
            }
            var recipient = modelProvider(
                first.provider,
                name: first.providerName,
                isOnServerComputer: matches.allSatisfy(\.isLocal),
                destination: uniformDestination
            )
            recipient?.hosts = Set(matches.compactMap(\.host)).sorted()
            recipient?.providerHosts = Set(catalog.filter { $0.provider == first.provider }.compactMap(\.host)).sorted()
            return .some(recipient)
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
        /// The hosts the person allowed. Nil for a voice service, and for a model provider whose
        /// host the server had not said, as in every grant from before grants named hosts.
        var hosts: [String]? = nil

        /// `hosts`, or what an older grant still says: its sheet promised the server's own computer.
        var allowedHosts: [String] {
            hosts ?? (recipient.kind == .modelProvider && recipient.isOnServerComputer ? [Recipient.serverComputer] : [])
        }

        /// Whether the person allowed this very send. With no host known on one side the provider
        /// id decides, unless the server's word on its own computer or a third party changed.
        func covers(_ other: Recipient) -> Bool {
            guard recipient.matches(other) else { return false }
            guard !allowedHosts.isEmpty, !other.hosts.isEmpty else {
                guard let allowed = recipient.destination, let now = other.destination else { return true }
                return (allowed.kind == "host") == (now.kind == "host")
            }
            return Set(allowedHosts).isSuperset(of: other.hosts)
        }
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
        /// What the server's person calls the provider, when the server says.
        var providerName: String? = nil
        var isDefault: Bool = false
        /// The model runs on the server's own machine, not at a third party: `endpointHost` says
        /// so, or `authKind: "local"` from a server that sends no host. Never inferred from
        /// `destination.kind`.
        var isLocal: Bool = false
        /// Host-supplied destination metadata from `GET /models`, when present.
        var destination: Destination? = nil
        /// The host its requests go to, nil when the server does not say. An older server
        /// still says when that is its own computer.
        var host: String? = nil

        init(
            id: String,
            provider: String,
            providerName: String? = nil,
            isDefault: Bool = false,
            isLocal: Bool = false,
            destination: Destination? = nil,
            endpointHost: String? = nil
        ) {
            self.id = id
            self.provider = provider
            self.providerName = providerName
            self.isDefault = isDefault
            self.isLocal = endpointHost.map { $0 == Recipient.serverComputer } ?? isLocal
            self.destination = destination
            host = endpointHost
                ?? (isLocal || destination?.kind == "host" ? Recipient.serverComputer : nil)
        }

        private enum CodingKeys: String, CodingKey { case id, provider, providerName, isDefault, authKind, destination, endpointHost }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                id: try c.decode(String.self, forKey: .id),
                provider: try c.decode(String.self, forKey: .provider),
                providerName: try c.decodeIfPresent(String.self, forKey: .providerName),
                isDefault: try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false,
                isLocal: try c.decodeIfPresent(String.self, forKey: .authKind) == "local",
                destination: try c.decodeIfPresent(Destination.self, forKey: .destination),
                endpointHost: try c.decodeIfPresent(String.self, forKey: .endpointHost)
            )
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
    static let declinedKey = "aiSharingConsent.declinedSideModels"

    let defaults: UserDefaults

    /// This device's grants, shared with the app's extensions.
    static var device: Self { Self(defaults: SharedConstants.sharedDefaults) }

    // MARK: - Grants

    /// One stored grant, or nil for a recipient kind this build does not know:
    /// decoding drops that entry alone, so the owner's other grants survive.
    private struct StoredGrant: Decodable {
        let grant: Grant?

        init(from decoder: Decoder) throws {
            grant = try? Grant(from: decoder)
        }
    }

    var grants: [Grant] { stored(Self.storageKey) }

    /// Side models answered Not Now, each at the hosts it had then. A send never waits for one,
    /// so the answer is kept instead of asked at every send.
    var declinedSideModels: [Grant] { stored(Self.declinedKey) }

    private func stored(_ key: String) -> [Grant] {
        guard let data = defaults.data(forKey: key),
              let stored = try? JSONDecoder().decode([StoredGrant].self, from: data) else { return [] }
        return stored.compactMap(\.grant)
    }

    /// What a send to `serverId` carries.
    func sharing(serverId: String) -> AISharing {
        let grants = grants.filter { $0.serverId == serverId }
        func targets(_ kind: Recipient.Kind) -> [String]? {
            let ids = grants.filter { $0.recipient.kind == kind }.map(\.recipient.id)
            return ids.isEmpty ? nil : ids
        }
        return AISharing(
            providers: grants.filter { $0.recipient.kind == .modelProvider }.map {
                AISharing.Provider(id: $0.recipient.id, hosts: $0.allowedHosts.isEmpty ? nil : $0.allowedHosts)
            },
            dictation: targets(.dictation),
            liveVoice: targets(.liveVoice),
            speech: targets(.speech)
        )
    }

    func isGranted(_ recipient: Recipient, serverId: String) -> Bool {
        grants.contains { $0.serverId == serverId && $0.covers(recipient) }
    }

    /// The first side model with neither a yes nor a Not Now at its host.
    func sideModelToAsk(_ sideModels: [Recipient], serverId: String) -> Recipient? {
        let declined = declinedSideModels.filter { $0.serverId == serverId }
        return sideModels.first { model in
            !isGranted(model, serverId: serverId) && !declined.contains { $0.covers(model) }
        }
    }

    /// Not Now for a side model: kept until its provider or host changes, or it is allowed.
    /// Another host joins the ones declined before, so two models of one provider are each
    /// asked about once.
    func declineSideModel(_ recipient: Recipient, serverId: String, at date: Date = Date()) {
        save(joining(recipient, to: declinedSideModels, serverId: serverId, at: date), key: Self.declinedKey)
    }

    /// `stored` with `recipient` on `serverId` at its hosts and those it had there.
    private func joining(_ recipient: Recipient, to stored: [Grant], serverId: String, at date: Date) -> [Grant] {
        var next = stored
        var hosts = Set(recipient.hosts)
        next.removeAll {
            guard $0.serverId == serverId, $0.recipient.matches(recipient) else { return false }
            hosts.formUnion($0.allowedHosts)
            return true
        }
        next.append(Grant(
            serverId: serverId, recipient: recipient, grantedAt: date,
            hosts: hosts.isEmpty ? nil : hosts.sorted()
        ))
        return next
    }

    /// `recipient` as the sheet asks about it: with the hosts allowed before, when the person
    /// allowed this provider and none of the hosts it uses now.
    func asked(_ recipient: Recipient, serverId: String) -> Recipient {
        let allowed = Set(grants.filter { $0.serverId == serverId && $0.recipient.matches(recipient) }.flatMap(\.allowedHosts))
        guard !recipient.hosts.isEmpty, allowed.isDisjoint(with: recipient.hosts) else { return recipient }
        var asked = recipient
        asked.movedFrom = allowed.sorted()
        return asked
    }

    /// Allow: kept until withdrawn or the server is removed. Another host of an allowed provider
    /// joins the hosts allowed before, and a host the server does not say takes none away.
    func grant(_ recipient: Recipient, serverId: String, at date: Date = Date()) {
        save(joining(recipient, to: grants, serverId: serverId, at: date))
        // Its hosts are declined no more; any other host of the provider still is.
        let declined = declinedSideModels
        let left = declined.compactMap { answer -> Grant? in
            guard answer.serverId == serverId, answer.recipient.matches(recipient) else { return answer }
            let hosts = Set(answer.allowedHosts).subtracting(recipient.hosts)
            guard !recipient.hosts.isEmpty, !hosts.isEmpty else { return nil }
            var answer = answer
            answer.hosts = hosts.sorted()
            return answer
        }
        if left != declined { save(left, key: Self.declinedKey) }
    }

    /// A grant with no hosts, once a send learns them: it takes up every host the server lists
    /// for the provider now, so a person who changed nothing is not asked again. A change from
    /// before that moment cannot be seen. The server's own computer joins only when this send
    /// goes there, since the sheet named a third party.
    private func takeUpHosts(_ recipient: Recipient, serverId: String) {
        guard !recipient.hosts.isEmpty else { return }
        var next = grants
        guard let index = next.firstIndex(where: {
            $0.serverId == serverId && $0.recipient.matches(recipient) && $0.allowedHosts.isEmpty
        }) else { return }
        next[index].hosts = Set(recipient.providerHosts)
            .subtracting([Recipient.serverComputer])
            .union(recipient.hosts)
            .sorted()
        save(next)
    }

    /// Withdraw: the next send to this recipient asks again.
    func withdraw(_ recipient: Recipient, serverId: String) {
        save(grants.filter { !($0.serverId == serverId && $0.recipient.matches(recipient)) })
    }

    /// The server was removed from this device.
    func withdrawAll(serverId: String) {
        save(grants.filter { $0.serverId != serverId })
        save(declinedSideModels.filter { $0.serverId != serverId }, key: Self.declinedKey)
    }

    private func save(_ grants: [Grant], key: String = Self.storageKey) {
        if grants.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(grants) {
            defaults.set(data, forKey: key)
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
            guard !isGranted(recipient, serverId: serverId) else {
                takeUpHosts(recipient, serverId: serverId)
                continue
            }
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
