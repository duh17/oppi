import CryptoKit
import Foundation

/// Push envelope v1 (protocol/push/spec.md §2): HPKE ciphertext (HKDF-SHA256, with the KEM
/// and AEAD byte 0 names) signed by the paired server's Ed25519 identity key. Opened only on
/// this device, by the Notification Service Extension; the relay and APNs carry it without
/// the key.
enum PushEnvelope {
    /// The key-encapsulation mechanism of a push key. The phone holds a key of each kind per
    /// server (spec §1): CryptoKit does not expose the X25519 half of an X-Wing key, and a
    /// server that cannot seal X-Wing still needs a 32-byte X25519 key.
    enum KEM: CaseIterable, Sendable {
        case x25519
        /// X-Wing: ML-KEM-768 with X25519, the post-quantum hybrid. Its private key is the
        /// 32-byte seed, so it fits the same keychain record and action tag as an X25519 key.
        case xwing

        /// A new 32-byte private key: a raw X25519 key, or an X-Wing seed.
        func newPrivateKey() throws -> Data {
            switch self {
            case .x25519: Curve25519.KeyAgreement.PrivateKey().rawRepresentation
            case .xwing: try XWingMLKEM768X25519.PrivateKey.generate().seedRepresentation
            }
        }

        /// The raw public key a server seals to: 32 bytes, or 1,216 for X-Wing (the ML-KEM-768
        /// encapsulation key, then the X25519 key).
        func publicKey(forPrivateKey privateKey: Data) throws -> Data {
            switch self {
            case .x25519:
                try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey).publicKey.rawRepresentation
            case .xwing:
                try XWingMLKEM768X25519.PrivateKey(seedRepresentation: privateKey, publicKey: nil)
                    .publicKey.rawRepresentation
            }
        }

        fileprivate func recipient(
            privateKey: Data,
            ciphersuite: HPKE.Ciphersuite,
            encapsulatedKey: Data
        ) throws -> HPKE.Recipient {
            switch self {
            case .x25519:
                try HPKE.Recipient(
                    privateKey: Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey),
                    ciphersuite: ciphersuite,
                    info: hpkeInfo,
                    encapsulatedKey: encapsulatedKey
                )
            case .xwing:
                try HPKE.Recipient(
                    privateKey: XWingMLKEM768X25519.PrivateKey(seedRepresentation: privateKey, publicKey: nil),
                    ciphersuite: ciphersuite,
                    info: hpkeInfo,
                    encapsulatedKey: encapsulatedKey
                )
            }
        }
    }

    /// Byte 0: the envelope's version, which names the HPKE suite (spec §2.1) and with it the
    /// envelope's length. The signature covers this byte. A server and an app that drifted
    /// apart still read each other's pushes.
    enum Suite: UInt8, CaseIterable, Sendable {
        /// Every envelope sealed before the server moved to AES-256-GCM.
        case chacha20Poly1305 = 0x01
        case aes256Gcm = 0x02
        /// X-Wing and AES-256-GCM: an envelope recorded today stays closed to a future quantum
        /// computer while either ML-KEM-768 or X25519 holds.
        case xwingAes256Gcm = 0x03

        var ciphersuite: HPKE.Ciphersuite {
            switch self {
            case .chacha20Poly1305:
                return .Curve25519_SHA256_ChachaPoly
            case .aes256Gcm:
                // CryptoKit has no named constant for X25519 with AES-GCM; the initializer
                // builds DHKEM(X25519, HKDF-SHA256) / HKDF-SHA256 / AES-256-GCM.
                return HPKE.Ciphersuite(
                    kem: .Curve25519_HKDF_SHA256,
                    kdf: .HKDF_SHA256,
                    aead: .AES_GCM_256
                )
            case .xwingAes256Gcm:
                return .XWingMLKEM768X25519_SHA256_AES_GCM_256
            }
        }

        /// Its name in `PUT /me/push-registration` `suites`.
        var name: String {
            switch self {
            case .chacha20Poly1305: "chacha20-poly1305"
            case .aes256Gcm: "aes-256-gcm"
            case .xwingAes256Gcm: "xwing-aes-256-gcm"
            }
        }

        /// The kind of push key this suite seals to.
        var kem: KEM {
            self == .xwingAes256Gcm ? .xwing : .x25519
        }

        /// `enc`: an ephemeral X25519 public key, or the X-Wing ciphertext (ML-KEM-768's 1,088
        /// bytes, then the ephemeral X25519 key).
        var encapsulatedKeyLength: Int {
            switch kem {
            case .x25519: 32
            case .xwing: 1120
            }
        }

        var signedLength: Int { headerLength + encapsulatedKeyLength + ciphertextLength }
        /// 641 bytes, or 1,729 for X-Wing. Every envelope of a suite has its suite's length.
        var length: Int { signedLength + signatureLength }
    }

    /// The suites this app opens, as the registration lists them. X-Wing never goes alone: a
    /// server that cannot seal it right now (an older server, a runtime without ML-KEM, a relay
    /// that refuses its size) seals AES-256-GCM instead, but only for a phone that listed it.
    static var suites: [String] { Suite.allCases.map(\.name) }

    static let keyIdLength = 16
    static let paddedPlaintextLength = 512
    static let ciphertextLength = paddedPlaintextLength + 16
    static let signatureLength = 64
    static let headerLength = 1 + keyIdLength

    static let hpkeInfo = Data("oppi-push-envelope-v1".utf8)
    static let signatureLabel = Data("oppi-push-envelope-v1-sig".utf8) + Data([0])

    /// Pushes older than the relay's longest TTL, plus clock skew, are stale.
    static let maxAge: TimeInterval = 3600 + 300
    static let maxClockSkew: TimeInterval = 300

    /// `kid`: the first 16 bytes of SHA-256 of the raw public key, of either kind.
    static func keyId(forPublicKey publicKey: Data) -> Data {
        Data(SHA256.hash(data: publicKey).prefix(keyIdLength))
    }
}

