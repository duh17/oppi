import CryptoKit
import Testing
import Foundation
@testable import Oppi

// swiftlint:disable force_unwrapping

// MARK: - Session Codable

@Suite("Session Codable")
struct SessionCodableTests {

    @Test func decodeFullSession() throws {
        let json = """
        {
            "id": "s1",
            "workspaceId": "w1",
            "workspaceName": "Dev",
            "name": "Test Session",
            "status": "busy",
            "createdAt": 1700000000000,
            "lastActivity": 1700003600000,
            "lastAgentReplyAt": 1700003500000,
            "model": "claude-sonnet-4-20250514",
            "messageCount": 5,
            "tokens": {"input": 100, "output": 50},
            "cost": 0.01,
            "contextTokens": 1500,
            "contextWindow": 200000,
            "lastMessage": "Hello world"
        }
        """
        let session = try JSONDecoder().decode(Session.self, from: json.data(using: .utf8)!)

        #expect(session.id == "s1")
        #expect(session.workspaceId == "w1")
        #expect(session.workspaceName == "Dev")
        #expect(session.name == "Test Session")
        #expect(session.status == .busy)
        #expect(session.model == "claude-sonnet-4-20250514")
        #expect(session.messageCount == 5)
        #expect(session.tokens.input == 100)
        #expect(session.tokens.output == 50)
        #expect(session.cost == 0.01)
        #expect(session.contextTokens == 1500)
        #expect(session.contextWindow == 200000)
        #expect(session.lastMessage == "Hello world")

        // Unix milliseconds → Date
        #expect(session.createdAt.timeIntervalSince1970 == 1700000000)
        #expect(session.lastActivity.timeIntervalSince1970 == 1700003600)
        #expect(session.lastAgentReplyAt?.timeIntervalSince1970 == 1700003500)
    }

    @Test func decodeMinimalSession() throws {
        let json = """
        {
            "id": "s2",
            "status": "ready",
            "createdAt": 1700000000000,
            "lastActivity": 1700000000000,
            "messageCount": 0,
            "tokens": {"input": 0, "output": 0},
            "cost": 0
        }
        """
        let session = try JSONDecoder().decode(Session.self, from: json.data(using: .utf8)!)

        #expect(session.id == "s2")
        #expect(session.workspaceId == nil)
        #expect(session.workspaceName == nil)
        #expect(session.name == nil)
        #expect(session.model == nil)
        #expect(session.contextTokens == nil)
        #expect(session.contextWindow == nil)
        #expect(session.lastMessage == nil)
        #expect(session.tokens.cacheRead == nil)
        #expect(session.tokens.cacheWrite == nil)
    }

    @Test func decodeSessionTokenUsageCacheFields() throws {
        let json = """
        {
            "id": "s-cache",
            "status": "ready",
            "createdAt": 1700000000000,
            "lastActivity": 1700000000000,
            "messageCount": 0,
            "tokens": {
                "input": 120,
                "output": 45,
                "cacheRead": 30,
                "cacheWrite": 12
            },
            "cost": 0
        }
        """
        let session = try JSONDecoder().decode(Session.self, from: json.data(using: .utf8)!)

        #expect(session.tokens.input == 120)
        #expect(session.tokens.output == 45)
        #expect(session.tokens.cacheRead == 30)
        #expect(session.tokens.cacheWrite == 12)
    }

    @Test func encodeDecodeRoundTrip() throws {
        let json = """
        {
            "id": "s3",
            "workspaceId": "w1",
            "workspaceName": "Workspace",
            "name": "Round Trip",
            "status": "stopped",
            "createdAt": 1700000000000,
            "lastActivity": 1700001000000,
            "lastAgentReplyAt": 1700000900000,
            "model": "claude-sonnet-4-20250514",
            "messageCount": 10,
            "tokens": {"input": 200, "output": 100},
            "cost": 0.05,
            "contextTokens": 3000,
            "contextWindow": 100000,
            "lastMessage": "Done"
        }
        """
        let original = try JSONDecoder().decode(Session.self, from: json.data(using: .utf8)!)
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(Session.self, from: encoded)

        #expect(original == decoded)
    }

    @Test func allSessionStatuses() throws {
        let statuses: [(String, SessionStatus)] = [
            ("starting", .starting),
            ("ready", .ready),
            ("busy", .busy),
            ("stopping", .stopping),
            ("stopped", .stopped),
            ("error", .error),
        ]
        for (raw, expected) in statuses {
            let json = """
            {
                "id": "s", "status": "\(raw)",
                "createdAt": 0, "lastActivity": 0,
                "messageCount": 0, "tokens": {"input": 0, "output": 0}, "cost": 0
            }
            """
            let session = try JSONDecoder().decode(Session.self, from: json.data(using: .utf8)!)
            #expect(session.status == expected)
        }
    }

    @Test func tokenUsageRoundTrip() throws {
        let json = """
        {"input": 42, "output": 17}
        """
        let original = try JSONDecoder().decode(TokenUsage.self, from: json.data(using: .utf8)!)
        #expect(original.input == 42)
        #expect(original.output == 17)

        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(TokenUsage.self, from: encoded)
        #expect(original == decoded)
    }
}

// MARK: - ModelInfo Codable

@Suite("ModelInfo Codable")
struct ModelInfoCodableTests {

    @Test func decodeModelInfo() throws {
        let json = """
        {
            "id": "claude-sonnet-4-20250514",
            "name": "Claude Sonnet 4",
            "provider": "anthropic",
            "contextWindow": 200000
        }
        """
        let model = try JSONDecoder().decode(ModelInfo.self, from: json.data(using: .utf8)!)
        #expect(model.id == "claude-sonnet-4-20250514")
        #expect(model.name == "Claude Sonnet 4")
        #expect(model.provider == "anthropic")
        #expect(model.contextWindow == 200000)
        #expect(model.thinkingLevels == nil)
        #expect(model.isDefault == false)
    }

