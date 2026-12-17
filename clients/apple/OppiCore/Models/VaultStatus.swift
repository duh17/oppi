import Foundation

/// Credential vault mode reported by `GET /vault/status`.
enum VaultMode: Codable, Sendable, Equatable, Hashable {
    case standard
    case vault
    case unknown(String)

    var rawValue: String {
        switch self {
        case .standard: "standard"
        case .vault: "vault"
        case .unknown(let raw): raw
        }
    }

    init(rawValue: String) {
        switch rawValue {
        case "standard": self = .standard
        case "vault": self = .vault
        default: self = .unknown(rawValue)
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Per-provider credential protection state reported by `GET /vault/status`.
enum VaultProviderCoverage: Codable, Sendable, Equatable, Hashable {
    case protected
    case notProtected
    case managedElsewhere
    case waitingForApproval
    case unknown(String)

    var rawValue: String {
        switch self {
        case .protected: "protected"
        case .notProtected: "not_protected"
        case .managedElsewhere: "managed_elsewhere"
        case .waitingForApproval: "waiting_for_approval"
        case .unknown(let raw): raw
        }
    }

    init(rawValue: String) {
        switch rawValue {
        case "protected": self = .protected
        case "not_protected": self = .notProtected
        case "managed_elsewhere": self = .managedElsewhere
        case "waiting_for_approval": self = .waitingForApproval
        default: self = .unknown(rawValue)
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Approval channel for a vault route reported by `GET /vault/status`.
enum VaultRouteChannel: Codable, Sendable, Equatable, Hashable {
    case builtIn
    case adminCLI
    case copilotToken
    case unknown(String)

    var rawValue: String {
        switch self {
        case .builtIn: "built-in"
        case .adminCLI: "admin-cli"
        case .copilotToken: "copilot-token"
        case .unknown(let raw): raw
        }
    }

    init(rawValue: String) {
        switch rawValue {
        case "built-in": self = .builtIn
        case "admin-cli": self = .adminCLI
        case "copilot-token": self = .copilotToken
        default: self = .unknown(rawValue)
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// An approved provider route reported by `GET /vault/status`.
struct VaultRouteStatus: Codable, Sendable, Equatable, Hashable {
    let providerId: String
    let origin: String
    let pathPrefix: String
    let methods: [String]
    let reason: String
    let channel: VaultRouteChannel
    let approvedAt: Double?
    let allowPrivate: Bool?
}

/// A refused request waiting for owner route approval reported by `GET /vault/status`.
struct VaultWaitingRouteStatus: Codable, Sendable, Equatable, Hashable {
    let providerId: String?
    let origin: String
    let method: String?
    let path: String?
    let approvalCommand: String
}

/// What a vault credential change did: stored or removed a credential.
enum VaultCredentialChangeType: Codable, Sendable, Equatable, Hashable {
    case put
    case delete
    case unknown(String)

    var rawValue: String {
        switch self {
        case .put: "put"
        case .delete: "delete"
        case .unknown(let raw): raw
        }
    }

    init(rawValue: String) {
        switch rawValue {
        case "put": self = .put
        case "delete": self = .delete
        default: self = .unknown(rawValue)
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// A credential stored or removed in the vault broker by any caller (this app, the server,
/// or an agent on the server), reported by `GET /vault/status`.
struct VaultCredentialChange: Codable, Sendable, Equatable, Hashable {
    let type: VaultCredentialChangeType
    let providerId: String
    /// Unix milliseconds.
    let at: Double
}

/// Per-provider vault status entry reported by `GET /vault/status`.
struct VaultProviderStatus: Codable, Sendable, Equatable, Hashable {
    let providerId: String
    let state: VaultProviderCoverage
    let detail: String?
}

/// Mode, per-provider coverage, and approved/waiting routes reported by `GET /vault/status`.
struct VaultStatus: Codable, Sendable, Equatable, Hashable {
    let mode: VaultMode
    let available: Bool
    let error: String?
    /// True after this start moved keys out of auth.json: copies may remain in backups, so the
    /// owner should replace each API key and sign in again to each OAuth provider.
    var rekeyRecommended: Bool?
    /// Providers whose credentials that move covered.
    var migratedProviders: [String]?
    let providers: [VaultProviderStatus]
    let routes: [VaultRouteStatus]
    let waitingRoutes: [VaultWaitingRouteStatus]
    /// The most recent credential changes since the broker started, newest first.
    var recentChanges: [VaultCredentialChange]?
    /// Every credential change since the broker started, including ones no longer listed.
    var changeCount: Int?
}
