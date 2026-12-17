import Foundation
import Testing
@testable import PiDeviceKit

/// Sign in with ChatGPT on the device: the server's provider-auth routes and pi-ai's own login and refresh running
/// in the host runtime, the browser callback on the host's loopback listener, and the token endpoint stubbed on
/// loopback (the bundle's requests to auth.openai.com are pointed at the stub; nothing reaches the network).
@Suite(.serialized)
struct ProviderSignInTests {
    private static let directScope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"

    private static func tokenResponse(access: String, refresh: String, idToken: Bool, delayMs: Int = 0) throws -> AnthropicStubServer.ScriptedResponse {
        var body: [String: Any] = [
            "access_token": access,
            "refresh_token": refresh,
            "scope": directScope,
            "expires_in": 3600,
            "token_type": "Bearer",
        ]
        if idToken { body["id_token"] = "header.payload.signature" }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        return AnthropicStubServer.ScriptedResponse(
            statusCode: 200,
            statusText: "OK",
            headers: [("Content-Type", "application/json")],
            chunks: [json],
            chunkDelayMs: delayMs,
            stallAfterChunks: false,
            onStalled: nil,
            onDisconnect: nil
        )
    }

    /// A host runtime over `credentials` whose requests to OpenAI's auth server go to `stub`.
    private static func hostRuntime(_ sandbox: Sandbox, credentials: PiCredentialStore, stub: AnthropicStubServer, deviceId: String) async throws -> PiRuntime {
        var config = sandbox.configuration
        config.credentials = credentials
        let runtime = try await PiRuntime(configuration: config)
        _ = try await runtime.evaluate("""
        (() => {
            const realFetch = globalThis.fetch;
            globalThis.fetch = (input, init) => realFetch(String(input).replace("https://auth.openai.com", "\(stub.baseURL)"), init);
            return "ok";
        })()
        """)
        _ = try await runtime.call("hostOpen", try jsonString(["deviceId": deviceId]))
        return runtime
    }