    @Test func decodeModelInfoThinkingLevelsAndDefault() throws {
        let json = """
        {
            "id": "claude-sonnet-4-20250514",
            "name": "Claude Sonnet 4",
            "provider": "anthropic",
            "contextWindow": 200000,
            "thinkingLevels": ["off", "low", "high", "not-a-level"],
            "isDefault": true,
            "destination": { "kind": "cloud", "name": "Anthropic" }
        }
        """
        let model = try JSONDecoder().decode(ModelInfo.self, from: json.data(using: .utf8)!)
        #expect(model.thinkingLevels == [.off, .low, .high])
        #expect(model.isDefault)
        #expect(model.destination == ModelDestination(kind: .cloud, name: "Anthropic"))
        #expect(model.destination?.displayLabel(providerTitle: "Anthropic") == "Cloud service")
        #expect(model.destination?.displayLabel(providerTitle: "Work Gateway") == "Cloud service: Anthropic")
        #expect(model.destination?.displayLabel() == "Cloud service: Anthropic")
    }

    @Test func decodeCommittedModelJobsFixture() throws {
        struct Fixture: Decodable {
            let capability: ServerInfo.CapabilityVersion
            let response: ModelJobsResponse
            let putRequests: [PutModelJobRequest]
        }

        let data = try ProtocolFixtures.data("model-jobs.json")
        let fixture = try JSONDecoder().decode(Fixture.self, from: data)
        #expect(fixture.capability == ServerInfo.CapabilityVersion(version: 1))
        #expect(fixture.response.sections.map(\.id) == ["sessions", "background", "voice", "agentTools"])
        let jobs = fixture.response.sections.flatMap(\.jobs)
        func job(_ id: String) throws -> ModelJob { try #require(jobs.first { $0.id == id }) }

        let defaultModel = try job("defaultModel")
        #expect(defaultModel.kind == .single)
        #expect(defaultModel.value == .one("anthropic/claude-sonnet-5-5"))
        #expect(defaultModel.valueLabel == "Claude Sonnet 5.5")
        #expect(defaultModel.destination == "Anthropic")
        #expect(defaultModel.options.last == ModelJobOption(
            value: "omlx/qwen4-35b-a3b", title: "Qwen4 35B A3B", destination: "On this Mac", group: "oMLX"
        ))
        let pickerModels = try job("pickerModels")
        #expect(pickerModels.kind == .multi)
        #expect(pickerModels.value == .many(["anthropic/claude-sonnet-5-5", "anthropic/claude-haiku-5-5"]))
        // `null`: no single value (Mixed), with the host's note.
        let titles = try job("titlesAndSuggestions")
        #expect(titles.value == ModelJobValue.none)
        #expect(titles.note != nil)
        #expect(titles.options.first?.subtitle != nil)
        let classifier = try job("classifier")
        #expect(classifier.kind == .info)
        #expect(classifier.options.isEmpty && !classifier.writable)

