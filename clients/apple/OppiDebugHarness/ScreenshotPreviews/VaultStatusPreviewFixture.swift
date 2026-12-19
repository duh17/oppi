#if DEBUG
import CryptoKit
import Foundation
import Synchronization
import UIKit

/// Synthetic `GET /vault/status`, `GET /vault/approvals`, and in-memory approver key-store
/// fixtures for the settings-sweep Model Providers & Login Vault slice-3 design-review pages.
/// Holds no real keys or host credentials; every key is derived from fixed synthetic preview bytes.
@MainActor
enum VaultStatusPreviewFixture {
    static let standardPage = "model-providers-vault-standard"
    static let vaultPage = "model-providers-vault"
    static let unavailablePage = "model-providers-vault-unavailable"

    // Slice-3 phone approver & sealed API key review pages.
    static let enrollmentPage = "model-providers-vault-enrollment"
    static let enrollmentConfirmedPage = "model-providers-vault-enrollment-confirmed"
    static let approvalsPage = "model-providers-vault-approvals"
    static let approvalDetailRoutePage = "model-providers-vault-approval-route"
    static let approvalDetailUnverifiedPage = "model-providers-vault-approval-unverified"
    static let approvalDetailSignInPage = "model-providers-vault-approval-signin"
    static let approvalDetailBlockedPage = "model-providers-vault-approval-blocked"
    static let sealedKeyPage = "model-providers-vault-sealed-key"
    static let invalidatedPage = "model-providers-vault-invalidated"
    static let unsealedWarningPage = "model-providers-vault-unsealed-warning"

    private static let slice3Pages: Set<String> = [
        enrollmentPage,
        enrollmentConfirmedPage,
        approvalsPage,
        approvalDetailRoutePage,
        approvalDetailUnverifiedPage,
        approvalDetailSignInPage,
        approvalDetailBlockedPage,
        sealedKeyPage,
        invalidatedPage,
        unsealedWarningPage,
    ]

    static func covers(_ page: String) -> Bool {
        page == standardPage
            || page == vaultPage
            || page == unavailablePage
            || Self.slice3Pages.contains(page)
    }

    static func failsProviderAuthStatus(page: String) -> Bool {
        page == unavailablePage
    }

    static func returnsNoApproverOnSealedPut(page: String) -> Bool {
        page == unsealedWarningPage
    }

    static func status(for page: String) -> VaultStatus? {
        switch page {
        case standardPage:
            return Self.standardStatus
        case vaultPage:
            return Self.vaultStatus
        case unavailablePage:
            return Self.unavailableStatus
        case enrollmentPage,
             enrollmentConfirmedPage,
             approvalsPage,
             approvalDetailRoutePage,
             approvalDetailUnverifiedPage,
             approvalDetailSignInPage,
             approvalDetailBlockedPage,
             sealedKeyPage,
             invalidatedPage:
            return Self.slice3GatedStatus
        case unsealedWarningPage:
            return Self.unsealedWarningStatus
        default:
            return nil
        }
    }

    static func approvalsResponse(for page: String) -> VaultApprovalsResponse? {
        switch page {
        case approvalsPage,
             approvalDetailRoutePage,
             approvalDetailUnverifiedPage,
             approvalDetailSignInPage,
             approvalDetailBlockedPage:
            return VaultApprovalsResponse(approvals: Self.pendingApprovals)
        case invalidatedPage:
            return VaultApprovalsResponse(approvals: [Self.routeAddApproval, Self.signInApproval])
        default:
            return nil
        }
    }

