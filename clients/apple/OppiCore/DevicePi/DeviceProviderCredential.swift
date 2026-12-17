import Foundation
import PiDeviceKit
import Security

/// Credential kind stored for an on-device model provider.
enum DeviceProviderCredentialKind: String, Codable, Sendable, Equatable {
    case apiKey = "api_key"
    case oauth
    /// Placeholder for stored metadata whose kind could not be decoded; never saved.
    case unknown

    /// Wire `credentialType` for `/provider-auth/status`.
    var providerAuthType: ProviderAuthProviderStatus.CredentialType? {
        switch self {
        case .apiKey:
            .apiKey
        case .oauth:
            .oauth
        case .unknown:
            nil
        }
    }

    /// Wire `authKind` for `GET /models`, matching `server/src/types/protocol.ts`.
    var modelAuthKind: String? {
        switch self {
        case .apiKey:
            "apiKey"
        case .oauth:
            "subscription"
        case .unknown:
            nil
        }
    }
}

/// Model-provider credential stored in the device Keychain for on-device Pi.
///
/// Encodes directly in pi-ai's `Credential` JSON shape (`{"type":"api_key","key":...}`
/// and `{"type":"oauth","access":...,"refresh":...,"expires":...}`). An OAuth credential keeps
/// every other field its sign-in stored (an issued client id, scopes, an account id) as given,
/// because pi-ai's refresh needs them back.
///
/// String descriptions always redact secrets so accidental logging, printing, or
/// assertion messages can never expose credential material.
enum DeviceProviderCredential: Sendable, Equatable {
    struct OAuth: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        let access: String
        let refresh: String
        /// Expiry timestamp in epoch milliseconds, matching pi-ai's `Credential.expires`.
        let expires: Int64
        /// The sign-in's other fields, opaque here and written back unchanged.
        let extra: [String: JSONValue]

        init(access: String, refresh: String, expires: Int64, extra: [String: JSONValue] = [:]) {
            self.access = access
            self.refresh = refresh
            self.expires = expires
            self.extra = extra
        }

        var description: String {
            "OAuth(access: <redacted>, refresh: <redacted>, expires: \(expires))"
        }

        var debugDescription: String {
            description
        }

        var customMirror: Mirror {
            Mirror(
                self,
                children: [
                    "kind": DeviceProviderCredentialKind.oauth.rawValue,
                    "expires": expires,
                ],
                displayStyle: .struct
            )
        }
    }

    case apiKey(String)
    case oauth(OAuth)

    var kind: DeviceProviderCredentialKind {
        switch self {
        case .apiKey:
            .apiKey
        case .oauth:
            .oauth
        }
    }

    /// Non-secret metadata safe to persist in `kSecAttrGeneric` and return from `list()`.
    func metadata(providerId: String) -> DeviceProviderCredentialMetadata {
        switch self {
        case .apiKey:
            DeviceProviderCredentialMetadata(providerId: providerId, kind: .apiKey, expiresAt: nil)
        case .oauth(let oauth):
            DeviceProviderCredentialMetadata(providerId: providerId, kind: .oauth, expiresAt: oauth.expires)
        }
    }

    var isEmpty: Bool {
        switch self {
        case .apiKey(let key):
            key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .oauth(let oauth):
            oauth.access.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || oauth.refresh.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

extension DeviceProviderCredential: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String {
        switch self {
        case .apiKey:
            "DeviceProviderCredential(apiKey: <redacted>)"
        case .oauth(let oauth):
            "DeviceProviderCredential(oauth: \(oauth.description))"
        }
    }

    var debugDescription: String {
        description
    }

    var customMirror: Mirror {
        let expires: Int64?
        switch self {
        case .apiKey:
            expires = nil
        case .oauth(let oauth):
            expires = oauth.expires
        }
        return Mirror(
            self,
            children: [
                "kind": kind.rawValue,
                "expires": expires as Any,
            ],
            displayStyle: .enum
        )
    }
}

extension DeviceProviderCredential: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case key
        case access
        case refresh
        case expires
    }

    /// Any JSON object key, for the OAuth fields this type does not name.
    private struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private static let namedKeys: Set<String> = ["type", "key", "access", "refresh", "expires"]

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(DeviceProviderCredentialKind.self, forKey: .type)
        switch type {
        case .apiKey:
            let key = try container.decode(String.self, forKey: .key)
            self = .apiKey(key)
        case .oauth:
            let access = try container.decode(String.self, forKey: .access)
            let refresh = try container.decode(String.self, forKey: .refresh)
            // Milliseconds; a token endpoint's fractional `expires_in` can leave a fraction, which must not fail the
            // save of a token OpenAI has already rotated.
            let expires = Int64(try container.decode(Double.self, forKey: .expires).rounded())
            let all = try decoder.container(keyedBy: AnyKey.self)
            var extra: [String: JSONValue] = [:]
            for key in all.allKeys where !Self.namedKeys.contains(key.stringValue) {
                extra[key.stringValue] = try all.decode(JSONValue.self, forKey: key)
            }
            self = .oauth(OAuth(access: access, refresh: refresh, expires: expires, extra: extra))
        case .unknown:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown credential kind"
            )
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .apiKey(let key):
            try container.encode(DeviceProviderCredentialKind.apiKey, forKey: .type)
            try container.encode(key, forKey: .key)
        case .oauth(let oauth):
            try container.encode(DeviceProviderCredentialKind.oauth, forKey: .type)
            try container.encode(oauth.access, forKey: .access)
            try container.encode(oauth.refresh, forKey: .refresh)
            try container.encode(oauth.expires, forKey: .expires)
            var all = encoder.container(keyedBy: AnyKey.self)
            for (key, value) in oauth.extra where !Self.namedKeys.contains(key) {
                try all.encode(value, forKey: AnyKey(stringValue: key))
            }
        }
    }
}