        #expect(fixture.putRequests.map(\.value) == [
            .one("anthropic/claude-haiku-5-5"),
            .many(["anthropic/claude-sonnet-5-5", "anthropic/claude-haiku-5-5"]),
            .one("automatic"),
            .one("openrouter/openai/whisper-large-v3-turbo"),
        ])
        // The app's PUT bodies are the bytes the server's fixture records.
        let raw = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rawBodies = try #require(raw["putRequests"] as? [[String: Any]])
        for (request, rawBody) in zip(fixture.putRequests, rawBodies) {
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? NSDictionary
            #expect(encoded == rawBody as NSDictionary)
        }

        // A kind from a newer host reads as a list, never as something the app writes.
        let newer = try JSONDecoder().decode(
            ModelJob.self,
            from: Data(#"{"id":"x","title":"X","kind":"ranked","value":null,"valueLabel":"","options":[],"writable":true}"#.utf8)
        )
        #expect(newer.kind == .info)
    }

    @Test func decodeCommittedModelProvidersFixtureAndUnknownDestinationKind() throws {
        struct Fixture: Decodable {
            let models: [ModelInfo]
            let providers: [ProviderAuthProviderStatus]
            let local: ProviderLocalSection
            let customEndpointsCapability: ServerInfo.CustomEndpointsCapability
            let credentialVaultCapability: ServerInfo.CapabilityVersion
            let endpoints: [ModelEndpoint]
            let probeResponse: ProbeModelEndpointResponse
        }

        let fixture = try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("model-providers.json"))
        #expect(fixture.models.count >= 4)
        #expect(fixture.providers.count >= 4)
        #expect(fixture.customEndpointsCapability == ServerInfo.CustomEndpointsCapability(
            version: 1,
            apis: ["openai-completions", "anthropic-messages"]
        ))
        #expect(fixture.credentialVaultCapability == ServerInfo.CapabilityVersion(version: 1))
        #expect(fixture.endpoints.count == 2)
        let omlx = try #require(fixture.endpoints.first { $0.id == "mac-studio-omlx" })
        #expect(omlx.api == .openAICompletions)
        #expect(omlx.hasApiKey == false)
        #expect(omlx.destination == ModelDestination(kind: .network, name: "mac-studio.example.ts.net"))
        #expect(omlx.compat?["thinkingFormat"] == .string("chat-template"))
        #expect(omlx.compat?["maxTokensField"] == .string("max_tokens"))
        #expect(fixture.probeResponse.modelIds == ["qwen4-35b-a3b", "llama-4-8b"])
        #expect(fixture.probeResponse.destination == ModelDestination(kind: .network, name: "mac-studio.example.ts.net"))

        let chatGPT = try #require(fixture.providers.first { $0.id == "openai" }?.oauth)
        #expect(chatGPT.supportsServerBrowserLaunch == false)
        #expect(chatGPT.phoneLoopbackCallback == true)
        #expect(chatGPT.presentation?.actionTitle == "Continue with ChatGPT")
        #expect(chatGPT.presentation?.planLabel == "Using ChatGPT plan")
        #expect(chatGPT.presentation?.manageUsageURL == URL(string: "https://chatgpt.com/settings/usage"))
        #expect(chatGPT.presentation?.notice?.title == "You're using your ChatGPT plan")
        #expect(chatGPT.presentation?.usageLimitErrorCodes?.contains("subscription_sharing_usage_limit_exceeded") == true)

        let omlxProvider = try #require(fixture.providers.first { $0.id == "omlx" })
        #expect(omlxProvider.authenticated)
        #expect(omlxProvider.credentialType == nil)
        #expect(omlxProvider.configuredAuth == ProviderConfiguredAuth(source: "models_json", label: nil))
        #expect(omlxProvider.endpointStatus?.state == "running")
        #expect(omlxProvider.endpointStatus?.modelCount == 4)
        #expect(omlxProvider.endpointStatus?.unlistedModelIds == ["gemma-4-12b"])
        let lan = try #require(fixture.providers.first { $0.id == "studio-lan" })
        #expect(lan.configuredAuth?.label == "STUDIO_LAN_API_KEY")
        #expect(lan.endpointStatus?.state == "unreachable")
        let command = try #require(fixture.providers.first { $0.id == "lan-proxy" })
        #expect(command.configuredAuth?.source == "models_json_command")
        #expect(command.endpointStatus == nil)
        #expect(fixture.providers.first { $0.id == "lab-box" }?.endpointStatus?.isChecking == true)
        #expect(fixture.providers.first { $0.id == "gateway" }?.endpointStatus?.httpStatus == 401)

        // What each connected provider offers, the suggestions, and the host's own machine.
        #expect(fixture.providers.first { $0.id == "openai" }?.capabilities?.map(\.label) == ["Chat", "Image", "Classifier", "Voice"])
        #expect(omlxProvider.capabilities == [ProviderCapabilityTag(kind: "chat", label: "Chat")])
        #expect(fixture.providers.first { $0.id == "studio-lan" }?.capabilities == nil)
        #expect(Set(fixture.providers.filter { $0.suggested == true }.map(\.id)) == ["anthropic", "openai", "openrouter"])
        #expect(fixture.local.title == "On this Mac")
        let yuwp = try #require(fixture.local.services.first)
        #expect(yuwp.name == "Yuwp")
        #expect(yuwp.state == "ready")
        #expect(yuwp.serves == ["Dictation", "Read aloud", "Live Voice"])
        #expect(yuwp.detail == nil)
        #expect(fixture.local.services.last?.detail?.hasPrefix("Fish Realtime is not running") == true)

        let modelKinds = Set(fixture.models.compactMap { $0.destination?.kind })
        let providerKinds = Set(fixture.providers.compactMap { $0.destination?.kind })
        #expect(modelKinds == [.host, .network, .cloud])
        #expect(providerKinds == [.host, .network, .cloud])

        let openRouterModel = try #require(fixture.models.first { $0.provider == "openrouter" })
        #expect(openRouterModel.destination == ModelDestination(
            kind: .cloud,
            name: "OpenRouter",
            forwardsTo: .modelHost
        ))
        #expect(openRouterModel.destination?.displayLabel(providerTitle: "OpenRouter") == "Cloud service · forwards to the model's provider")
        #expect(openRouterModel.destination?.displayLabel(providerTitle: "Custom Proxy") == "Cloud service: OpenRouter · forwards to the model's provider")

        let hostModel = try #require(fixture.models.first { $0.destination?.kind == .host })
        #expect(hostModel.destination?.displayLabel(hostLabel: "This server") == "This server")
        #expect(hostModel.destination?.displayLabel(hostLabel: "This iPhone") == "This iPhone")

        let networkModel = try #require(fixture.models.first { $0.destination?.kind == .network })
        #expect(networkModel.destination?.displayLabel() == "Your network: mac-studio.local")

        let futureJSON = """
        { "kind": "enclave", "name": "Private Enclave", "forwardsTo": "futureRelay" }
        """
        let future = try JSONDecoder().decode(ModelDestination.self, from: Data(futureJSON.utf8))
        #expect(future == ModelDestination(kind: .unknown("enclave"), name: "Private Enclave", forwardsTo: .unknown("futureRelay")))
        #expect(future.displayLabel() == "Private Enclave")
        let reencoded = try JSONEncoder().encode(future)
        let roundTripped = try JSONDecoder().decode(ModelDestination.self, from: reencoded)
        #expect(roundTripped == future)
    }
}

// MARK: - Provider Auth Codable

@Suite("ProviderAuth Codable")
struct ProviderAuthCodableTests {

    @Test func decodeProviderStatus() throws {
        let json = """
        {
            "id": "openai-codex",
            "name": "ChatGPT (Codex)",
            "supportsApiKey": false,
            "oauth": {
                "flowType": "oauth_callback",
                "supportsServerBrowserLaunch": true,
                "supportsPhoneBrowserLaunch": true,
                "supportsManualCodeInput": true,
                "mayPromptForInput": true
            },
            "authenticated": true,
            "credentialType": "oauth",
            "expiresAt": 1700003600000
        }
        """

        let status = try JSONDecoder().decode(
            ProviderAuthProviderStatus.self,
            from: json.data(using: .utf8)!
        )

        #expect(status.id == "openai-codex")
        #expect(status.oauth?.flowType == .oauthCallback)
        #expect(status.authenticated)
        #expect(status.credentialType == .oauth)
        #expect(status.expiresAtDate?.timeIntervalSince1970 == 1700003600)
    }

    @Test func decodeFlowSnapshot() throws {
        let json = """
        {
            "flowId": "pa_123",
            "providerId": "openai-codex",
            "flowType": "oauth_callback",
            "launchMode": "server_browser",
            "status": "awaiting_manual_code",
            "auth": {
                "url": "https://auth.openai.com/oauth/authorize?foo=bar",
                "instructions": "Complete sign-in in browser"
            },
            "prompt": null,
            "lastProgress": "waiting",
            "error": null,
            "createdAt": 1700000000000,
            "updatedAt": 1700000100000,
            "expiresAt": 1700000600000
        }
        """

        let flow = try JSONDecoder().decode(
            ProviderAuthFlowSnapshot.self,
            from: json.data(using: .utf8)!
        )

        #expect(flow.id == "pa_123")
        #expect(flow.flowType == .oauthCallback)
        #expect(flow.launchMode == .serverBrowser)
        #expect(flow.status == .awaitingManualCode)
        #expect(flow.auth?.url == "https://auth.openai.com/oauth/authorize?foo=bar")
        #expect(flow.status.isTerminal == false)
    }
}