    static func makeController(
        page: String,
        root: AppRootEnvironment,
        server: PairedServer,
        client: APIClient
    ) -> UIViewController {
        let keyStore = Self.makeKeyStore(for: page, serverId: server.id)
        let modelProviders = ModelProvidersViewController(
            target: .init(serverId: server.id),
            root: root,
            keyStore: keyStore
        )

        switch page {
        case enrollmentPage:
            return ModelProvidersModalPreviewHost(
                base: modelProviders,
                root: root
            ) { presenter in
                let sheet = VaultEnrollmentViewController(
                    serverId: server.id,
                    api: client,
                    keyStore: keyStore,
                    root: root,
                    onComplete: {}
                )
                Router.present(sheet, presentation: .sheet.inNavigation(), from: presenter)
            }
        case enrollmentConfirmedPage:
            return ModelProvidersModalPreviewHost(
                base: modelProviders,
                root: root
            ) { presenter in
                let sheet = VaultEnrollmentViewController(
                    serverId: server.id,
                    api: client,
                    keyStore: keyStore,
                    root: root,
                    onComplete: {}
                )
                sheet.confirmEnrollment()
                Router.present(sheet, presentation: .sheet.inNavigation(), from: presenter)
            }
        case approvalDetailRoutePage:
            return Self.makeApprovalDetailHost(
                base: modelProviders,
                payloadB64: Self.routeAddApproval.payloadB64,
                serverId: server.id,
                client: client,
                keyStore: keyStore,
                root: root
            )
        case approvalDetailUnverifiedPage:
            return Self.makeApprovalDetailHost(
                base: modelProviders,
                payloadB64: Self.unverifiedAccountApproval.payloadB64,
                serverId: server.id,
                client: client,
                keyStore: keyStore,
                root: root
            )
        case approvalDetailSignInPage:
            return Self.makeApprovalDetailHost(
                base: modelProviders,
                payloadB64: Self.signInApproval.payloadB64,
                serverId: server.id,
                client: client,
                keyStore: keyStore,
                root: root
            )
        case approvalDetailBlockedPage:
            return Self.makeApprovalDetailHost(
                base: modelProviders,
                payloadB64: Self.foreignBrokerApproval.payloadB64,
                serverId: server.id,
                client: client,
                keyStore: keyStore,
                root: root
            )
        case sealedKeyPage:
            return ModelProvidersModalPreviewHost(
                base: modelProviders,
                root: root
            ) { presenter in
                presenter.presentAPIKeyEditorForPreview(providerId: "anthropic")
            }
        case unsealedWarningPage:
            return ModelProvidersModalPreviewHost(
                base: modelProviders,
                root: root
            ) { presenter in
                presenter.presentAPIKeyEditorForPreview(providerId: "anthropic")
                try? await Task.sleep(for: .milliseconds(700))
                presenter.saveAPIKeyForPreview(
                    "sk-ant-preview-synthetic-not-a-real-key",
                    providerId: "anthropic"
                )
            }
        default:
            return PreviewHost.screenStack(root: root) { modelProviders }
        }
    }

    private static func makeApprovalDetailHost(
        base: ModelProvidersViewController,
        payloadB64: String,
        serverId: String,
        client: APIClient,
        keyStore: VaultApproverKeyStore,
        root: AppRootEnvironment
    ) -> UIViewController {
        ModelProvidersModalPreviewHost(base: base, root: root) { presenter in
            let sheet = VaultApprovalDetailViewController(
                serverId: serverId,
                payloadB64: payloadB64,
                api: client,
                keyStore: keyStore,
                root: root,
                onApproved: {},
                onKeyInvalidated: {}
            )
            Router.present(sheet, presentation: .sheet.inNavigation(), from: presenter)
        }
    }

    // MARK: - Synthetic crypto material (non-secret deterministic preview seeds)

    private struct SyntheticMaterial: Sendable {
        let brokerPublicKey: Data
        let brokerKeyId: String
        let approverPublicKeyX963: Data
        let approverId: String
        let enrollmentCode: String
        let adminCommand: String
        let sealedDigest: String
    }

    private static let syntheticMaterial: SyntheticMaterial = {
        do {
            let brokerPrivate = try XWingMLKEM768X25519.PrivateKey(
                seedRepresentation: Data(repeating: 0x31, count: 32),
                publicKey: nil
            )
            let brokerPub = brokerPrivate.publicKey.rawRepresentation
            let brokerKeyId = try VaultApprovalCrypto.brokerKeyId(forPublicKey: brokerPub)

            let approverPrivate = try P256.Signing.PrivateKey(
                rawRepresentation: Data(repeating: 0x42, count: 32)
            )
            let approverPub = approverPrivate.publicKey.x963Representation
            let approverId = try VaultApprovalCrypto.approverId(forPublicKeyX963: approverPub)
            let code = try VaultApprovalCrypto.enrollmentCode(
                brokerPublicKey: brokerPub,
                candidatePublicKeyX963: approverPub
            )
            let adminCommand = VaultApprovalCrypto.enrollmentAdminCommand(code: code)
            let sealedDigest = String(repeating: "a4", count: 32)
            return SyntheticMaterial(
                brokerPublicKey: brokerPub,
                brokerKeyId: brokerKeyId,
                approverPublicKeyX963: approverPub,
                approverId: approverId,
                enrollmentCode: code,
                adminCommand: adminCommand,
                sealedDigest: sealedDigest
            )
        } catch {
            preconditionFailure("Synthetic vault preview material failed: \(error)")
        }
    }()

