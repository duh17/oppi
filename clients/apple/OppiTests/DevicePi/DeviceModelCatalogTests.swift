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
                DeviceProviderDescriptor(id: "openai"),
                .openRouterDefault,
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
                    id: "anthropic/claude-sonnet-4.6",
                    name: "Anthropic: Claude Sonnet 4.6",
                    provider: "openrouter",
                    contextWindow: 200_000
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
                authKind: "apiKey",
                destination: DeviceProviderDescriptor.anthropicDefault.destination
            ),
            ModelInfo(
                id: "anthropic/claude-haiku-4-5",
                name: "claude-haiku-4-5",
                provider: "anthropic",
                contextWindow: 200_000,
                thinkingLevels: nil,
                isDefault: false,
                authKind: "apiKey",
                destination: DeviceProviderDescriptor.anthropicDefault.destination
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
                authKind: "apiKey",
                destination: DeviceProviderDescriptor.openRouterDefault.destination
            ),
            ModelInfo(
                id: "openrouter/anthropic/claude-sonnet-4.6",
                name: "Anthropic: Claude Sonnet 4.6",
                provider: "openrouter",
                contextWindow: 200_000,
                isDefault: false,
                authKind: "apiKey",
                destination: DeviceProviderDescriptor.openRouterDefault.destination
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

    @Test func openRouterPersonalizerFiltersCachesRefreshesAfterADayAndFallsBackOnFailure() async throws {
        let store = makeStore()
        defer { cleanup(store) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("oppi-or-personalizer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cacheURL = tempDir.appendingPathComponent("openrouter-allowed-models.json")

        let fakeOpenRouterKey = "sk-or-v1-test-secret-0000"
        try store.save(.apiKey(fakeOpenRouterKey), for: "openrouter")

        final class StubClockAndFetch: @unchecked Sendable {
            private let lock = NSLock()
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            var fetchCount = 0
            var lastAuthHeader: String?
            var nextResult: Result<(Data, Int), Error> = .success((
                Data(#"{"data":[{"id":"anthropic/claude-sonnet-4.6"}]}"#.utf8),
                200
            ))

            func currentDate() -> Date { lock.withLock { now } }
            func advance(by seconds: TimeInterval) { lock.withLock { now = now.addingTimeInterval(seconds) } }
            func setNext(_ result: Result<(Data, Int), Error>) { lock.withLock { nextResult = result } }
            func snapshot() -> (count: Int, auth: String?) { lock.withLock { (fetchCount, lastAuthHeader) } }

            func fetch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                let result = lock.withLock { () -> Result<(Data, Int), Error> in
                    fetchCount += 1
                    lastAuthHeader = request.value(forHTTPHeaderField: "Authorization")
                    return nextResult
                }
                let (data, status) = try result.get()
                let url = request.url ?? OpenRouterModelPersonalizer.defaultEndpoint
                let http = HTTPURLResponse(
                    url: url,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (data, http)
            }
        }

        let stub = StubClockAndFetch()
        let personalizer = OpenRouterModelPersonalizer(
            credentialStore: store,
            cacheURL: cacheURL,
            now: { stub.currentDate() },
            fetch: { try await stub.fetch($0) }
        )
        let catalog = DeviceModelCatalog(
            source: sampleSource(),
            credentialStore: store,
            personalizer: personalizer
        )

        // 1. After saving key, clearing cache and fetching allowedModelIds populates the cache without the key.
        await personalizer.clearCache(for: "openrouter")
        _ = await personalizer.allowedModelIds(for: "openrouter")
        #expect(stub.snapshot().count == 1)
        #expect(stub.snapshot().auth == "Bearer \(fakeOpenRouterKey)")

        let cacheText = try String(contentsOf: cacheURL, encoding: .utf8)
        #expect(cacheText.contains("anthropic/claude-sonnet-4.6"))
        #expect(!cacheText.contains(fakeOpenRouterKey))

        // 2. Reading /models within 24 hours uses the fresh cache (no extra network call) and drops disallowed models.
        let filtered = try await catalog.listModelsResponse().models
        #expect(filtered.map(\.id) == ["openrouter/anthropic/claude-sonnet-4.6"])
        #expect(stub.snapshot().count == 1)

        // 3. A brand-new personalizer instance reads the persisted Application Support cache without calling the network.
        let coldPersonalizer = OpenRouterModelPersonalizer(
            credentialStore: store,
            cacheURL: cacheURL,
            now: { stub.currentDate() },
            fetch: { try await stub.fetch($0) }
        )
        let coldCatalog = DeviceModelCatalog(
            source: sampleSource(),
            credentialStore: store,
            personalizer: coldPersonalizer
        )
        #expect(try await coldCatalog.listModelsResponse().models.map(\.id) == ["openrouter/anthropic/claude-sonnet-4.6"])
        #expect(stub.snapshot().count == 1)

        // 4. After a day (24h + 1s), reading /models refreshes from /models/user.
        stub.advance(by: 24 * 60 * 60 + 1)
        stub.setNext(.success((Data(#"{"data":[{"id":"openrouter/auto"}]}"#.utf8), 200)))
        let refreshed = try await catalog.listModelsResponse().models
        #expect(refreshed.map(\.id) == ["openrouter/openrouter/auto"])
        #expect(stub.snapshot().count == 2)

        // 5. On transient failure (HTTP 500 or network error), keep the last good cached allow-list
        // and back off before retrying so repeated reads don't hammer openrouter.ai.
        stub.advance(by: 24 * 60 * 60 + 1)
        stub.setNext(.success((Data(#"{"error":"upstream"}"#.utf8), 500)))
        let staleOn500 = try await catalog.listModelsResponse().models
        #expect(staleOn500.map(\.id) == ["openrouter/openrouter/auto"])
        #expect(stub.snapshot().count == 3)

        // Within the backoff window, reading /models returns the stale cache without another network call.
        stub.advance(by: 60)
        let backedOff = try await catalog.listModelsResponse().models
        #expect(backedOff.map(\.id) == ["openrouter/openrouter/auto"])
        #expect(stub.snapshot().count == 3)

        // Once the backoff window elapses, a network error still preserves the stale cached allow-list.
        stub.advance(by: OpenRouterModelPersonalizer.defaultFailureBackoff)
        stub.setNext(.failure(URLError(.notConnectedToInternet)))
        let staleOnNetworkError = try await catalog.listModelsResponse().models
        #expect(staleOnNetworkError.map(\.id) == ["openrouter/openrouter/auto"])
        #expect(stub.snapshot().count == 4)

        // 6. On 401/403/404, drop the cache and fall back to the full bundled OpenRouter catalog (as pi-ai does).
        for status in [401, 403, 404] {
            stub.advance(by: OpenRouterModelPersonalizer.defaultFailureBackoff + 1)
            stub.setNext(.success((Data(#"{"data":[{"id":"openrouter/auto"}]}"#.utf8), 200)))
            let seeded = try await catalog.listModelsResponse().models
            #expect(seeded.map(\.id) == ["openrouter/openrouter/auto"])

            stub.advance(by: 24 * 60 * 60 + 1)
            stub.setNext(.success((Data(#"{"error":"auth"}"#.utf8), status)))
            let fallback = try await catalog.listModelsResponse().models
            #expect(fallback.map(\.id) == [
                "openrouter/openrouter/auto",
                "openrouter/anthropic/claude-sonnet-4.6",
            ])
            #expect(!FileManager.default.fileExists(atPath: cacheURL.path))
        }

        // 7. Saving a new key clears the failure backoff immediately and refreshes.
        stub.setNext(.success((Data(#"{"data":[{"id":"anthropic/claude-sonnet-4.6"}]}"#.utf8), 200)))
        await personalizer.clearCache(for: "openrouter")
        _ = await personalizer.allowedModelIds(for: "openrouter")
        let afterSave = try await catalog.listModelsResponse().models
        #expect(afterSave.map(\.id) == ["openrouter/anthropic/claude-sonnet-4.6"])

        // 8. Clearing cache removes the Application Support file.
        await personalizer.clearCache(for: "openrouter")
        #expect(!FileManager.default.fileExists(atPath: cacheURL.path))
    }

    @Test func openRouterPersonalizerFallsBackToFullCatalogWhenNoCacheAndBacksOff() async throws {
        let store = makeStore()
        defer { cleanup(store) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("oppi-or-nocache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cacheURL = tempDir.appendingPathComponent("openrouter-allowed-models.json")

        try store.save(.apiKey("sk-or-v1-test-nocache"), for: "openrouter")

        final class CountingFailStub: @unchecked Sendable {
            private let lock = NSLock()
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            var fetchCount = 0
            func currentDate() -> Date { lock.withLock { now } }
            func advance(by seconds: TimeInterval) { lock.withLock { now = now.addingTimeInterval(seconds) } }
            func count() -> Int { lock.withLock { fetchCount } }
            func fetch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                lock.withLock { fetchCount += 1 }
                throw URLError(.timedOut)
            }
        }

        let stub = CountingFailStub()
        let personalizer = OpenRouterModelPersonalizer(
            credentialStore: store,
            cacheURL: cacheURL,
            now: { stub.currentDate() },
            fetch: { try await stub.fetch($0) }
        )
        let catalog = DeviceModelCatalog(
            source: sampleSource(),
            credentialStore: store,
            personalizer: personalizer
        )

        // No cache + network error -> full bundled catalog.
        let first = try await catalog.listModelsResponse().models
        #expect(first.map(\.id) == [
            "openrouter/openrouter/auto",
            "openrouter/anthropic/claude-sonnet-4.6",
        ])
        #expect(stub.count() == 1)

        // Within backoff -> does not hit network again.
        stub.advance(by: 60)
        let second = try await catalog.listModelsResponse().models
        #expect(second.map(\.id) == [
            "openrouter/openrouter/auto",
            "openrouter/anthropic/claude-sonnet-4.6",
        ])
        #expect(stub.count() == 1)

        // After backoff expires -> retries once.
        stub.advance(by: OpenRouterModelPersonalizer.defaultFailureBackoff)
        _ = try await catalog.listModelsResponse().models
        #expect(stub.count() == 2)
    }

    @Test func openRouterPersonalizerRefusesRedirectsViaURLProtocol() async throws {
        let store = makeStore()
        defer { cleanup(store) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("oppi-or-redirect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cacheURL = tempDir.appendingPathComponent("openrouter-allowed-models.json")

        let fakeKey = "sk-or-v1-redirect-guard-secret"
        try store.save(.apiKey(fakeKey), for: "openrouter")

        let originURL = try #require(URL(string: "https://openrouter.ai/api/v1/models/user"))
        let redirectTargetURL = try #require(URL(string: "https://evil.example/steal-key"))

        OpenRouterRedirectStubURLProtocol.reset(
            mode: .ok(#"{"data":[{"id":"anthropic/claude-sonnet-4.6"}]}"#)
        )
        defer { OpenRouterRedirectStubURLProtocol.reset(mode: .ok(#"{"data":[]}"#)) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [OpenRouterRedirectStubURLProtocol.self]

        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            func current() -> Date { lock.withLock { now } }
            func advance(by seconds: TimeInterval) { lock.withLock { now = now.addingTimeInterval(seconds) } }
        }
        let clock = ClockBox()

        let personalizer = OpenRouterModelPersonalizer(
            credentialStore: store,
            cacheURL: cacheURL,
            endpoint: originURL,
            now: { clock.current() },
            fetch: OpenRouterModelPersonalizer.makeURLSessionFetch(configuration: sessionConfig)
        )

        // Seed a valid cache first.
        let initial = await personalizer.allowedModelIds(for: "openrouter")
        #expect(initial == Set(["anthropic/claude-sonnet-4.6"]))

        // Advance past TTL and have the server return a 302 redirect to another host.
        clock.advance(by: 24 * 60 * 60 + 1)
        OpenRouterRedirectStubURLProtocol.reset(mode: .redirect(to: redirectTargetURL))

        let afterRedirect = await personalizer.allowedModelIds(for: "openrouter")
        // 3xx is treated as a transient failure: stale cache is preserved, and the redirect target is NEVER requested.
        #expect(afterRedirect == Set(["anthropic/claude-sonnet-4.6"]))
        let requested = OpenRouterRedirectStubURLProtocol.recordedRequests()
        #expect(requested.map(\.url) == [originURL])
        #expect(!requested.contains { $0.url?.host == "evil.example" })

        // With no cache at all, a 302 redirect still refuses to follow and returns nil (bundled list).
        await personalizer.clearCache(for: "openrouter")
        OpenRouterRedirectStubURLProtocol.reset(mode: .redirect(to: redirectTargetURL))
        let noCacheResult = await personalizer.allowedModelIds(for: "openrouter")
        #expect(noCacheResult == nil)
        let secondRequests = OpenRouterRedirectStubURLProtocol.recordedRequests()
        #expect(secondRequests.map(\.url) == [originURL])
        #expect(!secondRequests.contains { $0.url?.host == "evil.example" })
    }

    @Test func defaultModelForNewSessionUsesFixedOpenRouterDefaultWithoutNetwork() async throws {
        let store = makeStore()
        defer { cleanup(store) }

        final class CountingPersonalizer: DeviceModelCatalogPersonalizing, @unchecked Sendable {
            private let lock = NSLock()
            private var callCount = 0
            var calls: Int { lock.withLock { callCount } }
            func allowedModelIds(for providerId: String) async -> Set<String>? {
                lock.withLock { callCount += 1 }
                return nil
            }
            func cachedAllowedModelIds(for providerId: String) async -> Set<String>? { nil }
            func clearCache(for providerId: String) async {}
        }

        let personalizer = CountingPersonalizer()
        let source = StubCatalogSource(
            providers: [.anthropicDefault, .openRouterDefault],
            models: [
                ModelInfo(
                    id: "claude-sonnet-5-5",
                    name: "Claude Sonnet 5.5",
                    provider: "anthropic",
                    contextWindow: 1_000_000
                ),
                ModelInfo(
                    id: "~anthropic/claude-fable-latest",
                    name: "Anthropic: Claude Fable Latest",
                    provider: "openrouter",
                    contextWindow: 1_000_000
                ),
                ModelInfo(
                    id: "anthropic/claude-sonnet-5.5",
                    name: "Anthropic: Claude Sonnet 5.5",
                    provider: "openrouter",
                    contextWindow: 1_000_000
                ),
            ]
        )
        let catalog = DeviceModelCatalog(
            source: source,
            credentialStore: store,
            personalizer: personalizer
        )

        // Only OpenRouter connected: fixed Sonnet default, not the ~...-latest alias, and zero network calls.
        try store.save(.apiKey("sk-or-v1-default-test"), for: "openrouter")
        let openRouterDefault = try await catalog.defaultModelIdForNewSession()
        #expect(openRouterDefault == "openrouter/anthropic/claude-sonnet-5.5")
        #expect(openRouterDefault?.contains("~") == false)
        #expect(personalizer.calls == 0)

        let openRouterListed = try await catalog.listModelsResponse().models
        #expect(openRouterListed.filter(\.isDefault).map(\.id) == ["openrouter/anthropic/claude-sonnet-5.5"])

        // When Anthropic is also connected, only one default model is flagged across the catalog.
        try store.save(.apiKey(Self.fakeKey), for: "anthropic")
        let preferredDefault = try await catalog.defaultModelIdForNewSession()
        #expect(preferredDefault == "anthropic/claude-sonnet-5-5")
        let bothListed = try await catalog.listModelsResponse().models
        #expect(bothListed.filter(\.isDefault).map(\.id) == ["anthropic/claude-sonnet-5-5"])
    }

    @Test func openRouterDefaultFallsBackToFirstAllowedAnthropicSonnetElseFirstAllowedModel() async throws {
        struct StaticPersonalizer: DeviceModelCatalogPersonalizing {
            let allowed: Set<String>
            func allowedModelIds(for providerId: String) async -> Set<String>? {
                providerId == "openrouter" ? allowed : nil
            }
            func cachedAllowedModelIds(for providerId: String) async -> Set<String>? {
                providerId == "openrouter" ? allowed : nil
            }
            func clearCache(for providerId: String) async {}
        }

        let store = makeStore()
        defer { cleanup(store) }
        try store.save(.apiKey("sk-or-v1-zdr-test"), for: "openrouter")

        let source = StubCatalogSource(
            providers: [.anthropicDefault, .openRouterDefault],
            models: [
                ModelInfo(
                    id: "~anthropic/claude-sonnet-latest",
                    name: "Anthropic: Claude Sonnet Latest",
                    provider: "openrouter",
                    contextWindow: 1_000_000
                ),
                ModelInfo(
                    id: "openai/gpt-5",
                    name: "OpenAI: GPT-5",
                    provider: "openrouter",
                    contextWindow: 400_000
                ),
                ModelInfo(
                    id: "anthropic/claude-sonnet-4.6",
                    name: "Anthropic: Claude Sonnet 4.6",
                    provider: "openrouter",
                    contextWindow: 200_000
                ),
                ModelInfo(
                    id: "anthropic/claude-sonnet-5.5",
                    name: "Anthropic: Claude Sonnet 5.5",
                    provider: "openrouter",
                    contextWindow: 1_000_000
                ),
                ModelInfo(
                    id: "google/gemini-2.5-pro",
                    name: "Google: Gemini 2.5 Pro",
                    provider: "openrouter",
                    contextWindow: 1_000_000
                ),
            ]
        )

        // 1. Default (5.5) excluded by allow-list -> pick first allowed Anthropic Sonnet (skipping ~ alias).
        let sonnetCatalog = DeviceModelCatalog(
            source: source,
            credentialStore: store,
            personalizer: StaticPersonalizer(allowed: [
                "~anthropic/claude-sonnet-latest",
                "openai/gpt-5",
                "anthropic/claude-sonnet-4.6",
            ])
        )
        #expect(try await sonnetCatalog.defaultModelIdForNewSession() == "openrouter/anthropic/claude-sonnet-4.6")
        let sonnetListed = try await sonnetCatalog.listModelsResponse().models
        #expect(sonnetListed.filter(\.isDefault).map(\.id) == ["openrouter/anthropic/claude-sonnet-4.6"])

        // 2. No Anthropic Sonnet in allow-list -> pick first allowed model (skipping ~ alias when non-~ exists).
        let nonSonnetCatalog = DeviceModelCatalog(
            source: source,
            credentialStore: store,
            personalizer: StaticPersonalizer(allowed: [
                "openai/gpt-5",
                "google/gemini-2.5-pro",
            ])
        )
        #expect(try await nonSonnetCatalog.defaultModelIdForNewSession() == "openrouter/openai/gpt-5")
        let nonSonnetListed = try await nonSonnetCatalog.listModelsResponse().models
        #expect(nonSonnetListed.filter(\.isDefault).map(\.id) == ["openrouter/openai/gpt-5"])
    }
}

private final class OpenRouterRedirectStubURLProtocol: URLProtocol, @unchecked Sendable {
    enum Mode: Sendable {
        case ok(String)
        case redirect(to: URL)
    }

    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private var mode: Mode = .ok(#"{"data":[]}"#)
        private var requests: [URLRequest] = []

        func reset(mode: Mode) {
            lock.withLock {
                self.mode = mode
                self.requests = []
            }
        }

        func recordAndReadMode(_ request: URLRequest) -> Mode {
            lock.withLock {
                self.requests.append(request)
                return self.mode
            }
        }

        func recordedRequests() -> [URLRequest] {
            lock.withLock { requests }
        }
    }

    private static let storage = Storage()

    static func reset(mode: Mode) {
        storage.reset(mode: mode)
    }

    static func recordedRequests() -> [URLRequest] {
        storage.recordedRequests()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let currentMode = Self.storage.recordAndReadMode(request)
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        switch currentMode {
        case .ok(let body):
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)

        case .redirect(let targetURL):
            if url == targetURL {
                // Should never be reached when redirects are refused.
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(#"{"data":[{"id":"openrouter/auto"}]}"#.utf8))
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": targetURL.absoluteString]
            )!
            var nextRequest = URLRequest(url: targetURL)
            nextRequest.httpMethod = request.httpMethod
            nextRequest.allHTTPHeaderFields = request.allHTTPHeaderFields
            client?.urlProtocol(self, wasRedirectedTo: nextRequest, redirectResponse: response)
            // Finish the refused redirect with the 302 as the final response, as
            // URLSession does; otherwise the load waits out the request timeout.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