// MARK: - User + ServerCredentials

@Suite("User Codable")
struct UserCodableTests {

    @Test func decodeUser() throws {
        let json = """
        {"user": "u1", "name": "Test User"}
        """
        let user = try JSONDecoder().decode(User.self, from: json.data(using: .utf8)!)
        #expect(user.user == "u1")
        #expect(user.name == "Test User")
    }

    @Test func encodeDecodeRoundTrip() throws {
        let json = """
        {"user": "u2", "name": "Alice"}
        """
        let original = try JSONDecoder().decode(User.self, from: json.data(using: .utf8)!)
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(User.self, from: encoded)
        #expect(original == decoded)
    }
}

@Suite("ServerCredentials")
struct ServerCredentialsTests {

    @Test func baseURLDefaultsToHTTPS() {
        let creds = ServerCredentials(host: "192.168.1.10", port: 7749, token: "sk_test", name: "Test")
        let url = creds.baseURL
        #expect(url != nil)
        #expect(url?.absoluteString == "https://192.168.1.10:7749")
    }

    @Test func baseURLWithHostnameDefaultsToHTTPS() {
        let creds = ServerCredentials(host: "my-server.ts.net", port: 7749, token: "sk_test", name: "Test")
        let url = creds.baseURL
        #expect(url != nil)
        #expect(url?.absoluteString == "https://my-server.ts.net:7749")
    }

    @Test func httpSchemeRequiresExplicitOptIn() {
        let creds = ServerCredentials(
            host: "192.168.1.10",
            port: 7749,
            token: "sk_test",
            name: "Test",
            scheme: .http
        )
        let url = creds.baseURL
        #expect(url != nil)
        #expect(url?.absoluteString == "http://192.168.1.10:7749")
    }

    @Test func httpsSchemeProducesHttpsAndWssURLs() {
        let creds = ServerCredentials(
            host: "tls.local",
            port: 7749,
            token: "sk_test",
            name: "TLS",
            scheme: .https,
            tlsCertFingerprint: "sha256:testleaf"
        )

        #expect(creds.baseURL?.absoluteString == "https://tls.local:7749")
        #expect(creds.normalizedTLSCertFingerprint == "sha256:testleaf")
    }

    @Test(arguments: [
        ("fd66::1", "https://[fd66::1]:7749"),
        ("[fd66::1]", "https://[fd66::1]:7749"),
        ("192.168.1.10", "https://192.168.1.10:7749"),
        ("my-server.ts.net", "https://my-server.ts.net:7749"),
    ])
    func baseURLFormatsHostKinds(host: String, expectedURL: String) throws {
        let creds = ServerCredentials(host: host, port: 7749, token: "sk_test", name: "Test")
        let url = try #require(creds.baseURL)
        #expect(url.absoluteString == expectedURL)
        #expect(url.host == host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
    }

