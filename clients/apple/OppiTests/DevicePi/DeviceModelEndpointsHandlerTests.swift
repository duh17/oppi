import Foundation
import PiDeviceKit
import Testing
@testable import Oppi

@Suite("Device model endpoints store and handler")
struct DeviceModelEndpointsHandlerTests {
    // MARK: - Store persistence & secret isolation

    @Test func fileStorePersistsAtomicallyAndNeverWritesKeys() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("oppi-endpoints-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("model-endpoints.json")

        let store = FileDeviceModelEndpointStore(fileURL: fileURL)
        #expect(store.list().isEmpty)

        let endpoint = StoredModelEndpoint(
            id: "mac-studio-omlx",
            name: "Mac Studio oMLX",
            api: .openAICompletions,
            baseUrl: "https://mac-studio.example.ts.net:8444/v1",
            models: [
                ModelEndpointModel(id: "qwen4-35b-a3b", name: "Qwen4 35B A3B", contextWindow: 131_072, reasoning: true),
            ],
            compat: [
                "thinkingFormat": .string("chat-template"),
                "maxTokensField": .string("max_tokens"),
            ]
        )
        try store.upsert(endpoint)

        // Reload from disk in a brand-new instance.
        let reloaded = FileDeviceModelEndpointStore(fileURL: fileURL)
        #expect(reloaded.list() == [endpoint])
        #expect(reloaded.get(id: "mac-studio-omlx") == endpoint)

        let rawText = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(!rawText.contains("apiKey"))
        #expect(!rawText.contains("sk-"))

        #expect(try reloaded.delete(id: "mac-studio-omlx") == true)
        #expect(try reloaded.delete(id: "mac-studio-omlx") == false)
        let afterDelete = FileDeviceModelEndpointStore(fileURL: fileURL)
        #expect(afterDelete.list().isEmpty)
    }

    // MARK: - Route CRUD, D2 host policy, compat validation, Keychain isolation

    @Test func putGetDeleteLifecycleAndKeychainCleanup() async throws {
        let store = InMemoryDeviceModelEndpointStore()
        let credentials = TestCredentialStore()
        let changeCount = CounterBox()
        let handler = DeviceModelEndpointsHandler(
            endpointStore: store,
            credentialStore: credentials,
            onEndpointsChanged: { _ in changeCount.increment() }
        )

        // PUT creates a Tailscale MagicDNS endpoint (network destination).
        let putBody = try JSONEncoder().encode(PutModelEndpointRequest(
            name: "Mac Studio oMLX",
            api: .openAICompletions,
            baseUrl: "https://mac-studio.example.ts.net:8444/v1/",
            models: [ModelEndpointModel(id: "qwen4-35b-a3b")],
            compat: ["thinkingFormat": .string("chat-template"), "maxTokensField": .string("max_tokens")]
        ))
        let putRes = try #require(await handler.handle(method: "PUT", path: "/model-endpoints/mac-studio-omlx", body: putBody))
        #expect(putRes.statusCode == 200)
        let saved = try JSONDecoder().decode(ModelEndpointResponse.self, from: putRes.body).endpoint
        #expect(saved.id == "mac-studio-omlx")
        #expect(saved.baseUrl == "https://mac-studio.example.ts.net:8444/v1")
        #expect(saved.hasApiKey == false)
        #expect(saved.destination == ModelDestination(kind: .network, name: "mac-studio.example.ts.net"))
        #expect(changeCount.value == 1)

        // Save a key through the credential store (simulating PUT /provider-auth/api-key).
        try credentials.save(.apiKey("sk-secret-omlx"), for: "mac-studio-omlx")

        // GET reflects hasApiKey == true without leaking the secret.
        let getRes = try #require(await handler.handle(method: "GET", path: "/model-endpoints"))
        #expect(getRes.statusCode == 200)
        #expect(!String(decoding: getRes.body, as: UTF8.self).contains("sk-secret-omlx"))
        let listed = try JSONDecoder().decode(ModelEndpointsListResponse.self, from: getRes.body).endpoints
        #expect(listed.count == 1)
        #expect(listed[0].hasApiKey == true)
        #expect(listed[0].destination == ModelDestination(kind: .network, name: "mac-studio.example.ts.net"))

        // DELETE removes both config and Keychain credential.
        let delRes = try #require(await handler.handle(method: "DELETE", path: "/model-endpoints/mac-studio-omlx"))
        #expect(delRes.statusCode == 200)
        #expect(store.list().isEmpty)
        #expect(try credentials.read(for: "mac-studio-omlx") == nil)
        #expect(changeCount.value == 2)

        // Deleting again returns 404.
        let missingDel = try #require(await handler.handle(method: "DELETE", path: "/model-endpoints/mac-studio-omlx"))
        #expect(missingDel.statusCode == 404)
    }

