import Foundation
import Network
import Testing
@testable import PiDeviceKit

@Suite("PiDeviceKit custom endpoints and URL policy")
struct CustomEndpointTests {
    // MARK: - Host-class table (Swift + JS parity)

    struct HostClassCase: Sendable {
        let host: String
        let expectedClass: PiEndpointHostClass
        let expectedDestination: PiEndpointDestinationKind
        let allowsHTTP: Bool
    }

    static let hostClassTable: [HostClassCase] = [
        // Loopback
        HostClassCase(host: "127.0.0.1", expectedClass: .loopback, expectedDestination: .network, allowsHTTP: true),
        HostClassCase(host: "127.0.1.2", expectedClass: .loopback, expectedDestination: .network, allowsHTTP: true),
        HostClassCase(host: "localhost", expectedClass: .loopback, expectedDestination: .network, allowsHTTP: true),
        HostClassCase(host: "LOCALHOST.", expectedClass: .loopback, expectedDestination: .network, allowsHTTP: true),
        HostClassCase(host: "[::1]", expectedClass: .loopback, expectedDestination: .network, allowsHTTP: true),
        HostClassCase(host: "[0:0:0:0:0:0:0:1]", expectedClass: .loopback, expectedDestination: .network, allowsHTTP: true),
        HostClassCase(host: "[::ffff:127.0.0.1]", expectedClass: .loopback, expectedDestination: .network, allowsHTTP: true),

        // Tailscale IP literals (100.64.0.0/10, fd7a:115c:a1e0::/48)
        HostClassCase(host: "100.64.0.1", expectedClass: .tailscaleIP, expectedDestination: .network, allowsHTTP: true),
        HostClassCase(host: "100.100.100.100", expectedClass: .tailscaleIP, expectedDestination: .network, allowsHTTP: true),
        HostClassCase(host: "100.127.255.254", expectedClass: .tailscaleIP, expectedDestination: .network, allowsHTTP: true),
        HostClassCase(host: "[fd7a:115c:a1e0::1]", expectedClass: .tailscaleIP, expectedDestination: .network, allowsHTTP: true),
        HostClassCase(host: "[FD7A:115C:A1E0:1234::42]", expectedClass: .tailscaleIP, expectedDestination: .network, allowsHTTP: true),
        HostClassCase(host: "[::ffff:100.64.1.9]", expectedClass: .tailscaleIP, expectedDestination: .network, allowsHTTP: true),

        // Tailscale MagicDNS (https only, network destination)
        HostClassCase(host: "mac-studio.example.ts.net", expectedClass: .tailscaleMagicDNS, expectedDestination: .network, allowsHTTP: false),
        HostClassCase(host: "box.tail1234.ts.net.", expectedClass: .tailscaleMagicDNS, expectedDestination: .network, allowsHTTP: false),
        HostClassCase(host: "node.beta.tailscale.net", expectedClass: .tailscaleMagicDNS, expectedDestination: .network, allowsHTTP: false),

        // RFC 1918 & non-Tailscale IPv6 ULA (https only)
        HostClassCase(host: "10.0.0.1", expectedClass: .rfc1918, expectedDestination: .cloud, allowsHTTP: false),
        HostClassCase(host: "172.16.0.1", expectedClass: .rfc1918, expectedDestination: .cloud, allowsHTTP: false),
        HostClassCase(host: "172.31.255.254", expectedClass: .rfc1918, expectedDestination: .cloud, allowsHTTP: false),
        HostClassCase(host: "192.168.1.20", expectedClass: .rfc1918, expectedDestination: .cloud, allowsHTTP: false),
        HostClassCase(host: "[fd00::1]", expectedClass: .rfc1918, expectedDestination: .cloud, allowsHTTP: false),
        HostClassCase(host: "[fd7a:115c:a1e1::1]", expectedClass: .rfc1918, expectedDestination: .cloud, allowsHTTP: false),
        HostClassCase(host: "[::ffff:192.168.1.20]", expectedClass: .rfc1918, expectedDestination: .cloud, allowsHTTP: false),

        // Link-local (https only)
        HostClassCase(host: "169.254.1.1", expectedClass: .linkLocal, expectedDestination: .cloud, allowsHTTP: false),
        HostClassCase(host: "[fe80::1]", expectedClass: .linkLocal, expectedDestination: .cloud, allowsHTTP: false),

        // .local (https only)
        HostClassCase(host: "mac-studio.local", expectedClass: .dotLocal, expectedDestination: .cloud, allowsHTTP: false),
        HostClassCase(host: "printer.local.", expectedClass: .dotLocal, expectedDestination: .cloud, allowsHTTP: false),

        // Unqualified short names (https only)
        HostClassCase(host: "mac-studio", expectedClass: .unqualifiedName, expectedDestination: .cloud, allowsHTTP: false),
        HostClassCase(host: "omlx", expectedClass: .unqualifiedName, expectedDestination: .cloud, allowsHTTP: false),

        // Public hosts & CIDR boundary checks (https only)
        HostClassCase(host: "100.63.255.255", expectedClass: .publicHost, expectedDestination: .cloud, allowsHTTP: false),
        HostClassCase(host: "100.128.0.1", expectedClass: .publicHost, expectedDestination: .cloud, allowsHTTP: false),
        HostClassCase(host: "172.15.255.255", expectedClass: .publicHost, expectedDestination: .cloud, allowsHTTP: false),
        HostClassCase(host: "172.32.0.1", expectedClass: .publicHost, expectedDestination: .cloud, allowsHTTP: false),
        HostClassCase(host: "api.example.com", expectedClass: .publicHost, expectedDestination: .cloud, allowsHTTP: false),
        HostClassCase(host: "8.8.8.8", expectedClass: .publicHost, expectedDestination: .cloud, allowsHTTP: false),
        HostClassCase(host: "[2606:4700::1]", expectedClass: .publicHost, expectedDestination: .cloud, allowsHTTP: false),
    ]