    @Test func credentialsCodableRoundTrip() throws {
        let json = """
        {"host":"10.0.0.1","port":8080,"token":"sk_abc","name":"Dev"}
        """
        let original = try JSONDecoder().decode(ServerCredentials.self, from: json.data(using: .utf8)!)
        #expect(original.host == "10.0.0.1")
        #expect(original.port == 8080)
        #expect(original.token == "sk_abc")
        #expect(original.name == "Dev")

        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ServerCredentials.self, from: encoded)
        #expect(original == decoded)
    }

    @Test func decodeCredentialPayloadWithFingerprint() throws {
        let json = """
        {
            "host":"secure-host",
            "port":7749,
            "token":"sk_secure",
            "name":"Secure",
            "serverFingerprint":"sha256:abc123"
        }
        """

        let decoded = try JSONDecoder().decode(ServerCredentials.self, from: json.data(using: .utf8)!)

        #expect(decoded.serverFingerprint == "sha256:abc123")
    }

    @Test func rotatingAccessTokenAndDisplayFieldsKeepTheSameIdentity() {
        let original = ServerCredentials(
            host: "studio.example.test",
            port: 7749,
            token: "",
            name: "Studio",
            scheme: .https,
            pairingToken: "pair_old",
            serverFingerprint: "sha256:device-auth-identity",
            tlsCertFingerprint: "sha256:tls",
            deviceCredential: DeviceCredential(
                deviceId: "dev_1",
                accessToken: "at_old",
                expiresAt: 1_000_000,
                refreshChallenge: DeviceAuthChallenge(
                    nonce: "n1",
                    audience: DeviceAuthSession.refreshAudience,
                    expiresAt: 1_500_000
                )
            )
        )
        let rotated = ServerCredentials(
            host: original.host,
            port: original.port,
            token: "",
            name: "Studio Renamed",
            scheme: original.scheme,
            pairingToken: "pair_new",
            serverFingerprint: original.serverFingerprint,
            tlsCertFingerprint: original.tlsCertFingerprint,
            deviceCredential: DeviceCredential(
                deviceId: "dev_1",
                accessToken: "at_rotated",
                expiresAt: 2_000_000,
                refreshChallenge: DeviceAuthChallenge(
                    nonce: "n2",
                    audience: DeviceAuthSession.refreshAudience,
                    expiresAt: 2_500_000
                )
            )
        )

        #expect(original.transportIdentity == rotated.transportIdentity)
        #expect(original != rotated)
    }

    @Test func leftoverStaticTokenIsPartOfIdentityUntilDeviceCredentialExists() {
        let leftover = ServerCredentials(
            host: "pairing.example.test",
            port: 7749,
            token: "dt_legacy",
            name: "Legacy",
            scheme: .https,
            serverFingerprint: "sha256:leftover-dt"
        )
        let rotatedLeftover = ServerCredentials(
            host: leftover.host,
            port: leftover.port,
            token: "dt_other",
            name: leftover.name,
            scheme: leftover.scheme,
            serverFingerprint: leftover.serverFingerprint
        )
        let migrated = leftover.withDeviceCredential(
            DeviceCredential(
                deviceId: "dev_1",
                accessToken: "at_replacement",
                expiresAt: 2_000_000,
                refreshChallenge: nil
            )
        )

        #expect(leftover.transportIdentity != rotatedLeftover.transportIdentity)
        #expect(leftover.transportIdentity != migrated.transportIdentity)
        #expect(leftover.transportIdentity.leftoverToken == "dt_legacy")
        #expect(migrated.transportIdentity.deviceId == "dev_1")
        #expect(migrated.transportIdentity.leftoverToken == nil)
    }

    @Test func hostPortSchemeFingerprintAndDeviceIdChangeIdentity() {
        let base = ServerCredentials(
            host: "studio.example.test",
            port: 7749,
            token: "",
            name: "Studio",
            scheme: .https,
            serverFingerprint: "sha256:device-auth-identity",
            tlsCertFingerprint: "sha256:tls",
            deviceCredential: DeviceCredential(
                deviceId: "dev_1",
                accessToken: "at_old",
                expiresAt: 1_000_000,
                refreshChallenge: nil
            )
        )

        #expect(base.transportIdentity != ServerCredentials(
            host: "studio-b.example.test",
            port: base.port,
            token: "",
            name: base.name,
            scheme: base.scheme,
            serverFingerprint: base.serverFingerprint,
            tlsCertFingerprint: base.tlsCertFingerprint,
            deviceCredential: base.deviceCredential
        ).transportIdentity)
        #expect(base.transportIdentity != ServerCredentials(
            host: base.host,
            port: 8443,
            token: "",
            name: base.name,
            scheme: base.scheme,
            serverFingerprint: base.serverFingerprint,
            tlsCertFingerprint: base.tlsCertFingerprint,
            deviceCredential: base.deviceCredential
        ).transportIdentity)
        #expect(base.transportIdentity != ServerCredentials(
            host: base.host,
            port: base.port,
            token: "",
            name: base.name,
            scheme: .http,
            serverFingerprint: base.serverFingerprint,
            tlsCertFingerprint: base.tlsCertFingerprint,
            deviceCredential: base.deviceCredential
        ).transportIdentity)
        #expect(base.transportIdentity != ServerCredentials(
            host: base.host,
            port: base.port,
            token: "",
            name: base.name,
            scheme: base.scheme,
            serverFingerprint: "sha256:other-fingerprint",
            tlsCertFingerprint: base.tlsCertFingerprint,
            deviceCredential: base.deviceCredential
        ).transportIdentity)
        #expect(base.transportIdentity != ServerCredentials(
            host: base.host,
            port: base.port,
            token: "",
            name: base.name,
            scheme: base.scheme,
            serverFingerprint: base.serverFingerprint,
            tlsCertFingerprint: "sha256:other-tls",
            deviceCredential: base.deviceCredential
        ).transportIdentity)
        #expect(base.transportIdentity != ServerCredentials(
            host: base.host,
            port: base.port,
            token: "",
            name: base.name,
            scheme: base.scheme,
            serverFingerprint: base.serverFingerprint,
            tlsCertFingerprint: base.tlsCertFingerprint,
            deviceCredential: DeviceCredential(
                deviceId: "dev_other",
                accessToken: "at_old",
                expiresAt: 1_000_000,
                refreshChallenge: nil
            )
        ).transportIdentity)
    }
}

private struct SignedInviteEnvelopeV3Fixture: Codable {
    var v: Int
    var signedPayload: String
    var publicKey: String
    var signature: String
}

private struct InvitePayloadV3Fixture: Codable {
    var v: Int
    var host: String
    var port: Int
    var scheme: String?
    var token: String
    var pairingToken: String?
    var name: String
    var tlsCertFingerprint: String?
    var fingerprint: String?
}

@Suite("PairDeviceResponse")
struct PairDeviceResponseTests {
    @Test func olderPairingResponseRequiresServerUpdateAndRepairing() {
        let data = Data(#"{"deviceToken":"dt_old_server"}"#.utf8)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(PairDeviceResponse.self, from: data)
        }
    }

    @Test func deviceKeyPairingResponsePreservesCredential() throws {
        let data = Data(#"{"deviceId":"dev_phone","accessToken":"at_paired","expiresAt":123456,"refreshChallenge":{"nonce":"next","audience":"oppi:refresh:v1","expiresAt":123000}}"#.utf8)
        let decoded = try JSONDecoder().decode(PairDeviceResponse.self, from: data)
        #expect(decoded.deviceCredential?.deviceId == "dev_phone")
        #expect(decoded.deviceCredential?.accessToken == "at_paired")
        #expect(decoded.deviceCredential?.refreshChallenge?.nonce == "next")
    }
}

@Suite("ServerCredentials Invite Security")
struct ServerCredentialsInviteSecurityTests {
    private func defaultPayloadV3() -> InvitePayloadV3Fixture {
        InvitePayloadV3Fixture(
            v: 3,
            host: "my-server.tail12345.ts.net",
            port: 7749,
            scheme: "https",
            token: "",
            pairingToken: "pt_test_invite",
            name: "my-server",
            tlsCertFingerprint: "sha256:test-leaf",
            fingerprint: "sha256:test-fingerprint"
        )
    }

    @Test func decodeInvitePayloadRejectsUnsignedV3PayloadWithPins() throws {
        let payload = defaultPayloadV3()
        let data = try JSONEncoder().encode(payload)
        let json = try #require(String(data: data, encoding: .utf8))

        let creds = ServerCredentials.decodeInvitePayload(json)

        #expect(creds == nil)
    }