    @Test func putDeletesStoredKeyOnHostChangeAndKeepsKeyOnSameHost() async throws {
        let store = InMemoryDeviceModelEndpointStore()
        let credentials = TestCredentialStore()
        let keyPresentAtCallback = LockBox<Bool?>(nil)
        let handler = DeviceModelEndpointsHandler(
            endpointStore: store,
            credentialStore: credentials,
            onEndpointsChanged: { _ in
                let present = (try? credentials.read(for: "omlx")) != nil
                keyPresentAtCallback.set(present)
            }
        )

        // Initial save at 100.64.1.2 + API key.
        let initialBody = try JSONEncoder().encode(PutModelEndpointRequest(
            name: "Mac Studio oMLX",
            api: .openAICompletions,
            baseUrl: "http://100.64.1.2:8444/v1",
            models: [ModelEndpointModel(id: "qwen4")]
        ))
        let initialRes = try #require(await handler.handle(method: "PUT", path: "/model-endpoints/omlx", body: initialBody))
        #expect(initialRes.statusCode == 200)
        try credentials.save(.apiKey("sk-old-tailscale-key"), for: "omlx")

        // Path-only edit on the same host keeps the stored key.
        let sameHostBody = try JSONEncoder().encode(PutModelEndpointRequest(
            name: "Mac Studio oMLX",
            api: .openAICompletions,
            baseUrl: "http://100.64.1.2:8444/v2",
            models: [ModelEndpointModel(id: "qwen4")]
        ))
        let sameHostRes = try #require(await handler.handle(method: "PUT", path: "/model-endpoints/omlx", body: sameHostBody))
        #expect(sameHostRes.statusCode == 200)
        let sameHostSaved = try JSONDecoder().decode(ModelEndpointResponse.self, from: sameHostRes.body).endpoint
        #expect(sameHostSaved.hasApiKey == true)
        #expect(try credentials.read(for: "omlx") == .apiKey("sk-old-tailscale-key"))
        #expect(keyPresentAtCallback.value == true)

        // Changing host deletes the stored key before notifying open runtimes.
        let newHostBody = try JSONEncoder().encode(PutModelEndpointRequest(
            name: "Cloud Proxy",
            api: .openAICompletions,
            baseUrl: "https://api.some-cloud.example/v1",
            models: [ModelEndpointModel(id: "qwen4")]
        ))
        let newHostRes = try #require(await handler.handle(method: "PUT", path: "/model-endpoints/omlx", body: newHostBody))
        #expect(newHostRes.statusCode == 200)
        let newHostSaved = try JSONDecoder().decode(ModelEndpointResponse.self, from: newHostRes.body).endpoint
        #expect(newHostSaved.hasApiKey == false)
        #expect(try credentials.read(for: "omlx") == nil)
        #expect(keyPresentAtCallback.value == false)
    }