/// Why a push showed the fallback text instead of its content. Names match the
/// `reason` values in protocol/push/vectors/server-envelopes.json.
enum PushEnvelopeRejection: String, Error, Equatable, Sendable {
    case size
    case version
    case unknownKey
    case signature
    case decrypt
    case plaintext
    case stale
    case replay
}

/// Decrypted push content (spec §2.4).
struct PushPlaintext: Decodable, Equatable, Sendable {
    /// Every case is listed when the app registers (`PushRegistrationRequest.events`): the
    /// server sends no other event, so a push this app cannot open never reaches it.
    enum Event: String, CaseIterable, Decodable, Sendable {
        case blocked, error, notify
        /// A session, itself or through a plugin, started publishing to a live stream.
        case liveStreamStarted = "live_stream_started"
        case pairingApproval = "pairing_approval"
        case deviceEnrolled = "device_enrolled"
        case pluginDisabled = "plugin_disabled"
        case vaultChanged = "vault_changed"

        var isSessionEvent: Bool {
            switch self {
            case .blocked, .error, .notify, .liveStreamStarted: true
            case .pairingApproval, .deviceEnrolled, .pluginDisabled, .vaultChanged: false
            }
        }

    }

    /// The events this server should register this phone for: every alert the extension
    /// opens, minus `vault_changed` while the server's `capabilities.credentialVault` is off.
    static func registeredEvents(credentialVaultEnabled: Bool) -> [Event] {
        Event.allCases.filter { credentialVaultEnabled || $0 != .vaultChanged }
    }

    enum Kind: String, Decodable, Sendable {
        case permission, question, auth
    }

    let v: Int
    /// Unix milliseconds when the server sealed it.
    let ts: Int64
    let event: Event
    let kind: Kind?
    /// Required for session events; omitted for pairing and server events.
    let sessionId: String?
    let workspaceId: String?
    let title: String
    let subtitle: String?
    let body: String
    let approvalId: String?
    let deviceId: String?
    let plugin: String?
    let providerId: String?