    /// Hosts that must be rejected as malformed in both Swift and JS classifiers (nil class).
    static let rejectedHosts: [String] = [
        "[fd7a:115c:a1e0::1%25en0]",
        "[fe80::1%25en0]",
        "[::1%25lo0]",
        "fd7a:115c:a1e0::1%en0",
        "example%2ecom",
    ]

    @Test func swiftHostClassifierCoversEveryClassAndScheme() throws {
        // Ensure the table covers every host class case.
        #expect(Set(Self.hostClassTable.map(\.expectedClass)) == Set(PiEndpointHostClass.allCases))

        for entry in Self.hostClassTable {
            let httpsURL = "https://\(entry.host):8444/v1"
            let httpsResult = PiEndpointURLPolicy.validate(urlString: httpsURL)
            switch httpsResult {
            case .success(let validated):
                #expect(validated.hostClass == entry.expectedClass, "https \(entry.host)")
                #expect(validated.destinationKind == entry.expectedDestination, "dest \(entry.host)")
            case .failure(let failure):
                Issue.record("Expected https allowed for \(entry.host), got: \(failure.message)")
            }

            let httpURL = "http://\(entry.host):8444/v1"
            let httpResult = PiEndpointURLPolicy.validate(urlString: httpURL)
            if entry.allowsHTTP {
                switch httpResult {
                case .success(let validated):
                    #expect(validated.hostClass == entry.expectedClass, "http \(entry.host)")
                    #expect(validated.destinationKind == entry.expectedDestination, "http dest \(entry.host)")
                case .failure(let failure):
                    Issue.record("Expected http allowed for \(entry.host), got: \(failure.message)")
                }
            } else {
                switch httpResult {
                case .success:
                    Issue.record("Expected http refused for \(entry.host)")
                case .failure(let failure):
                    #expect(failure.message.contains("https://"), "refusal suggests https for \(entry.host): \(failure.message)")
                    #expect(failure.message.contains("Tailscale"), "refusal suggests Tailscale for \(entry.host): \(failure.message)")
                }
            }
        }

        // Unsupported schemes, malformed URLs, and IPv6 zone-id hosts are refused.
        for bad in ["", "not-a-url", "ftp://127.0.0.1/v1", "file:///etc/hosts", "ws://127.0.0.1:8444/v1", "https:///v1"] {
            if case .success = PiEndpointURLPolicy.validate(urlString: bad) {
                Issue.record("Expected invalid URL refused: \(bad)")
            }
        }
        for rejectedHost in Self.rejectedHosts {
            #expect(PiEndpointURLPolicy.classifyHost(rejectedHost) == nil, "Expected nil class for \(rejectedHost)")
            for scheme in ["http", "https"] {
                if case .success = PiEndpointURLPolicy.validate(urlString: "\(scheme)://\(rejectedHost)/v1") {
                    Issue.record("Expected \(scheme)://\(rejectedHost)/v1 refused")
                }
            }
        }
    }