    @Test func decodeInvitePayloadAcceptsSignedV3PayloadWithPins() throws {
        let payload = defaultPayloadV3()
        let data = try JSONEncoder().encode(payload)
        let json = try #require(String(data: data, encoding: .utf8))
        let signingKey = Curve25519.Signing.PrivateKey()
        let publicKey = signingKey.publicKey.rawRepresentation
        let fingerprint = "sha256:\(Data(SHA256.hash(data: publicKey)).base64URLEncodedString)"
        var signedPayload = payload
        signedPayload.fingerprint = fingerprint
        let signedData = try JSONEncoder().encode(signedPayload)
        let signature = try signingKey.signature(for: signedData)
        let envelope = SignedInviteEnvelopeV3Fixture(
            v: 3,
            signedPayload: signedData.base64URLEncodedString,
            publicKey: publicKey.base64URLEncodedString,
            signature: signature.base64URLEncodedString
        )
        let envelopeData = try JSONEncoder().encode(envelope)
        let envelopeJson = try #require(String(data: envelopeData, encoding: .utf8))

        let creds = ServerCredentials.decodeInvitePayload(envelopeJson)

        #expect(creds?.host == payload.host)
        #expect(creds?.port == payload.port)
        #expect(creds?.resolvedScheme == .https)
        #expect(creds?.pairingToken == payload.pairingToken)
        #expect(creds?.normalizedTLSCertFingerprint == payload.tlsCertFingerprint)
        #expect(creds?.normalizedServerFingerprint == fingerprint)
    }

    @Test func decodeInvitePayloadDefaultsSchemeToHttpsWhenMissing() throws {
        var payload = defaultPayloadV3()
        payload.scheme = nil
        payload.tlsCertFingerprint = nil
        payload.fingerprint = nil

        let data = try JSONEncoder().encode(payload)
        let json = try #require(String(data: data, encoding: .utf8))

        let creds = ServerCredentials.decodeInvitePayload(json)
        #expect(creds?.resolvedScheme == .https)
    }

    @Test func decodeInviteURLRejectsUnsignedV3DeepLinkWithPins() throws {
        let payload = defaultPayloadV3()
        let data = try JSONEncoder().encode(payload)
        let json = try #require(String(data: data, encoding: .utf8))
        let inviteB64 = Data(json.utf8).base64URLEncodedString

        let connectURL = testUnwrap(URL(string: "oppi://connect?v=3&invite=\(inviteB64)"))
        let pairURL = testUnwrap(URL(string: "oppi://pair?v=3&invite=\(inviteB64)"))

        let connectCreds = ServerCredentials.decodeInviteURL(connectURL)
        let pairCreds = ServerCredentials.decodeInviteURL(pairURL)

        #expect(connectCreds == nil)
        #expect(pairCreds == nil)
    }

    @Test func decodeInviteURLRejectsUnsupportedVersion() throws {
        let payload = defaultPayloadV3()
        let data = try JSONEncoder().encode(payload)
        let json = try #require(String(data: data, encoding: .utf8))
        let inviteB64 = Data(json.utf8).base64URLEncodedString

        let unsupported = testUnwrap(URL(string: "oppi://connect?v=2&invite=\(inviteB64)"))
        let retired = testUnwrap(URL(string: "oppi://connect?v=4&invite=\(inviteB64)"))

        #expect(ServerCredentials.decodeInviteURL(unsupported) == nil)
        #expect(ServerCredentials.decodeInviteURL(retired) == nil)
    }

    @Test func decodeInviteURLRejectsUnknownRoute() throws {
        let payload = defaultPayloadV3()
        let data = try JSONEncoder().encode(payload)
        let json = try #require(String(data: data, encoding: .utf8))
        let inviteB64 = Data(json.utf8).base64URLEncodedString

        let unsupported = testUnwrap(URL(string: "oppi://migrate?invite=\(inviteB64)"))
        let creds = ServerCredentials.decodeInviteURL(unsupported)
        #expect(creds == nil)
    }

    @Test func decodeInvitePayloadRejectsUnsignedPayload() {
        let unsigned = """
        {
            "host": "my-server.tail12345.ts.net",
            "port": 7749,
            "token": "sk_test_unsigned",
            "name": "unsigned"
        }
        """

        let creds = ServerCredentials.decodeInvitePayload(unsigned)
        #expect(creds == nil)
    }
}

// MARK: - IconChoice Codable

@Suite("IconChoice Codable")
struct IconChoiceCodableTests {
    @Test func roundTripsEveryTaggedCase() throws {
        let assetId = "ia_" + String(repeating: "A", count: 43)
        let choices: [IconChoice] = [
            .defaultValue,
            .emoji("🧘"),
            .symbol("checkmark.shield"),
            .symbol("sparkles", effect: .wiggle),
            .genmoji(assetId: assetId, contentDescription: "A smiling fox"),
            .image(assetId: assetId),
        ]

        for choice in choices {
            let encoded = try JSONEncoder().encode(choice)
            let decoded = try JSONDecoder().decode(IconChoice.self, from: encoded)
            #expect(decoded == choice)
        }
    }

    @Test func malformedAndUnknownCasesDecodeAsDefault() throws {
        let payloads = [
            #"{"kind":"future","payload":"ignored"}"#,
            #"{"kind":"emoji","value":"not emoji"}"#,
            #"{"kind":"symbol","name":"not/a/symbol"}"#,
            #"{"kind":"genmoji","assetId":"../../etc/passwd","contentDescription":"bad"}"#,
            #"{"kind":"genmoji","assetId":"ia_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","contentDescription":"   "}"#,
            #"{"kind":"image","assetId":"../../etc/passwd"}"#,
            #"{"kind":"image"}"#,
            #""historical-string""#,
            #"null"#,
        ]

        for payload in payloads {
            let decoded = try JSONDecoder().decode(IconChoice.self, from: Data(payload.utf8))
            #expect(decoded == .defaultValue)
        }
    }
}

// MARK: - Workspace Codable

@Suite("Workspace Codable")
struct WorkspaceCodableTests {