    private static func request(_ runtime: PiRuntime, _ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> (status: Int, body: [String: Any]) {
        var payload: [String: Any] = ["method": method, "path": path]
        if let body { payload["body"] = try jsonString(body) }
        let answer = try json(try await runtime.call("hostRequest", try jsonString(payload)))
        return (try #require(answer["status"] as? Int), try #require(answer["body"] as? [String: Any]))
    }

    private static func flow(_ runtime: PiRuntime, _ flowId: String, until done: ([String: Any]) -> Bool) async throws -> [String: Any] {
        for _ in 0..<200 {
            let answer = try await request(runtime, "GET", "/provider-auth/flows/\(flowId)")
            let flow = try #require(answer.body["flow"] as? [String: Any])
            if done(flow) { return flow }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw TestTimeout()
    }

    private struct TestTimeout: Error {}

    private static func storedCredential(_ backing: PiMemoryCredentialBacking, _ providerId: String) throws -> [String: Any]? {
        guard let data = try backing.readCredential(providerId: providerId) else { return nil }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    @Test func signInThroughLoopbackCallbackStoresCredentialWithItsExtraFields() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let stub = try AnthropicStubServer(responses: [try Self.tokenResponse(access: "access-1", refresh: "refresh-1", idToken: true)])
        defer { stub.stop() }
        let backing = PiMemoryCredentialBacking()
        let deviceId = UUID().uuidString
        let runtime = try await Self.hostRuntime(sandbox, credentials: PiCredentialStore(backing: backing), stub: stub, deviceId: deviceId)
        defer { Task { await runtime.tearDown(retainDatabase: false) } }

        let status = try await Self.request(runtime, "GET", "/provider-auth/status")
        let providers = try #require(status.body["providers"] as? [[String: Any]])
        let openai = try #require(providers.first { $0["id"] as? String == "openai" })
        let oauth = try #require(openai["oauth"] as? [String: Any])
        #expect(oauth["supportsServerBrowserLaunch"] as? Bool == false)
        #expect(oauth["phoneLoopbackCallback"] as? Bool == true)
        let presentation = try #require(oauth["presentation"] as? [String: Any])
        #expect(presentation["actionTitle"] as? String == "Continue with ChatGPT")
        #expect(presentation["manageUsageUrl"] as? String == "https://chatgpt.com/settings/usage")
        #expect(openai["authenticated"] as? Bool == false)
        let anthropic = try #require(providers.first { $0["id"] as? String == "anthropic" })
        #expect(anthropic["oauth"] == nil, "only ChatGPT sign-in runs on the device")
        #expect(anthropic["supportsApiKey"] as? Bool == true)

        let refused = try await Self.request(runtime, "POST", "/provider-auth/flows", ["providerId": "openai", "launchMode": "server_browser"])
        #expect(refused.status == 400)

        let started = try await Self.request(runtime, "POST", "/provider-auth/flows", ["providerId": "openai", "launchMode": "phone_browser"])
        #expect(started.status == 201)
        let flowId = try #require((started.body["flow"] as? [String: Any])?["flowId"] as? String)
        let waiting = try await Self.flow(runtime, flowId) { $0["status"] as? String == "awaiting_manual_code" }
        let authURLString = try #require((waiting["auth"] as? [String: Any])?["url"] as? String)
        let authURL = try #require(URL(string: authURLString))
        let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: authURL, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(authURL.host == "auth.openai.com")
        #expect(query["agent_name_hint"] == "Oppi")
        #expect(query["ext_agent_host_id"] == "urn:uuid:\(deviceId.lowercased())")
        #expect(query["redirect_uri"] == "http://127.0.0.1:1455/auth/callback")
        let state = try #require(query["state"])

        // The browser's redirect, answered by the host's listener and pi-ai's callback handler.
        var callback = URLComponents(string: "http://127.0.0.1:1455/auth/callback")!
        callback.queryItems = [
            URLQueryItem(name: "code", value: "code-1"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "client_id", value: "app_issued_client"),
        ]
        let callbackURL = try #require(callback.url)
        let (page, response) = try await URLSession.shared.data(from: callbackURL)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: page, as: UTF8.self).contains("ChatGPT authentication completed"))

        let finished = try await Self.flow(runtime, flowId) { ($0["status"] as? String).map { ["completed", "failed", "cancelled", "expired"].contains($0) } ?? false }
        #expect(finished["status"] as? String == "completed", "\(finished)")

        let stored = try #require(try Self.storedCredential(backing, "openai"))
        #expect(stored["type"] as? String == "oauth")
        #expect(stored["access"] as? String == "access-1")
        #expect(stored["refresh"] as? String == "refresh-1")
        #expect(stored["clientId"] as? String == "app_issued_client")
        #expect((stored["scopes"] as? [String])?.contains("chatgpt.tokens.use.direct") == true)

        let tokenRequest = try #require(stub.requests.first)
        let form = String(decoding: tokenRequest.body, as: UTF8.self)
        #expect(tokenRequest.path == "/api/accounts/oauth/token")
        #expect(form.contains("grant_type=authorization_code"))
        #expect(form.contains("client_id=app_issued_client"))
        #expect(form.contains("code=code-1"))

        let after = try await Self.request(runtime, "GET", "/provider-auth/status")
        let signedIn = try #require((after.body["providers"] as? [[String: Any]])?.first { $0["id"] as? String == "openai" })
        #expect(signedIn["authenticated"] as? Bool == true)
        #expect(signedIn["credentialType"] as? String == "oauth")

        // The listener is gone once the flow ends.
        await #expect(throws: (any Error).self) {
            _ = try await URLSession.shared.data(from: callbackURL)
        }
    }