    init(
        v: Int,
        ts: Int64,
        event: Event,
        kind: Kind? = nil,
        sessionId: String? = nil,
        workspaceId: String? = nil,
        title: String,
        subtitle: String? = nil,
        body: String,
        approvalId: String? = nil,
        deviceId: String? = nil,
        plugin: String? = nil,
        providerId: String? = nil
    ) {
        self.v = v
        self.ts = ts
        self.event = event
        self.kind = kind
        self.sessionId = sessionId
        self.workspaceId = workspaceId
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.approvalId = approvalId
        self.deviceId = deviceId
        self.plugin = plugin
        self.providerId = providerId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        ts = try c.decode(Int64.self, forKey: .ts)
        event = try c.decode(Event.self, forKey: .event)
        kind = try c.decodeIfPresent(Kind.self, forKey: .kind)
        workspaceId = try c.decodeIfPresent(String.self, forKey: .workspaceId)
        title = try c.decode(String.self, forKey: .title)
        subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle)
        body = try c.decode(String.self, forKey: .body)

        if event.isSessionEvent {
            let sessionId = try c.decode(String.self, forKey: .sessionId)
            let trimmed = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .sessionId,
                    in: c,
                    debugDescription: "Session push events require sessionId"
                )
            }
            self.sessionId = trimmed
            approvalId = try c.decodeIfPresent(String.self, forKey: .approvalId)
            deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId)
            plugin = try c.decodeIfPresent(String.self, forKey: .plugin)
            providerId = try c.decodeIfPresent(String.self, forKey: .providerId)
        } else {
            sessionId = try Self.decodeOptionalNonEmpty(c, key: .sessionId)
            switch event {
            case .pairingApproval:
                approvalId = try Self.decodeRequiredNonEmpty(c, key: .approvalId)
                deviceId = try Self.decodeOptionalNonEmpty(c, key: .deviceId)
                plugin = try Self.decodeOptionalNonEmpty(c, key: .plugin)
                providerId = try Self.decodeOptionalNonEmpty(c, key: .providerId)
            case .deviceEnrolled:
                deviceId = try Self.decodeRequiredNonEmpty(c, key: .deviceId)
                approvalId = try Self.decodeOptionalNonEmpty(c, key: .approvalId)
                plugin = try Self.decodeOptionalNonEmpty(c, key: .plugin)
                providerId = try Self.decodeOptionalNonEmpty(c, key: .providerId)
            case .pluginDisabled:
                plugin = try Self.decodeRequiredNonEmpty(c, key: .plugin)
                approvalId = try Self.decodeOptionalNonEmpty(c, key: .approvalId)
                deviceId = try Self.decodeOptionalNonEmpty(c, key: .deviceId)
                providerId = try Self.decodeOptionalNonEmpty(c, key: .providerId)
            case .vaultChanged:
                providerId = try Self.decodeRequiredNonEmpty(c, key: .providerId)
                approvalId = try Self.decodeOptionalNonEmpty(c, key: .approvalId)
                deviceId = try Self.decodeOptionalNonEmpty(c, key: .deviceId)
                plugin = try Self.decodeOptionalNonEmpty(c, key: .plugin)
            case .blocked, .error, .notify, .liveStreamStarted:
                approvalId = nil
                deviceId = nil
                plugin = nil
                providerId = nil
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case v, ts, event, kind, sessionId, workspaceId, title, subtitle, body, approvalId, deviceId, plugin, providerId
    }

    private static func decodeRequiredNonEmpty(
        _ c: KeyedDecodingContainer<CodingKeys>,
        key: CodingKeys
    ) throws -> String {
        let value = try c.decode(String.self, forKey: key)
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: key,
                in: c,
                debugDescription: "\(key.stringValue) is required"
            )
        }
        return trimmed
    }

    private static func decodeOptionalNonEmpty(
        _ c: KeyedDecodingContainer<CodingKeys>,
        key: CodingKeys
    ) throws -> String? {
        guard let value = try c.decodeIfPresent(String.self, forKey: key) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// What the extension needs to open envelopes for one paired server's push key.
struct PushKeyMaterial: Sendable {
    /// 32 bytes: the raw X25519 private key (`Curve25519.KeyAgreement.PrivateKey.rawRepresentation`),
    /// or the X-Wing seed (`XWingMLKEM768X25519.PrivateKey.seedRepresentation`).
    let privateKey: Data
    let kem: PushEnvelope.KEM
    /// Raw Ed25519 identity public key of the server this key belongs to.
    let serverPublicKey: Data
    /// `PairedServer.id` (the server identity fingerprint).
    let serverId: String
}

struct OpenedPushEnvelope: Sendable {
    let keyId: Data
    /// Identifies the push for replay checks (spec §2.5 step 7): the HPKE `enc`, which is fresh
    /// per push and covered by the signature. For X-Wing it is SHA-256 of the 1,120-byte
    /// `enc`, so a replay ledger entry stays small.
    let messageId: Data
    let serverId: String
    let plaintext: PushPlaintext
    /// Tags this push's alert actions with the key that opened it.
    let actionTag: PushActionTag
}

/// Proof, in a delivered alert's `userInfo`, that this device's extension opened the push it
/// shows (spec §6.1). A push sent to APNs without `mutable-content` never reaches the
/// extension, so iOS shows its category and `userInfo` as sent, and its actions with them.
/// Only the extension holds a push key, so only it can tag an alert; an action that acts
/// without opening Oppi (a pairing Deny) checks the tag first.
struct PushActionTag: Sendable {
    static let keyIdField = "actionKeyId"
    static let tagField = "actionTag"

    let keyId: Data
    private let key: SymmetricKey

    /// `privateKey`: the push key `keyId` names, as `PushKeyMaterial.privateKey` holds it.
    init(keyId: Data, privateKey: Data) {
        self.keyId = keyId
        key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: privateKey),
            info: Data("oppi-push-action-v1".utf8),
            outputByteCount: 32
        )
    }

    /// The fields a pairing alert carries for `approvalId` on `serverId`.
    func userInfo(serverId: String, approvalId: String) -> [String: String] {
        let code = HMAC<SHA256>.authenticationCode(for: Self.message(serverId, approvalId), using: key)
        return [
            Self.keyIdField: keyId.base64URLEncodedString,
            Self.tagField: Data(code).base64URLEncodedString,
        ]
    }

    /// True when `userInfo` carries a tag for `approvalId` on `serverId`, made with a push key
    /// of that server that this device still holds.
    static func verifies(
        _ userInfo: [String: String],
        serverId: String,
        approvalId: String,
        key: (Data) -> PushKeyMaterial?
    ) -> Bool {
        guard let keyId = userInfo[keyIdField].flatMap({ Data(base64URLEncoded: $0) }),
              let tag = userInfo[tagField].flatMap({ Data(base64URLEncoded: $0) }),
              let material = key(keyId), material.serverId == serverId else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(
            tag,
            authenticating: message(serverId, approvalId),
            using: Self(keyId: keyId, privateKey: material.privateKey).key
        )
    }

    private static func message(_ serverId: String, _ approvalId: String) -> Data {
        Data("\(serverId)\n\(approvalId)".utf8)
    }
}