    nonisolated private static let savedBiometryDomain = Data([0x01, 0x02, 0x03, 0x04])
    nonisolated private static let changedBiometryDomain = Data([0x09, 0x08, 0x07, 0x06])

    private static func makeApproverRecord(invalidated: Bool = false) -> VaultApproverRecord {
        let m = Self.syntheticMaterial
        return VaultApproverRecord(
            brokerKeyId: m.brokerKeyId,
            brokerPublicKeyB64: m.brokerPublicKey.base64EncodedString(),
            approverId: m.approverId,
            publicKeyX963B64: m.approverPublicKeyX963.base64EncodedString(),
            sealedPrivateKeyData: Data([0xDE, 0xAD, 0xBE, 0xEF]),
            biometryDomainState: Self.savedBiometryDomain,
            label: "Alex's iPhone",
            createdAt: Date(timeIntervalSince1970: 1_797_465_600),
            invalidated: invalidated
        )
    }

    private static func makeKeyStore(for page: String, serverId: String) -> VaultApproverKeyStore {
        let storage = PreviewVaultApproverStorage()
        let m = Self.syntheticMaterial
        let record = Self.makeApproverRecord()

        switch page {
        case enrollmentPage, enrollmentConfirmedPage:
            let candidate = VaultEnrollmentCandidate(
                record: record,
                enrollmentCode: m.enrollmentCode,
                adminCommand: m.adminCommand
            )
            try? storage.savePendingCandidate(candidate, forServerId: serverId)
            return VaultApproverKeyStore(
                storage: storage,
                isEnclaveAvailable: { true },
                biometryProbe: { .available(Self.savedBiometryDomain) }
            )
        case invalidatedPage:
            try? storage.saveRecord(record)
            try? storage.saveBrokerKeyId(record.brokerKeyId, forServerId: serverId)
            // Simulate Face ID changing after enrollment: current domain state differs from saved.
            return VaultApproverKeyStore(
                storage: storage,
                isEnclaveAvailable: { true },
                biometryProbe: { .available(Self.changedBiometryDomain) }
            )
        case approvalsPage,
             approvalDetailRoutePage,
             approvalDetailUnverifiedPage,
             approvalDetailSignInPage,
             approvalDetailBlockedPage,
             sealedKeyPage,
             unsealedWarningPage:
            try? storage.saveRecord(record)
            try? storage.saveBrokerKeyId(record.brokerKeyId, forServerId: serverId)
            let store = VaultApproverKeyStore(
                storage: storage,
                isEnclaveAvailable: { true },
                biometryProbe: { .available(Self.savedBiometryDomain) }
            )
            store.recordLocalSealedDigest(m.sealedDigest, forServerId: serverId)
            return store
        default:
            return VaultApproverKeyStore(
                storage: storage,
                isEnclaveAvailable: { true },
                biometryProbe: { .available(Self.savedBiometryDomain) }
            )
        }
    }

    // MARK: - Synthetic pending approvals

    private static func encodeApproval(
        id: String,
        action: VaultApprovalAction,
        title: String,
        rows: [VaultApprovalDisplayRow],
        brokerKeyId: String = syntheticMaterial.brokerKeyId,
        sealedDigest: String? = nil
    ) -> VaultPendingApproval {
        let payload = VaultApprovalPayload(
            v: 1,
            type: "oppi-vault-approval",
            broker: brokerKeyId,
            id: id,
            issuedAt: 1_797_469_000_000,
            expiresAt: 1_797_469_600_000,
            action: action,
            display: VaultApprovalDisplay(title: title, rows: rows),
            sealedDigest: sealedDigest
        )
        let data = (try? JSONEncoder().encode(payload)) ?? Data()
        return VaultPendingApproval(id: id, payloadB64: data.base64EncodedString())
    }