    @Test func decodeFullWorkspace() throws {
        let json = """
        {
            "id": "w1",
            "name": "Development",
            "description": "Dev workspace",
            "icon": {"kind":"symbol","name":"hammer"},
            "skills": ["searxng", "fetch"],
            "systemPrompt": "You are helpful",
            "systemPromptMode": "append",
            "hostMount": "/Users/me/workspace",
            "defaultModel": "anthropic/claude-sonnet-4-0",
            "extensionMode": "explicit",
            "extensions": ["memory", "todos"],
            "createdAt": 1700000000000,
            "updatedAt": 1700001000000
        }
        """
        let ws = try JSONDecoder().decode(Workspace.self, from: json.data(using: .utf8)!)

        #expect(ws.id == "w1")
        #expect(ws.name == "Development")
        #expect(ws.description == "Dev workspace")
        #expect(ws.icon == .symbol("hammer"))
        #expect(ws.systemPrompt == "You are helpful")
        #expect(ws.systemPromptMode == .append)
        #expect(ws.hostMount == "/Users/me/workspace")
        #expect(ws.createdAt.timeIntervalSince1970 == 1700000000)
        #expect(ws.updatedAt.timeIntervalSince1970 == 1700001000)
    }

    @Test func decodeMinimalWorkspace() throws {
        let json = """
        {
            "id": "w2",
            "name": "Minimal",
            "skills": [],
            "createdAt": 1700000000000,
            "updatedAt": 1700000000000
        }
        """
        let ws = try JSONDecoder().decode(Workspace.self, from: json.data(using: .utf8)!)

        #expect(ws.id == "w2")
        #expect(ws.description == nil)
        #expect(ws.icon == .defaultValue)
        #expect(ws.systemPrompt == nil)
        #expect(ws.systemPromptMode == .append)
        #expect(ws.hostMount == nil)
    }

    @Test func encodeDecodeRoundTrip() throws {
        let json = """
        {
            "id": "w3", "name": "RT",
            "description": "test", "icon": {"kind":"symbol","name":"star"},
            "skills": ["fetch"],
            "systemPrompt": "prompt", "systemPromptMode": "append", "hostMount": "/work",
            "extensionMode": "explicit", "extensions": ["custom-ext"],
            "createdAt": 1700000000000, "updatedAt": 1700001000000
        }
        """
        let original = try JSONDecoder().decode(Workspace.self, from: json.data(using: .utf8)!)
        let encoded = try JSONEncoder().encode(original)
        let encodedObject = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(encodedObject["skills"] == nil)
        #expect(encodedObject["extensions"] == nil)
        #expect(encodedObject["defaultModel"] == nil)
        let decoded = try JSONDecoder().decode(Workspace.self, from: encoded)
        #expect(original == decoded)
    }

    @Test func decodeWorkspaceWithoutRuntimeField() throws {
        let json = """
        {
            "id": "w4", "name": "NoRuntimeField",
            "skills": [], "createdAt": 0, "updatedAt": 0
        }
        """
        let ws = try JSONDecoder().decode(Workspace.self, from: json.data(using: .utf8)!)
        #expect(ws.id == "w4")
        #expect(ws.name == "NoRuntimeField")
    }
}

// MARK: - TraceEvent Codable

@Suite("TraceEvent Codable")
struct TraceEventCodableTests {

    @Test func decodeUserEvent() throws {
        let json = """
        {"id":"e1","type":"user","timestamp":"2025-01-01T00:00:00Z","text":"hello"}
        """
        let event = try JSONDecoder().decode(TraceEvent.self, from: json.data(using: .utf8)!)
        #expect(event.id == "e1")
        #expect(event.type == .user)
        #expect(event.text == "hello")
        #expect(event.tool == nil)
    }

    @Test func decodeUserEventWithStoredImageMedia() throws {
        let json = """
        {
            "id":"e1","type":"user","timestamp":"2025-01-01T00:00:00Z","text":"look at this",
            "media":[{
                "kind":"image","id":"att_user_AbCd","mimeType":"image/png",
                "sessionId":"session-owner",
                "fileName":"user-image.png","sizeBytes":68,"storageKey":"s1/att_user_AbCd.png",
                "sha256":"abc","width":1206,"height":2622
            }]
        }
        """
        let event = try JSONDecoder().decode(TraceEvent.self, from: json.data(using: .utf8)!)
        #expect(event.type == .user)
        #expect(event.text == "look at this")
        let media = try #require(event.media?.first)
        #expect(media.kind == "image")
        #expect(media.id == "att_user_AbCd")
        #expect(media.mimeType == "image/png")
        #expect(media.fileName == "user-image.png")
        #expect(media.sizeBytes == 68)
        #expect(media.width == 1206)
        #expect(media.height == 2622)
        #expect(media.durationSeconds == nil)
        #expect(media.sessionId == "session-owner")
        #expect(media.inline == nil)
    }

    @Test func decodeUserEventWithInlineImagePlaceholder() throws {
        let json = """
        {
            "id":"e1","type":"user","timestamp":"2025-01-01T00:00:00Z",
            "text":"data:image/png;base64,AAAA",
            "media":[{"kind":"image","mimeType":"image/png","inline":true}]
        }
        """
        let event = try JSONDecoder().decode(TraceEvent.self, from: json.data(using: .utf8)!)
        let media = try #require(event.media?.first)
        #expect(media.id == nil)
        #expect(media.inline == true)
        #expect(media.mimeType == "image/png")
    }

    @Test func decodeUserEventWithoutMediaStaysInline() throws {
        let json = """
        {"id":"e1","type":"user","timestamp":"2025-01-01T00:00:00Z","text":"data:image/png;base64,AAAA"}
        """
        let event = try JSONDecoder().decode(TraceEvent.self, from: json.data(using: .utf8)!)
        #expect(event.media == nil)
    }

