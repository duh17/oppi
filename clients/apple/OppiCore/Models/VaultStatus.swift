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
    case phone
    case unknown(String)

    var rawValue: String {
        switch self {
        case .builtIn: "built-in"
        case .adminCLI: "admin-cli"
        case .copilotToken: "copilot-token"
        case .phone: "phone"
        case .unknown(let raw): raw
        }
    }

    init(rawValue: String) {
        switch rawValue {
        case "built-in": self = .builtIn
        case "admin-cli": self = .adminCLI
        case "copilot-token": self = .copilotToken
        case "phone": self = .phone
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
    var approverId: String?
    let allowPrivate: Bool?

    init(
        providerId: String,
        origin: String,
        pathPrefix: String,
        methods: [String],
        reason: String,
        channel: VaultRouteChannel,
        approvedAt: Double? = nil,
        approverId: String? = nil,
        allowPrivate: Bool? = nil
    ) {
        self.providerId = providerId
        self.origin = origin
        self.pathPrefix = pathPrefix
        self.methods = methods
        self.reason = reason
        self.channel = channel
        self.approvedAt = approvedAt
        self.approverId = approverId
        self.allowPrivate = allowPrivate
    }
}

/// A refused request waiting for owner route approval reported by `GET /vault/status`.
struct VaultWaitingRouteStatus: Codable, Sendable, Equatable, Hashable {
    var waitingKey: String?
    var pendingApprovalId: String?
    let providerId: String?
    let origin: String
    let method: String?
    let path: String?
    let approvalCommand: String

    init(
        waitingKey: String? = nil,
        pendingApprovalId: String? = nil,
        providerId: String? = nil,
        origin: String,
        method: String? = nil,
        path: String? = nil,
        approvalCommand: String
    ) {
        self.waitingKey = waitingKey
        self.pendingApprovalId = pendingApprovalId
        self.providerId = providerId
        self.origin = origin
        self.method = method
        self.path = path
        self.approvalCommand = approvalCommand
    }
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
    /// Number of enrolled phone approvers (0 when approvals are off or untrusted).
    var approverCount: Int?
    /// True while approvers.json exists (active or untrusted fail-closed).
    var approvalsGated: Bool?
    /// Present when approvers.json exists but is untrusted or corrupt (fail closed).
    var approversError: String?
    /// Number of unexpired pending approvals waiting in memory.
    var pendingApprovalCount: Int?
}

/// Broker X-Wing public key response from `GET /vault/broker-key`.
struct VaultBrokerKeyResponse: Codable, Sendable, Equatable, Hashable {
    let brokerKeyId: String
    let publicKeyB64: String
}

/// Candidate enrollment response from `POST /vault/approvers/candidates`.
struct VaultEnrollCandidateResponse: Codable, Sendable, Equatable, Hashable {
    let id: String
    let label: String
    let expiresAt: Double
}

/// Action kind inside a broker approval payload. List views tolerate `.unknown`,
/// while signing strictly refuses `.unknown`.
enum VaultApprovalAction: Codable, Sendable, Equatable, Hashable {
    case put
    case sealedPut
    case migrationPut
    case signIn
    case delete
    case routeAdd
    case unknown(String)

    var rawValue: String {
        switch self {
        case .put: "put"
        case .sealedPut: "sealed_put"
        case .migrationPut: "migration_put"
        case .signIn: "sign_in"
        case .delete: "delete"
        case .routeAdd: "route_add"
        case .unknown(let raw): raw
        }
    }

    var isRenderableForSigning: Bool {
        if case .unknown = self { return false }
        return true
    }

    init(rawValue: String) {
        switch rawValue {
        case "put": self = .put
        case "sealed_put": self = .sealedPut
        case "migration_put": self = .migrationPut
        case "sign_in": self = .signIn
        case "delete": self = .delete
        case "route_add": self = .routeAdd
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

/// One broker-produced display row inside an approval payload.
struct VaultApprovalDisplayRow: Codable, Sendable, Equatable, Hashable {
    let label: String
    let value: String
    var warn: Bool?
}

/// Broker-produced display section inside an approval payload.
struct VaultApprovalDisplay: Codable, Sendable, Equatable, Hashable {
    let title: String
    let rows: [VaultApprovalDisplayRow]
}

/// Exact UTF-8 JSON approval payload generated by the broker and signed by the phone.
struct VaultApprovalPayload: Codable, Sendable, Equatable, Hashable {
    let v: Int
    let type: String
    let broker: String
    let id: String
    let issuedAt: Double
    let expiresAt: Double
    let action: VaultApprovalAction
    let display: VaultApprovalDisplay
    var sealedDigest: String?
}

/// One pending approval item returned by `GET /vault/approvals`.
struct VaultPendingApproval: Codable, Sendable, Equatable, Hashable {
    let id: String
    let payloadB64: String
}

/// Response from `GET /vault/approvals`.
struct VaultApprovalsResponse: Codable, Sendable, Equatable, Hashable {
    let approvals: [VaultPendingApproval]
}

/// Response from `POST /vault/approvals/route` and `POST /vault/sealed-put`.
struct VaultPendingCreationResponse: Codable, Sendable, Equatable, Hashable {
    let pendingApproval: String
    let payloadB64: String
}

/// Response from `POST /vault/approvals/approve`.
struct VaultApproveResponse: Codable, Sendable, Equatable, Hashable {
    let approved: Bool
    let id: String
    let action: String
    let providerId: String
}

/// Response from `POST /vault/routes/remove`.
struct VaultRemoveRouteResponse: Codable, Sendable, Equatable, Hashable {
    let removed: Int
}
