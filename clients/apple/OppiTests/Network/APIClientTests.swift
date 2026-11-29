import Testing
import Foundation
import UniformTypeIdentifiers
@testable import Oppi

// swiftlint:disable force_unwrapping

// MARK: - Mock URL Protocol

/// Backward-compatible alias. Shared implementation lives in Support/TestDoubles.swift.
typealias MockURLProtocol = TestURLProtocol

private actor BootstrapDeadlineGate {
    private var expired = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !expired else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func expire() {
        expired = true
        continuation?.resume()
        continuation = nil
    }
}

private actor BootstrapRequestProbe {
    private var started = false
    private var cancelled = false
    private var startContinuation: CheckedContinuation<Void, Never>?
    private var cancellationContinuation: CheckedContinuation<Void, Never>?

    func requestDidStart() {
        started = true
        startContinuation?.resume()
        startContinuation = nil
    }

    func requestDidCancel() {
        cancelled = true
        cancellationContinuation?.resume()
        cancellationContinuation = nil
    }

    func waitForStart() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startContinuation = continuation
        }
    }

    func waitForCancellation() async {
        guard !cancelled else { return }
        await withCheckedContinuation { continuation in
            cancellationContinuation = continuation
        }
    }
}

private final class BlockingBootstrapURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var probe: BootstrapRequestProbe?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let probe = Self.probe {
            Task { await probe.requestDidStart() }
        }
    }

    override func stopLoading() {
        if let probe = Self.probe {
            Task { await probe.requestDidCancel() }
        }
    }
}