    private static let routeAddApproval = encodeApproval(
        id: "appr-route-1",
        action: .routeAdd,
        title: "Approve provider route",
        rows: [
            VaultApprovalDisplayRow(label: "Provider", value: "mistral"),
            VaultApprovalDisplayRow(label: "Origin", value: "https://mistral-gateway.example.com"),
            VaultApprovalDisplayRow(
                label: "Host warning",
                value: "Not a built-in host for this provider",
                warn: true
            ),
            VaultApprovalDisplayRow(label: "Path", value: "/v1/chat/completions"),
            VaultApprovalDisplayRow(label: "Methods", value: "POST"),
            VaultApprovalDisplayRow(label: "Credential header", value: "authorization"),
            VaultApprovalDisplayRow(label: "Private network", value: "Disallowed (sudo only)"),
        ]
    )

    private static let sealedPutApproval = encodeApproval(
        id: "appr-sealed-2",
        action: .sealedPut,
        title: "Store sealed API key",
        rows: [
            VaultApprovalDisplayRow(label: "Provider", value: "anthropic"),
            VaultApprovalDisplayRow(label: "Type", value: "API key (sealed to broker)"),
            VaultApprovalDisplayRow(label: "Change", value: "Replaces existing API key", warn: true),
        ],
        sealedDigest: syntheticMaterial.sealedDigest
    )

    private static let deleteApproval = encodeApproval(
        id: "appr-delete-3",
        action: .delete,
        title: "Remove credential",
        rows: [
            VaultApprovalDisplayRow(label: "Provider", value: "openai"),
            VaultApprovalDisplayRow(label: "Change", value: "Deletes stored API key", warn: true),
        ]
    )

    private static let signInApproval = encodeApproval(
        id: "appr-signin-4",
        action: .signIn,
        title: "Save provider sign-in",
        rows: [
            VaultApprovalDisplayRow(label: "Provider", value: "github-copilot"),
            VaultApprovalDisplayRow(label: "Type", value: "OAuth sign-in"),
            VaultApprovalDisplayRow(label: "Account", value: "alex@example.com"),
            VaultApprovalDisplayRow(label: "Change", value: "Adds new credential"),
        ]
    )

    private static let unverifiedAccountApproval = encodeApproval(
        id: "appr-unverified-5",
        action: .put,
        title: "Store credential",
        rows: [
            VaultApprovalDisplayRow(label: "Provider", value: "openai-codex"),
            VaultApprovalDisplayRow(label: "Type", value: "OAuth"),
            VaultApprovalDisplayRow(label: "Source", value: "Mac (unsealed)", warn: true),
            VaultApprovalDisplayRow(
                label: "Account",
                value: "alex@example.com (claimed by Mac, unverified)",
                warn: true
            ),
            VaultApprovalDisplayRow(
                label: "Change",
                value: "Replaces existing OAuth sign-in",
                warn: true
            ),
        ]
    )

    private static let foreignBrokerApproval = encodeApproval(
        id: "appr-foreign-6",
        action: .delete,
        title: "Remove credential",
        rows: [
            VaultApprovalDisplayRow(label: "Provider", value: "anthropic"),
            VaultApprovalDisplayRow(label: "Change", value: "Deletes stored API key", warn: true),
        ],
        brokerKeyId: "00000000000000000000000000000000"
    )

    private static let pendingApprovals: [VaultPendingApproval] = [
        routeAddApproval,
        sealedPutApproval,
        deleteApproval,
        signInApproval,
        unverifiedAccountApproval,
    ]

    // MARK: - VaultStatus fixtures

    private static let standardStatus = VaultStatus(
        mode: .standard,
        available: true,
        error: nil,
        providers: [
            VaultProviderStatus(
                providerId: "anthropic",
                state: .notProtected,
                detail: "Standard mode: credentials in auth.json or the environment"
            ),
            VaultProviderStatus(
                providerId: "openai",
                state: .notProtected,
                detail: "Standard mode: credentials in auth.json or the environment"
            ),
        ],
        routes: [],
        waitingRoutes: []
    )