/// Non-secret summary returned by `list()`. Never carries keys or tokens.
struct DeviceProviderCredentialMetadata: Sendable, Equatable {
    let providerId: String
    let kind: DeviceProviderCredentialKind
    /// Epoch milliseconds for OAuth credentials; nil for API keys.
    let expiresAt: Int64?
}

/// Management surface for on-device provider credentials. Every store is also the backing of the
/// runtimes' `PiCredentialStore`, which hands pi-ai each credential as its JSON.
protocol DeviceProviderCredentialStoring: PiCredentialBacking {
    func save(_ credential: DeviceProviderCredential, for providerId: String) throws
    func read(for providerId: String) throws -> DeviceProviderCredential?
    func delete(for providerId: String) throws
    func list() throws -> [DeviceProviderCredentialMetadata]
}

extension DeviceProviderCredentialStoring {
    func readCredential(providerId: String) throws -> Data? {
        try read(for: providerId).map { try JSONEncoder().encode($0) }
    }

    func writeCredential(_ json: Data, providerId: String) throws {
        guard let credential = try? JSONDecoder().decode(DeviceProviderCredential.self, from: json) else {
            throw DeviceCredentialStoreError.corruptCredential(providerId: providerId)
        }
        try save(credential, for: providerId)
    }

    func deleteCredential(providerId: String) throws {
        try delete(for: providerId)
    }

    func listCredentials() throws -> [PiCredentialInfo] {
        try list().compactMap { metadata in
            metadata.kind.providerAuthType.map { PiCredentialInfo(providerId: metadata.providerId, type: $0.rawValue) }
        }
    }
}

extension PiCredentialStore {
    /// The app's credentials: the Keychain, behind one lock per provider for every runtime.
    static let app = PiCredentialStore(backing: KeychainDeviceProviderCredentialStore.app)
}

/// Keychain and validation errors for on-device provider credentials.
///
/// Messages name only the provider id and `OSStatus` — never credential secrets.
enum DeviceCredentialStoreError: LocalizedError, Equatable, Sendable {
    case invalidProviderId
    case emptyCredential(providerId: String)
    case saveFailed(providerId: String, status: OSStatus)
    case readFailed(providerId: String, status: OSStatus)
    case deleteFailed(providerId: String, status: OSStatus)
    case listFailed(status: OSStatus)
    case corruptCredential(providerId: String)

    var errorDescription: String? {
        switch self {
        case .invalidProviderId:
            "Provider id is required"
        case .emptyCredential(let providerId):
            "Credential for \(providerId) cannot be empty"
        case .saveFailed(let providerId, let status):
            "Keychain save failed for \(providerId) (\(status))"
        case .readFailed(let providerId, let status):
            "Keychain read failed for \(providerId) (\(status))"
        case .deleteFailed(let providerId, let status):
            "Keychain delete failed for \(providerId) (\(status))"
        case .listFailed(let status):
            "Keychain list failed (\(status))"
        case .corruptCredential(let providerId):
            "Stored credential for \(providerId) could not be decoded"
        }
    }
}