    @Test func decodeAssistantEventWithOptionalStructuralIdentity() throws {
        let indexedJSON = """
        {"id":"e2","type":"assistant","timestamp":"2025-01-01T00:00:00Z","text":"world","contentIndex":3,"runOrdinal":1}
        """
        let indexed = try JSONDecoder().decode(
            TraceEvent.self,
            from: indexedJSON.data(using: .utf8)!
        )
        #expect(indexed.type == .assistant)
        #expect(indexed.text == "world")
        #expect(indexed.contentIndex == 3)
        #expect(indexed.runOrdinal == 1)

        let olderJSON = """
        {"id":"e2-old","type":"assistant","timestamp":"2025-01-01T00:00:00Z","text":"world"}
        """
        let older = try JSONDecoder().decode(TraceEvent.self, from: olderJSON.data(using: .utf8)!)
        #expect(older.contentIndex == nil)
        #expect(older.runOrdinal == nil)
    }

    @Test func decodeToolCallEvent() throws {
        let json = """
        {
            "id":"e3","type":"toolCall","timestamp":"2025-01-01T00:00:00Z",
            "tool":"bash","args":{"command":"ls -la"},
            "callSegments":[{"text":"$ ","style":"bold"},{"text":"ls -la","style":"accent"}]
        }
        """
        let event = try JSONDecoder().decode(TraceEvent.self, from: json.data(using: .utf8)!)
        #expect(event.type == .toolCall)
        #expect(event.tool == "bash")
        #expect(event.args?["command"] == .string("ls -la"))
        #expect(event.callSegments?.map(\.text) == ["$ ", "ls -la"])
        #expect(event.text == nil)
    }

    @Test func decodeToolResultEvent() throws {
        let json = """
        {
            "id":"e4","type":"toolResult","timestamp":"2025-01-01T00:00:00Z",
            "output":"file.txt","toolCallId":"tc1","toolName":"bash","isError":false,
            "resultSegments":[{"text":"done","style":"success"}]
        }
        """
        let event = try JSONDecoder().decode(TraceEvent.self, from: json.data(using: .utf8)!)
        #expect(event.type == .toolResult)
        #expect(event.output == "file.txt")
        #expect(event.toolCallId == "tc1")
        #expect(event.toolName == "bash")
        #expect(event.isError == false)
        #expect(event.resultSegments?.map(\.text) == ["done"])
    }

    @Test func decodeThinkingEvent() throws {
        let json = """
        {"id":"e5","type":"thinking","timestamp":"2025-01-01T00:00:00Z","thinking":"Let me consider..."}
        """
        let event = try JSONDecoder().decode(TraceEvent.self, from: json.data(using: .utf8)!)
        #expect(event.type == .thinking)
        #expect(event.thinking == "Let me consider...")
    }

    @Test func decodeSystemEvent() throws {
        let json = """
        {"id":"e6","type":"system","timestamp":"2025-01-01T00:00:00Z","text":"Session started"}
        """
        let event = try JSONDecoder().decode(TraceEvent.self, from: json.data(using: .utf8)!)
        #expect(event.type == .system)
    }

    @Test func decodeCompactionEvent() throws {
        let json = """
        {"id":"e7","type":"compaction","timestamp":"2025-01-01T00:00:00Z","text":"Context compacted"}
        """
        let event = try JSONDecoder().decode(TraceEvent.self, from: json.data(using: .utf8)!)
        #expect(event.type == .compaction)
    }

    @Test func decodeCompatibleLifecycleMetadata() throws {
        let json = """
        {
            "id":"result-1","type":"toolResult","timestamp":"2025-01-01T00:00:03Z",
            "output":"done","toolCallId":"tc1","toolName":"bash","isError":false,
            "lifecycleBefore":[
                {"id":"start-1","event":"toolStart","timestamp":"2025-01-01T00:00:01Z","toolCallId":"tc1","toolName":"bash"},
                {"id":"end-1","event":"toolEnd","timestamp":"2025-01-01T00:00:03Z","toolCallId":"tc1","toolName":"bash","isError":false}
            ]
        }
        """
        let event = try JSONDecoder().decode(TraceEvent.self, from: json.data(using: .utf8)!)

        #expect(event.type == .toolResult)
        #expect(event.lifecycleBefore?.map(\.event) == [.toolStart, .toolEnd])
        #expect(event.lifecycleBefore?.allSatisfy { $0.toolCallId == "tc1" } == true)
    }

    @Test func allEventTypes() throws {
        let types: [(String, TraceEventType)] = [
            ("user", .user),
            ("assistant", .assistant),
            ("toolCall", .toolCall),
            ("toolResult", .toolResult),
            ("thinking", .thinking),
            ("system", .system),
            ("compaction", .compaction),
        ]
        for (raw, expected) in types {
            let json = """
            {"id":"e","type":"\(raw)","timestamp":"t"}
            """
            let event = try JSONDecoder().decode(TraceEvent.self, from: json.data(using: .utf8)!)
            #expect(event.type == expected)
        }
    }
}

// MARK: - SkillInfo Codable

@Suite("SkillInfo Codable")
struct SkillInfoCodableTests {

    @Test func decodeSkillInfo() throws {
        let json = """
        {
            "name": "searxng",
            "description": "Private web search",
            "path": "/Users/me/.pi/agent/skills/searxng"
        }
        """
        let skill = try JSONDecoder().decode(SkillInfo.self, from: json.data(using: .utf8)!)
        #expect(skill.name == "searxng")
        #expect(skill.description == "Private web search")
        #expect(skill.builtIn == true)
        #expect(skill.id == "searxng")
    }

    @Test func encodeDecodeRoundTrip() throws {
        let json = """
        {
            "name": "tmux",
            "description": "Terminal multiplexer",
            "path": "/path/to/tmux",
            "builtIn": false
        }
        """
        let original = try JSONDecoder().decode(SkillInfo.self, from: json.data(using: .utf8)!)
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(SkillInfo.self, from: encoded)
        #expect(original == decoded)
    }
}