    private static let vaultStatus = VaultStatus(
        mode: .vault,
        available: true,
        error: nil,
        rekeyRecommended: true,
        migratedProviders: ["anthropic", "openai-codex"],
        providers: [
            VaultProviderStatus(
                providerId: "anthropic",
                state: .protected,
                detail: "Credential stored in the vault broker; the server holds only a placeholder"
            ),
            VaultProviderStatus(
                providerId: "openai-codex",
                state: .notProtected,
                detail: "Stored in the vault, but a copy in auth.json is readable by agents"
            ),
            VaultProviderStatus(
                providerId: "xai",
                state: .managedElsewhere,
                detail: "Command or template key stays in auth.json"
            ),
            VaultProviderStatus(
                providerId: "amazon-bedrock",
                state: .notProtected,
                detail: "API key with environment settings stays in auth.json"
            ),
            VaultProviderStatus(
                providerId: "mistral",
                state: .waitingForApproval,
                detail: "Approve the request under Waiting for Approval"
            ),
        ],
        routes: [
            VaultRouteStatus(
                providerId: "anthropic",
                origin: "https://api.anthropic.com",
                pathPrefix: "/v1/messages",
                methods: ["POST"],
                reason: "Anthropic anthropic-messages request",
                channel: .builtIn,
                approvedAt: nil,
                allowPrivate: nil
            ),
            VaultRouteStatus(
                providerId: "anthropic",
                origin: "https://mcp.example.com",
                pathPrefix: "/mcp",
                methods: ["GET", "POST"],
                reason: "MCP server docs",
                channel: .adminCLI,
                approvedAt: 1_797_465_600_000,
                allowPrivate: nil
            ),
            VaultRouteStatus(
                providerId: "github-copilot",
                origin: "https://api.business.githubcopilot.com",
                pathPrefix: "/chat/completions",
                methods: ["POST"],
                reason: "GitHub Copilot endpoint derived from the token's proxy-ep",
                channel: .copilotToken,
                approvedAt: nil,
                allowPrivate: nil
            ),
        ],
        waitingRoutes: [
            VaultWaitingRouteStatus(
                providerId: "mistral",
                origin: "https://mistral-gateway.example.com",
                method: "POST",
                path: "/v1/chat/completions",
                approvalCommand: "/usr/bin/sudo '/Library/Application Support/OppiVault/bin/oppi-vault-admin' route add --provider mistral --origin https://mistral-gateway.example.com --path /v1/chat/completions --methods POST --credential-header authorization --reason 'approved for mistral'"
            ),
        ],
        recentChanges: [
            VaultCredentialChange(type: .delete, providerId: "openai", at: 1_797_469_200_000),
            VaultCredentialChange(type: .put, providerId: "anthropic", at: 1_797_468_300_000),
            VaultCredentialChange(type: .put, providerId: "openai-codex", at: 1_797_465_900_000),
        ],
        changeCount: 24
    )

    private static let slice3GatedStatus = VaultStatus(
        mode: .vault,
        available: true,
        error: nil,
        providers: [
            VaultProviderStatus(
                providerId: "anthropic",
                state: .protected,
                detail: "Credential stored in the vault broker; the server holds only a placeholder"
            ),
            VaultProviderStatus(
                providerId: "mistral",
                state: .waitingForApproval,
                detail: "Approve the request under Waiting for Approval"
            ),
        ],
        routes: [
            VaultRouteStatus(
                providerId: "anthropic",
                origin: "https://api.anthropic.com",
                pathPrefix: "/v1/messages",
                methods: ["POST"],
                reason: "Anthropic anthropic-messages request",
                channel: .builtIn
            ),
            VaultRouteStatus(
                providerId: "anthropic",
                origin: "https://gateway.example.com",
                pathPrefix: "/v1/messages",
                methods: ["POST"],
                reason: "Approved from Alex's iPhone",
                channel: .phone,
                approvedAt: 1_797_468_000_000,
                approverId: syntheticMaterial.approverId
            ),
        ],
        waitingRoutes: [
            VaultWaitingRouteStatus(
                waitingKey: "mistral|https://mistral-gateway.example.com|/v1/chat/completions|POST",
                pendingApprovalId: routeAddApproval.id,
                providerId: "mistral",
                origin: "https://mistral-gateway.example.com",
                method: "POST",
                path: "/v1/chat/completions",
                approvalCommand: "/usr/bin/sudo '/Library/Application Support/OppiVault/bin/oppi-vault-admin' route add --provider mistral --origin https://mistral-gateway.example.com --path /v1/chat/completions --methods POST --credential-header authorization --reason 'approved for mistral'"
            ),
        ],
        approverCount: 1,
        approvalsGated: true,
        pendingApprovalCount: 5
    )