    @Test func putRefusesDisallowedHTTPURLsAndReservedIdsAndInvalidCompat() async throws {
        let store = InMemoryDeviceModelEndpointStore()
        let credentials = TestCredentialStore()
        let handler = DeviceModelEndpointsHandler(endpointStore: store, credentialStore: credentials)

        // D2: plain http refused for RFC 1918, link-local, .local, short name, MagicDNS, public.
        for disallowed in [
            "http://192.168.1.20:8444/v1",
            "http://10.0.0.5:8444/v1",
            "http://169.254.1.2:8444/v1",
            "http://mac-studio.local:8444/v1",
            "http://mac-studio:8444/v1",
            "http://mac-studio.example.ts.net:8444/v1",
            "http://api.example.com/v1",
        ] {
            let body = try JSONEncoder().encode(PutModelEndpointRequest(
                name: "Test",
                api: .openAICompletions,
                baseUrl: disallowed,
                models: [ModelEndpointModel(id: "m1")]
            ))
            let res = try #require(await handler.handle(method: "PUT", path: "/model-endpoints/test-ep", body: body))
            #expect(res.statusCode == 400, "Expected 400 for \(disallowed)")
            struct ErrorBody: Decodable { let error: String }
            let errorMessage = try JSONDecoder().decode(ErrorBody.self, from: res.body).error
            #expect(errorMessage.contains("https://") && errorMessage.contains("Tailscale"), "Expected clear guidance for \(disallowed): \(errorMessage)")
        }

        // D2: plain http allowed for Tailscale IP literals and loopback.
        for (id, allowed, expectedHost) in [
            ("ts-v4", "http://100.64.1.2:8444/v1", "100.64.1.2"),
            ("ts-v6", "http://[fd7a:115c:a1e0::1]:8444/v1", "fd7a:115c:a1e0::1"),
            ("loop", "http://127.0.0.1:8444/v1", "127.0.0.1"),
        ] {
            let body = try JSONEncoder().encode(PutModelEndpointRequest(
                name: id,
                api: .openAICompletions,
                baseUrl: allowed,
                models: [ModelEndpointModel(id: "m1")]
            ))
            let res = try #require(await handler.handle(method: "PUT", path: "/model-endpoints/\(id)", body: body))
            #expect(res.statusCode == 200, "Expected 200 for \(allowed)")
            let ep = try JSONDecoder().decode(ModelEndpointResponse.self, from: res.body).endpoint
            #expect(ep.destination == ModelDestination(kind: .network, name: expectedHost))
        }

        // Public https gets cloud destination.
        let cloudBody = try JSONEncoder().encode(PutModelEndpointRequest(
            name: "Cloud Proxy",
            api: .anthropicMessages,
            baseUrl: "https://api.example.com/v1",
            models: [ModelEndpointModel(id: "claude-1")]
        ))
        let cloudRes = try #require(await handler.handle(method: "PUT", path: "/model-endpoints/cloud-proxy", body: cloudBody))
        #expect(cloudRes.statusCode == 200)
        let cloudEp = try JSONDecoder().decode(ModelEndpointResponse.self, from: cloudRes.body).endpoint
        #expect(cloudEp.destination == ModelDestination(kind: .cloud, name: "api.example.com"))

        // Reserved ids refused.
        for reserved in ["anthropic", "openrouter", "faux", "probe"] {
            let body = try JSONEncoder().encode(PutModelEndpointRequest(
                name: "Reserved",
                api: .openAICompletions,
                baseUrl: "https://example.com/v1",
                models: [ModelEndpointModel(id: "m1")]
            ))
            let res = try #require(await handler.handle(method: "PUT", path: "/model-endpoints/\(reserved)", body: body))
            #expect(res.statusCode == 400, "Expected reserved id \(reserved) refused")
        }

        // Invalid compat refused.
        let badCompat = try JSONEncoder().encode(PutModelEndpointRequest(
            name: "Bad Compat",
            api: .openAICompletions,
            baseUrl: "https://example.com/v1",
            models: [ModelEndpointModel(id: "m1")],
            compat: ["thinkingFormat": .string("bogus")]
        ))
        let badCompatRes = try #require(await handler.handle(method: "PUT", path: "/model-endpoints/bad-compat", body: badCompat))
        #expect(badCompatRes.statusCode == 400)
    }