    @Test func jsFetchBridgeMatchesSwiftHostPolicyForRefusedClasses() async throws {
        let sandbox = try makeSandbox()
        defer { sandbox.cleanup() }
        let runtime = try await PiRuntime(configuration: sandbox.configuration)
        defer { Task { await runtime.tearDown(retainDatabase: false) } }

        let refusedHTTP = Self.hostClassTable.filter { !$0.allowsHTTP }.map { "http://\($0.host):8444/v1" }
        let rejectedZoneURLs = Self.rejectedHosts.flatMap { ["http://\($0)/v1", "https://\($0)/v1"] }
        let allRefused = refusedHTTP + rejectedZoneURLs
        let urlsJSON = String(decoding: try JSONSerialization.data(withJSONObject: allRefused), as: UTF8.self)
        let raw = try await runtime.evaluateAsync("""
        (async () => {
            const urls = \(urlsJSON);
            const results = {};
            for (const url of urls) {
                try {
                    await fetch(url);
                    results[url] = "allowed";
                } catch (error) {
                    results[url] = error.name + ": " + error.message;
                }
            }
            return JSON.stringify(results);
        })()
        """)
        let results = try #require(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: String])
        for url in refusedHTTP {
            let outcome = results[url] ?? "missing"
            #expect(outcome.hasPrefix("TypeError:"), "JS fetch should refuse \(url), got \(outcome)")
            #expect(outcome.contains("https://") && outcome.contains("Tailscale"), "JS refusal should suggest https or Tailscale for \(url): \(outcome)")
        }
        for url in rejectedZoneURLs {
            let outcome = results[url] ?? "missing"
            #expect(outcome.hasPrefix("TypeError:"), "JS fetch should refuse zone-id/percent host \(url), got \(outcome)")
        }
    }

    @Test func proxyRouteProviderIsConsultedForTargetHost() async throws {
        let sandbox = try makeSandbox()
        defer { sandbox.cleanup() }
        let stub = try AnthropicStubServer(responses: [
            .json(status: 200, statusText: "OK", body: #"{"ok":true}"#),
        ])
        defer { stub.stop() }

        let seenHosts = LockedBox<[String]>([])
        var config = sandbox.configuration
        config.proxyRouteProvider = { host in
            seenHosts.withValue { $0.append(host) }
            return nil
        }

        let runtime = try await PiRuntime(configuration: config)
        let status = try await runtime.evaluateAsync("""
        (async () => {
            const res = await fetch("\(stub.baseURL)/ping");
            return String(res.status);
        })()
        """)
        #expect(status == "200")
        #expect(seenHosts.value == ["127.0.0.1"])
        await runtime.tearDown(retainDatabase: false)
    }

    @Test func redirectRefusedWhenProxyRouteChangesFromDirectToProxied() async throws {
        let sandbox = try makeSandbox()
        defer { sandbox.cleanup() }
        // Direct fetch to 127.0.0.1 gets a 307 redirect to a proxied Tailscale host.
        let stub = try AnthropicStubServer(responses: [
            AnthropicStubServer.ScriptedResponse(
                statusCode: 307,
                statusText: "Temporary Redirect",
                headers: [("Location", "https://mac-studio.example.ts.net/v1/chat"), ("Content-Length", "0")],
                chunks: [],
                chunkDelayMs: 0,
                stallAfterChunks: false,
                onStalled: nil,
                onDisconnect: nil
            ),
        ])
        defer { stub.stop() }

        let dummySocks = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: 10801))
        var config = sandbox.configuration
        config.proxyRouteProvider = { host in
            if host == "mac-studio.example.ts.net" {
                return PiRuntimeProxyRoute(cacheKey: "tailnet-1", proxyConfigurations: [dummySocks])
            }
            return nil
        }