    @Test func expiredTokenRefreshesOnceAcrossRuntimes() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let other = try Sandbox()
        defer { other.remove() }
        // Two scripted answers: a second refresh would take the second token, and the test would see it.
        let stub = try AnthropicStubServer(responses: [
            try Self.tokenResponse(access: "access-2", refresh: "refresh-2", idToken: false, delayMs: 400),
            try Self.tokenResponse(access: "access-3", refresh: "refresh-3", idToken: false),
        ])
        defer { stub.stop() }
        let backing = PiMemoryCredentialBacking([
            "openai": try JSONSerialization.data(withJSONObject: [
                "type": "oauth", "access": "access-1", "refresh": "refresh-1", "expires": 0,
                "clientId": "app_issued_client", "scopes": ["chatgpt.tokens.use.direct"],
            ]),
        ])
        let credentials = PiCredentialStore(backing: backing)
        let first = try await Self.hostRuntime(sandbox, credentials: credentials, stub: stub, deviceId: UUID().uuidString)
        let second = try await Self.hostRuntime(other, credentials: credentials, stub: stub, deviceId: UUID().uuidString)
        defer {
            Task {
                await first.tearDown(retainDatabase: false)
                await second.tearDown(retainDatabase: false)
            }
        }

        async let firstAuth = first.evaluateAsync("__PiDeviceInternal.resolveAuth('openai')")
        async let secondAuth = second.evaluateAsync("__PiDeviceInternal.resolveAuth('openai')")
        let answers = try await [firstAuth, secondAuth].map { try json($0) }

        #expect(answers.map { $0["apiKey"] as? String } == ["access-2", "access-2"])
        #expect(stub.requests.count == 1, "one refresh for both runtimes")
        let refreshRequest = try #require(stub.requests.first)
        let form = String(decoding: refreshRequest.body, as: UTF8.self)
        #expect(form.contains("grant_type=refresh_token"))
        #expect(form.contains("refresh_token=refresh-1"))
        let stored = try #require(try Self.storedCredential(backing, "openai"))
        #expect(stored["refresh"] as? String == "refresh-2")
        #expect(stored["clientId"] as? String == "app_issued_client")
    }

    @Test func cancelledUpdateLeavesTheLockQueueWithoutWaitingForTheHolder() async throws {
        let credentials = PiCredentialStore(backing: PiMemoryCredentialBacking())
        let (held, holding) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        let holder = Task {
            try await credentials.modify(providerId: "openai") { _ in
                holding.yield()
                for await _ in released { break }
                return .keep
            }
        }
        for await _ in held { break }

        let waiter = Task { try await credentials.modify(providerId: "openai") { _ in .keep } }
        try await Task.sleep(for: .milliseconds(50))
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }

        release.yield()
        _ = try await holder.value
        // The cancelled waiter is gone from the queue: the lock goes to the next caller.
        _ = try await credentials.modify(providerId: "openai") { _ in .keep }
    }

    @Test func invalidGrantSignsOutAndAsksToSignInAgain() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let stub = try AnthropicStubServer(responses: [
            .json(status: 400, statusText: "Bad Request", body: #"{"error":"invalid_grant","error_description":"refresh token revoked"}"#),
        ])
        defer { stub.stop() }
        let backing = PiMemoryCredentialBacking([
            "openai": try JSONSerialization.data(withJSONObject: [
                "type": "oauth", "access": "access-1", "refresh": "refresh-dead", "expires": 0,
                "clientId": "app_issued_client", "scopes": ["chatgpt.tokens.use.direct"],
            ]),
        ])
        let runtime = try await Self.hostRuntime(sandbox, credentials: PiCredentialStore(backing: backing), stub: stub, deviceId: UUID().uuidString)
        defer { Task { await runtime.tearDown(retainDatabase: false) } }

        var message = ""
        do {
            _ = try await runtime.evaluateAsync("__PiDeviceInternal.resolveAuth('openai')")
        } catch {
            message = "\(error)"
        }
        #expect(message.contains("Sign in again"), "\(message)")
        #expect(!message.contains("refresh-dead"), "the refresh token never reaches an error")
        #expect(try backing.readCredential(providerId: "openai") == nil)

        let status = try await Self.request(runtime, "GET", "/provider-auth/status")
        let openai = try #require((status.body["providers"] as? [[String: Any]])?.first { $0["id"] as? String == "openai" })
        #expect(openai["authenticated"] as? Bool == false)
    }
}