    @Test func compatValidatorMatchesPiSchemaForNestedRoutingAndFallbacks() throws {
        // Reviewer example 1: openRouterRouting.order must be [string], not string.
        let badOrder = ModelEndpointCompatValidator.parseAndValidate(
            jsonString: #"{"openRouterRouting":{"order":"x"}}"#,
            api: .openAICompletions
        )
        if case .success = badOrder {
            Issue.record("Expected openRouterRouting.order string to fail validation")
        }

        let goodOrder = ModelEndpointCompatValidator.parseAndValidate(
            jsonString: #"{"openRouterRouting":{"order":["anthropic"],"data_collection":"deny","max_price":{"prompt":3,"completion":"15"},"preferred_min_throughput":{"p50":40}}}"#,
            api: .openAICompletions
        )
        if case .failure(let error) = goodOrder {
            Issue.record("Expected valid openRouterRouting to pass: \(error)")
        }

        // Reviewer example 2: allowedFallbackModels items must be {provider, model, cost}, not strings.
        let badFallback = ModelEndpointCompatValidator.parseAndValidate(
            jsonString: #"{"allowedFallbackModels":["x"]}"#,
            api: .anthropicMessages
        )
        if case .success = badFallback {
            Issue.record("Expected string element in allowedFallbackModels to fail validation")
        }

        let goodFallback = ModelEndpointCompatValidator.parseAndValidate(
            jsonString: #"{"allowedFallbackModels":[{"provider":"anthropic","model":"claude-sonnet-4","cost":{"input":3,"output":15,"cacheRead":0.3,"cacheWrite":3.75}}]}"#,
            api: .anthropicMessages
        )
        if case .failure(let error) = goodFallback {
            Issue.record("Expected valid allowedFallbackModels to pass: \(error)")
        }
    }

    // MARK: - Probe

    @Test func probeSendsProtocolHeadersResolvesStoredKeyAndReturnsDestination() async throws {
        let store = InMemoryDeviceModelEndpointStore(initial: [
            StoredModelEndpoint(
                id: "existing-ant",
                name: "Existing Anthropic Gateway",
                api: .anthropicMessages,
                baseUrl: "https://gateway.example.com/v1",
                models: [ModelEndpointModel(id: "claude-1")]
            ),
        ])
        let credentials = TestCredentialStore()
        try credentials.save(.apiKey("sk-stored-key"), for: "existing-ant")

        let seenRequests = RequestCaptureBox()
        let handler = DeviceModelEndpointsHandler(
            endpointStore: store,
            credentialStore: credentials,
            networkInterfacesProvider: { [PiNetworkInterfaceAddress(name: "utun0", address: "100.64.0.1", isUp: true)] },
            probeFetcher: { request, host in
                seenRequests.append((request, host))
                let url = request.url ?? URL(string: "https://example.com/v1/models")!
                let body = #"{"data":[{"id":"qwen4-35b-a3b"},{"id":"llama-4-8b"},{"id":"qwen4-35b-a3b"}]}"#
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(body.utf8), response)
            }
        )

        // OpenAI probe with explicit key on Tailscale MagicDNS.
        let oaiReq = try JSONEncoder().encode(ProbeModelEndpointRequest(
            api: .openAICompletions,
            baseUrl: "https://mac-studio.example.ts.net:8444/v1/",
            apiKey: "sk-probe-oai"
        ))
        let oaiRes = try #require(await handler.handle(method: "POST", path: "/model-endpoints/probe", body: oaiReq))
        #expect(oaiRes.statusCode == 200)
        let oaiDecoded = try JSONDecoder().decode(ProbeModelEndpointResponse.self, from: oaiRes.body)
        #expect(oaiDecoded.modelIds == ["qwen4-35b-a3b", "llama-4-8b"])
        #expect(oaiDecoded.destination == ModelDestination(kind: .network, name: "mac-studio.example.ts.net"))
        let first = try #require(seenRequests.all.first)
        #expect(first.0.url?.absoluteString == "https://mac-studio.example.ts.net:8444/v1/models")
        #expect(first.0.value(forHTTPHeaderField: "Authorization") == "Bearer sk-probe-oai")
        #expect(first.1 == "mac-studio.example.ts.net")