        let runtime = try await PiRuntime(configuration: config)
        let outcome = try await runtime.evaluateAsync("""
        (async () => {
            try {
                await fetch("\(stub.baseURL)/start", { method: "POST", body: "secret" });
                return "followed";
            } catch (error) {
                return String(error.message || error);
            }
        })()
        """)
        #expect(outcome.contains("redirect to an unsupported URL"), "Expected redirect refused, got: \(outcome)")
        await runtime.tearDown(retainDatabase: false)
    }

    @Test func plainHTTPToTailscaleLiteralRequiresTailscaleRouteOrUtunInterface() async throws {
        let v4Validation = try PiEndpointURLPolicy.validate(urlString: "http://100.64.1.2:8444/v1").get()
        let v4MappedValidation = try PiEndpointURLPolicy.validate(urlString: "http://[::ffff:100.64.1.2]:8444/v1").get()
        let v6Validation = try PiEndpointURLPolicy.validate(urlString: "http://[fd7a:115c:a1e0::1]:8444/v1").get()
        let httpsValidation = try PiEndpointURLPolicy.validate(urlString: "https://100.64.1.2:8444/v1").get()
        let loopbackValidation = try PiEndpointURLPolicy.validate(urlString: "http://127.0.0.1:8444/v1").get()

        // Carrier CGNAT on pdp_ip0 or downed utun does not count as Tailscale.
        let cellularOnly = [
            PiNetworkInterfaceAddress(name: "pdp_ip0", address: "100.64.10.5", isUp: true),
            PiNetworkInterfaceAddress(name: "en0", address: "192.168.1.5", isUp: true),
            PiNetworkInterfaceAddress(name: "utun0", address: "100.64.10.6", isUp: false),
            PiNetworkInterfaceAddress(name: "utun1", address: "10.0.0.2", isUp: true),
        ]
        #expect(PiEndpointURLPolicy.verifyTailscaleTransport(
            for: v4Validation,
            routedOverEmbeddedTailnet: false,
            interfaces: { cellularOnly }
        ) == "Tailscale isn't connected")
        #expect(PiEndpointURLPolicy.verifyTailscaleTransport(
            for: v4MappedValidation,
            routedOverEmbeddedTailnet: false,
            interfaces: { cellularOnly }
        ) == "Tailscale isn't connected")
        #expect(PiEndpointURLPolicy.verifyTailscaleTransport(
            for: v6Validation,
            routedOverEmbeddedTailnet: false,
            interfaces: { cellularOnly }
        ) == "Tailscale isn't connected")

        // HTTPS and loopback are unaffected when Tailscale is down.
        #expect(PiEndpointURLPolicy.verifyTailscaleTransport(
            for: httpsValidation,
            routedOverEmbeddedTailnet: false,
            interfaces: { [] }
        ) == nil)
        #expect(PiEndpointURLPolicy.verifyTailscaleTransport(
            for: loopbackValidation,
            routedOverEmbeddedTailnet: false,
            interfaces: { [] }
        ) == nil)

        // Embedded tailnet proxy allows plain HTTP without a system utun interface.
        #expect(PiEndpointURLPolicy.verifyTailscaleTransport(
            for: v4Validation,
            routedOverEmbeddedTailnet: true,
            interfaces: { [] }
        ) == nil)
        #expect(PiEndpointURLPolicy.verifyTailscaleTransport(
            for: v6Validation,
            routedOverEmbeddedTailnet: true,
            interfaces: { [] }
        ) == nil)

        // Active utun with Tailscale IPv4 allows IPv4 & v4-mapped, not IPv6.
        let utunV4 = [PiNetworkInterfaceAddress(name: "utun4", address: "100.100.1.2", isUp: true)]
        #expect(PiEndpointURLPolicy.verifyTailscaleTransport(
            for: v4Validation,
            routedOverEmbeddedTailnet: false,
            interfaces: { utunV4 }
        ) == nil)
        #expect(PiEndpointURLPolicy.verifyTailscaleTransport(
            for: v4MappedValidation,
            routedOverEmbeddedTailnet: false,
            interfaces: { utunV4 }
        ) == nil)
        #expect(PiEndpointURLPolicy.verifyTailscaleTransport(
            for: v6Validation,
            routedOverEmbeddedTailnet: false,
            interfaces: { utunV4 }
        ) == "Tailscale isn't connected")

        // Active utun with Tailscale IPv6 allows IPv6.
        let utunV6 = [PiNetworkInterfaceAddress(name: "utun4", address: "fd7a:115c:a1e0::9", isUp: true)]
        #expect(PiEndpointURLPolicy.verifyTailscaleTransport(
            for: v6Validation,
            routedOverEmbeddedTailnet: false,
            interfaces: { utunV6 }
        ) == nil)

        // Fetch bridge enforces the same check at request time.
        let sandbox = try makeSandbox()
        defer { sandbox.cleanup() }
        var config = sandbox.configuration
        config.networkInterfacesProvider = { cellularOnly }
        let runtime = try await PiRuntime(configuration: config)
        let outcome = try await runtime.evaluateAsync("""
        (async () => {
            try {
                await fetch("http://100.64.1.2:8444/v1/models");
                return "allowed";
            } catch (error) {
                return String(error.message || error);
            }
        })()
        """)
        #expect(outcome.contains("Tailscale isn't connected"), "Expected Tailscale refusal, got: \(outcome)")
        await runtime.tearDown(retainDatabase: false)
    }

    // MARK: - Custom endpoint turns against loopback fixtures

    @Test func customOpenAICompletionsEndpointToolCallAndCompat() async throws {
        let sandbox = try makeSandbox()
        defer { sandbox.cleanup() }

        let modelId = "qwen4-35b-a3b"
        let stub = try AnthropicStubServer(responses: [
            .sse(try OpenAICompletionsSSE.toolCall(
                completionId: "chatcmpl_custom_1",
                model: modelId,
                toolCallId: "call_custom_write_1",
                toolName: "write",
                arguments: ["path": "omlx-note.txt", "content": "hello from omlx"]
            )),
            .sse(try OpenAICompletionsSSE.text(
                completionId: "chatcmpl_custom_2",
                model: modelId,
                chunks: ["Wrote ", "omlx-note.txt."]
            )),
        ])
        defer { stub.stop() }

        // Keyless custom endpoint (credentialProvider returns nil) with oMLX-style compat.
        let runtime = try await PiRuntime(configuration: sandbox.configuration)
        _ = try await runtime.call("open", try jsonString([
            "model": ["provider": "mac-studio-omlx", "modelId": modelId],
            "thinkingLevel": "low",
            "partialIntervalMs": 1,
            "customEndpoints": [[
                "id": "mac-studio-omlx",
                "name": "Mac Studio oMLX",
                "api": "openai-completions",
                "baseUrl": "\(stub.baseURL)/v1",
                "models": [[
                    "id": modelId,
                    "name": "Qwen4 35B A3B",
                    "contextWindow": 131_072,
                    "maxTokens": 8192,
                    "reasoning": true,
                ]],
                "compat": [
                    "thinkingFormat": "chat-template",
                    "maxTokensField": "max_tokens",
                    "chatTemplateKwargs": [
                        "enable_thinking": ["$var": "thinking.enabled"],
                    ],
                ],
            ]],
        ]))

        let submitted = try parseJSON(try await runtime.call("submit", "Write omlx-note.txt", "custom-openai-1"))
        let submissionId = try #require(submitted["submissionId"] as? String)
        let settled = try parseJSON(try await runtime.call("wait", submissionId))
        #expect(settled["status"] as? String == "done", "\(settled)")

        let written = try String(contentsOf: sandbox.workspace.appendingPathComponent("omlx-note.txt"), encoding: .utf8)
        #expect(written == "hello from omlx")

        let requests = stub.requests
        #expect(requests.count == 2)
        #expect(requests[0].path == "/v1/chat/completions")
        let firstBody = try #require(requests[0].jsonBody)
        #expect(firstBody["model"] as? String == modelId)
        // compat.maxTokensField == "max_tokens" must be respected in the outgoing request.
        #expect(firstBody["max_tokens"] != nil)
        #expect(firstBody["max_completion_tokens"] == nil)
        let kwargs = firstBody["chat_template_kwargs"] as? [String: Any]
        #expect(kwargs?["enable_thinking"] as? Bool == true)

        _ = try await runtime.call("close")
        await runtime.tearDown(retainDatabase: false)
    }

    @Test func customAnthropicMessagesEndpointTurnWithApiKey() async throws {
        let sandbox = try makeSandbox()
        defer { sandbox.cleanup() }

        let modelId = "claude-gateway-1"
        let stub = try AnthropicStubServer(responses: [
            .sse(try AnthropicSSE.text(
                messageId: "msg_custom_ant_1",
                model: modelId,
                chunks: ["Hello ", "from custom Anthropic endpoint."]
            )),
        ])
        defer { stub.stop() }

        let requestedProviders = LockedBox<[String]>([])
        var config = sandbox.configuration
        config.credentialProvider = { providerId in
            requestedProviders.withValue { $0.append(providerId) }
            guard providerId == "corp-anthropic" else { return nil }
            let data = try JSONSerialization.data(withJSONObject: ["type": "api_key", "key": "sk-custom-ant-key"])
            return String(decoding: data, as: UTF8.self)
        }

        let runtime = try await PiRuntime(configuration: config)
        _ = try await runtime.call("open", try jsonString([
            "model": ["provider": "corp-anthropic", "modelId": modelId],
            "partialIntervalMs": 1,
            "customEndpoints": [[
                "id": "corp-anthropic",
                "name": "Corp Anthropic",
                "api": "anthropic-messages",
                "baseUrl": stub.baseURL,
                "models": [[
                    "id": modelId,
                    "name": "Claude Gateway",
                    "contextWindow": 200_000,
                ]],
                "compat": [
                    "supportsCacheControlOnTools": false,
                ],
            ]],
        ]))

        let submitted = try parseJSON(try await runtime.call("submit", "Say hello", "custom-ant-1"))
        let submissionId = try #require(submitted["submissionId"] as? String)
        let settled = try parseJSON(try await runtime.call("wait", submissionId))
        #expect(settled["status"] as? String == "done", "\(settled)")

        let requests = stub.requests
        #expect(requests.count == 1)
        #expect(requests[0].path.hasPrefix("/v1/messages"), "\(requests[0].path)")
        #expect(requests[0].headers["x-api-key"] == "sk-custom-ant-key")
        #expect(requestedProviders.value.contains("corp-anthropic"))

        let transcript = try JSONSerialization.jsonObject(
            with: Data(try await runtime.call("transcript").utf8)
        ) as? [[String: Any]]
        let assistantText = transcript?.last?["text"] as? String ?? ""
        #expect(assistantText.contains("Hello from custom Anthropic endpoint."))

        _ = try await runtime.call("close")
        await runtime.tearDown(retainDatabase: false)
    }

    @Test func invalidCustomEndpointIsSkippedWithoutBlockingHealthyEndpointsOrBuiltIns() async throws {
        let sandbox = try makeSandbox()
        defer { sandbox.cleanup() }
        let stub = try AnthropicStubServer(responses: [
            .sse(try OpenAICompletionsSSE.text(
                completionId: "chatcmpl_healthy_1",
                model: "good-model",
                chunks: ["Healthy endpoint answered."]
            )),
        ])
        defer { stub.stop() }

        let logs = LockedBox<[String]>([])
        let runtime = try await PiRuntime(
            configuration: sandbox.configuration,
            onLog: { level, message in
                if level >= 2 { logs.withValue { $0.append(message) } }
            }
        )

        // Open with BOTH a broken custom endpoint and a healthy one (whose id is "constructor",
        // verifying Object.hasOwn instead of prototype lookup via `in`).
        _ = try await runtime.call("open", try jsonString([
            "model": ["provider": "constructor", "modelId": "good-model"],
            "partialIntervalMs": 1,
            "customEndpoints": [
                [
                    "id": "bad-compat",
                    "name": "Bad Compat",
                    "api": "openai-completions",
                    "baseUrl": "https://example.com/v1",
                    "models": [["id": "m1"]],
                    "compat": [
                        "openRouterRouting": ["order": "x"],
                    ],
                ],
                [
                    "id": "constructor",
                    "name": "Constructor Endpoint",
                    "api": "openai-completions",
                    "baseUrl": "\(stub.baseURL)/v1",
                    "models": [["id": "good-model"]],
                ],
            ],
        ]))

        // Warning logged for the skipped endpoint.
        #expect(logs.value.contains { $0.contains("bad-compat") && $0.contains("compat is invalid") })

        // Healthy endpoint turn succeeds even though bad-compat failed.
        let submitted = try parseJSON(try await runtime.call("submit", "Hello", "good-1"))
        let settled = try parseJSON(try await runtime.call("wait", try #require(submitted["submissionId"] as? String)))
        #expect(settled["status"] as? String == "done", "\(settled)")
        #expect(stub.requests.count == 1)

        // Switching to the broken endpoint fails the turn with its specific validation error.
        _ = try await runtime.call("configure", try jsonString([
            "model": ["provider": "bad-compat", "modelId": "m1"],
        ]))
        do {
            _ = try await runtime.call("submit", "Should fail", "bad-1")
            Issue.record("Expected submit on failed custom endpoint to throw")
        } catch {
            #expect(String(describing: error).contains("compat is invalid"))
        }

        _ = try await runtime.call("close")
        await runtime.tearDown(retainDatabase: false)
    }

    @Test func setCustomEndpointsHotUpdatesRegisteredProvidersOnOpenSession() async throws {
        let sandbox = try makeSandbox()
        defer { sandbox.cleanup() }
        let stub = try AnthropicStubServer(responses: [
            .sse(try OpenAICompletionsSSE.text(
                completionId: "chatcmpl_hot_1",
                model: "hot-model",
                chunks: ["Hot swap worked."]
            )),
        ])
        defer { stub.stop() }

        let runtime = try await PiRuntime(configuration: sandbox.configuration)
        _ = try await runtime.call("open", try jsonString([
            "model": ["provider": "anthropic", "modelId": PiDeviceCatalog.defaultAnthropicModelId],
            "partialIntervalMs": 1,
        ]))

        // Dynamically register a new custom endpoint on the open session and switch to it.
        _ = try await runtime.call("setCustomEndpoints", try jsonString([[
            "id": "hot-omlx",
            "name": "Hot oMLX",
            "api": "openai-completions",
            "baseUrl": "\(stub.baseURL)/v1",
            "models": [["id": "hot-model"]],
        ]]))
        _ = try await runtime.call("configure", try jsonString([
            "model": ["provider": "hot-omlx", "modelId": "hot-model"],
        ]))

        let submitted = try parseJSON(try await runtime.call("submit", "Ping", "hot-1"))
        let settled = try parseJSON(try await runtime.call("wait", try #require(submitted["submissionId"] as? String)))
        #expect(settled["status"] as? String == "done", "\(settled)")
        #expect(stub.requests.count == 1)

        _ = try await runtime.call("close")
        await runtime.tearDown(retainDatabase: false)
    }

    // MARK: - Helpers

    private struct LocalSandbox {
        let root: URL
        let workspace: URL
        let store: URL

        var configuration: PiRuntime.Configuration {
            PiRuntime.Configuration(workspace: workspace, store: store)
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeSandbox() throws -> LocalSandbox {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PiDeviceKitCustomEndpointTests-\(UUID().uuidString)", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let store = root.appendingPathComponent("store/session.sqlite", isDirectory: false)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        return LocalSandbox(root: root, workspace: workspace, store: store)
    }

    private func jsonString(_ object: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func parseJSON(_ raw: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T

    init(_ initial: T) {
        self.storage = initial
    }

    var value: T {
        lock.withLock { storage }
    }

    func withValue(_ body: (inout T) -> Void) {
        lock.withLock { body(&storage) }
    }
}
