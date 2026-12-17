import Foundation
import Testing
@testable import Oppi

@Suite("VaultStatus decoding and client")
struct VaultStatusTests {
    /// `protocol/vault-status.json`: the `GET /vault/status` bodies the server answers, built from
    /// its protocol types by `server/tests/vault-status-fixtures.ts`.
    @Test("decodes every GET /vault/status body in the protocol fixture")
    func decodesProtocolFixture() throws {
        struct Fixture: Decodable {
            let standard: VaultStatus
            let vault: VaultStatus
            let unavailable: VaultStatus
            let brokerKey: VaultBrokerKeyResponse
            let approvals: VaultApprovalsResponse
            let approvalPayload: VaultApprovalPayload
        }
        let fixture = try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("vault-status.json"))

        #expect(fixture.standard.mode == .standard)
        #expect(fixture.standard.rekeyRecommended == nil)

        let vault = fixture.vault
        #expect(vault.mode == .vault)
        #expect(vault.available)
        #expect(vault.rekeyRecommended == true)
        #expect(vault.migratedProviders == ["anthropic", "openai-codex"])
        #expect(Set(vault.providers.map(\.state)) == [.protected, .notProtected, .managedElsewhere, .waitingForApproval])
        #expect(Set(vault.routes.map(\.channel)) == [.builtIn, .adminCLI, .copilotToken, .phone])
        #expect(vault.approverCount == 1)
        #expect(vault.approvalsGated == true)
        #expect(vault.pendingApprovalCount == 1)
        let phoneRoute = try #require(vault.routes.first { $0.channel == .phone })
        #expect(phoneRoute.approverId == "0123456789abcdef0123456789abcdef")
        let waiting = try #require(vault.waitingRoutes.first)
        #expect(waiting.waitingKey == "0123456789abcdef01234567")
        #expect(waiting.pendingApprovalId == "a1b2c3d4e5f60718293a4b5c6d7e8f90")
        #expect(waiting.approvalCommand.hasPrefix(
            "/usr/bin/sudo '/Library/Application Support/OppiVault/bin/oppi-vault-admin' route add"
        ))
        #expect(fixture.brokerKey.brokerKeyId == "fedcba9876543210fedcba9876543210")
        #expect(fixture.approvals.approvals.count == 1)
        #expect(fixture.approvalPayload.action == .routeAdd)
        #expect(fixture.approvalPayload.display.rows.contains { $0.warn == true })
        #expect(VaultStatusSectionModel(status: vault).rekey != nil)
        // Stored in the vault, yet auth.json still holds a plain-text copy: reported not_protected.
        let openai = try #require(VaultStatusSectionModel(status: vault).providerRow(for: "openai-codex"))
        #expect(openai.state == .notProtected)
        #expect(openai.detail == "Stored in the vault, but a copy in auth.json is readable by agents")
        let mistral = try #require(VaultStatusSectionModel(status: vault).providerRow(for: "mistral"))
        #expect(mistral.state == .waitingForApproval)
        #expect(mistral.detail == "Approve the request under Waiting for Approval")
        #expect(vault.recentChanges == [
            VaultCredentialChange(type: .delete, providerId: "openai", at: 1_794_384_360_000),
            VaultCredentialChange(type: .put, providerId: "anthropic", at: 1_794_384_300_000),
        ])
        #expect(vault.changeCount == 2)
        #expect(fixture.standard.recentChanges == nil)

        #expect(fixture.unavailable.mode == .vault)
        #expect(!fixture.unavailable.available)
        #expect(fixture.unavailable.error == "Credential vault unavailable")
    }

    @Test("decodes standard mode payload matching server shape")
    func decodesStandardModePayload() throws {
        let json = """
        {
            "mode": "standard",
            "available": true,
            "providers": [
                {
                    "providerId": "anthropic",
                    "state": "not_protected",
                    "detail": "Standard mode: credentials in auth.json or the environment"
                }
            ],
            "routes": [],
            "waitingRoutes": []
        }
        """

        let status = try JSONDecoder().decode(VaultStatus.self, from: Data(json.utf8))

        #expect(status.mode == .standard)
        #expect(status.available == true)
        #expect(status.error == nil)
        #expect(status.providers == [
            VaultProviderStatus(
                providerId: "anthropic",
                state: .notProtected,
                detail: "Standard mode: credentials in auth.json or the environment"
            ),
        ])
        #expect(status.routes.isEmpty)
        #expect(status.waitingRoutes.isEmpty)
    }

    @Test("decodes vault mode with every provider coverage state and route channel")
    func decodesVaultModeWithAllCoverageStatesAndChannels() throws {
        let json = """
        {
            "mode": "vault",
            "available": true,
            "providers": [
                {
                    "providerId": "anthropic",
                    "state": "protected",
                    "detail": "Credential stored in the vault broker; the server holds only a placeholder"
                },
                {
                    "providerId": "xai",
                    "state": "managed_elsewhere",
                    "detail": "Command or template key stays in auth.json"
                },
                {
                    "providerId": "extension-provider",
                    "state": "not_protected",
                    "detail": "Extension provider credential stays in auth.json"
                },
                {
                    "providerId": "openai",
                    "state": "waiting_for_approval",
                    "detail": "sudo oppi vault route add --provider openai --origin https://gateway.example.com --path /v1/responses --method POST --reason \\"custom gateway\\""
                }
            ],
            "routes": [
                {
                    "providerId": "anthropic",
                    "origin": "https://api.anthropic.com",
                    "pathPrefix": "/v1/messages",
                    "methods": ["POST"],
                    "reason": "Built-in Anthropic API",
                    "channel": "built-in"
                },
                {
                    "providerId": "anthropic",
                    "origin": "https://gateway.example.com",
                    "pathPrefix": "/v1/messages",
                    "methods": ["POST"],
                    "reason": "Corporate proxy",
                    "channel": "admin-cli",
                    "approvedAt": 1700000000000,
                    "allowPrivate": true
                },
                {
                    "providerId": "github-copilot",
                    "origin": "https://api.enterprise.githubcopilot.com",
                    "pathPrefix": "/chat/completions",
                    "methods": ["POST", "GET"],
                    "reason": "Derived from Copilot token proxy-ep",
                    "channel": "copilot-token"
                }
            ],
            "waitingRoutes": [
                {
                    "providerId": "openai",
                    "origin": "https://gateway.example.com",
                    "method": "POST",
                    "path": "/v1/responses",
                    "approvalCommand": "sudo oppi vault route add --provider openai --origin https://gateway.example.com --path /v1/responses --method POST --reason \\"custom gateway\\""
                },
                {
                    "origin": "https://mcp.example.com",
                    "approvalCommand": "sudo oppi vault route add --origin https://mcp.example.com"
                }
            ]
        }
        """

        let status = try JSONDecoder().decode(VaultStatus.self, from: Data(json.utf8))

        #expect(status.mode == .vault)
        #expect(status.available == true)
        #expect(status.error == nil)
        #expect(status.providers.map(\.state) == [
            .protected,
            .managedElsewhere,
            .notProtected,
            .waitingForApproval,
        ])
        #expect(status.routes.map(\.channel) == [.builtIn, .adminCLI, .copilotToken])
        #expect(status.routes[1].approvedAt == 1_700_000_000_000)
        #expect(status.routes[1].allowPrivate == true)
        #expect(status.routes[0].approvedAt == nil)
        #expect(status.routes[0].allowPrivate == nil)
        #expect(status.waitingRoutes.count == 2)
        #expect(status.waitingRoutes[0].providerId == "openai")
        #expect(status.waitingRoutes[0].method == "POST")
        #expect(status.waitingRoutes[0].path == "/v1/responses")
        #expect(status.waitingRoutes[1].providerId == nil)
        #expect(status.waitingRoutes[1].method == nil)
        #expect(status.waitingRoutes[1].path == nil)
    }

    @Test("decodes unavailable vault fail-closed payload")
    func decodesUnavailableVaultPayload() throws {
        let json = """
        {
            "mode": "vault",
            "available": false,
            "error": "Credential vault unavailable",
            "providers": [],
            "routes": [],
            "waitingRoutes": []
        }
        """

        let status = try JSONDecoder().decode(VaultStatus.self, from: Data(json.utf8))

        #expect(status == VaultStatus(
            mode: .vault,
            available: false,
            error: "Credential vault unavailable",
            providers: [],
            routes: [],
            waitingRoutes: []
        ))
    }

    @Test("ignores extra keys added by a newer server")
    func ignoresUnknownFieldsFromNewerServer() throws {
        let json = """
        {
            "mode": "vault",
            "available": true,
            "brokerVersion": "2.0.0",
            "providers": [
                {
                    "providerId": "anthropic",
                    "state": "protected",
                    "detail": "Protected",
                    "rotatedAt": 1700000000000
                }
            ],
            "routes": [
                {
                    "providerId": "anthropic",
                    "origin": "https://api.anthropic.com",
                    "pathPrefix": "/v1/messages",
                    "methods": ["POST"],
                    "reason": "Built-in",
                    "channel": "built-in",
                    "signature": "future-field"
                }
            ],
            "waitingRoutes": [
                {
                    "providerId": "anthropic",
                    "origin": "https://proxy.example.com",
                    "method": "POST",
                    "path": "/v1/messages",
                    "approvalCommand": "sudo oppi vault route add",
                    "count": 3
                }
            ]
        }
        """

        let status = try JSONDecoder().decode(VaultStatus.self, from: Data(json.utf8))
        #expect(status.mode == .vault)
        #expect(status.providers.count == 1)
        #expect(status.routes.count == 1)
        #expect(status.waitingRoutes.count == 1)
    }

    @Test("decodes unknown mode, provider coverage, and route channel raw values without failing")
    func decodesUnknownEnumRawValues() throws {
        let json = """
        {
            "mode": "hardware-enclave",
            "available": true,
            "providers": [
                {
                    "providerId": "anthropic",
                    "state": "phone_approval_pending",
                    "detail": "Waiting for Face ID confirmation"
                }
            ],
            "routes": [
                {
                    "providerId": "anthropic",
                    "origin": "https://gateway.example.com",
                    "pathPrefix": "/v1/messages",
                    "methods": ["POST"],
                    "reason": "Approved from iPhone",
                    "channel": "phone-approved"
                }
            ],
            "waitingRoutes": []
        }
        """

        let status = try JSONDecoder().decode(VaultStatus.self, from: Data(json.utf8))
        #expect(status.mode == .unknown("hardware-enclave"))
        #expect(status.mode.rawValue == "hardware-enclave")
        #expect(status.providers.first?.state == .unknown("phone_approval_pending"))
        #expect(status.providers.first?.state.rawValue == "phone_approval_pending")
        #expect(status.routes.first?.channel == .unknown("phone-approved"))
        #expect(status.routes.first?.channel.rawValue == "phone-approved")

        let reencoded = try JSONEncoder().encode(status)
        let roundTripped = try JSONDecoder().decode(VaultStatus.self, from: reencoded)
        #expect(roundTripped == status)
    }

    @Test("round-trips through Codable")
    func roundTripsThroughCodable() throws {
        let original = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            providers: [
                VaultProviderStatus(providerId: "anthropic", state: .protected, detail: "In broker"),
            ],
            routes: [
                VaultRouteStatus(
                    providerId: "anthropic",
                    origin: "https://api.anthropic.com",
                    pathPrefix: "/v1/messages",
                    methods: ["POST"],
                    reason: "Built-in",
                    channel: .builtIn,
                    approvedAt: 1_700_000_000_000,
                    allowPrivate: false
                ),
            ],
            waitingRoutes: [
                VaultWaitingRouteStatus(
                    providerId: "anthropic",
                    origin: "https://gateway.example.com",
                    method: "POST",
                    path: "/v1/messages",
                    approvalCommand: "sudo oppi vault route add --provider anthropic"
                ),
            ]
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(VaultStatus.self, from: data)
        #expect(decoded == original)
    }

    @Test("APIClient.getVaultStatus sends GET /vault/status and decodes 200")
    func apiClientGetVaultStatusDecodes200() async throws {
        let expected = VaultStatus(
            mode: .vault,
            available: true,
            error: nil,
            providers: [
                VaultProviderStatus(providerId: "anthropic", state: .protected, detail: "In broker"),
            ],
            routes: [],
            waitingRoutes: []
        )

        let scope = TestURLProtocol.routeScope { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.path == "/vault/status")
            return try mockJSONResponse(encoding: expected, for: request)
        }
        defer { scope.end() }

        let client = makeTestURLProtocolClient(host: "vault-200.test")
        let actual = try await client.getVaultStatus()
        #expect(actual == expected)
    }

    @Test("APIClient.getVaultStatus returns nil on 404 for an older server")
    func apiClientGetVaultStatusReturnsNilOn404ForOlderServer() async throws {
        let plain404Scope = TestURLProtocol.routeScope { request in
            try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
        }
        let client = makeTestURLProtocolClient(host: "vault-404.test")
        let plainResult = try await client.getVaultStatus()
        plain404Scope.end()
        #expect(plainResult == nil)

        let coded404Scope = TestURLProtocol.routeScope { request in
            try mockJSONResponse(
                status: 404,
                json: #"{"error":"Route not found","code":"route_not_found"}"#,
                for: request
            )
        }
        defer { coded404Scope.end() }
        let codedResult = try await client.getVaultStatus()
        #expect(codedResult == nil)
    }

    @Test("APIClient.getVaultStatus propagates non-404 HTTP errors")
    func apiClientGetVaultStatusPropagatesNon404Errors() async throws {
        let scope = TestURLProtocol.routeScope { request in
            try mockJSONResponse(status: 500, json: #"{"error":"Internal failure"}"#, for: request)
        }
        defer { scope.end() }

        let client = makeTestURLProtocolClient(host: "vault-500.test")
        await #expect(throws: APIError.self) {
            _ = try await client.getVaultStatus()
        }
    }
}