    private static let unsealedWarningStatus = VaultStatus(
        mode: .vault,
        available: true,
        error: nil,
        providers: [
            VaultProviderStatus(
                providerId: "anthropic",
                state: .protected,
                detail: "Credential stored in the vault broker; the server holds only a placeholder"
            ),
        ],
        routes: [],
        waitingRoutes: [],
        approverCount: 0,
        approvalsGated: false,
        pendingApprovalCount: 0
    )

    private static let unavailableStatus = VaultStatus(
        mode: .vault,
        available: false,
        error: "Broker socket unreachable at /var/run/oppi-vault/broker.sock",
        providers: [],
        routes: [],
        waitingRoutes: []
    )
}

/// In-memory `VaultApproverRecordStorage` for design-review previews so no Keychain state is read or modified.
private final class PreviewVaultApproverStorage: VaultApproverRecordStorage, Sendable {
    private struct State: Sendable {
        var records: [String: VaultApproverRecord] = [:]
        var serverLinks: [String: String] = [:]
        var pendingCandidates: [String: VaultEnrollmentCandidate] = [:]
    }

    private let state = Mutex<State>(State())

    func loadRecord(forBrokerKeyId brokerKeyId: String) throws -> VaultApproverRecord? {
        state.withLock { $0.records[brokerKeyId] }
    }

    func saveRecord(_ record: VaultApproverRecord) throws {
        state.withLock { $0.records[record.brokerKeyId] = record }
    }

    func deleteRecord(forBrokerKeyId brokerKeyId: String) throws {
        state.withLock { _ = $0.records.removeValue(forKey: brokerKeyId) }
    }

    func loadBrokerKeyId(forServerId serverId: String) throws -> String? {
        state.withLock { $0.serverLinks[serverId] }
    }

    func saveBrokerKeyId(_ brokerKeyId: String, forServerId serverId: String) throws {
        state.withLock { $0.serverLinks[serverId] = brokerKeyId }
    }

    func deleteBrokerKeyId(forServerId serverId: String) throws {
        state.withLock { _ = $0.serverLinks.removeValue(forKey: serverId) }
    }

    func loadPendingCandidate(forServerId serverId: String) throws -> VaultEnrollmentCandidate? {
        state.withLock { $0.pendingCandidates[serverId] }
    }

    func savePendingCandidate(_ candidate: VaultEnrollmentCandidate, forServerId serverId: String) throws {
        state.withLock { $0.pendingCandidates[serverId] = candidate }
    }

    func deletePendingCandidate(forServerId serverId: String) throws {
        state.withLock { _ = $0.pendingCandidates.removeValue(forKey: serverId) }
    }
}

/// Hosts `ModelProvidersViewController` inside a navigation stack, waits for its fixture load
/// to populate providers, then runs `present` once to open a sheet or alert over it (a vault
/// modal, Add Provider).
@MainActor
final class ModelProvidersModalPreviewHost: UIViewController {
    private let base: ModelProvidersViewController
    private let root: AppRootEnvironment
    private let presentAction: @MainActor (ModelProvidersViewController) async -> Void
    private var didSchedulePresentation = false
    private var presentationTask: Task<Void, Never>?

    init(
        base: ModelProvidersViewController,
        root: AppRootEnvironment,
        present: @escaping @MainActor (ModelProvidersViewController) async -> Void
    ) {
        self.base = base
        self.root = root
        self.presentAction = present
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        presentationTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let stack = PreviewHost.screenStack(root: root) { [base] in base }
        PreviewHost.fill(self, with: stack)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didSchedulePresentation else { return }
        didSchedulePresentation = true
        let base = base
        let presentAction = presentAction
        presentationTask = Task { @MainActor [weak self] in
            for _ in 0..<80 {
                if base.hasLoadedProvidersForPreview { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled, self != nil else { return }
            await presentAction(base)
        }
    }
}
#endif
