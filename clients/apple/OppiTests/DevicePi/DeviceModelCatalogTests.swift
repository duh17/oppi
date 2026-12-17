import Foundation
import Security
import Testing
@testable import Oppi

@Suite("DeviceModelCatalog", .serialized)
struct DeviceModelCatalogTests {
    private static let fakeKey = "sk-ant-test-0000"
    private static let fakeOAuthAccess = "oauth-access-test-0000"
    private static let fakeOAuthRefresh = "oauth-refresh-test-0000"

    private struct StubCatalogSource: DeviceModelCatalogSource {
        let providers: [DeviceProviderDescriptor]
        let models: [ModelInfo]

        func supportedProviders() async throws -> [DeviceProviderDescriptor] {
            providers
        }

        func catalogModels() async throws -> [ModelInfo] {
            models
        }
    }

    private func makeStore() -> KeychainDeviceProviderCredentialStore {
        KeychainDeviceProviderCredentialStore(
            service: "dev.chenda.Oppi.tests.device-catalog.\(UUID().uuidString)"
        )
    }

    private func cleanup(_ store: KeychainDeviceProviderCredentialStore) {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: store.service,
            kSecAttrSynchronizable as String: false,
        ] as CFDictionary)
    }

    private func sampleSource() -> StubCatalogSource {
        StubCatalogSource(
            providers: [
                .anthropicDefault,
                DeviceProviderDescriptor(id: "openai", name: "OpenAI", supportsApiKey: true, oauth: nil),
                DeviceProviderDescriptor(id: "openrouter", name: "OpenRouter", supportsApiKey: true, oauth: nil),
            ],
            models: [
                ModelInfo(
                    id: "claude-sonnet-4-6",
                    name: "Claude Sonnet 4.6",
                    provider: "anthropic",
                    contextWindow: 200_000,
                    thinkingLevels: [.off, .low, .medium, .high]
                ),
                // Source ids are provider-local even when they contain a slash.
                ModelInfo(
                    id: "openrouter/auto",
                    name: "OpenRouter Auto",
                    provider: "openrouter",
                    contextWindow: 1_000_000
                ),
                ModelInfo(
                    id: "claude-haiku-4-5",
                    name: "",
                    provider: "anthropic",
                    contextWindow: 0
                ),
                ModelInfo(
                    id: "gpt-5",
                    name: "GPT-5",
                    provider: "openai",
                    contextWindow: 400_000
                ),
            ]
        )
    }

    @Test func emptyWhenNoCredentialsStored() async throws {
        let store = makeStore()
        defer { cleanup(store) }

        let catalog = DeviceModelCatalog(source: sampleSource(), credentialStore: store)
        let response = try await catalog.listModelsResponse()
        #expect(response.models.isEmpty)
    }

    @Test func filtersToAuthenticatedProvidersCanonicalizesAndSetsAuthKind() async throws {
        let store = makeStore()
        defer { cleanup(store) }

        try store.save(.apiKey(Self.fakeKey), for: "anthropic")

        let catalog = DeviceModelCatalog(
            source: sampleSource(),
            credentialStore: store,
            defaultModel: { DeviceDefaultModelRef(provider: "anthropic", modelId: "claude-sonnet-4-6") }
        )

        let apiKeyModels = try await catalog.listModelsResponse().models
        #expect(apiKeyModels == [
            ModelInfo(
                id: "anthropic/claude-sonnet-4-6",
                name: "Claude Sonnet 4.6",
                provider: "anthropic",
                contextWindow: 200_000,
                thinkingLevels: [.off, .low, .medium, .high],
                isDefault: true,
                authKind: "apiKey"
            ),
            ModelInfo(
                id: "anthropic/claude-haiku-4-5",
                name: "claude-haiku-4-5",
                provider: "anthropic",
                contextWindow: 200_000,
                thinkingLevels: nil,
                isDefault: false,
                authKind: "apiKey"
            ),
        ])

        // Replacing with an OAuth credential switches authKind to "subscription".
        try store.save(
            .oauth(.init(access: Self.fakeOAuthAccess, refresh: Self.fakeOAuthRefresh, expires: 1_800_000_000_000)),
            for: "anthropic"
        )
        let oauthModels = try await catalog.listModelsResponse().models
        #expect(oauthModels.map(\.authKind) == ["subscription", "subscription"])
    }

    @Test func providerLocalIdWithSlashIsAlwaysPrefixedWithProvider() async throws {
        let store = makeStore()
        defer { cleanup(store) }

        try store.save(.apiKey(Self.fakeKey), for: "openrouter")

        let catalog = DeviceModelCatalog(source: sampleSource(), credentialStore: store)
        let models = try await catalog.listModelsResponse().models
        #expect(models == [
            ModelInfo(
                id: "openrouter/openrouter/auto",
                name: "OpenRouter Auto",
                provider: "openrouter",
                contextWindow: 1_000_000,
                isDefault: false,
                authKind: "apiKey"
            ),
        ])
    }

    @Test func httpHandlerServesModelsRouteAndIgnoresOtherPaths() async throws {
        let store = makeStore()
        defer { cleanup(store) }

        try store.save(.apiKey(Self.fakeKey), for: "anthropic")
        let catalog = DeviceModelCatalog(source: sampleSource(), credentialStore: store)

        #expect(await catalog.handle(method: "POST", path: "/models") == nil)
        #expect(await catalog.handle(method: "GET", path: "/provider-auth/status") == nil)

        let response = try #require(await catalog.handle(method: "GET", path: "/models?refresh=1"))
        #expect(response.statusCode == 200)
        #expect(response.contentType == "application/json")

        let decoded = try JSONDecoder().decode(DeviceModelsResponse.self, from: response.body)
        #expect(decoded.models.map(\.id) == [
            "anthropic/claude-sonnet-4-6",
            "anthropic/claude-haiku-4-5",
        ])

        let bodyText = String(decoding: response.body, as: UTF8.self)
        #expect(!bodyText.contains(Self.fakeKey))
    }
}
