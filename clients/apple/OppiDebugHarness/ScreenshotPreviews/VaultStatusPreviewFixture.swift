#if DEBUG
import Foundation

/// Synthetic `GET /vault/status` payloads for the settings-sweep Model Providers
/// design-review pages (`model-providers-vault-standard`, `model-providers-vault`,
/// and `model-providers-vault-unavailable`). Holds no real keys or host credentials.
enum VaultStatusPreviewFixture {
    static let standardPage = "model-providers-vault-standard"
    static let vaultPage = "model-providers-vault"
    static let unavailablePage = "model-providers-vault-unavailable"

    static func covers(_ page: String) -> Bool {
        page == standardPage || page == vaultPage || page == unavailablePage
    }

    static func failsProviderAuthStatus(page: String) -> Bool {
        page == unavailablePage
    }

    static func status(for page: String) -> VaultStatus? {
        switch page {
        case standardPage:
            return Self.standardStatus
        case vaultPage:
            return Self.vaultStatus
        case unavailablePage:
            return Self.unavailableStatus
        default:
            return nil
        }
    }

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

    private static let unavailableStatus = VaultStatus(
        mode: .vault,
        available: false,
        error: "Broker socket unreachable at /var/run/oppi-vault/broker.sock",
        providers: [],
        routes: [],
        waitingRoutes: []
    )
}
#endif