private actor AvailabilityFailureRecorder {
    private var recorded: [APIClientAvailabilityFailure] = []

    func record(_ failure: APIClientAvailabilityFailure) {
        recorded.append(failure)
    }

    func failures() -> [APIClientAvailabilityFailure] {
        recorded
    }

    /// Availability observers are fire-and-forget from APIClient.
    func waitForFailures(
        count: Int,
        timeoutMs: Int = 1_000
    ) async -> [APIClientAvailabilityFailure] {
        let attempts = max(1, timeoutMs / 5)
        for _ in 0..<attempts {
            if recorded.count >= count { return recorded }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return recorded
    }
}

@Suite("APIClient", .serialized)
struct APIClientTests {

    private func makeClient() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: config)
        let environment = OppiClientEnvironment(
            baseURL: URL(string: "http://localhost:7749")!,
            bearerToken: "sk_test"
        )
        return APIClient(
            environment: environment,
            configuration: config
        )
    }

    private func cleanup() {
        MockURLProtocol.handler = nil
    }

    /// Query items of a `/files/current` URL by name.
    private func currentFileQuery(_ url: URL?) -> [String: String] {
        let items = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    private func mockResponse(status: Int = 200, json: String) -> (Data, HTTPURLResponse) {
        let data = json.data(using: .utf8)!
        let response = HTTPURLResponse(
            url: URL(string: "http://localhost:7749")!,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        return (data, response)
    }

    private struct UploadCreateRequestBody: Decodable {
        let name: String
        let mimeType: String
        let sizeBytes: Int
        let purpose: String
    }

    private func requestBodyData(_ request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }

        guard let stream = request.httpBodyStream else {
            return Data()
        }

        stream.open()
        defer { stream.close() }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)

        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 {
                break
            }
            data.append(contentsOf: buffer.prefix(read))
        }

        return data
    }

    // MARK: - Health

    @Test func serverInfoBootstrapUsesAuthenticatedRequestAndDecodesResponse() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.path == "/server/info")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk_test")
            return self.mockResponse(json: """
            {"name":"Test","version":"1.0","uptime":1,"os":"darwin","arch":"arm64","hostname":"test","nodeVersion":"22","piVersion":"1","configVersion":1,"stats":{"workspaceCount":0,"activeSessionCount":0,"totalSessionCount":0,"skillCount":0,"modelCount":0}}
            """)
        }

        let info = try await client.serverInfo(bootstrapDeadline: .after(.seconds(1)))
        #expect(info.name == "Test")
    }

    @Test func bootstrapDeadlineCancelsItsURLSessionRequestAndReportsTimeout() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BlockingBootstrapURLProtocol.self]
        let probe = BootstrapRequestProbe()
        let deadlineGate = BootstrapDeadlineGate()
        let recorder = AvailabilityFailureRecorder()
        BlockingBootstrapURLProtocol.probe = probe
        defer { BlockingBootstrapURLProtocol.probe = nil }

        let client = APIClient(
            environment: OppiClientEnvironment(
                baseURL: URL(string: "http://localhost:7749")!,
                bearerToken: "sk_test"
            ),
            configuration: configuration,
            availabilityObserver: { failure in
                await recorder.record(failure)
            }
        )
        let request = Task {
            try await client.serverInfo(bootstrapDeadline: .init(wait: {
                await deadlineGate.wait()
            }))
        }

        await probe.waitForStart()
        await deadlineGate.expire()

        await #expect(throws: URLError.self) {
            _ = try await request.value
        }
        await probe.waitForCancellation()
        #expect(await recorder.waitForFailures(count: 1) == [.timedOut])
    }

    @Test(arguments: [
        (URLError.Code.timedOut, APIClientAvailabilityFailure.timedOut),
        (.cannotFindHost, .cannotFindHost),
        (.cannotConnectToHost, .cannotConnectToHost),
        (.networkConnectionLost, .networkConnectionLost),
        (.notConnectedToInternet, .notConnectedToInternet),
        (.dnsLookupFailed, .dnsLookupFailed),
        (.cannotLoadFromNetwork, .cannotLoadFromNetwork),
    ])
    func availabilityClassifierRecognizesOnlyRoutingFailures(
        code: URLError.Code,
        expected: APIClientAvailabilityFailure
    ) {
        #expect(APIClientAvailabilityFailure(error: URLError(code)) == expected)
    }

    @Test(arguments: [
        URLError.Code.cancelled,
        .secureConnectionFailed,
        .serverCertificateHasBadDate,
        .serverCertificateUntrusted,
    ])
    func availabilityClassifierIgnoresCancellationAndTLSFailures(code: URLError.Code) {
        #expect(APIClientAvailabilityFailure(error: URLError(code)) == nil)
    }

    @Test func availabilityObserverIgnoresHTTPStatusAndDecodingFailures() async throws {
        let recorder = AvailabilityFailureRecorder()
        let configuration = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: configuration)
        let client = APIClient(
            environment: OppiClientEnvironment(
                baseURL: URL(string: "http://localhost:7749")!,
                bearerToken: "sk_test"
            ),
            configuration: configuration,
            availabilityObserver: { failure in
                await recorder.record(failure)
            }
        )
        defer { cleanup() }

        MockURLProtocol.handler = { _ in
            self.mockResponse(status: 503, json: "{\"error\":\"unavailable\"}")
        }
        await #expect(throws: APIError.self) {
            _ = try await client.me()
        }

        MockURLProtocol.handler = { _ in
            self.mockResponse(json: "{\"not\":\"a user\"}")
        }
        await #expect(throws: DecodingError.self) {
            _ = try await client.me()
        }

        #expect(await recorder.failures().isEmpty)
    }

    @Test func availabilityObserverReportsNetworkFailureOnce() async throws {
        let recorder = AvailabilityFailureRecorder()
        let configuration = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: configuration)
        let client = APIClient(
            environment: OppiClientEnvironment(
                baseURL: URL(string: "http://localhost:7749")!,
                bearerToken: "sk_test"
            ),
            configuration: configuration,
            availabilityObserver: { failure in
                await recorder.record(failure)
            }
        )
        defer { cleanup() }

        MockURLProtocol.handler = { _ in
            throw URLError(.cannotConnectToHost)
        }

        await #expect(throws: URLError.self) {
            _ = try await client.me()
        }
        #expect(await recorder.waitForFailures(count: 1) == [.cannotConnectToHost])
    }

    @Test func failedTelemetryUploadIsNotARouteAvailabilityFailure() async throws {
        let recorder = AvailabilityFailureRecorder()
        let configuration = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: configuration)
        let client = APIClient(
            environment: OppiClientEnvironment(
                baseURL: URL(string: "http://localhost:7749")!,
                bearerToken: "sk_test"
            ),
            configuration: configuration,
            availabilityObserver: { failure in
                await recorder.record(failure)
            }
        )
        defer { cleanup() }
        MockURLProtocol.handler = { _ in throw URLError(.timedOut) }

        await #expect(throws: URLError.self) {
            _ = try await client.uploadTelemetryEvents(
                request: TelemetryEventUploadRequest(
                    generatedAt: 0,
                    client: TelemetryClientInfo(
                        kind: .ios, appVersion: nil, buildNumber: nil, gitCommit: nil,
                        osVersion: nil, deviceModel: nil, appInstanceId: nil, bootId: nil,
                        debugBuild: nil
                    ),
                    events: []
                )
            )
        }
        // A normal request on the same client still reports, so the observer is connected and
        // the one report below is the request's, not the upload's.
        await #expect(throws: URLError.self) { _ = try await client.me() }
        #expect(await recorder.waitForFailures(count: 1) == [.timedOut])
        try? await Task.sleep(for: .milliseconds(100))
        #expect(await recorder.failures() == [.timedOut])
    }

    @Test func healthReturnsTrue() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { _ in
            self.mockResponse(json: "{\"status\":\"ok\"}")
        }

        let result = try await client.health()
        #expect(result == true)
    }

    @Test func healthReturnsFalseOnNon200() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { _ in
            self.mockResponse(status: 503, json: "{\"error\":\"down\"}")
        }

        let result = try await client.health()
        #expect(result == false)
    }

    @Test func pairResponseDecodesHTTPSDeviceCredential() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            let body = try #require(
                JSONSerialization.jsonObject(with: self.requestBodyData(request)) as? [String: Any]
            )
            let key = body["devicePublicKey"] as? [String: Any]
            #expect(key?["kty"] as? String == "EC")
            #expect(key?["crv"] as? String == "P-256")
            return self.mockResponse(json: #"{"deviceId":"dev_1","accessToken":"at_1","expiresAt":2000000,"refreshChallenge":{"nonce":"n","audience":"oppi:refresh:v1","expiresAt":2000000}}"#)
        }

        let response = try await client.pairDevice(
            pairingToken: "pt_dual",
            deviceName: nil,
            devicePublicKey: DevicePublicKey(x: "x", y: "y")
        )

        #expect(response.deviceId == "dev_1")
        #expect(response.accessToken == "at_1")
    }

    @Test func issueTailscalePairingInvitePostsBootstrapRoute() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/pair/tailscale")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return self.mockResponse(
                json: #"{"name":"mac","pairingToken":"pt_1","fingerprint":"sha256:fp","host":"100.101.102.1","port":7749,"scheme":"https","inviteURL":"oppi://connect?v=3&invite=abc"}"#
            )
        }

        let invite = try await client.issueTailscalePairingInvite()
        #expect(invite.pairingToken == "pt_1")
        #expect(invite.host == "100.101.102.1")
        #expect(invite.tlsCertFingerprint == nil)
    }

    // MARK: - me

    @Test func meDecodesUser() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { _ in
            self.mockResponse(json: "{\"user\":\"u1\",\"name\":\"Test User\"}")
        }

        let user = try await client.me()
        #expect(user.user == "u1")
        #expect(user.name == "Test User")
    }

    // MARK: - Sessions

    @Test func searchSessionsUsesQueryItemsAndDecodesResults() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            #expect(components?.path == "/sessions/search")
            #expect(components?.queryItems?.first(where: { $0.name == "q" })?.value == "launch bug")
            #expect(components?.queryItems?.first(where: { $0.name == "workspaceId" })?.value == "ws-1")
            #expect(components?.queryItems?.first(where: { $0.name == "limit" })?.value == "7")
            return self.mockResponse(json: """
            {
              "results": [
                {
                  "sessionId": "sess-1",
                  "workspaceId": "ws-1",
                  "title": "Launch bug",
                  "snippet": "Fixed <b>launch</b> flash",
                  "rank": 0.25,
                  "session": null
                }
              ],
              "query": "launch bug",
              "totalResults": 1
            }
            """)
        }

        let response = try await client.searchSessions(query: "launch bug", workspaceId: "ws-1", limit: 7)

        #expect(response.query == "launch bug")
        #expect(response.totalResults == 1)
        #expect(response.results.map(\.sessionId) == ["sess-1"])
        #expect(response.results.first?.snippet == "Fixed <b>launch</b> flash")
    }

    @Test func listRecentWorkspaceSessionSummariesUsesAggregatedEndpoint() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/sessions/recent")
            #expect(request.url?.query == "recentDays=3")
            return self.mockResponse(json: """
            {"sessions":[
                {"id":"s2","workspaceId":"w2","status":"busy","createdAt":0,"lastActivity":2000,"currentTurnStartedAt":1500,"messageCount":5,"tokens":{"input":100,"output":50},"cost":0.01,"pendingAskCount":1},
                {"id":"s1","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":1000,"messageCount":0,"tokens":{"input":0,"output":0},"cost":0,"pendingAskCount":0}
            ]}
            """)
        }

        let summaries = try await client.listRecentWorkspaceSessionSummaries(recentDays: 3)
        #expect(summaries.count == 2)
        #expect(summaries[0].id == "s2")
        #expect(summaries[1].id == "s1")
        #expect(summaries[0].status == .busy)
        #expect(summaries[0].pendingAskCount == 1)
        #expect(summaries[1].pendingAskCount == 0)
    }

    /// A server may add control domains/intents a shipped build does not know. The row
    /// must stay a control session instead of failing the whole recent-sessions page.
    @Test func recentSessionPageDecodesUnknownControlDomainAndIntent() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { _ in
            self.mockResponse(json: """
            {"sessions":[
                {"id":"known","status":"ready","createdAt":0,"lastActivity":3000,"messageCount":0,"tokens":{"input":0,"output":0},"cost":0,"control":{"domain":"agents","intent":"create"}},
                {"id":"future","status":"ready","createdAt":0,"lastActivity":2000,"messageCount":0,"tokens":{"input":0,"output":0},"cost":0,"control":{"domain":"future-domain","intent":"future-intent","targetId":"t1"}},
                {"id":"plain","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":1000,"messageCount":0,"tokens":{"input":0,"output":0},"cost":0}
            ]}
            """)
        }

        let summaries = try await client.listRecentWorkspaceSessionSummaries()
        #expect(summaries.map(\.id) == ["known", "future", "plain"])
        #expect(summaries[0].control?.domain == .agents)

        let future = summaries[1].session
        #expect(future.control != nil)
        #expect(future.control?.domain == nil)
        #expect(future.control?.intent == nil)
        #expect(future.control?.targetId == "t1")
        #expect(future.usesControlRoutes)
        #expect(SessionInboxSessionRouting.routeScope(for: future) == .control)
        #expect(summaries[2].control == nil)

        // Cached copies keep the server's value rather than coercing it.
        let encoded = try String(decoding: JSONEncoder().encode(future), as: UTF8.self)
        #expect(encoded.contains("future-domain"))
        #expect(try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(future)) == future)
    }

    @Test func getSessionRecordUsesGenericSessionRoute() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/sessions/s1")
            return self.mockResponse(json: """
            {"session":{"id":"s1","workspaceId":"w1","status":"busy","createdAt":0,"lastActivity":1000,"messageCount":1,"tokens":{"input":0,"output":0},"cost":0}}
            """)
        }

        let session = try await client.getSessionRecord(sessionId: "s1")
        #expect(session.id == "s1")
        #expect(session.workspaceId == "w1")
        #expect(session.status == .busy)
    }

    @Test func getSessionDialogsDecodesSnapshotsWithoutSessionId() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/sessions/s1/dialogs")
            return self.mockResponse(json: """
            {"dialogs":[{"id":"ask-1","method":"ask","questions":[{"id":"q","question":"Which?","options":[{"value":"a","label":"A"}]}],"allowCustom":false,"timeout":1000}],"serverNow":9}
            """)
        }

        let response = try await client.getSessionDialogs(sessionId: "s1")
        #expect(response.dialogs.count == 1)
        #expect(response.dialogs.first?.id == "ask-1")
        #expect(response.dialogs.first?.method == "ask")
        #expect(response.serverNow == 9)
    }

    @Test func listSessionsFromWorkspacesUsesAggregatedEndpoint() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/sessions/recent")
            #expect(request.url?.query == "recentDays=3")
            return self.mockResponse(json: """
            {"sessions":[
                {"id":"s2","workspaceId":"w2","status":"busy","createdAt":0,"lastActivity":2000,"currentTurnStartedAt":1500,"messageCount":5,"tokens":{"input":100,"output":50},"cost":0.01},
                {"id":"s1","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":1000,"messageCount":0,"tokens":{"input":0,"output":0},"cost":0}
            ]}
            """)
        }

        let sessions = try await client.listSessionsFromWorkspaces()
        #expect(sessions.count == 2)
        #expect(sessions[0].id == "s2")
        #expect(sessions[1].id == "s1")
        #expect(sessions[0].status == .busy)
        #expect(sessions[0].currentTurnStartedAt == Date(timeIntervalSince1970: 1.5))
    }

    @Test func getWorkspaceSessionListUsesResourceEndpoints() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            switch request.url?.path {
            case "/workspaces/w1/sessions":
                let queryItems = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let query = Dictionary(uniqueKeysWithValues: queryItems.map { ($0.name, $0.value ?? "") })
                #expect(query["status"] == "active,stopped")
                #expect(query["sinceMs"] == "1000")
                #expect(query["untilMs"] == "2000")
                return self.mockResponse(json: """
                {
                  "workspaceId":"w1",
                  "sinceMs":1000,
                  "untilMs":2000,
                  "serverNow":3000,
                  "active":[
                    {"id":"active","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":1500,"messageCount":1,"tokens":{"input":0,"output":0},"cost":0}
                  ],
                  "stopped":[
                    {"id":"stopped","workspaceId":"w1","status":"stopped","createdAt":0,"lastActivity":1400,"messageCount":1,"tokens":{"input":0,"output":0},"cost":0},
                    {"id":"/tmp/local.jsonl","source":"tui","status":"stopped","workspaceId":"w1","path":"/tmp/local.jsonl","piSessionId":"pi-1","cwd":"/work","messageCount":3,"createdAt":0,"lastModified":1300,"lastActivity":1300,"tokens":{"input":0,"output":0},"cost":0}
                  ]
                }
                """)

            case "/workspaces/w1/session-buckets":
                let queryItems = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let query = Dictionary(uniqueKeysWithValues: queryItems.map { ($0.name, $0.value ?? "") })
                #expect(query["status"] == "stopped")
                #expect(query["beforeMs"] == "1000")
                return self.mockResponse(json: """
                {"workspaceId":"w1","status":"stopped","beforeMs":1000,"serverNow":3000,"buckets":[{"bucketId":"day:2026-05-10","bucketKind":"day","startMs":0,"endMs":86400000,"itemCount":17,"managedStoppedCount":16,"importableLocalCount":1,"latestActivity":1778452656439}]}
                """)

            case "/workspaces/w1/attention":
                return self.mockResponse(json: """
                {"workspaceId":"w1","serverNow":3000,"attention":{"permissions":[],"asks":[]}}
                """)

            default:
                Issue.record("Unexpected path: \(request.url?.path ?? "nil")")
                return self.mockResponse(status: 404, json: "{\"error\":\"not found\"}")
            }
        }

        let response = try await client.getWorkspaceSessionList(
            workspace: Workspace(id: "w1", name: "Dev", createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0)),
            since: Date(timeIntervalSince1970: 1),
            until: Date(timeIntervalSince1970: 2)
        )

        #expect(response.workspace.id == "w1")
        #expect(response.serverNow == 3000)
        #expect(response.sessionSummaries.map(\.id) == ["active", "stopped"])
        #expect(response.importableSessions.map(\.path) == ["/tmp/local.jsonl"])
        #expect(response.archiveBuckets.map(\.id) == ["day:2026-05-10"])
        let bucket = try #require(response.archiveBuckets.first)
        #expect(bucket.kind == .day)
        #expect(bucket.itemCount == 17)
        #expect(bucket.managedStoppedCount == 16)
        #expect(bucket.importableLocalCount == 1)
        // Wire value is epoch milliseconds; Date is seconds.
        let latest = try #require(bucket.latestActivity)
        #expect(abs(latest.timeIntervalSince1970 - 1778452656.439) < 0.001)
    }

    @Test func getWorkspaceSessionListBucketRequestsStoppedSessionCollection() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/workspaces/w1/sessions")
            let queryItems = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let query = Dictionary(uniqueKeysWithValues: queryItems.map { ($0.name, $0.value ?? "") })
            #expect(query["status"] == "stopped")
            #expect(query["sinceMs"] == "1000")
            #expect(query["untilMs"] == "2000")
            return self.mockResponse(json: """
            {
              "workspaceId":"w1",
              "sinceMs":1000,
              "untilMs":2000,
              "serverNow":3000,
              "stopped":[
                {"id":"s1","workspaceId":"w1","status":"stopped","createdAt":0,"lastActivity":1500,"messageCount":1,"tokens":{"input":0,"output":0},"cost":0},
                {"id":"/tmp/local.jsonl","source":"tui","status":"stopped","workspaceId":"w1","path":"/tmp/local.jsonl","piSessionId":"pi-1","cwd":"/work","messageCount":3,"createdAt":0,"lastModified":1600,"lastActivity":1600,"tokens":{"input":0,"output":0},"cost":0}
              ]
            }
            """)
        }

        let response = try await client.getWorkspaceSessionListBucket(
            workspaceId: "w1",
            since: Date(timeIntervalSince1970: 1),
            until: Date(timeIntervalSince1970: 2)
        )

        #expect(response.sessionSummaries.map(\.id) == ["s1"])
        #expect(response.importableSessions.map(\.path) == ["/tmp/local.jsonl"])
    }

    @Test func sessionScopedAttachmentUploadUsesSessionRoutes() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            switch (request.httpMethod, request.url?.path) {
            case ("POST", "/workspaces/w1/sessions/s1/attachments"):
                let body = try JSONDecoder().decode(UploadCreateRequestBody.self, from: self.requestBodyData(request))
                #expect(body.name == "note.txt")
                #expect(body.mimeType == "text/plain")
                #expect(body.sizeBytes == 5)
                return self.mockResponse(status: 201, json: """
                {"uploadId":"upl_123","attachmentId":"upl_123","contentUrl":"/workspaces/w1/sessions/s1/attachments/upl_123/content","maxFileBytes":1000,"expiresAt":2000}
                """)

            case ("PUT", "/workspaces/w1/sessions/s1/attachments/upl_123/content"):
                #expect(request.value(forHTTPHeaderField: "Content-Type") == "text/plain")
                #expect(self.requestBodyData(request) == Data("hello".utf8))
                return self.mockResponse(json: """
                {"attachment":{"type":"attachment","id":"upl_123","source":"upload","name":"note.txt","mimeType":"text/plain","sizeBytes":5,"sha256":"abc","kind":"text"}}
                """)

            default:
                Issue.record("Unexpected request: \(request.httpMethod ?? "nil") \(request.url?.path ?? "nil")")
                return self.mockResponse(status: 404, json: "{\"error\":\"not found\"}")
            }
        }

        let upload = try await client.createSessionAttachmentUpload(
            scope: .workspace("w1"),
            sessionId: "s1",
            name: "note.txt",
            mimeType: "text/plain",
            sizeBytes: 5
        )
        #expect(upload.uploadId == "upl_123")

        let attachment = try await client.uploadSessionAttachmentContent(
            scope: .workspace("w1"),
            sessionId: "s1",
            attachmentId: upload.uploadId,
            data: Data("hello".utf8),
            contentType: "text/plain"
        )
        #expect(attachment.id == "upl_123")
        #expect(attachment.source == .upload)
    }

    @Test func sessionScopedAttachmentUploadFromFileUsesSessionRoutes() async throws {
        let client = makeClient()
        defer { cleanup() }
        let fileURL = FileManager.default.temporaryDirectory.appending(
            path: "\(UUID().uuidString).mp4",
            directoryHint: .notDirectory
        )
        let fileBytes = Data("video-bytes".utf8)
        try fileBytes.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        MockURLProtocol.handler = { request in
            switch (request.httpMethod, request.url?.path) {
            case ("PUT", "/workspaces/w1/sessions/s1/attachments/upl_video/content"):
                #expect(request.value(forHTTPHeaderField: "Content-Type") == "video/mp4")
                return self.mockResponse(json: """
                {"attachment":{"type":"attachment","id":"upl_video","source":"upload","name":"clip.mp4","mimeType":"video/mp4","sizeBytes":11,"kind":"video"}}
                """)
            default:
                Issue.record("Unexpected request: \(request.httpMethod ?? "nil") \(request.url?.path ?? "nil")")
                return self.mockResponse(status: 404, json: "{\"error\":\"not found\"}")
            }
        }

        let attachment = try await client.uploadSessionAttachmentContent(
            scope: .workspace("w1"),
            sessionId: "s1",
            attachmentId: "upl_video",
            fileURL: fileURL,
            contentType: "video/mp4"
        )
        #expect(attachment.id == "upl_video")
        #expect(attachment.mimeType == "video/mp4")
        #expect(attachment.source == .upload)
    }

    @Test func createWorkspaceSessionIncognitoEncodesEphemeral() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/workspaces/w1/sessions")

            let body = self.requestBodyData(request)
            if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                #expect(json["ephemeral"] as? Bool == true)
            } else {
                Issue.record("Expected JSON body")
            }

            return self.mockResponse(json: """
            {"session":{"id":"new","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":0,"messageCount":0,"tokens":{"input":0,"output":0},"cost":0,"ephemeral":true}}
            """)
        }

        let response = try await client.createWorkspaceSession(workspaceId: "w1", ephemeral: true)
        #expect(response.session.id == "new")
        #expect(response.session.ephemeral == true)
    }

    /// A server with Durable Sessions on starts a create that names no engine durable, so a
    /// Classic launch must say classic; a launch with no engine choice names none.
    @Test(arguments: [Optional<SessionEngine>.none, .some(.classic), .some(.durable)])
    func createWorkspaceSessionNamesTheEngineItWasGiven(engine: SessionEngine?) async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            let body = try #require(
                JSONSerialization.jsonObject(with: self.requestBodyData(request)) as? [String: Any]
            )
            #expect(body.keys.contains("engine") == (engine != nil))
            #expect(body["engine"] as? String == engine?.rawValue)
            return self.mockResponse(json: """
            {"session":{"id":"new","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":0,"messageCount":0,"tokens":{"input":0,"output":0},"cost":0}}
            """)
        }

        _ = try await client.createWorkspaceSession(workspaceId: "w1", engine: engine)
    }

    @Test(arguments: [Optional<String>.none, .some("openai-codex/gpt-5.6-sol")])
    @MainActor
    func quickAndGuidedLaunchesOnlyEncodeExplicitModel(selectedModelId: String?) async throws {
        let client = makeClient()
        defer { cleanup() }
        let modelOverride = NewSessionModelOverride(
            explicitlySelectedModelId: selectedModelId
        )

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/workspaces/w1/sessions")
            let body = try #require(
                JSONSerialization.jsonObject(with: self.requestBodyData(request)) as? [String: Any]
            )
            #expect(body.keys.contains("model") == (selectedModelId != nil))
            #expect(body["model"] as? String == selectedModelId)
            return self.mockResponse(json: """
            {"session":{"id":"new","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":0,"messageCount":0,"tokens":{"input":0,"output":0},"cost":0}}
            """)
        }

        _ = try await client.createWorkspaceSession(
            workspaceId: "w1",
            model: modelOverride.requestModelId
        )

        let guidedLaunch = GuidedControlSessionAtomicLaunch.make(
            domain: .agents,
            intent: .create,
            targetId: nil,
            targetName: nil,
            targetPath: nil,
            workspaceId: "w1",
            workspaceName: "Workspace",
            sourceDraftText: "Create an agent",
            cleanRequest: "Create an agent",
            sessionName: "Create Agent",
            model: modelOverride.requestModelId,
            thinking: .medium,
            requestId: "guided-model-policy",
            comments: nil
        )
        let guidedBody = try #require(
            JSONSerialization.jsonObject(
                with: JSONEncoder().encode(guidedLaunch.request)
            ) as? [String: Any]
        )
        #expect(guidedBody.keys.contains("model") == (selectedModelId != nil))
        #expect(guidedBody["model"] as? String == selectedModelId)
    }

    @Test func createWorkspaceSessionEncodesWorktreeId() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/workspaces/w1/sessions")

            let body = self.requestBodyData(request)
            if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                #expect(json["worktreeId"] as? String == "wt_feature")
            } else {
                Issue.record("Expected JSON body")
            }

            return self.mockResponse(json: """
            {"session":{"id":"new","workspaceId":"w1","worktreeId":"wt_feature","status":"ready","createdAt":0,"lastActivity":0,"messageCount":0,"tokens":{"input":0,"output":0},"cost":0}}
            """)
        }

        let response = try await client.createWorkspaceSession(
            workspaceId: "w1",
            worktreeId: "wt_feature"
        )
        #expect(response.session.id == "new")
        #expect(response.session.worktreeId == "wt_feature")
    }

    @Test func createWorkspaceSessionEncodesLaunchIdempotencyKey() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/workspaces/w1/sessions")
            let body = try #require(
                JSONSerialization.jsonObject(with: self.requestBodyData(request)) as? [String: Any]
            )
            #expect(body["prompt"] as? String == "Ship it")
            #expect(body["launchIdempotencyKey"] as? String == "ios-siri-start-1")
            return self.mockResponse(json: """
            {"session":{"id":"new","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":0,"messageCount":0,"tokens":{"input":0,"output":0},"cost":0},"prompted":true}
            """)
        }

        let response = try await client.createWorkspaceSession(
            workspaceId: "w1",
            prompt: "Ship it",
            launchIdempotencyKey: "ios-siri-start-1"
        )
        #expect(response.session.id == "new")
        #expect(response.prompted == true)
    }

    @Test func forkWorkspaceSession() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/workspaces/w1/sessions/s1/fork")

            let body = self.requestBodyData(request)
            if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                #expect(json["entryId"] as? String == "entry-123")
                #expect(json["name"] as? String == "Fork: feature branch")
            } else {
                Issue.record("Expected JSON body")
            }

            return self.mockResponse(json: """
            {"session":{"id":"forked-1","workspaceId":"w1","name":"Fork: feature branch","status":"ready","createdAt":0,"lastActivity":0,"messageCount":0,"tokens":{"input":0,"output":0},"cost":0}}
            """)
        }

        let session = try await client.forkWorkspaceSession(
            workspaceId: "w1",
            sessionId: "s1",
            entryId: "entry-123",
            name: "Fork: feature branch"
        )

        #expect(session.id == "forked-1")
        #expect(session.workspaceId == "w1")
        #expect(session.name == "Fork: feature branch")
    }

    @Test func getSessionWithTrace() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/workspaces/w1/sessions/s1")
            #expect(request.url?.query == "view=context")
            return self.mockResponse(json: """
            {
                "session":{"id":"s1","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":0,"messageCount":1,"tokens":{"input":10,"output":5},"cost":0},
                "trace":[
                    {"id":"e1","type":"user","timestamp":"2025-01-01T00:00:00Z","text":"Hello"}
                ]
            }
            """)
        }

        let (session, trace) = try await client.getSession(scope: .workspace("w1"), sessionId: "s1", traceView: .context)
        #expect(session.id == "s1")
        #expect(trace.count == 1)
        #expect(trace[0].type == .user)
    }

    @Test func getSessionWithFullTraceViewUsesQuery() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/workspaces/w1/sessions/s1")
            #expect(request.url?.query == "view=full")
            return self.mockResponse(json: """
            {
                "session":{"id":"s1","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":0,"messageCount":1,"tokens":{"input":10,"output":5},"cost":0},
                "trace":[
                    {"id":"e1","type":"user","timestamp":"2025-01-01T00:00:00Z","text":"Hello"}
                ]
            }
            """)
        }

        let (_, trace) = try await client.getSession(scope: .workspace("w1"), sessionId: "s1", traceView: .full)
        #expect(trace.count == 1)
    }

    @Test func getSessionTracePageDecodesPageMetadataAndPreviewFields() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/workspaces/w1/sessions/s1/trace-page")
            #expect(request.url?.query == "presentation=mobile&cursor=older-1&previewBytes=4096")
            return self.mockResponse(json: """
            {
                "session":{"id":"s1","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":0,"messageCount":1,"tokens":{"input":10,"output":5},"cost":0},
                "trace":[
                    {"id":"tc1","type":"toolCall","timestamp":"2025-01-01T00:00:00Z","tool":"bash","args":{"command":"echo hi"}},
                    {"id":"result-r1","type":"toolResult","timestamp":"2025-01-01T00:00:01Z","toolCallId":"tc1","toolName":"bash","output":"preview","outputTruncated":true,"outputPreviewBytes":4096,"outputTotalBytes":9000}
                ],
                "page":{"hasOlder":true,"olderCursor":"older-2","traceVersion":"123:456","previewBytes":4096,"staleCursor":false},
                "metrics":{"rawEntryCount":10,"traceEventCount":2,"selectedRawEntryCount":2,"jsonlBytes":123,"scannedBytes":123,"readMs":1,"parseMs":2,"selectMs":3,"formatMs":4,"previewMs":5,"jsonBytes":456,"gzipBytes":78,"stringifyMs":1,"gzipMs":2}
            }
            """)
        }

        let response = try await client.getSessionTracePage(
            scope: .workspace("w1"),
            sessionId: "s1",
            cursor: "older-1",
            previewBytes: 4096
        )

        #expect(response.session.id == "s1")
        #expect(response.trace.map(\.id) == ["tc1", "result-r1"])
        #expect(response.trace[1].outputTruncated == true)
        #expect(response.trace[1].outputPreviewBytes == 4096)
        #expect(response.trace[1].outputTotalBytes == 9000)
        #expect(response.page.hasOlder)
        #expect(response.page.olderCursor == "older-2")
        #expect(response.metrics.traceEventCount == 2)
        #expect(response.metrics.scannedBytes == 123)
    }

    @Test func getSessionTracePageRepairsTruncatedWebSearchSurrogate() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/workspaces/w1/sessions/s1/trace-page")
            return self.mockResponse(json: """
            {
                "session":{"id":"s1","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":0,"messageCount":1,"tokens":{"input":10,"output":5},"cost":0},
                "trace":[
                    {
                        "id":"seg-1","type":"system","timestamp":"2025-01-01T00:00:00Z",
                        "text":"Artificial Analysis Intelligence Index v4.1.1 includes: GDPval-AA v2, \\ud835...",
                        "callSegments":[{"text":"GDPval-AA v2, \\ud835...","style":"muted"}]
                    }
                ],
                "page":{"hasOlder":false,"olderCursor":null,"traceVersion":"1","previewBytes":4096,"staleCursor":false},
                "metrics":{"rawEntryCount":1,"traceEventCount":1,"selectedRawEntryCount":1,"jsonlBytes":1,"scannedBytes":1,"readMs":1,"parseMs":1,"selectMs":1,"formatMs":1,"previewMs":1}
            }
            """)
        }

        let response = try await client.getSessionTracePage(
            scope: .workspace("w1"),
            sessionId: "s1",
            previewBytes: 4096
        )

        #expect(response.trace.count == 1)
        #expect(response.trace[0].text?.contains("\u{FFFD}") == true)
        #expect(response.trace[0].callSegments?.first?.text.contains("\u{FFFD}") == true)
    }

    @Test func getSessionTracePageCanRequestLargerOlderPage() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/workspaces/w1/sessions/s1/trace-page")
            #expect(request.url?.query == "presentation=mobile&cursor=c1&targetEvents=1000&previewBytes=4096")
            return self.mockResponse(json: """
            {
                "session":{"id":"s1","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":0,"messageCount":1,"tokens":{"input":10,"output":5},"cost":0},
                "trace":[
                    {"id":"a1-text-0","type":"assistant","timestamp":"2025-01-01T00:00:00Z","text":"Found it"}
                ],
                "page":{"hasOlder":true,"olderCursor":"older-1","traceVersion":"123:456","previewBytes":4096,"staleCursor":false},
                "metrics":{"rawEntryCount":3,"traceEventCount":1,"selectedRawEntryCount":1,"jsonlBytes":123,"scannedBytes":123,"readMs":1,"parseMs":2,"selectMs":3,"formatMs":4,"previewMs":5,"jsonBytes":456,"gzipBytes":78,"stringifyMs":1,"gzipMs":2}
            }
            """)
        }

        let response = try await client.getSessionTracePage(
            scope: .workspace("w1"),
            sessionId: "s1",
            cursor: "c1",
            targetEvents: 1_000,
            previewBytes: 4096
        )

        #expect(response.trace.map(\.id) == ["a1-text-0"])
        #expect(response.page.olderCursor == "older-1")
    }

    @Test func getSessionEventsDecodesSequencedCatchUp() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path.hasSuffix("/workspaces/w1/sessions/s1/events") == true)
            #expect(request.url?.query == "since=5")
            return self.mockResponse(json: """
            {
              "events": [
                {"type":"agent_start","seq":6},
                {"type":"message_end","role":"assistant","content":"Recovered","seq":7},
                {"type":"agent_end","seq":8}
              ],
              "currentSeq": 8,
              "session": {"id":"s1","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":0,"messageCount":1,"tokens":{"input":10,"output":5},"cost":0},
              "catchUpComplete": true,
              "live": true
            }
            """)
        }

        let response = try await client.getSessionEvents(scope: .workspace("w1"), id: "s1", since: 5)
        #expect(response.currentSeq == 8)
        #expect(response.catchUpComplete)
        #expect(response.live)
        #expect(response.events.count == 3)
        #expect(response.events.map(\.seq) == [6, 7, 8])

        guard case .messageEnd(_, let content, _, _, _, _) = response.events[1].message else {
            Issue.record("Expected message_end in second event")
            return
        }
        #expect(content == "Recovered")
    }

    @Test func getSessionEventsDecodesInactiveSessionWithoutACursor() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/control-sessions/control-1/events")
            #expect(request.url?.query == "since=4")
            return self.mockResponse(json: """
            {
              "events": [],
              "currentSeq": 0,
              "catchUpComplete": false,
              "live": false,
              "session": {"id":"control-1","status":"stopped","createdAt":0,"lastActivity":0,"messageCount":2,"tokens":{"input":0,"output":0},"cost":0,"control":{"domain":"agents","intent":"create"}}
            }
            """)
        }

        let response = try await client.getSessionEvents(scope: .control, id: "control-1", since: 4)
        #expect(!response.live)
        #expect(!response.catchUpComplete)
        #expect(response.currentSeq == 0)
        #expect(response.events.isEmpty)
        #expect(response.session.status == .stopped)
        #expect(response.session.messageCount == 2)
    }

    @Test func stopSession() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/workspaces/w1/sessions/s1/stop")
            return self.mockResponse(json: """
            {"session":{"id":"s1","workspaceId":"w1","status":"stopped","createdAt":0,"lastActivity":0,"messageCount":0,"tokens":{"input":0,"output":0},"cost":0}}
            """)
        }

        let session = try await client.stopSession(scope: .workspace("w1"), sessionId: "s1")
        #expect(session.status == .stopped)
    }

    @Test func deleteSession() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "DELETE")
            #expect(request.url?.path == "/workspaces/w1/sessions/s1")
            return self.mockResponse(json: "{}")
        }

        try await client.deleteSession(scope: .workspace("w1"), sessionId: "s1")
    }

    @Test func deleteSessionRefusedByTheServerThrows() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { _ in
            self.mockResponse(status: 500, json: "{\"error\":\"disk full\"}")
        }

        do {
            try await client.deleteSession(scope: .workspace("w1"), sessionId: "s1")
            Issue.record("A 500 must not read as a deleted session")
        } catch APIError.server(let status, let message) {
            #expect(status == 500)
            #expect(message == "disk full")
        }
    }

    // getSessionTrace removed — merged into getSession.

    // MARK: - Models

    @Test func listModels() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { _ in
            self.mockResponse(json: """
            {"models":[{"id":"claude-sonnet-4-20250514","name":"Claude Sonnet 4","provider":"anthropic","contextWindow":200000}]}
            """)
        }

        let models = try await client.listModels()
        #expect(models.count == 1)
        #expect(models[0].id == "claude-sonnet-4-20250514")
    }

    // MARK: - Workspaces

    @Test func listWorkspaces() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { _ in
            self.mockResponse(json: """
            {
              "serverNow": 1700000000000,
              "workspaces":[{"id":"w1","name":"Dev","skills":[],"createdAt":0,"updatedAt":0}],
              "summaries":[{"workspaceId":"w1","activeCount":1,"stoppedCount":2,"hasAttention":true,"hasErrorRoot":false,"latestActivity":1500}]
            }
            """)
        }

        let workspaces = try await client.listWorkspaces()
        #expect(workspaces.count == 1)
        #expect(workspaces[0].name == "Dev")
    }

    @Test func listWorkspaceCatalogDecodesSummaries() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/workspaces")
            return self.mockResponse(json: """
            {
              "serverNow": 1700000000000,
              "workspaces":[{"id":"w1","name":"Dev","skills":[],"createdAt":0,"updatedAt":0}],
              "summaries":[{"workspaceId":"w1","activeCount":1,"stoppedCount":2,"hasAttention":true,"hasErrorRoot":false,"latestActivity":1500}]
            }
            """)
        }

        let catalog = try await client.listWorkspaceCatalog()
        #expect(catalog.serverNow == 1700000000000)
        #expect(catalog.workspaces.map(\.id) == ["w1"])
        #expect(catalog.summaries?.count == 1)
        #expect(catalog.summaries?.first?.workspaceId == "w1")
        #expect(catalog.summaries?.first?.activeCount == 1)
        #expect(catalog.summaries?.first?.latestActivity == Date(timeIntervalSince1970: 1.5))
    }

    @Test func createWorkspace() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "POST")
            return self.mockResponse(json: """
            {"workspace":{"id":"w2","name":"New","skills":["searxng"],"createdAt":0,"updatedAt":0}}
            """)
        }

        let ws = try await client.createWorkspace(CreateWorkspaceRequest(name: "New"))
        #expect(ws.id == "w2")
    }

    @Test func updateWorkspace() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "PUT")

            let body = self.requestBodyData(request)
            if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                #expect(json["name"] as? String == "Updated")
            } else {
                Issue.record("Expected JSON body")
            }

            return self.mockResponse(json: """
            {"workspace":{"id":"w1","name":"Updated","skills":[],"createdAt":0,"updatedAt":0}}
            """)
        }

        let ws = try await client.updateWorkspace(id: "w1", UpdateWorkspaceRequest(name: "Updated"))
        #expect(ws.name == "Updated")
    }

    @Test func updateWorkspaceEncodesNullForClearedPrompt() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "PUT")
            #expect(request.url?.path == "/workspaces/w1")

            let body = self.requestBodyData(request)
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                Issue.record("Expected JSON body")
                return self.mockResponse(status: 400, json: "{\"error\":\"bad request\"}")
            }

            #expect(json["systemPrompt"] is NSNull)
            #expect(json["systemPromptMode"] as? String == "append")

            return self.mockResponse(json: """
            {"workspace":{"id":"w1","name":"Updated","skills":[],"createdAt":0,"updatedAt":0}}
            """)
        }

        _ = try await client.updateWorkspace(
            id: "w1",
            UpdateWorkspaceRequest(systemPrompt: .null, systemPromptMode: .append)
        )
    }

    @Test func deleteWorkspace() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "DELETE")
            return self.mockResponse(json: "{}")
        }

        try await client.deleteWorkspace(id: "w1")
    }

    @Test func deleteWorkspaceRefusedByTheServerThrows() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { _ in
            self.mockResponse(status: 409, json: "{\"error\":\"sessions still running\"}")
        }

        do {
            try await client.deleteWorkspace(id: "w1")
            Issue.record("A 409 must not read as a deleted workspace")
        } catch APIError.server(let status, let message) {
            #expect(status == 409)
            #expect(message == "sessions still running")
        }
    }

    // MARK: - Skills

    @Test func listSkills() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { _ in
            self.mockResponse(json: """
            {"skills":[{"name":"fetch","description":"Fetch URLs","path":"/path"}]}
            """)
        }

        let skills = try await client.listSkills()
        #expect(skills.count == 1)
        #expect(skills[0].name == "fetch")
    }

    @Test func listSkillsForWorkspaceAddsWorkspaceScope() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let workspaceId = components?.queryItems?.first(where: { $0.name == "workspaceId" })?.value
            #expect(workspaceId == "sandbox-workspace")
            #expect(components?.queryItems?.contains(where: { $0.name == "cwd" }) == false)
            return self.mockResponse(json: """
            {"skills":[]}
            """)
        }

        let skills = try await client.listSkills(workspaceId: "sandbox-workspace")
        #expect(skills.isEmpty)
    }

    @Test func setPiResourceEnabledUsesWorkspaceScope() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            let body = self.requestBodyData(request)
            let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            #expect(json?["workspaceId"] as? String == "sandbox-workspace")
            #expect(json?["cwd"] == nil)
            return self.mockResponse(json: "{\"ok\":true}")
        }

        try await client.setPiResourceEnabled(
            type: "skills",
            path: "/path/to/skill",
            workspaceId: "sandbox-workspace",
            enabled: false
        )
    }

    @Test func listExtensions() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/extensions")
            return self.mockResponse(json: """
            {"extensions":[{"name":"memory","path":"/Users/me/.pi/agent/extensions/memory.ts","kind":"file","source":"pi"}]}
            """)
        }

        let list = try await client.listExtensions()
        #expect(list.projectTrust == nil)
        let extensions = list.extensions
        #expect(extensions.count == 1)
        #expect(extensions[0].name == "memory")
        #expect(extensions[0].kind == "file")
        #expect(extensions[0].source == "pi")
    }

    @Test func listExtensionsWithCwdAddsQueryParam() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/extensions")
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let cwd = components?.queryItems?.first(where: { $0.name == "cwd" })?.value
            #expect(cwd == "~/workspace/oppi")
            return self.mockResponse(json: """
            {"extensions":[],"projectTrust":"distrusted"}
            """)
        }

        let list = try await client.listExtensions(cwd: "~/workspace/oppi")
        #expect(list.extensions.isEmpty)
        #expect(list.projectTrust == .distrusted)
    }

    @Test func getHostPathStatusUsesQueryString() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/host/path/status")
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let path = components?.queryItems?.first(where: { $0.name == "path" })?.value
            #expect(path == "~/workspace/new project")
            return self.mockResponse(json: """
            {"status":{"path":"~/workspace/new project","resolvedPath":"/Users/me/workspace/new project","exists":false,"isDirectory":false,"isFile":false,"issue":"missing","message":"Path does not exist"}}
            """)
        }

        let status = try await client.getHostPathStatus(path: "~/workspace/new project")
        #expect(status.issue == "missing")
        #expect(status.userMessage == "Path doesn’t exist")
    }

    @Test func completeHostPathUsesPrefixQuery() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/host/path/completions")
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            #expect(components?.queryItems?.first(where: { $0.name == "prefix" })?.value == "~/workspace/op")
            #expect(components?.queryItems?.first(where: { $0.name == "limit" })?.value == "8")
            return self.mockResponse(json: """
            {"completions":[{"path":"~/workspace/oppi","name":"oppi"}]}
            """)
        }

        let completions = try await client.completeHostPath(prefix: "~/workspace/op", limit: 8)
        #expect(completions.map(\.path) == ["~/workspace/oppi"])
    }

    @Test func createHostPathPostsConfirmedBody() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/host/path/create")
            let body = try JSONSerialization.jsonObject(with: self.requestBodyData(request)) as? [String: Any]
            #expect(body?["path"] as? String == "~/workspace/new-project")
            #expect(body?["confirmed"] as? Bool == true)
            return self.mockResponse(json: """
            {"created":true,"status":{"path":"~/workspace/new-project","resolvedPath":"/Users/me/workspace/new-project","exists":true,"isDirectory":true,"isFile":false}}
            """)
        }

        let result = try await client.createHostPath(path: "~/workspace/new-project")
        #expect(result.created)
        #expect(result.status.isValidWorkspaceDirectory)
    }

    // MARK: - Files + Query Paths

    @Test func gitStatusUsesResourceRoute() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.path == "/workspaces/w1/git/status")
            return self.mockResponse(json: """
            {"isGitRepo":true,"branch":"main","headSha":"abc123","ahead":0,"behind":0,"dirtyCount":0,"untrackedCount":0,"stagedCount":0,"files":[],"totalFiles":0,"addedLines":0,"removedLines":0,"stashCount":0,"lastCommitMessage":null,"lastCommitDate":null,"recentCommits":[]}
            """)
        }

        let status = try await client.getGitStatus(workspaceId: "w1")
        #expect(status.branch == "main")
    }

    @Test func getSkillFileUsesQueryString() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let pathQuery = components?.queryItems?.first(where: { $0.name == "path" })?.value

            #expect(request.url?.path == "/skills/fetch/file")
            #expect(pathQuery == "nested dir/SKILL.md")
            #expect(request.url?.absoluteString.contains("%3Fpath=") == false)
            return self.mockResponse(json: "{\"content\":\"ok\"}")
        }

        let content = try await client.getSkillFile(name: "fetch", path: "nested dir/SKILL.md")
        #expect(content == "ok")
    }

    @Test func sessionFileReadSendsAbsoluteReportedPath() async throws {
        let client = makeClient()
        defer { cleanup() }
        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/files/current")
            #expect(self.currentFileQuery(request.url) == [
                "origin": "session", "sessionId": "s1", "path": "/tmp/main.swift",
            ])
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/plain"]
            )!
            return (Data("preview".utf8), response)
        }

        let data = try await client.getSessionFileData(
            sessionId: "s1",
            path: "/tmp/main.swift"
        )
        #expect(String(data: data, encoding: .utf8) == "preview")
    }

    @Test func sessionFileReadPreservesExactReportedPathWhitespace() async throws {
        let client = makeClient()
        defer { cleanup() }
        MockURLProtocol.handler = { request in
            #expect(self.currentFileQuery(request.url)["path"] == " /tmp/movie.mp4 ")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "video/mp4"]
            )!
            return (Data(), response)
        }

        _ = try await client.getSessionFileData(
            sessionId: "s1",
            path: " /tmp/movie.mp4 "
        )
    }

    @Test func fileEndpointsPercentEncodePathSegmentsAndUseStructuredQueries() async throws {
        let client = makeClient()
        defer { cleanup() }

        let workspacePath = "folder one/plus+?hash#percent%&/日本語 image.png"
        let directoryPath = "folder one/日本語 #?/"
        let expectedDirectoryPath = "/workspaces/w1/contents/folder%20one/%E6%97%A5%E6%9C%AC%E8%AA%9E%20%23%3F/"
        var step = 0

        MockURLProtocol.handler = { request in
            step += 1
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            switch step {
            case 1, 2:
                #expect(components?.percentEncodedPath == "/files/current")
                #expect(self.currentFileQuery(request.url) == [
                    "origin": "workspace", "workspaceId": "w1", "path": workspacePath,
                ])
            case 3:
                #expect(components?.percentEncodedPath == expectedDirectoryPath)
                #expect(components?.queryItems?.isEmpty ?? true)
            default:
                Issue.record("Unexpected request count: \(step)")
            }
            return self.mockResponse(json: "{\"path\":\"/\",\"entries\":[],\"truncated\":false}")
        }

        _ = try await client.currentFileRead(.workspace(workspaceId: "w1", worktreeId: nil), path: workspacePath)
        _ = try await client.browseWorkspaceFile(workspaceId: "w1", path: workspacePath)
        _ = try await client.listWorkspaceDirectory(workspaceId: "w1", path: directoryPath)
        #expect(step == 3)
    }

    @Test func listHostDirectoryEncodesHomeRelativePath() async throws {
        let client = makeClient()
        defer { cleanup() }
        var step = 0
        let directoryPath = "folder one/日本語 #?/"
        let expectedDirectoryPath = "/host/contents/folder%20one/%E6%97%A5%E6%9C%AC%E8%AA%9E%20%23%3F/"

        MockURLProtocol.handler = { request in
            step += 1
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            switch step {
            case 1:
                #expect(components?.percentEncodedPath == "/host/contents/")
                #expect(components?.queryItems?.isEmpty ?? true)
            case 2:
                #expect(components?.percentEncodedPath == expectedDirectoryPath)
                #expect(components?.queryItems?.isEmpty ?? true)
            default:
                Issue.record("Unexpected request count: \(step)")
            }
            return self.mockResponse(json: "{\"path\":\"/\",\"entries\":[],\"truncated\":false}")
        }

        _ = try await client.listHostDirectory(path: "")
        _ = try await client.listHostDirectory(path: directoryPath)
        #expect(step == 2)
    }

    @Test func listingPagesSendTheCursorAndReadTheNext() async throws {
        let client = makeClient()
        defer { cleanup() }
        var cursors: [String?] = []
        var lastQuery: String?
        MockURLProtocol.handler = { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            cursors.append(components?.queryItems?.first(where: { $0.name == "after" })?.value)
            lastQuery = components?.percentEncodedQuery
            return self.mockResponse(json: #"{"path":"src/","entries":[],"truncated":true,"next":"b&c=d #e"}"#)
        }

        let first = try await client.listWorkspaceDirectory(workspaceId: "w1", path: "src/")
        #expect(first.next == "b&c=d #e")
        _ = try await client.listWorkspaceDirectory(workspaceId: "w1", path: "src/", after: first.next)
        _ = try await client.listHostDirectory(path: "Documents/", after: "x+y")
        // A name holding query syntax travels as one value.
        #expect(cursors == [nil, "b&c=d #e", "x+y"])
        // `+` is encoded, so the server's form decoding cannot read it as a space.
        #expect(lastQuery == "after=x%2By")
    }

    @Test func workspaceFileEndpointsAppendWorktreeQueryWhenProvided() async throws {
        let client = makeClient()
        defer { cleanup() }
        var step = 0

        MockURLProtocol.handler = { request in
            step += 1
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            switch step {
            case 1:
                #expect(components?.percentEncodedPath == "/workspaces/w1/contents/src/")
            case 2:
                #expect(components?.percentEncodedPath == "/files/current")
                #expect(components?.queryItems?.first(where: { $0.name == "path" })?.value == "src/main.swift")
            case 3:
                #expect(components?.percentEncodedPath == "/workspaces/w1/paths")
            default:
                Issue.record("Unexpected request count: \(step)")
            }
            #expect(components?.queryItems?.first(where: { $0.name == "worktreeId" })?.value == "wt_feature")
            if step == 3 {
                return self.mockResponse(json: "{\"paths\":[],\"truncated\":false}")
            }
            return self.mockResponse(json: "{\"path\":\"/\",\"entries\":[],\"truncated\":false}")
        }

        _ = try await client.listWorkspaceDirectory(workspaceId: "w1", path: "src/", worktreeId: "wt_feature")
        _ = try await client.browseWorkspaceFile(workspaceId: "w1", path: "src/main.swift", worktreeId: "wt_feature")
        _ = try await client.fetchFileIndex(workspaceId: "w1", worktreeId: "wt_feature")
        #expect(step == 3)
    }

    @Test func workspaceMediaSourceUsesEncodedPathSegmentsAndBearerAuth() async throws {
        let client = makeClient()
        let source = try await client.makeWorkspaceMediaSource(
            workspaceId: "w1",
            path: "clips/space +?#%&/日本語 sample.mov",
            contentTypeHint: "video/quicktime",
            sourceFileExtension: "mov"
        )

        #expect(source.url.path == "/files/current")
        #expect(currentFileQuery(source.url) == [
            "origin": "workspace", "workspaceId": "w1", "path": "clips/space +?#%&/日本語 sample.mov",
        ])
        #expect(source.url.absoluteString.contains("sk_test") == false)
        #expect(source.identity.contains("sk_test") == false)
        #expect(try await source.authorizationProvider() == "Bearer sk_test")
        #expect(source.contentTypeHint == "video/quicktime")
        #expect(source.sourceFileExtension == "mov")
    }

    @Test func hostFileMediaSourceRefreshesBearerPerRequest() async throws {
        let client = makeClient()
        let source = try await client.makeHostFileMediaSource(
            path: "/tmp/clip.mp4",
            contentTypeHint: "video/mp4",
            sourceFileExtension: "mp4"
        )

        #expect(source.url.path == "/files/current")
        #expect(currentFileQuery(source.url) == ["origin": "host", "path": "/tmp/clip.mp4"])
        #expect(source.url.absoluteString.contains("sk_test") == false)
        #expect(try await source.authorizationProvider() == "Bearer sk_test")
        #expect(source.contentTypeHint == "video/mp4")
    }

    @Test func currentFileReadsUseOriginQueriesAndSidecarListing() async throws {
        let client = makeClient()
        defer { cleanup() }
        func query(_ source: AuthenticatedMediaSource) -> [String: String] { currentFileQuery(source.url) }

        let session = try await client.makeSessionFileMediaSource(
            sessionId: "s1", path: "/workspace/demo/clip.mp4"
        )
        #expect(session.url.path == "/files/current")
        #expect(query(session) == ["origin": "session", "sessionId": "s1", "path": "/workspace/demo/clip.mp4"])
        let workspace = try await client.makeWorkspaceMediaSource(
            workspaceId: "w1", path: "media/clip.mp4", worktreeId: "wt-1"
        )
        #expect(query(workspace) == [
            "origin": "workspace", "workspaceId": "w1", "worktreeId": "wt-1", "path": "media/clip.mp4",
        ])
        let host = try await client.makeHostFileMediaSource(path: "~/Movies/clip.mp4")
        #expect(query(host) == ["origin": "host", "path": "~/Movies/clip.mp4"])
        let control = try await client.makeHostFileMediaSource(path: "clip.mp4", controlSessionId: "c1")
        #expect(query(control) == ["origin": "session", "sessionId": "c1", "path": "clip.mp4"])
        // Media info describes the same file through the same origin query.
        for source in [session, workspace, host, control] {
            let mediaInfoURL = try #require(source.mediaInfoURL)
            #expect(mediaInfoURL.path == "/files/current/media-info")
            #expect(currentFileQuery(mediaInfoURL) == query(source))
        }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/files/current/sidecars")
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            #expect(items.first(where: { $0.name == "origin" })?.value == "host")
            #expect(items.first(where: { $0.name == "path" })?.value == "~/Movies/clip.mp4")
            return self.mockResponse(json: #"{"names":["clip.srt","clip.en.srt"],"truncated":false}"#)
        }
        let names = try await client.listCurrentFileSidecars(
            .host(controlSessionId: nil), mediaPath: "~/Movies/clip.mp4"
        )
        #expect(names == ["clip.srt", "clip.en.srt"])
    }

    @Test func sessionFileMediaSourceUsesSessionOriginForExternalPath() async throws {
        let client = makeClient()
        let source = try await client.makeSessionFileMediaSource(
            sessionId: "s1",
            path: "/tmp/movie clip.mp4",
            contentTypeHint: "video/mp4",
            sourceFileExtension: "mp4"
        )

        #expect(source.url.path == "/files/current")
        #expect(currentFileQuery(source.url) == [
            "origin": "session", "sessionId": "s1", "path": "/tmp/movie clip.mp4",
        ])
        #expect(try await source.authorizationProvider() == "Bearer sk_test")
        #expect(source.contentTypeHint == "video/mp4")
        #expect(source.sourceFileExtension == "mp4")
    }

    @Test func hostFileReadUsesAuthenticatedQueryPath() async throws {
        let client = makeClient()
        defer { cleanup() }
        var methods: [String] = []

        MockURLProtocol.handler = { request in
            methods.append(request.httpMethod ?? "")
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            #expect(components?.percentEncodedPath == "/files/current")
            #expect(self.currentFileQuery(request.url) == ["origin": "host", "path": "/tmp/server.ts"])
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk_test")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "Content-Type": "text/plain",
                    HostFileResolvedPathHeaders.resolvedPathField: "/private/tmp/server.ts",
                ]
            )!
            return (Data("host".utf8), response)
        }

        let resolved = try await client.resolveHostFile(path: "/tmp/server.ts")
        let data = try await client.browseHostFile(path: "/tmp/server.ts")
        #expect(resolved == "/private/tmp/server.ts")
        #expect(String(data: data, encoding: .utf8) == "host")
        #expect(methods == ["HEAD", "GET"])
    }

    @MainActor
    @Test func revisionReadsServeTheBlobAtThatRevisionNotTheWorkingTree() async throws {
        let client = makeClient()
        defer { cleanup() }
        let access = FileViewerFileAccess(
            source: .workspaceFile,
            serverId: nil,
            workspaceId: "ws-1",
            worktreeId: "wt-1",
            sessionId: nil,
            controlSessionId: nil,
            workspaceRuntime: nil,
            revision: "abc1234^"
        )
        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/workspaces/ws-1/git/blob")
            #expect(self.currentFileQuery(request.url) == [
                "rev": "abc1234^", "path": "docs/images/app icon.png", "worktreeId": "wt-1",
            ])
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk_test")
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("old png".utf8), response)
        }
        let data = try await access.browseFile(api: client, path: "docs/images/app icon.png")
        #expect(String(data: data, encoding: .utf8) == "old png")

        let video = try await access.mediaSource(
            api: client, path: "clip.mp4", contentTypeHint: "video/mp4", sourceFileExtension: "mp4"
        )
        #expect(video.url.path == "/workspaces/ws-1/git/blob")
        #expect(currentFileQuery(video.url)["rev"] == "abc1234^")
        #expect(video.mediaInfoURL == nil)
    }

    @MainActor
    @Test func currentSessionReaderProvidersNeverUseHostWhenRuntimeMetadataIsMissing() async throws {
        let client = makeClient()
        defer { cleanup() }
        let access = FileViewerFileAccess(
            source: .sessionFile(sessionId: "session-origin"),
            serverId: "server-origin",
            workspaceId: "workspace-origin",
            worktreeId: nil,
            sessionId: "session-origin",
            controlSessionId: nil,
            workspaceRuntime: nil
        )
        guard case .markdown(_, _, let reader, _, _) = access.fullScreenContent(
            text: "# Current", sourcePath: "/workspace/project/docs/current.md", api: client, audioPlayer: nil
        ) else {
            Issue.record("Expected current-file Markdown reader context")
            return
        }
        let expectedHost = await client.baseURL.host
        #expect(reader.identity.routesFileReferencesThroughSession)
        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/files/current")
            #expect(self.currentFileQuery(request.url) == [
                "origin": "session", "sessionId": "session-origin", "path": "/workspace/project/docs/image.png",
            ])
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("session image bytes".utf8), response)
        }
        let fetchImage = try #require(reader.fetchHostFile)
        let image = try #require(try await fetchImage("/workspace/project/docs/image.png", nil).data)
        #expect(String(data: image, encoding: .utf8) == "session image bytes")
        for path in ["/workspace/project/docs/clip.mp4", "docs/clip.mp4"] {
            let reference = ResourceReference(
                target: path, sourceServerID: "server-origin", workspaceID: "workspace-origin",
                sourceSessionID: "session-origin", fileCandidatePath: path,
                kind: path.hasPrefix("/") ? .hostFile : .workspaceFile
            )
            let makeVideo = try #require(reader.makeMarkdownVideoSource)
            let makeAudio = try #require(reader.makeMarkdownAudioSource)
            let video = try await makeVideo(MarkdownVideoEmbed(reference: reference))
            let audio = try await makeAudio(MarkdownAudioEmbed(reference: reference))
            for source in [video, audio] {
                #expect(source.url.path == "/files/current")
                #expect(self.currentFileQuery(source.url) == [
                    "origin": "session", "sessionId": "session-origin", "path": path,
                ])
                #expect(source.url.host == expectedHost)
            }
        }
    }

    /// An Org note opened by its host path (a chat's `[[~/notes/training.org]]`) or from its
    /// workspace draws charts from the CSVs beside it: the reader hands its chart loader the
    /// origin the note itself was read from, as it does for a Markdown file's images.
    @MainActor
    @Test(arguments: [
        (FileBrowserContentSource.hostFile, "/Users/someone/notes/dashboards/training.org",
         ["origin": "host", "path": "/Users/someone/notes/dashboards/training/weekly.csv"]),
        (FileBrowserContentSource.workspaceFile, "dashboards/training.org",
         ["origin": "workspace", "workspaceId": "notes", "path": "dashboards/training/weekly.csv"]),
    ])
    func orgNoteChartsReadTheirDataWhereTheNoteLives(
        source: FileBrowserContentSource, notePath: String, expectedQuery: [String: String]
    ) async throws {
        let client = makeClient()
        defer { cleanup() }
        let access = FileViewerFileAccess(
            source: source, serverId: "server", workspaceId: "notes", worktreeId: nil,
            sessionId: nil, controlSessionId: nil, workspaceRuntime: .host
        )
        let spec = #"{"title": "Weekly hours (\#(notePath))", "data": {"url": "training/weekly.csv"}, "mark": "bar", "encoding": {"x": {"field": "week", "type": "ordinal"}, "y": {"field": "hours", "type": "quantitative"}}}"#
        let note = "* Volume\n#+begin_src vega-lite\n\(spec)\n#+end_src\n"
        guard case .orgMode(_, let filePath, let reader) = access.fullScreenContent(
            text: note, sourcePath: notePath, api: client, audioPlayer: nil
        ) else {
            Issue.record("Expected the Org reader")
            return
        }
        var queries: [[String: String]] = []
        MockURLProtocol.handler = { request in
            queries.append(self.currentFileQuery(request.url))
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("week,hours\nw1,3\nw2,4\n".utf8), response)
        }
        let config = AssistantMarkdownContentView.Configuration.make(
            content: note, isStreaming: false, themeID: .dark, resourceAccess: reader, sourceFilePath: filePath
        )
        let outcome = await VegaLiteChartLoader.load(
            code: spec,
            source: VegaLiteChartLoader.Source(resourceAccess: config.resourceAccess, sourceDirectory: config.sourceDirectory)
        )
        guard case .chart(let document) = outcome else {
            Issue.record("The chart did not draw: \(outcome)")
            return
        }
        #expect(document.drawing.chart?.layers.first?.table.count == 2)
        #expect(queries.count == 1)
        let query = try #require(queries.first)
        #expect(query.filter { expectedQuery.keys.contains($0.key) } == expectedQuery)
    }

    @MainActor
    @Test func fileBrowserMarkdownMediaProvidersPreserveRoutesIdentityAndMissingOrigin() async throws {
        let client = APIClient(environment: OppiClientEnvironment(
            baseURL: URL(string: "https://origin.example:7749")!, bearerToken: "fixture-token",
            pinnedCertificateFingerprint: "fixture-pin", tlsServerName: "origin.example"
        ))
        struct Case {
            var source: FileBrowserContentSource = .workspaceFile
            var workspace = "origin-workspace"
            var session: String?
            var runtime: WorkspaceRuntime?
            var kind: ResourceReferenceKind = .workspaceFile
            /// Expected `/files/current` query minus `path`; nil must fail closed.
            var query: [String: String]?
        }
        let cases: [Case] = [
            .init(source: .hostFile, workspace: "", session: "control-session", kind: .hostFile,
                  query: ["origin": "session", "sessionId": "control-session"]),
            .init(query: ["origin": "workspace", "workspaceId": "reference-workspace", "worktreeId": "origin-worktree"]),
            .init(session: "origin-session", query: ["origin": "session", "sessionId": "origin-session"]),
            .init(session: "origin-session", runtime: .sandbox, kind: .hostFile,
                  query: ["origin": "session", "sessionId": "origin-session"]),
            .init(runtime: .sandbox, kind: .hostFile,
                  query: ["origin": "workspace", "workspaceId": "origin-workspace", "worktreeId": "origin-worktree"]),
            .init(source: .sessionFile(sessionId: "exact-session"), kind: .hostFile,
                  query: ["origin": "session", "sessionId": "exact-session"]),
            .init(source: .sessionFile(sessionId: "exact-session"), session: "other-session",
                  query: ["origin": "session", "sessionId": "exact-session"]),
            .init(workspace: "", runtime: .sandbox, kind: .hostFile),
            .init(workspace: ""),
        ]
        for item in cases {
            let access = FileViewerFileAccess(
                source: item.source, serverId: "origin-server", workspaceId: item.workspace,
                worktreeId: "origin-worktree", sessionId: item.session,
                controlSessionId: "control-session", workspaceRuntime: item.runtime
            )
            guard case .markdown(_, _, let reader, _, _) = access.fullScreenContent(
                text: "# Current", sourcePath: "docs/current.md", api: client, audioPlayer: nil
            ) else {
                Issue.record("Expected Markdown reader context")
                return
            }
            let makeVideo = try #require(reader.makeMarkdownVideoSource)
            let makeAudio = try #require(reader.makeMarkdownAudioSource)
            for (ext, mime) in [("mp4", "video/mp4"), ("m4a", "audio/mp4")] {
                let path = "/tmp/clip.\(ext)"
                let reference = ResourceReference(
                    target: "ignored-label", sourceServerID: "origin-server",
                    workspaceID: item.workspace.isEmpty ? nil : "reference-workspace",
                    sourceSessionID: item.session,
                    fileCandidatePath: item.source.routesFileReferencesThroughSession ? path : " \(path) ", kind: item.kind
                )
                do {
                    let source: AuthenticatedMediaSource = if ext == "mp4" {
                        try await makeVideo(MarkdownVideoEmbed(reference: reference))
                    } else {
                        try await makeAudio(MarkdownAudioEmbed(reference: reference))
                    }
                    let expected = try #require(item.query, "Missing origin must fail closed")
                    #expect(source.url.path == "/files/current")
                    #expect(source.url.host == "origin.example")
                    #expect(currentFileQuery(source.url) == expected.merging(["path": path]) { $1 })
                    #expect(source.contentTypeHint == mime)
                    #expect(source.sourceFileExtension == ext)
                    #expect(source.tlsCertFingerprint == "fixture-pin")
                    #expect(source.tlsServerName == "origin.example")
                    #expect(source.identity == [source.url.absoluteString, "fixture-pin", "origin.example", mime, ext].joined(separator: "|"))
                    #expect(try await source.authorizationProvider() == "Bearer fixture-token")
                } catch let error as CocoaError where item.query == nil {
                    #expect(error.code == .fileNoSuchFile)
                }
            }
        }
    }

    @Test func controlHostReadPreservesCanonicalParentForNestedLinksInOneGET() async throws {
        let client = makeClient()
        defer { cleanup() }
        let canonicalPath = "/data/control-sessions/cwd/notes/current.md"
        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.path == "/files/current")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["X-Oppi-Resolved-Path": canonicalPath]
            )!
            return (Data("[Child](child.md)".utf8), response)
        }
        let file = try await client.browseHostFileContent(path: "notes/current.md", controlSessionId: "control-1")
        #expect(file.resolvedPath == canonicalPath)
        let rewritten = MarkdownWikiLinkRewriter.rewrite(
            blocks: parseCommonMark(try #require(String(data: file.data, encoding: .utf8))),
            serverID: "server-origin", workspaceID: "", sessionID: "control-1",
            sourceDirectory: (try #require(file.resolvedPath) as NSString).deletingLastPathComponent
        )
        guard case .paragraph(let inlines) = try #require(rewritten.first),
              case .link(_, let destination) = try #require(inlines.first),
              let destination, let url = URL(string: destination),
              let reference = ResourceReferenceURL.parse(url) else {
            Issue.record("Expected an owner-host child link with canonical parent")
            return
        }
        #expect(reference.kind == .hostFile)
        #expect(reference.fileCandidatePath == "/data/control-sessions/cwd/notes/child.md")
        #expect(reference.sourceServerID == "server-origin")
        #expect(reference.sourceSessionID == "control-1")
    }

    @Test func controlHostFileReadCarriesDeclaredSessionForRelativePath() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.url?.path == "/files/current")
            #expect(self.currentFileQuery(request.url) == [
                "origin": "session", "sessionId": "control-1", "path": "notes/current.md",
            ])
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            return (Data("control bytes".utf8), response)
        }

        let data = try await client.browseHostFile(
            path: "notes/current.md",
            controlSessionId: "control-1"
        )
        let source = try await client.makeHostFileMediaSource(
            path: "notes/current.md",
            controlSessionId: "control-1"
        )
        #expect(String(data: data, encoding: .utf8) == "control bytes")
        #expect(currentFileQuery(source.url)["sessionId"] == "control-1")
    }

    @Test func hostFileHEADUsesCanonicalResolvedPathHeader() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "HEAD")
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            #expect(components?.queryItems?.first(where: { $0.name == "path" })?.value == "~/secret")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [HostFileResolvedPathHeaders.resolvedPathField: "/Users/me/secret"]
            )!
            return (Data(), response)
        }

        let resolved = try await client.resolveHostFile(path: "~/secret")
        #expect(resolved == "/Users/me/secret")
        #expect(resolved != "~/secret")
    }

    @Test func hostFileResolvedPathHeaderDecodesPercentEncodedNonLatinPath() {
        #expect(
            HostFileResolvedPathHeaders.decode("/private/tmp/%E4%B8%AD%E6%96%87.md")
                == "/private/tmp/中文.md"
        )
        #expect(HostFileResolvedPathHeaders.decode("/private/tmp/server.ts") == "/private/tmp/server.ts")
        #expect(HostFileResolvedPathHeaders.decode("relative.md") == nil)
    }

    @Test func sessionAttachmentMediaSourceUsesEncodedPathSegmentsAndBearerAuth() async throws {
        let client = makeClient()
        let source = try await client.makeSessionAttachmentMediaSource(
            scope: nil,
            sessionId: "s1",
            attachmentId: "att_space +?#%& 日本語",
            contentTypeHint: "audio/wav",
            sourceFileExtension: "wav"
        )

        let components = URLComponents(url: source.url, resolvingAgainstBaseURL: false)
        #expect(
            components?.percentEncodedPath ==
                "/sessions/s1/attachments/att_space%20%2B%3F%23%25%26%20%E6%97%A5%E6%9C%AC%E8%AA%9E"
        )
        #expect(components?.queryItems?.isEmpty ?? true)
        #expect(source.url.absoluteString.contains("sk_test") == false)
        #expect(source.identity.contains("sk_test") == false)
        #expect(try await source.authorizationProvider() == "Bearer sk_test")
        #expect(source.contentTypeHint == "audio/wav")
        #expect(source.sourceFileExtension == "wav")
    }

    @Test func mediaAuthorizationProviderFailsClosedWithoutBearer() async throws {
        // A device-key pairing clears the static token; with no auth session
        // attached the media provider must throw rather than emit an empty
        // `Authorization: Bearer ` header.
        let environment = OppiClientEnvironment(
            baseURL: URL(string: "http://localhost:7749")!,
            bearerToken: ""
        )
        let client = APIClient(environment: environment)
        let source = try await client.makeWorkspaceMediaSource(
            workspaceId: "w1",
            path: "image.png"
        )
        do {
            _ = try await source.authorizationProvider()
            Issue.record("expected the media provider to throw without a bearer")
        } catch {
            #expect(error as? DeviceAuthError == .challengeUnavailable)
        }
    }

    @Test func fetchSessionAttachmentBypassesCacheAndRejectsShortBody() async throws {
        let client = makeClient()
        defer { cleanup() }

        var sawRequest = false
        MockURLProtocol.handler = { request in
            sawRequest = true
            #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk_test")
            #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-cache")
            #expect(request.url?.path == "/sessions/s1/attachments/att-image")

            let data = Data([0xFF, 0xD8, 0xFF])
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Length": "4", "Content-Type": "image/jpeg"]
            )!
            return (data, response)
        }

        do {
            _ = try await client.fetchSessionAttachment(
                scope: nil,
                sessionId: "s1",
                attachmentId: "att-image"
            )
            Issue.record("Expected short attachment body to throw")
        } catch APIError.server(let status, let message) {
            #expect(status == 200)
            #expect(message.contains("incomplete"))
        }

        #expect(sawRequest)
    }

    @Test func authenticatedMediaContentTypePrefersSpecificServerType() {
        let type = AuthenticatedMediaContentType.resolve(
            responseMimeType: "audio/mpeg",
            contentTypeHint: "audio/mp4",
            fileExtension: "m4a"
        )
        #expect(type == UTType.mp3.identifier)
    }

    @Test func authenticatedMediaContentTypeIgnoresGenericServerType() {
        // An older server serves `.m4b` as octet-stream; AVFoundation cannot open `public.data`.
        let type = AuthenticatedMediaContentType.resolve(
            responseMimeType: "application/octet-stream",
            contentTypeHint: "audio/mp4",
            fileExtension: "m4b"
        )
        #expect(type == UTType.mpeg4Audio.identifier)
    }

    @Test func authenticatedMediaContentTypeFallsBackToExtension() {
        let type = AuthenticatedMediaContentType.resolve(
            responseMimeType: "application/octet-stream",
            contentTypeHint: nil,
            fileExtension: "mp4"
        )
        #expect(type == UTType.mpeg4Movie.identifier)
    }

    @Test func authenticatedMediaResponseValidatorAcceptsMatchingPartialContent() {
        let range = AuthenticatedMediaRequestedRange(start: 1_024, end: 2_047)
        let error = AuthenticatedMediaResponseValidator.errorMessage(
            statusCode: 206,
            requestedRange: range,
            contentRange: "bytes 1024-2047/4096"
        )
        #expect(error == nil)
    }

    @Test func authenticatedMediaResponseValidatorAcceptsClampedFinalPartialContent() {
        let range = AuthenticatedMediaRequestedRange(start: 4_096, end: 5_119)
        let error = AuthenticatedMediaResponseValidator.errorMessage(
            statusCode: 206,
            requestedRange: range,
            contentRange: "bytes 4096-4999/5000"
        )
        #expect(error == nil)
    }

    @Test func authenticatedMediaResponseValidatorRejectsRangeRequestWithFullResponse() {
        let range = AuthenticatedMediaRequestedRange(start: 1_024, end: 2_047)
        let error = AuthenticatedMediaResponseValidator.errorMessage(
            statusCode: 200,
            requestedRange: range,
            contentRange: nil
        )
        #expect(error != nil)
    }

    @Test func authenticatedMediaResponseValidatorRejectsMismatchedContentRange() {
        let range = AuthenticatedMediaRequestedRange(start: 1_024, end: 2_047)
        let error = AuthenticatedMediaResponseValidator.errorMessage(
            statusCode: 206,
            requestedRange: range,
            contentRange: "bytes 0-1023/4096"
        )
        #expect(error != nil)
    }

    @Test func authenticatedMediaResponseValidatorRejectsMissingContentRange() {
        let range = AuthenticatedMediaRequestedRange(start: 1_024, end: 2_047)
        let error = AuthenticatedMediaResponseValidator.errorMessage(
            statusCode: 206,
            requestedRange: range,
            contentRange: nil
        )
        #expect(error != nil)
    }

    @Test func authenticatedMediaResponseValidatorRejectsMalformedContentRange() {
        let range = AuthenticatedMediaRequestedRange(start: 1_024, end: 2_047)
        let error = AuthenticatedMediaResponseValidator.errorMessage(
            statusCode: 206,
            requestedRange: range,
            contentRange: "bytes 1024-2047/not-a-size"
        )
        #expect(error != nil)
    }

    @Test func authenticatedMediaRangeKeepsClosedHeaderForBoundedRequest() {
        let range = AuthenticatedMediaRequestedRange.make(
            offset: 1_024,
            requestedLength: 1_024,
            requestsAllDataToEndOfResource: false
        )
        #expect(range.headerValue == "bytes=1024-2047")
        #expect(range.start == 1_024)
        #expect(range.end == 2_047)
    }

    @Test func authenticatedMediaRangeCapsRestOfFileRequestToOneMegabyteChunk() {
        let range = AuthenticatedMediaRequestedRange.make(
            offset: 4_096,
            requestedLength: Int.max,
            requestsAllDataToEndOfResource: true
        )
        #expect(range.headerValue == "bytes=4096-1052671")
        #expect(range.start == 4_096)
        #expect(range.end == 1_052_671)
        #expect(range.continuesToEnd)
    }

    @Test func authenticatedMediaRangeCapsHugeLengthWithoutAllDataFlag() {
        let range = AuthenticatedMediaRequestedRange.make(
            offset: 0,
            requestedLength: Int.max,
            requestsAllDataToEndOfResource: false
        )
        #expect(range.headerValue == "bytes=0-1048575")
        #expect(range.end == 1_048_575)
        #expect(range.continuesToEnd)
    }

    @Test func authenticatedMediaRangeCapsOverflowingOffsetPlusLength() {
        let range = AuthenticatedMediaRequestedRange.make(
            offset: 1_048_576,
            requestedLength: Int.max,
            requestsAllDataToEndOfResource: false
        )
        #expect(range.headerValue == "bytes=1048576-2097151")
        #expect(range.end == 2_097_151)
        #expect(range.continuesToEnd)
    }

    @Test func authenticatedMediaRangeDoesNotStreamBoundedRequestPastRequestedLength() {
        let range = AuthenticatedMediaRequestedRange.make(
            offset: 0,
            requestedLength: 2_097_152,
            requestsAllDataToEndOfResource: false
        )
        #expect(range.headerValue == "bytes=0-1048575")
        #expect(range.end == 1_048_575)
        #expect(range.continuesToEnd == false)
        #expect(range.requestedEnd == 2_097_151)
    }

    @Test func authenticatedMediaRangeContinuesFiniteRequestAcrossChunksUntilRequestedEnd() {
        let first = AuthenticatedMediaRequestedRange.make(
            offset: 0,
            requestedLength: 2_097_152,
            requestsAllDataToEndOfResource: false
        )
        #expect(first.headerValue == "bytes=0-1048575")
        #expect(first.continuesToEnd == false)
        #expect(first.requestedEnd == 2_097_151)

        let nextOffset = AuthenticatedMediaRangeContinuation.nextOffset(
            afterEnd: 1_048_575,
            totalLength: 5_242_880,
            requestedEnd: first.requestedEnd
        )
        #expect(nextOffset == 1_048_576)

        let second = AuthenticatedMediaRangeContinuation.nextChunk(
            offset: 1_048_576,
            continueToEnd: false,
            requestedEnd: first.requestedEnd
        )
        #expect(second?.headerValue == "bytes=1048576-2097151")
        #expect(second?.continuesToEnd == false)
        #expect(second?.requestedEnd == 2_097_151)

        #expect(
            AuthenticatedMediaRangeContinuation.nextOffset(
                afterEnd: 2_097_151,
                totalLength: 5_242_880,
                requestedEnd: first.requestedEnd
            ) == nil
        )
    }

    @Test func authenticatedMediaRangeFiniteContinuationStopsAtResourceEnd() {
        #expect(
            AuthenticatedMediaRangeContinuation.nextOffset(
                afterEnd: 1_572_863,
                totalLength: 1_572_864,
                requestedEnd: 2_097_151
            ) == nil
        )
    }

    @Test func authenticatedMediaRangeFiniteContinuationDoesNotFetchRemainder() {
        #expect(
            AuthenticatedMediaRangeContinuation.nextOffset(
                afterEnd: 2_097_151,
                totalLength: 10_485_760,
                requestedEnd: 2_097_151
            ) == nil
        )
    }

    @Test func authenticatedMediaRangeFiniteTailChunkMatchesRemainingBytes() {
        let tail = AuthenticatedMediaRangeContinuation.nextChunk(
            offset: 1_048_576,
            continueToEnd: false,
            requestedEnd: 1_048_675
        )
        #expect(tail?.headerValue == "bytes=1048576-1048675")
        #expect(tail?.continuesToEnd == false)
        #expect(tail?.end == 1_048_675)
        #expect(tail?.requestedEnd == 1_048_675)
    }

    @Test func authenticatedMediaRangeFiniteRequestedEndUsesOriginalOffsetWhenCurrentHasAdvanced() {
        let range = AuthenticatedMediaRequestedRange.make(
            currentOffset: 1_000,
            requestedOffset: 0,
            requestedLength: 2_097_152,
            requestsAllDataToEndOfResource: false
        )
        #expect(range.start == 1_000)
        #expect(range.requestedEnd == 2_097_151)
        #expect(range.requestedEnd != 2_098_151)
        #expect(range.end == 1_049_575)
        #expect(range.continuesToEnd == false)
    }

    @Test func authenticatedMediaRangeFiniteResumeReducesRemainingNotRequestedEnd() {
        let range = AuthenticatedMediaRequestedRange.make(
            currentOffset: 1_048_576,
            requestedOffset: 0,
            requestedLength: 2_097_152,
            requestsAllDataToEndOfResource: false
        )
        #expect(range.headerValue == "bytes=1048576-2097151")
        #expect(range.requestedEnd == 2_097_151)
        #expect(range.continuesToEnd == false)
    }

    @Test func authenticatedMediaRangeNextOffsetAfterInt64MaxIsNil() {
        #expect(
            AuthenticatedMediaRangeContinuation.nextOffset(
                afterEnd: Int64.max,
                totalLength: nil,
                requestedEnd: Int64.max
            ) == nil
        )
        #expect(
            AuthenticatedMediaRangeContinuation.nextOffset(
                afterEnd: Int64.max,
                totalLength: Int64.max
            ) == nil
        )
    }

    @Test func authenticatedMediaRangeFiniteRemainderAtIntMaxDoesNotBecomeOpenEnded() {
        let chunk = AuthenticatedMediaRangeContinuation.nextChunk(
            offset: 0,
            continueToEnd: false,
            requestedEnd: Int64.max
        )
        #expect(chunk?.continuesToEnd == false)
        #expect(chunk?.requestedEnd == Int64.max)
        #expect(chunk?.headerValue == "bytes=0-1048575")
        #expect(chunk?.end == AuthenticatedMediaRequestedRange.maxChunkLength - 1)
    }

    @Test func authenticatedMediaRangeShorter206ContinuesAtActualDeliveredOffsetNotRequestedEnd() {
        #expect(
            AuthenticatedMediaRangeContinuation.nextOffset(
                afterEnd: 65_535,
                totalLength: 4_000_000,
                requestedEnd: 1_048_575
            ) == 65_536
        )
        #expect(
            AuthenticatedMediaRangeContinuation.nextOffset(
                afterEnd: 65_535,
                totalLength: 4_000_000,
                requestedEnd: 1_048_575
            ) != 1_048_576
        )
        let next = AuthenticatedMediaRangeContinuation.nextChunk(
            offset: 65_536,
            continueToEnd: false,
            requestedEnd: 1_048_575
        )
        #expect(next?.start == 65_536)
        #expect(next?.requestedEnd == 1_048_575)
        #expect(next?.end == 1_048_575)
        #expect(next?.continuesToEnd == false)
    }

    @Test func authenticatedMediaRangeDoesNotSkipToAdvertisedEndAfterShortBody() {
        #expect(
            AuthenticatedMediaRangeContinuation.nextOffset(
                afterEnd: 31,
                totalLength: 4_000_000,
                requestedEnd: 1_048_575
            ) == 32
        )
        #expect(
            AuthenticatedMediaRangeContinuation.nextChunk(
                offset: 32,
                continueToEnd: false,
                requestedEnd: 1_048_575
            )?.start == 32
        )
    }

    @Test func authenticatedMediaResponseValidatorAcceptsShorter206WithinRequestedChunk() {
        let range = AuthenticatedMediaRequestedRange.make(
            offset: 0,
            requestedLength: 1_048_576,
            requestsAllDataToEndOfResource: false
        )
        let error = AuthenticatedMediaResponseValidator.errorMessage(
            statusCode: 206,
            requestedRange: range,
            contentRange: "bytes 0-65535/4000000"
        )
        #expect(error == nil)
        #expect(range.end == 1_048_575)
    }

    @Test func authenticatedMediaResponseBodyShortfallUsesAdvertisedSpanNotRequestedChunk() {
        #expect(
            AuthenticatedMediaResponseBody.shortfallErrorMessage(
                receivedByteCount: 65_536,
                rangeStart: 0,
                advertisedEnd: 65_535
            ) == nil
        )
        #expect(
            AuthenticatedMediaResponseBody.shortfallErrorMessage(
                receivedByteCount: 32,
                rangeStart: 0,
                advertisedEnd: 1_048_575
            ) == AuthenticatedMediaResponseBody.shorterThanContentRange
        )
        #expect(
            AuthenticatedMediaResponseBody.shortfallErrorMessage(
                receivedByteCount: 32,
                rangeStart: 0,
                advertisedEnd: 31
            ) == nil
        )
        #expect(
            AuthenticatedMediaResponseBody.shortfallErrorMessage(
                receivedByteCount: 32,
                rangeStart: 0,
                advertisedEnd: nil
            ) == nil
        )
    }

    @Test func authenticatedMediaResponseBodyOverrunRejectsLargerThanAdvertisedSpan() {
        #expect(
            AuthenticatedMediaResponseBody.overrunErrorMessage(
                receivedByteCount: 1_048_577,
                rangeStart: 0,
                advertisedEnd: 1_048_575
            ) == AuthenticatedMediaResponseBody.longerThanContentRange
        )
        #expect(
            AuthenticatedMediaResponseBody.overrunErrorMessage(
                receivedByteCount: 1_048_576,
                rangeStart: 0,
                advertisedEnd: 1_048_575
            ) == nil
        )
        #expect(
            AuthenticatedMediaResponseBody.overrunErrorMessage(
                receivedByteCount: 2_000_000,
                rangeStart: 0,
                advertisedEnd: nil
            ) == nil
        )
    }

    @Test func authenticatedMediaResponseBodyDoesNotForwardBytesPastAdvertisedSpan() {
        #expect(
            AuthenticatedMediaResponseBody.allowedForwardableByteCount(
                receivedByteCount: 0,
                incomingByteCount: 2_097_152,
                rangeStart: 0,
                advertisedEnd: 1_048_575
            ) == 1_048_576
        )
        #expect(
            AuthenticatedMediaResponseBody.allowedForwardableByteCount(
                receivedByteCount: 1_048_576,
                incomingByteCount: 64,
                rangeStart: 0,
                advertisedEnd: 1_048_575
            ) == 0
        )
        #expect(
            AuthenticatedMediaResponseBody.allowedForwardableByteCount(
                receivedByteCount: 1_048_000,
                incomingByteCount: 2_000,
                rangeStart: 0,
                advertisedEnd: 1_048_575
            ) == 576
        )
        #expect(
            AuthenticatedMediaResponseBody.allowedForwardableByteCount(
                receivedByteCount: 0,
                incomingByteCount: 64,
                rangeStart: 0,
                advertisedEnd: nil
            ) == 64
        )
    }

    @Test func authenticatedMediaResponseValidatorAcceptsUnknownTotalContentRange() {
        let range = AuthenticatedMediaRequestedRange.make(
            offset: 0,
            requestedLength: 1_048_576,
            requestsAllDataToEndOfResource: false
        )
        let error = AuthenticatedMediaResponseValidator.errorMessage(
            statusCode: 206,
            requestedRange: range,
            contentRange: "bytes 0-1048575/*"
        )
        #expect(error == nil)
    }

    @Test func authenticatedMediaOpenEndedUnknownTotalDoesNotContinueAfterFirstChunk() {
        // Pre-existing: Oppi's server sends totals. Open-ended `*` stops after
        // the first capped GET rather than looping without an end.
        #expect(
            AuthenticatedMediaRangeContinuation.nextOffset(
                afterEnd: 1_048_575,
                totalLength: nil,
                requestedEnd: nil
            ) == nil
        )
    }

    @Test func authenticatedMediaFiniteUnknownTotalStillContinuesToRequestedEnd() {
        #expect(
            AuthenticatedMediaRangeContinuation.nextOffset(
                afterEnd: 1_048_575,
                totalLength: nil,
                requestedEnd: 2_097_151
            ) == 1_048_576
        )
        let next = AuthenticatedMediaRangeContinuation.nextChunk(
            offset: 1_048_576,
            continueToEnd: false,
            requestedEnd: 2_097_151
        )
        #expect(next?.headerValue == "bytes=1048576-2097151")
        #expect(next?.continuesToEnd == false)
    }

    @Test func authenticatedMediaRangeContinuationStopsAtKnownTotal() {
        #expect(
            AuthenticatedMediaRangeContinuation.nextOffset(
                afterEnd: 1_048_575,
                totalLength: 1_048_576
            ) == nil
        )
        #expect(
            AuthenticatedMediaRangeContinuation.nextOffset(
                afterEnd: 1_048_575,
                totalLength: 2_097_152
            ) == 1_048_576
        )
    }

    @Test func authenticatedMediaResponseValidatorAcceptsOpenEndedPartialContent() {
        let range = AuthenticatedMediaRequestedRange.make(
            offset: 1_024,
            requestedLength: Int.max,
            requestsAllDataToEndOfResource: true
        )
        let error = AuthenticatedMediaResponseValidator.errorMessage(
            statusCode: 206,
            requestedRange: range,
            contentRange: "bytes 1024-4999/5000"
        )
        #expect(error == nil)
    }

    @Test func authenticatedMediaResponseValidatorRejectsOpenEndedRequestWithFullResponse() {
        let range = AuthenticatedMediaRequestedRange.make(
            offset: 1_024,
            requestedLength: Int.max,
            requestsAllDataToEndOfResource: true
        )
        let error = AuthenticatedMediaResponseValidator.errorMessage(
            statusCode: 200,
            requestedRange: range,
            contentRange: nil
        )
        #expect(error != nil)
    }

    @Test func sessionAndSkillFileURLsUseQueryItemsForSpecialCharacters() async throws {
        let client = makeClient()
        defer { cleanup() }

        let specialPath = "Sources/space +?#%&=/日本語.swift"
        let specialSkillPath = "nested dir/+?#%&=/日本語.md"
        var step = 0

        MockURLProtocol.handler = { request in
            step += 1
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let pathQuery = components?.queryItems?.first(where: { $0.name == "path" })?.value
            if step == 1 {
                #expect(components?.percentEncodedPath == "/files/current")
                #expect(self.currentFileQuery(request.url) == [
                    "origin": "session", "sessionId": "s1", "path": specialPath,
                ])
                let encodedQuery = components?.percentEncodedQuery ?? ""
                #expect(encodedQuery.contains("%2B"))
                #expect(encodedQuery.contains("%26"))
                #expect(encodedQuery.contains("+") == false)
            } else if step == 2 {
                let encodedQuery = components?.percentEncodedQuery ?? ""
                #expect(encodedQuery.contains("%2B"))
                #expect(encodedQuery.contains("%26"))
                #expect(encodedQuery.contains("%3D"))
                #expect(encodedQuery.contains("+") == false)
                #expect(components?.percentEncodedPath == "/skills/fetch/file")
                #expect(pathQuery == specialSkillPath)
            } else {
                Issue.record("Unexpected request count: \(step)")
            }
            return self.mockResponse(json: step == 1 ? "{}" : "{\"content\":\"ok\"}")
        }

        _ = try await client.getSessionFileData(sessionId: "s1", path: specialPath)
        let content = try await client.getSkillFile(name: "fetch", path: specialSkillPath)
        #expect(content == "ok")
        #expect(step == 2)
    }

    @Test func sessionChangesAndDiffUseResourceShapedRoutes() async throws {
        let client = makeClient()
        defer { cleanup() }

        var step = 0
        MockURLProtocol.handler = { request in
            step += 1
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            if step == 1 {
                #expect(request.httpMethod == "GET")
                #expect(components?.percentEncodedPath == "/workspaces/w1/sessions/s1/changes")
                return self.mockResponse(json: """
                {"workspaceId":"w1","sessionId":"s1","files":[{"path":"Sources/App.swift"}],"changedFileCount":1,"changedFilesOverflow":0}
                """)
            }

            #expect(request.httpMethod == "GET")
            #expect(components?.percentEncodedPath == "/workspaces/w1/sessions/s1/diff")
            #expect(components?.queryItems?.first(where: { $0.name == "path" })?.value == "Sources/App.swift")
            return self.mockResponse(json: """
            {"workspaceId":"w1","path":"Sources/App.swift","baselineText":"old","currentText":"new","addedLines":1,"removedLines":1,"hunks":[]}
            """)
        }

        let changes = try await client.listSessionChanges(workspaceId: "w1", sessionId: "s1")
        #expect(changes.files.map(\.path) == ["Sources/App.swift"])

        let diff = try await client.getSessionDiff(workspaceId: "w1", sessionId: "s1", path: "Sources/App.swift")
        #expect(diff.path == "Sources/App.swift")
        #expect(step == 2)
    }

    // MARK: - Push Registration

    @Test func putPushRegistrationSendsTheSignedKeyAndReadsTheServerKey() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "PUT")
            #expect(request.url?.path.hasSuffix("/me/push-registration") == true)
            let json = try? JSONSerialization.jsonObject(with: self.requestBodyData(request)) as? [String: Any]
            #expect(json?["keyId"] as? String == "kid")
            #expect(json?["sendToken"] as? String == "osp1.r.p.s")
            #expect(json?["issuedAt"] as? Int64 == 1_760_000_000_000)
            #expect(json?["liveActivity"] as? Bool == true)
            #expect(json?["events"] as? [String] == ["blocked", "notify"])
            return self.mockResponse(json: #"{"serverPublicKey":"spk","keyId":"kid"}"#)
        }

        let response = try await client.putPushRegistration(PushRegistrationRequest(
            keyId: "kid",
            publicKey: "pk",
            sendToken: "osp1.r.p.s",
            relay: "https://push.example.test",
            issuedAt: 1_760_000_000_000,
            signature: "sig",
            liveActivity: true,
            events: ["blocked", "notify"]
        ))
        #expect(response == PushRegistrationResponse(serverPublicKey: "spk", keyId: "kid"))
    }

    @Test func deletePushRegistrationUsesDelete() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "DELETE")
            #expect(request.url?.path.hasSuffix("/me/push-registration") == true)
            return self.mockResponse(json: #"{"ok":true}"#)
        }

        try await client.deletePushRegistration()
    }

    // MARK: - Diagnostics

    @Test func clientLogRedactorRemovesSensitiveKeysAndValues() {
        let metadata = ClientLogRedactor.redactedMetadata([
            "accessToken": "plain-token-that-does-not-match-value-regex",
            "apiKey": "unpatterned-api-key",
            "authPresent": "true",
            "tokenCount": "42",
            "url": "https://example.test/path?token=secret-token",
        ])

        #expect(metadata["accessToken"] == ClientLogRedactor.redacted)
        #expect(metadata["apiKey"] == ClientLogRedactor.redacted)
        #expect(metadata["authPresent"] == "true")
        #expect(metadata["tokenCount"] == "42")
        #expect(metadata["url"] == "https://example.test/path?token=[REDACTED]")
        #expect(ClientLogRedactor.redactedText("Authorization: Bearer abcdefghi") == "Authorization: Bearer [REDACTED]")
    }

    @Test func uploadClientLogsUsesTelemetryPostPathWithSortedMetadata() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/telemetry/client-logs")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk_test")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")

            let body = self.requestBodyData(request)
            let bodyText = String(data: body, encoding: .utf8) ?? ""
            #expect(bodyText.contains(#""metadata":{"a":"first","z":"last"}"#))

            return self.mockResponse(json: "{\"ok\":true,\"accepted\":1,\"windowStartMs\":1,\"windowEndMs\":1}")
        }

        try await client.uploadClientLogs(
            request: ClientLogUploadRequest(
                generatedAt: 1,
                client: ClientLogUploadClient(
                    kind: .ios,
                    appVersion: "1.0",
                    buildNumber: "1",
                    osVersion: "test-os",
                    deviceModel: "test-device",
                    gitCommit: nil,
                    appInstanceId: "app-1",
                    bootId: "boot-1",
                    debugBuild: nil
                ),
                droppedCount: nil,
                entries: [
                    ClientLogUploadEntry(
                        ts: 1,
                        seq: 1,
                        level: .warn,
                        category: "Network",
                        message: "Stream reconnect",
                        metadata: ["z": "last", "a": "first"],
                        sessionId: "s1",
                        workspaceId: "w1"
                    ),
                ]
            )
        )
    }

    // MARK: - Error handling

    @Test func serverErrorExtractsMessage() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { _ in
            self.mockResponse(status: 401, json: "{\"error\":\"Invalid token\"}")
        }

        do {
            _ = try await client.me()
            Issue.record("Expected error")
        } catch let error as APIError {
            guard case .server(let status, let msg) = error else {
                Issue.record("Expected server error")
                return
            }
            #expect(status == 401)
            #expect(msg == "Invalid token")
        }
    }

    @Test func serverErrorFallsBackToBody() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { _ in
            self.mockResponse(status: 500, json: "raw error text")
        }

        do {
            _ = try await client.me()
            Issue.record("Expected error")
        } catch let error as APIError {
            guard case .server(let status, let msg) = error else {
                Issue.record("Expected server error")
                return
            }
            #expect(status == 500)
            #expect(msg == "raw error text")
        }
    }

    @Test func authorizationHeaderSet() async throws {
        let client = makeClient()
        defer { cleanup() }

        MockURLProtocol.handler = { request in
            let auth = request.value(forHTTPHeaderField: "Authorization")
            #expect(auth == "Bearer sk_test")
            return self.mockResponse(json: "{\"user\":\"u1\",\"name\":\"Test\"}")
        }

        _ = try await client.me()
    }

    // MARK: - APIError descriptions

    @Test func apiErrorDescriptions() {
        let invalid = APIError.invalidResponse
        #expect(invalid.errorDescription?.contains("Invalid") == true)

        let server = APIError.server(status: 500, message: "Internal error")
        #expect(server.errorDescription == "Internal error")
    }
}