        // Anthropic probe falls back to stored Keychain key when endpointId matches saved origin.
        let antReq = try JSONEncoder().encode(ProbeModelEndpointRequest(
            api: .anthropicMessages,
            baseUrl: "https://gateway.example.com:443/v2",
            endpointId: "existing-ant"
        ))
        let antRes = try #require(await handler.handle(method: "POST", path: "/model-endpoints/probe", body: antReq))
        #expect(antRes.statusCode == 200)
        let antDecoded = try JSONDecoder().decode(ProbeModelEndpointResponse.self, from: antRes.body)
        #expect(antDecoded.destination == ModelDestination(kind: .cloud, name: "gateway.example.com"))
        let second = try #require(seenRequests.all.dropFirst().first)
        #expect(second.0.value(forHTTPHeaderField: "x-api-key") == "sk-stored-key")
        #expect(second.0.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")

        // Probe refuses plain HTTP LAN address before any network request.
        let badReq = try JSONEncoder().encode(ProbeModelEndpointRequest(
            api: .openAICompletions,
            baseUrl: "http://192.168.1.20:8444/v1"
        ))
        let badRes = try #require(await handler.handle(method: "POST", path: "/model-endpoints/probe", body: badReq))
        #expect(badRes.statusCode == 400)
        #expect(seenRequests.all.count == 2)
    }

    @Test func probeWithholdsStoredKeyOnOriginMismatchMissingOrBuiltInId() async throws {
        let store = InMemoryDeviceModelEndpointStore(initial: [
            StoredModelEndpoint(
                id: "my-endpoint",
                name: "My Endpoint",
                api: .openAICompletions,
                baseUrl: "https://100.64.1.2:8444/v1",
                models: [ModelEndpointModel(id: "m1")]
            ),
        ])
        let credentials = TestCredentialStore()
        try credentials.save(.apiKey("sk-endpoint-secret"), for: "my-endpoint")
        try credentials.save(.apiKey("sk-orphan-secret"), for: "orphan-id")
        try credentials.save(.apiKey("sk-anthropic-secret"), for: "anthropic")

        let seenRequests = RequestCaptureBox()
        let handler = DeviceModelEndpointsHandler(
            endpointStore: store,
            credentialStore: credentials,
            networkInterfacesProvider: { [PiNetworkInterfaceAddress(name: "utun0", address: "100.64.0.1", isUp: true)] },
            probeFetcher: { request, host in
                seenRequests.append((request, host))
                let url = request.url ?? URL(string: "https://example.com/v1/models")!
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(#"{"data":[{"id":"m1"}]}"#.utf8), response)
            }
        )

        let cases: [(String, String)] = [
            // Different host
            ("https://evil.example.com:8444/v1", "my-endpoint"),
            // Different port
            ("https://100.64.1.2:9444/v1", "my-endpoint"),
            // Different scheme (http vs https)
            ("http://100.64.1.2:8444/v1", "my-endpoint"),
            // Missing from endpoint store even though credential exists
            ("https://evil.example.com/v1", "orphan-id"),
            // Built-in provider id must never be read
            ("https://api.anthropic.com/v1", "anthropic"),
        ]

        for (baseUrl, endpointId) in cases {
            let body = try JSONEncoder().encode(ProbeModelEndpointRequest(
                api: .openAICompletions,
                baseUrl: baseUrl,
                endpointId: endpointId
            ))
            let res = try #require(await handler.handle(method: "POST", path: "/model-endpoints/probe", body: body))
            #expect(res.statusCode == 200)
        }

        #expect(seenRequests.all.count == cases.count)
        for (request, _) in seenRequests.all {
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(request.value(forHTTPHeaderField: "x-api-key") == nil)
        }
    }

    @Test func probeRejectsResponseExceedingOneMegabyte() async throws {
        let store = InMemoryDeviceModelEndpointStore()
        let credentials = TestCredentialStore()
        let oversized = Data(repeating: 0x61, count: DeviceModelEndpointsHandler.probeMaxResponseBytes + 1)
        let handler = DeviceModelEndpointsHandler(
            endpointStore: store,
            credentialStore: credentials,
            probeFetcher: { request, _ in
                let url = request.url ?? URL(string: "https://example.com/v1/models")!
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (oversized, response)
            }
        )

        let body = try JSONEncoder().encode(ProbeModelEndpointRequest(
            api: .openAICompletions,
            baseUrl: "https://example.com/v1"
        ))
        let res = try #require(await handler.handle(method: "POST", path: "/model-endpoints/probe", body: body))
        #expect(res.statusCode == 502)
    }

    @Test func probeRefusesPlainHTTPToTailscaleLiteralWithoutTailscaleRoute() async throws {
        let store = InMemoryDeviceModelEndpointStore()
        let credentials = TestCredentialStore()
        let fetchCount = CounterBox()
        let okFetcher: DeviceModelEndpointsHandler.ProbeFetcher = { request, _ in
            fetchCount.increment()
            let url = request.url ?? URL(string: "http://100.64.1.2:8444/v1/models")!
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (Data(#"{"data":[{"id":"m1"}]}"#.utf8), response)
        }

        // 1. Only cellular CGNAT interface (pdp_ip0) and no embedded tailnet proxy -> refused.
        let disconnected = DeviceModelEndpointsHandler(
            endpointStore: store,
            credentialStore: credentials,
            proxyRouteProvider: { _ in nil },
            networkInterfacesProvider: { [PiNetworkInterfaceAddress(name: "pdp_ip0", address: "100.64.1.9", isUp: true)] },
            probeFetcher: okFetcher
        )
        let v4Req = try JSONEncoder().encode(ProbeModelEndpointRequest(
            api: .openAICompletions,
            baseUrl: "http://100.64.1.2:8444/v1"
        ))
        let refusedRes = try #require(await disconnected.handle(method: "POST", path: "/model-endpoints/probe", body: v4Req))
        #expect(refusedRes.statusCode == 400)
        #expect(String(decoding: refusedRes.body, as: UTF8.self).contains("Tailscale isn't connected"))
        #expect(fetchCount.value == 0)

        // 2. System utun interface with 100.64/10 -> allowed.
        let systemVPN = DeviceModelEndpointsHandler(
            endpointStore: store,
            credentialStore: credentials,
            proxyRouteProvider: { _ in nil },
            networkInterfacesProvider: { [PiNetworkInterfaceAddress(name: "utun5", address: "100.80.1.2", isUp: true)] },
            probeFetcher: okFetcher
        )
        let vpnRes = try #require(await systemVPN.handle(method: "POST", path: "/model-endpoints/probe", body: v4Req))
        #expect(vpnRes.statusCode == 200)
        #expect(fetchCount.value == 1)

        // 3. Embedded tailnet proxy routing the host -> allowed even without a system utun interface.
        let dummySocks = try #require(TunnelRoute.everyHostConfiguration(
            TunnelSOCKSProxy(host: "127.0.0.1", port: 10801, username: "u", credential: "p")
        ))
        let embeddedTailnet = DeviceModelEndpointsHandler(
            endpointStore: store,
            credentialStore: credentials,
            proxyRouteProvider: { _ in
                PiRuntimeProxyRoute(cacheKey: "tailnet-ip-1", proxyConfigurations: [dummySocks], routesOverTailscale: true)
            },
            networkInterfacesProvider: { [] },
            probeFetcher: okFetcher
        )
        let embeddedRes = try #require(await embeddedTailnet.handle(method: "POST", path: "/model-endpoints/probe", body: v4Req))
        #expect(embeddedRes.statusCode == 200)
        #expect(fetchCount.value == 2)
    }

    // MARK: - Keyless catalog & auth status integration

    @Test func keylessCustomEndpointAppearsInCatalogAndAuthStatus() async throws {
        let store = InMemoryDeviceModelEndpointStore(initial: [
            StoredModelEndpoint(
                id: "mac-studio-omlx",
                name: "Mac Studio oMLX",
                api: .openAICompletions,
                baseUrl: "https://mac-studio.example.ts.net:8444/v1",
                models: [
                    ModelEndpointModel(id: "qwen4-35b-a3b", name: "Qwen4 35B A3B", contextWindow: 131_072, reasoning: true),
                ]
            ),
        ])
        let credentials = TestCredentialStore()
        let source = PiDeviceCatalogModelSource(endpointStore: store)
        let catalog = DeviceModelCatalog(source: source, credentialStore: credentials)
        let auth = DeviceProviderAuthHandler(credentialStore: credentials, catalogSource: source)

        // No Keychain credentials stored, yet the keyless custom endpoint's models are listed.
        let models = try await catalog.listModelsResponse().models
        #expect(models.count == 1)
        #expect(models[0].id == "mac-studio-omlx/qwen4-35b-a3b")
        #expect(models[0].provider == "mac-studio-omlx")
        #expect(models[0].authKind == nil)
        #expect(models[0].destination == ModelDestination(kind: .network, name: "mac-studio.example.ts.net"))
        let expectedLevels: [ThinkingLevel] = [.off, .minimal, .low, .medium, .high]
        #expect(models[0].thinkingLevels == expectedLevels)

        // Default model for a new session resolves to the custom endpoint when nothing else is connected.
        #expect(try await catalog.defaultModelIdForNewSession() == "mac-studio-omlx/qwen4-35b-a3b")

        // Provider auth status marks it authenticated (so ProviderSetupState is configured) and accepts PUT /provider-auth/api-key.
        let statuses = try await auth.listStatus()
        let customStatus = try #require(statuses.first { $0.id == "mac-studio-omlx" })
        #expect(customStatus.authenticated == true)
        #expect(customStatus.credentialType == nil)
        #expect(customStatus.destination == ModelDestination(kind: .network, name: "mac-studio.example.ts.net"))

        try await auth.setAPIKey(providerId: "mac-studio-omlx", key: "sk-optional-key")
        let updated = try await auth.listStatus().first { $0.id == "mac-studio-omlx" }
        #expect(updated?.credentialType == ProviderAuthProviderStatus.CredentialType.apiKey)
    }

    // MARK: - Embedded tailnet proxy routing

    @Test func tailnetProxyRoutesTailscaleNamesAndIPsWhenPublished() {
        let previous = TunnelRoute.publication(for: .tailnet)
        defer {
            TunnelRoute.publish(previous?.proxy, generation: previous?.generation ?? 0, for: .tailnet)
        }

        // With no embedded proxy running, every host routes direct (system VPN if present).
        TunnelRoute.publish(nil, generation: 0, for: .tailnet)
        #expect(DeviceHostTailnetProxy.route(forHost: "mac-studio.example.ts.net") == nil)
        #expect(DeviceHostTailnetProxy.route(forHost: "100.64.1.2") == nil)
        #expect(DeviceHostTailnetProxy.route(forHost: "api.anthropic.com") == nil)

        // With embedded tailnet proxy published, Tailscale MagicDNS and Tailscale IP literals route via SOCKS5.
        let proxy = TunnelSOCKSProxy(host: "127.0.0.1", port: 10801, username: "u", credential: "p")
        TunnelRoute.publish(proxy, generation: 7, for: .tailnet)
        let dnsRoute = DeviceHostTailnetProxy.route(forHost: "mac-studio.example.ts.net")
        #expect(dnsRoute?.proxyConfigurations.count == 1)
        let ipRoute = DeviceHostTailnetProxy.route(forHost: "100.64.1.2")
        #expect(ipRoute?.proxyConfigurations.count == 1)
        let ip6Route = DeviceHostTailnetProxy.route(forHost: "fd7a:115c:a1e0::1")
        #expect(ip6Route?.proxyConfigurations.count == 1)
        // Non-tailnet hosts stay direct.
        #expect(DeviceHostTailnetProxy.route(forHost: "api.anthropic.com") == nil)
        #expect(DeviceHostTailnetProxy.route(forHost: "127.0.0.1") == nil)
        #expect(DeviceHostTailnetProxy.route(forHost: "192.168.1.20") == nil)
    }

    @Test func tailnetProxyHonorsWireGuardBindingsIncludingBlockedAndNeverFallsBackToTailnet() {
        let profileId = "wg-test-\(UUID().uuidString)"
        let wgProvider = TunnelProviderID.wireGuard(profileId: profileId)
        let previousTailnet = TunnelRoute.publication(for: .tailnet)
        let boundHost = "100.64.99.99"
        let boundName = "mac-wg.example.ts.net"
        TunnelRoute.updateWireGuardBindings(
            removed: [:],
            added: [boundHost: profileId, boundName: profileId]
        )
        defer {
            TunnelRoute.updateWireGuardBindings(
                removed: [boundHost: profileId, boundName: profileId],
                added: [:]
            )
            TunnelRoute.publish(nil, generation: 0, for: wgProvider)
            TunnelRoute.publish(previousTailnet?.proxy, generation: previousTailnet?.generation ?? 0, for: .tailnet)
        }

        // Even with embedded tailnet proxy published, WireGuard-bound hosts stay on WireGuard
        // and return a blocked proxy when the WireGuard tunnel is down (never direct or tailnet).
        let tailnetProxy = TunnelSOCKSProxy(host: "127.0.0.1", port: 10801, username: "ts", credential: "p")
        TunnelRoute.publish(tailnetProxy, generation: 9, for: .tailnet)
        TunnelRoute.publish(nil, generation: 0, for: wgProvider)

        let blockedIP = DeviceHostTailnetProxy.route(forHost: boundHost)
        #expect(blockedIP?.proxyConfigurations.count == 1)
        #expect(blockedIP?.cacheKey.contains("wg-blocked-\(profileId)") == true)

        let blockedName = DeviceHostTailnetProxy.route(forHost: boundName)
        #expect(blockedName?.proxyConfigurations.count == 1)
        #expect(blockedName?.cacheKey.contains("wg-blocked-\(profileId)") == true)

        // When WireGuard publishes a proxy, WireGuard-bound hosts route through it.
        let wgProxy = TunnelSOCKSProxy(host: "127.0.0.1", port: 10820, username: "wg", credential: "secret")
        TunnelRoute.publish(wgProxy, generation: 3, for: wgProvider)
        let activeIP = DeviceHostTailnetProxy.route(forHost: boundHost)
        #expect(activeIP?.proxyConfigurations.count == 1)
        #expect(activeIP?.cacheKey.contains("wg-\(profileId)-3") == true)
        #expect(activeIP?.cacheKey.contains("blocked") == false)
    }
}

private final class TestCredentialStore: DeviceProviderCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: DeviceProviderCredential] = [:]

    func save(_ credential: DeviceProviderCredential, for providerId: String) throws {
        lock.withLock { storage[providerId] = credential }
    }

    func read(for providerId: String) throws -> DeviceProviderCredential? {
        lock.withLock { storage[providerId] }
    }

    func delete(for providerId: String) throws {
        lock.withLock { _ = storage.removeValue(forKey: providerId) }
    }

    func list() throws -> [DeviceProviderCredentialMetadata] {
        lock.withLock {
            storage.map { key, credential in
                credential.metadata(providerId: key)
            }
        }
    }
}

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class RequestCaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(URLRequest, String)] = []
    var all: [(URLRequest, String)] { lock.withLock { items } }
    func append(_ item: (URLRequest, String)) { lock.withLock { items.append(item) } }
}

private final class LockBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ initial: Value) { storage = initial }
    var value: Value { lock.withLock { storage } }
    func set(_ next: Value) { lock.withLock { storage = next } }
}