enum PushEnvelopeOpener {
    /// Steps 1-6 of spec §2.5. Replay (step 7) is the caller's, against stored state.
    static func open(
        base64url envelope: String,
        now: Date,
        key: (Data) -> PushKeyMaterial?
    ) throws(PushEnvelopeRejection) -> OpenedPushEnvelope {
        let opened = try openSigned(base64url: envelope, key: key)
        let sealedAt = Date(timeIntervalSince1970: TimeInterval(opened.plaintext.ts) / 1000)
        let age = now.timeIntervalSince(sealedAt)
        guard age <= PushEnvelope.maxAge, age >= -PushEnvelope.maxClockSkew else { throw .stale }
        return opened
    }

    /// Steps 1-5 of spec §2.5: a genuine envelope from a paired server, whatever its age. For
    /// the Live Activity's top line, which names what waits on the person for as long as the
    /// card shows it; an alert opens with `open`.
    static func openSigned(
        base64url envelope: String,
        key: (Data) -> PushKeyMaterial?
    ) throws(PushEnvelopeRejection) -> OpenedPushEnvelope {
        guard let bytes = Data(base64URLEncoded: envelope), let version = bytes.first else { throw .size }
        guard let suite = PushEnvelope.Suite(rawValue: version) else { throw .version }
        guard bytes.count == suite.length else { throw .size }

        let base = bytes.startIndex
        let header = bytes[base..<(base + PushEnvelope.headerLength)]
        let keyId = Data(bytes[(base + 1)..<(base + PushEnvelope.headerLength)])
        let encStart = base + PushEnvelope.headerLength
        let ctStart = encStart + suite.encapsulatedKeyLength
        let sigStart = base + suite.signedLength
        let encapsulatedKey = Data(bytes[encStart..<ctStart])
        let ciphertext = Data(bytes[ctStart..<sigStart])
        let signed = Data(bytes[base..<sigStart])
        let signature = Data(bytes[sigStart...])

        // A key of the other kind is no key for this envelope.
        guard let material = key(keyId), material.kem == suite.kem else { throw .unknownKey }
        guard let serverKey = try? Curve25519.Signing.PublicKey(rawRepresentation: material.serverPublicKey),
              serverKey.isValidSignature(signature, for: PushEnvelope.signatureLabel + signed) else {
            throw .signature
        }

        let padded: Data
        do {
            var recipient = try suite.kem.recipient(
                privateKey: material.privateKey,
                ciphersuite: suite.ciphersuite,
                encapsulatedKey: encapsulatedKey
            )
            padded = try recipient.open(ciphertext, authenticating: Data(header))
        } catch {
            throw .decrypt
        }

        let plaintext = try decodePadded(padded)
        let messageId = switch suite.kem {
        case .x25519: encapsulatedKey
        case .xwing: Data(SHA256.hash(data: encapsulatedKey))
        }
        return OpenedPushEnvelope(
            keyId: keyId,
            messageId: messageId,
            serverId: material.serverId,
            plaintext: plaintext,
            actionTag: PushActionTag(keyId: keyId, privateKey: material.privateKey)
        )
    }

