import Foundation
import Security
import Synchronization
import Testing
@testable import Oppi

@Suite("DeviceProviderAuthHandler", .serialized)
struct DeviceProviderAuthHandlerTests {
    private static let fakeKey = "sk-ant-test-0000"
    private static let replacementFakeKey = "sk-ant-test-9999"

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
            service: "dev.chenda.Oppi.tests.device-provider-auth.\(UUID().uuidString)"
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
            providers: [.anthropicDefault],
            models: [
                ModelInfo(
                    id: "claude-sonnet-4-6",
                    name: "Claude Sonnet 4.6",
                    provider: "anthropic",
                    contextWindow: 200_000,
                    thinkingLevels: [.off, .low, .high]
                ),
            ]
        )
    }

    @Test func statusPutApiKeyAndDeleteLifecycle() async throws {
        let store = makeStore()
        defer { cleanup(store) }

        let changeCount = Mutex(0)
        let handler = DeviceProviderAuthHandler(
            credentialStore: store,
            catalogSource: sampleSource(),
            onCredentialsChanged: { changeCount.withLock { $0 += 1 } }
        )

        struct StatusEnvelope: Decodable { let providers: [ProviderAuthProviderStatus] }
        struct OKEnvelope: Decodable { let ok: Bool }

        // Initially unauthenticated.
        let initial = try #require(await handler.handle(method: "GET", path: "/provider-auth/status"))
        #expect(initial.statusCode == 200)
        let initialProviders = try JSONDecoder().decode(StatusEnvelope.self, from: initial.body).providers
        #expect(initialProviders == [
            ProviderAuthProviderStatus(
                id: "anthropic",
                name: "Anthropic",
                supportsApiKey: true,
                oauth: nil,
                authenticated: false,
                credentialType: nil,
                expiresAt: nil,
                maskedKey: nil,
                destination: DeviceProviderDescriptor.anthropicDefault.destination
            ),
        ])

        // Save API key (with whitespace trimmed).
        let saveBody = try JSONSerialization.data(withJSONObject: [
            "providerId": " anthropic ",
            "key": "  \(Self.fakeKey)  ",
        ])
        let saveResponse = try #require(
            await handler.handle(method: "PUT", path: "/provider-auth/api-key", body: saveBody)
        )
        #expect(saveResponse.statusCode == 200)
        #expect(try JSONDecoder().decode(OKEnvelope.self, from: saveResponse.body).ok)
        #expect(try store.read(for: "anthropic") == .apiKey(Self.fakeKey))
        #expect(changeCount.withLock { $0 } == 1)

        // Status reflects authenticated API key without leaking the key.
        let connected = try #require(await handler.handle(method: "GET", path: "/provider-auth/status"))
        #expect(connected.statusCode == 200)
        let connectedText = String(decoding: connected.body, as: UTF8.self)
        #expect(!connectedText.contains(Self.fakeKey))
        #expect(!connectedText.contains("0000"))

        let connectedProviders = try JSONDecoder().decode(StatusEnvelope.self, from: connected.body).providers
        #expect(connectedProviders == [
            ProviderAuthProviderStatus(
                id: "anthropic",
                name: "Anthropic",
                supportsApiKey: true,
                oauth: nil,
                authenticated: true,
                credentialType: .apiKey,
                expiresAt: nil,
                maskedKey: nil,
                destination: DeviceProviderDescriptor.anthropicDefault.destination
            ),
        ])

        // Replace API key.
        let replaceBody = try JSONSerialization.data(withJSONObject: [
            "providerId": "anthropic",
            "key": Self.replacementFakeKey,
        ])
        let replaceResponse = try #require(
            await handler.handle(method: "PUT", path: "/provider-auth/api-key", body: replaceBody)
        )
        #expect(replaceResponse.statusCode == 200)
        #expect(try store.read(for: "anthropic") == .apiKey(Self.replacementFakeKey))
        #expect(changeCount.withLock { $0 } == 2)

        // Delete credential (sign out).
        let deleteResponse = try #require(
            await handler.handle(method: "DELETE", path: "/provider-auth/anthropic")
        )
        #expect(deleteResponse.statusCode == 200)
        #expect(try JSONDecoder().decode(OKEnvelope.self, from: deleteResponse.body).ok)
        #expect(try store.read(for: "anthropic") == nil)
        #expect(changeCount.withLock { $0 } == 3)

        let afterDelete = try #require(await handler.handle(method: "GET", path: "/provider-auth/status"))
        let afterDeleteProviders = try JSONDecoder().decode(StatusEnvelope.self, from: afterDelete.body).providers
        #expect(afterDeleteProviders.first?.authenticated == false)
        #expect(afterDeleteProviders.first?.credentialType == nil)
    }

    @Test func validationErrorsAndOAuthFlowRoutesNeverLeakSecrets() async throws {
        let store = makeStore()
        defer { cleanup(store) }

        let handler = DeviceProviderAuthHandler(
            credentialStore: store,
            catalogSource: sampleSource()
        )

        // Status ignores a query string.
        let statusWithQuery = try #require(
            await handler.handle(method: "GET", path: "/provider-auth/status?refresh=1")
        )
        #expect(statusWithQuery.statusCode == 200)

        // Nil and empty bodies decode as an empty JSON object, then fail validation.
        for emptyBody in [nil, Data()] {
            let response = try #require(await handler.handle(
                method: "PUT",
                path: "/provider-auth/api-key",
                body: emptyBody
            ))
            #expect(response.statusCode == 400)
            #expect(String(decoding: response.body, as: UTF8.self).contains("providerId is required"))
        }

        // Empty providerId -> 400.
        let missingProvider = try #require(await handler.handle(
            method: "PUT",
            path: "/provider-auth/api-key",
            body: Data(#"{"providerId":" ","key":"sk-ant-test-0000"}"#.utf8)
        ))
        #expect(missingProvider.statusCode == 400)
        #expect(!String(decoding: missingProvider.body, as: UTF8.self).contains(Self.fakeKey))

        // Empty key -> 400.
        let missingKey = try #require(await handler.handle(
            method: "PUT",
            path: "/provider-auth/api-key",
            body: Data(#"{"providerId":"anthropic","key":"  "}"#.utf8)
        ))
        #expect(missingKey.statusCode == 400)

        // Unknown provider -> 404.
        let unknownProvider = try #require(await handler.handle(
            method: "PUT",
            path: "/provider-auth/api-key",
            body: Data(#"{"providerId":"unknown-ai","key":"sk-ant-test-0000"}"#.utf8)
        ))
        #expect(unknownProvider.statusCode == 404)
        #expect(!String(decoding: unknownProvider.body, as: UTF8.self).contains(Self.fakeKey))

        // Malformed JSON containing a secret -> 400 without echoing the payload.
        let malformed = try #require(await handler.handle(
            method: "PUT",
            path: "/provider-auth/api-key",
            body: Data(#"{"providerId":"anthropic","key":"sk-ant-test-0000""#.utf8)
        ))
        #expect(malformed.statusCode == 400)
        #expect(!String(decoding: malformed.body, as: UTF8.self).contains(Self.fakeKey))

        // OAuth flow start validates launchMode and refuses providers without OAuth.
        let badLaunchMode = try #require(await handler.handle(
            method: "POST",
            path: "/provider-auth/flows",
            body: Data(#"{"providerId":"anthropic","launchMode":"bogus"}"#.utf8)
        ))
        #expect(badLaunchMode.statusCode == 400)

        let unsupportedOAuth = try #require(await handler.handle(
            method: "POST",
            path: "/provider-auth/flows",
            body: Data(#"{"providerId":"anthropic","launchMode":"phone_browser"}"#.utf8)
        ))
        #expect(unsupportedOAuth.statusCode == 404)

        // Flow polling / submission / cancel routes answer 404 while no flows exist.
        for (method, path) in [
            ("GET", "/provider-auth/flows/flow-1"),
            ("POST", "/provider-auth/flows/flow-1/prompt-response"),
            ("POST", "/provider-auth/flows/flow-1/manual-code"),
            ("POST", "/provider-auth/flows/flow-1/cancel"),
        ] {
            let flowResponse = try #require(await handler.handle(method: method, path: path, body: Data("{}".utf8)))
            #expect(flowResponse.statusCode == 404, "\(method) \(path)")
        }

        // Unrelated path returns nil so the host can continue routing.
        #expect(await handler.handle(method: "GET", path: "/models") == nil)
        #expect(await handler.handle(method: "GET", path: "/provider-auth/unknown") == nil)
    }

    @Test func apiClientRoundTripOverMountedHandlersWorksUnchanged() async throws {
        let store = makeStore()
        defer { cleanup(store) }

        let source = sampleSource()
        let authHandler = DeviceProviderAuthHandler(credentialStore: store, catalogSource: source)
        let modelCatalog = DeviceModelCatalog(source: source, credentialStore: store)

        let host = "device-host-\(UUID().uuidString.lowercased()).test"
        let scope = TestURLProtocol.routeScope { request in
            guard request.url?.host == host else { throw URLError(.badURL) }
            let method = request.httpMethod ?? "GET"
            let path = request.url?.path ?? "/"
            let body = requestBodyData(from: request)

            let box = Mutex<DeviceHostRouteResponse?>(nil)
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                let response: DeviceHostRouteResponse?
                if let auth = await authHandler.handle(method: method, path: path, body: body) {
                    response = auth
                } else {
                    response = await modelCatalog.handle(method: method, path: path)
                }
                box.withLock { $0 = response }
                done.signal()
            }
            done.wait()

            guard let handled = box.withLock({ $0 }) else { throw URLError(.unsupportedURL) }
            let url = try #require(request.url)
            let http = try #require(HTTPURLResponse(
                url: url,
                statusCode: handled.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": handled.contentType]
            ))
            return (handled.body, http)
        }
        defer { scope.end() }

        let client = makeTestURLProtocolClient(host: host)

        // Before adding key: Anthropic is available, model picker sees no models.
        let beforeStatus = try await client.listProviderAuthStatus()
        #expect(beforeStatus.map(\.id) == ["anthropic"])
        #expect(beforeStatus.first?.authenticated == false)
        #expect(try await client.listModels().isEmpty)

        // Add key through the exact APIClient call the Providers page uses.
        try await client.setProviderAPIKey(providerId: "anthropic", key: Self.fakeKey)

        // Providers page sees connected Anthropic; model picker sees Anthropic models.
        let connectedStatus = try await client.listProviderAuthStatus()
        #expect(connectedStatus.first?.authenticated == true)
        #expect(connectedStatus.first?.credentialType == .apiKey)
        #expect(connectedStatus.first?.maskedKey == nil)

        let models = try await client.listModels()
        #expect(models.map(\.id) == ["anthropic/claude-sonnet-4-6"])
        #expect(models.first?.authKind == "apiKey")

        // Remove key through APIClient; models clear again.
        try await client.removeProviderCredential(providerId: "anthropic")
        let afterStatus = try await client.listProviderAuthStatus()
        #expect(afterStatus.first?.authenticated == false)
        #expect(try await client.listModels().isEmpty)
    }

    @Test func openRouterCredentialChangeFiresPerProviderCallbackAndReportsDestination() async throws {
        let store = makeStore()
        defer { cleanup(store) }

        let events = Mutex<[(String, Bool)]>([])
        let source = StubCatalogSource(
            providers: [.anthropicDefault, .openRouterDefault],
            models: []
        )
        let handler = DeviceProviderAuthHandler(
            credentialStore: store,
            catalogSource: source,
            onProviderCredentialChanged: { providerId, hasCredential in
                events.withLock { $0.append((providerId, hasCredential)) }
            }
        )

        let statuses = try await handler.listStatus()
        #expect(statuses.map(\.id) == ["anthropic", "openrouter"])
        let openRouter = try #require(statuses.first { $0.id == "openrouter" })
        #expect(openRouter.destination == ModelDestination(
            kind: .cloud,
            name: "OpenRouter",
            forwardsTo: .modelHost
        ))

        try await handler.setAPIKey(providerId: "openrouter", key: "sk-or-v1-test-key")
        try await handler.removeCredential(providerId: "openrouter")
        let recorded = events.withLock { $0 }
        #expect(recorded.count == 2)
        #expect(recorded[0] == ("openrouter", true))
        #expect(recorded[1] == ("openrouter", false))
    }

    private func requestBodyData(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return nil
        }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
