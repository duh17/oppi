import Foundation
import Testing
@testable import Oppi

@Suite("VaultStatusSectionModel")
struct VaultStatusSectionModelTests {
    @Test("standard mode shows only the mode row with the enable footer and no provider rows")
    func standardModeShowsModeAndFooterWithoutProviderRows() {
        let status = VaultStatus(
            mode: .standard,
            available: true,
            error: nil,
            providers: [
                VaultProviderStatus(
                    providerId: "anthropic",
                    state: .notProtected,
                    detail: "Standard mode: credentials in auth.json or the environment"
                ),
            ],
            routes: [],
            waitingRoutes: []
        )

        let model = VaultStatusSectionModel(status: status)

        #expect(model.mode == .standard)
        #expect(model.modeTitle == "Standard (auth.json)")
        #expect(!model.isHealthyVaultMode)
        #expect(model.sectionFooter == "Credentials are in auth.json. To turn on the vault, run \"oppi vault enable\" on the server's Mac.")
        #expect(model.unavailable == nil)
        #expect(model.waitingRoutes.isEmpty)
        #expect(model.approvedRoutes.isEmpty)
        #expect(model.providers.isEmpty)
    }

    @Test("asks to replace moved keys, naming each migrated provider once, only when recommended")
    func rekeyNoticeNamesMigratedProviders() throws {
        let status = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            rekeyRecommended: true,
            migratedProviders: ["anthropic", "openai-codex", "anthropic"],
            providers: [],
            routes: [],
            waitingRoutes: []
        )
        let model = VaultStatusSectionModel(status: status, providerNames: ["openai-codex": "ChatGPT"])
        let notice = try #require(model.rekey)
        #expect(notice.title == "Replace moved keys")
        #expect(notice.detail.hasSuffix("Moved: Anthropic, ChatGPT."))
        #expect(notice.detail.contains("Replace each API key at its provider"))