    /// `uint16 length || JSON || zero padding` (spec §2.3).
    static func decodePadded(_ padded: Data) throws(PushEnvelopeRejection) -> PushPlaintext {
        guard padded.count == PushEnvelope.paddedPlaintextLength else { throw .plaintext }
        let bytes = [UInt8](padded)
        let length = Int(bytes[0]) << 8 | Int(bytes[1])
        guard length <= PushEnvelope.paddedPlaintextLength - 2,
              bytes[(2 + length)...].allSatisfy({ $0 == 0 }),
              let plaintext = try? JSONDecoder().decode(PushPlaintext.self, from: Data(bytes[2..<(2 + length)])),
              plaintext.v == 1 else {
            throw .plaintext
        }
        return plaintext
    }
}

/// Replay state (spec §2.5 step 7): per push key, the message id (`OpenedPushEnvelope`) of every push
/// accepted within the freshness window, with when it was accepted. The server keeps no
/// replay state, so re-registering the same key, a restored server config, or a server
/// restart cannot collide with ids this phone has already seen, and APNs reordering is
/// harmless.
struct PushReplayLedger: Codable, Equatable, Sendable {
    /// How long an accepted push can still pass the freshness check: its `ts` may be up to
    /// `maxClockSkew` ahead of this phone's clock and stays fresh `maxAge` after `ts`.
    /// Entries older than this are pruned; freshness already rejects their replays.
    static let window: TimeInterval = PushEnvelope.maxAge + PushEnvelope.maxClockSkew

    /// kid (base64url) → message id (base64url) → accepted at (Unix seconds).
    private(set) var accepted: [String: [String: TimeInterval]] = [:]

    /// Records `messageId` for `keyId`; false when it was already accepted within the window.
    mutating func accept(messageId: Data, keyId: Data, now: Date) -> Bool {
        let cutoff = now.timeIntervalSince1970 - Self.window
        accepted = accepted.compactMapValues { ids in
            let kept = ids.filter { $0.value >= cutoff }
            return kept.isEmpty ? nil : kept
        }
        let kid = keyId.base64URLEncodedString
        let id = messageId.base64URLEncodedString
        guard accepted[kid]?[id] == nil else { return false }
        accepted[kid, default: [:]][id] = now.timeIntervalSince1970
        return true
    }

    /// Drops entries for keys no longer on the phone.
    mutating func retainKeys(_ keyIds: Set<String>) {
        accepted = accepted.filter { keyIds.contains($0.key) }
    }
}