        let quiet = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            migratedProviders: ["anthropic"],
            providers: [],
            routes: [],
            waitingRoutes: []
        )
        #expect(VaultStatusSectionModel(status: quiet).rekey == nil)
    }

    @Test("lists recent credential changes read-only with the running total, so pushed-off changes still show")
    func listsRecentChangesWithRunningTotal() throws {
        let status = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            providers: [],
            routes: [],
            waitingRoutes: [],
            recentChanges: [
                VaultCredentialChange(type: .delete, providerId: "openai", at: 1_794_384_360_000),
                VaultCredentialChange(type: .put, providerId: "anthropic", at: 1_794_384_300_000),
            ],
            changeCount: 25
        )
        let model = VaultStatusSectionModel(status: status, providerNames: ["openai": "OpenAI"])

        #expect(model.changesSummary == "25 credential changes since the vault started; the latest 2 are listed.")
        #expect(model.changes == [
            VaultStatusSectionModel.ChangeRow(
                id: 25,
                providerId: "openai",
                providerName: "OpenAI",
                actionLabel: "Removed",
                date: Date(timeIntervalSince1970: 1_794_384_360)
            ),
            VaultStatusSectionModel.ChangeRow(
                id: 24,
                providerId: "anthropic",
                providerName: "Anthropic",
                actionLabel: "Stored",
                date: Date(timeIntervalSince1970: 1_794_384_300)
            ),
        ])
        #expect(model.changes[1].title == "Stored Anthropic")
        #expect(model.changes[0].accessibilityIdentifier == "server.modelProviders.vault.change.25")

        let allListed = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            providers: [],
            routes: [],
            waitingRoutes: [],
            recentChanges: [VaultCredentialChange(type: .put, providerId: "anthropic", at: 0)],
            changeCount: 1
        )
        #expect(VaultStatusSectionModel(status: allListed).changesSummary == "1 credential change since the vault started.")

        let none = VaultStatus(
            mode: .vault, available: true, error: nil, providers: [], routes: [], waitingRoutes: [],
            recentChanges: [], changeCount: 0
        )
        #expect(VaultStatusSectionModel(status: none).changesSummary == "No credential changes since the vault started.")

        let standard = VaultStatus(
            mode: .standard, available: true, error: nil, providers: [], routes: [], waitingRoutes: []
        )
        #expect(VaultStatusSectionModel(status: standard).changesSummary == nil)
        #expect(VaultStatusSectionModel(status: standard).changes.isEmpty)
    }

    @Test("unavailable vault shows notice title and preserves distinct error detail")
    func unavailableVaultShowsTitleAndDistinctError() {
        let defaultErrorStatus = VaultStatus(
            mode: .vault,
            available: false,
            error: "Credential vault unavailable",
            providers: [],
            routes: [],
            waitingRoutes: []
        )
        let defaultModel = VaultStatusSectionModel(status: defaultErrorStatus)
        #expect(defaultModel.modeTitle == "Vault")
        #expect(!defaultModel.isHealthyVaultMode)
        #expect(defaultModel.unavailable == .init(title: "Credential vault unavailable", detail: nil))

        let detailedErrorStatus = VaultStatus(
            mode: .vault,
            available: false,
            error: "  Broker socket refused connection  ",
            providers: [],
            routes: [],
            waitingRoutes: []
        )
        let detailedModel = VaultStatusSectionModel(status: detailedErrorStatus)
        #expect(detailedModel.unavailable == .init(
            title: "Credential vault unavailable",
            detail: "Broker socket refused connection"
        ))

        let nilErrorStatus = VaultStatus(
            mode: .vault,
            available: false,
            error: nil,
            providers: [],
            routes: [],
            waitingRoutes: []
        )
        let nilModel = VaultStatusSectionModel(status: nilErrorStatus)
        #expect(nilModel.unavailable == .init(title: "Credential vault unavailable", detail: nil))
    }

    @Test("maps all four provider states, display name overrides, and deduplicates providers")
    func mapsAllProviderStatesAndDeduplicates() {
        let status = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            providers: [
                VaultProviderStatus(providerId: "anthropic", state: .protected, detail: "In broker"),
                VaultProviderStatus(providerId: "anthropic", state: .notProtected, detail: "Duplicate ignored"),
                VaultProviderStatus(providerId: "xai", state: .managedElsewhere, detail: "Command key"),
                VaultProviderStatus(providerId: "custom-ext", state: .notProtected, detail: "   "),
                VaultProviderStatus(
                    providerId: "openai-codex",
                    state: .waitingForApproval,
                    detail: "sudo oppi vault route add --provider openai-codex"
                ),
            ],
            routes: [],
            waitingRoutes: []
        )

        let model = VaultStatusSectionModel(
            status: status,
            providerNames: ["openai-codex": "ChatGPT (Codex)"]
        )

        #expect(model.providers.count == 4)
        #expect(model.providers[0].providerName == "Anthropic")
        #expect(model.providers[0].stateLabel == "Protected")
        #expect(model.providers[0].tone == .green)
        #expect(model.providers[0].detail == "In broker")

        #expect(model.providers[1].providerName == "xAI")
        #expect(model.providers[1].stateLabel == "Managed elsewhere")
        #expect(model.providers[1].tone == .accent)
        #expect(model.providers[1].detail == "Command key")

        #expect(model.providers[2].providerName == "Custom Ext")
        #expect(model.providers[2].stateLabel == "Not protected")
        #expect(model.providers[2].tone == .muted)
        #expect(model.providers[2].detail == nil)

        #expect(model.providers[3].providerName == "ChatGPT (Codex)")
        #expect(model.providers[3].stateLabel == "Waiting for approval")
        #expect(model.providers[3].tone == .orange)
        #expect(model.providers[3].detail == "sudo oppi vault route add --provider openai-codex")
    }

    @Test("maps approved routes with origin+path, provider, methods, reason, channel, and deduplication")
    func mapsApprovedRoutesAndChannels() {
        let status = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            providers: [],
            routes: [
                VaultRouteStatus(
                    providerId: "anthropic",
                    origin: "https://api.anthropic.com/",
                    pathPrefix: "/v1/messages",
                    methods: ["POST"],
                    reason: "Built-in Anthropic messages",
                    channel: .builtIn,
                    approvedAt: nil,
                    allowPrivate: nil
                ),
                VaultRouteStatus(
                    providerId: "anthropic",
                    origin: "https://api.anthropic.com/",
                    pathPrefix: "/v1/messages",
                    methods: ["POST"],
                    reason: "Duplicate route",
                    channel: .builtIn,
                    approvedAt: nil,
                    allowPrivate: nil
                ),
                VaultRouteStatus(
                    providerId: "openai",
                    origin: "https://gateway.example.com",
                    pathPrefix: "v1/responses",
                    methods: ["POST", "GET"],
                    reason: "  MCP gateway  ",
                    channel: .adminCLI,
                    approvedAt: 1_700_000_000_000,
                    allowPrivate: true
                ),
                VaultRouteStatus(
                    providerId: "github-copilot",
                    origin: "https://api.enterprise.githubcopilot.com",
                    pathPrefix: "/",
                    methods: [],
                    reason: "Derived from token",
                    channel: .copilotToken,
                    approvedAt: nil,
                    allowPrivate: nil
                ),
            ],
            waitingRoutes: []
        )

        let model = VaultStatusSectionModel(status: status)

        #expect(model.isHealthyVaultMode)
        #expect(model.approvedRoutes.count == 3)

        let builtIn = model.approvedRoutes[0]
        #expect(builtIn.endpoint == "https://api.anthropic.com/v1/messages")
        #expect(builtIn.providerName == "Anthropic")
        #expect(builtIn.methodsText == "POST")
        #expect(builtIn.metadataText == "Anthropic · POST · Built-in")
        #expect(builtIn.reason == "Built-in Anthropic messages")
        #expect(builtIn.channelLabel == "Built-in")
        #expect(builtIn.accessibilityIdentifier == "server.modelProviders.vault.route.\(builtIn.id)")

        let admin = model.approvedRoutes[1]
        #expect(admin.endpoint == "https://gateway.example.com/v1/responses")
        #expect(admin.metadataText == "OpenAI · POST, GET · Admin CLI")
        #expect(admin.reason == "MCP gateway")
        #expect(admin.channelLabel == "Admin CLI")

        let copilot = model.approvedRoutes[2]
        #expect(copilot.endpoint == "https://api.enterprise.githubcopilot.com/")
        #expect(copilot.methodsText == nil)
        #expect(copilot.metadataText == "GitHub Copilot · Copilot token")
        #expect(copilot.channelLabel == "Copilot token")
    }

    @Test("maps waiting routes with approval command, fallback provider, and deduplication")
    func mapsWaitingRoutes() {
        let command = "sudo oppi vault route add --provider anthropic --origin https://proxy.example.com --path /v1/messages --method POST --reason \"proxy\""
        let status = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            providers: [],
            routes: [],
            waitingRoutes: [
                VaultWaitingRouteStatus(
                    waitingKey: "wk-with-pending",
                    pendingApprovalId: "  appr-existing-1  ",
                    providerId: "anthropic",
                    origin: "https://proxy.example.com",
                    method: "POST",
                    path: "/v1/messages",
                    approvalCommand: command
                ),
                VaultWaitingRouteStatus(
                    waitingKey: "wk-with-pending",
                    pendingApprovalId: "appr-existing-1",
                    providerId: "anthropic",
                    origin: "https://proxy.example.com",
                    method: "POST",
                    path: "/v1/messages",
                    approvalCommand: command
                ),
                VaultWaitingRouteStatus(
                    providerId: nil,
                    origin: "https://mcp.example.com/",
                    method: nil,
                    path: nil,
                    approvalCommand: "sudo oppi vault route add --origin https://mcp.example.com"
                ),
            ]
        )

        let model = VaultStatusSectionModel(status: status)

        #expect(model.waitingRoutes.count == 2)

        let first = model.waitingRoutes[0]
        #expect(first.endpoint == "https://proxy.example.com/v1/messages")
        #expect(first.pendingApprovalId == "appr-existing-1")
        #expect(first.providerName == "Anthropic")
        #expect(first.metadataText == "Anthropic · POST")
        #expect(first.approvalCommand == command)
        #expect(first.accessibilityIdentifier == "server.modelProviders.vault.waitingRoute.\(first.id)")
        #expect(first.commandAccessibilityIdentifier == "server.modelProviders.vault.waitingRoute.\(first.id).command")

        let second = model.waitingRoutes[1]
        #expect(second.endpoint == "https://mcp.example.com/")
        #expect(second.providerName == "Unknown provider")
        #expect(second.metadataText == "Unknown provider")
        #expect(second.approvalCommand == "sudo oppi vault route add --origin https://mcp.example.com")
    }

    @Test("renders unknown mode, provider state, and route channel neutrally as plain text")
    func rendersUnknownValuesNeutrally() {
        let status = VaultStatus(
            mode: .unknown("hardware-enclave"),
            available: true,
            error: nil,
            providers: [
                VaultProviderStatus(
                    providerId: "anthropic",
                    state: .unknown("phone_approval_pending"),
                    detail: "Confirm on iPhone"
                ),
                VaultProviderStatus(
                    providerId: "openai",
                    state: .unknown("   "),
                    detail: nil
                ),
            ],
            routes: [
                VaultRouteStatus(
                    providerId: "anthropic",
                    origin: "https://gateway.example.com",
                    pathPrefix: "/v1/messages",
                    methods: ["POST"],
                    reason: "Approved on phone",
                    channel: .unknown("phone-approved"),
                    approvedAt: nil,
                    allowPrivate: nil
                ),
            ],
            waitingRoutes: []
        )

        let model = VaultStatusSectionModel(status: status)

        #expect(model.modeTitle == "hardware-enclave")
        #expect(model.providers[0].stateLabel == "phone_approval_pending")
        #expect(model.providers[0].tone == .muted)
        #expect(model.providers[1].stateLabel == "Unknown")
        #expect(model.providers[1].tone == .muted)
        #expect(model.approvedRoutes[0].channelLabel == "phone-approved")
        #expect(model.approvedRoutes[0].metadataText == "Anthropic · POST · phone-approved")
        #expect(model.sectionFooter == nil)
    }
}
