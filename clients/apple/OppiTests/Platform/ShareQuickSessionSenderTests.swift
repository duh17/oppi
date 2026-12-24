import Foundation
import Security
import Testing
@testable import Oppi

@Suite("Share Quick Session sender", .serialized)
struct ShareQuickSessionSenderTests {
    /// Sharing reads only the servers the app's id index names and never
    /// writes that index.
    @Test func loadsOnlyIndexedServersAndNeverWritesTheIndex() throws {
        let serverID = "share-unindexed-\(UUID().uuidString)"
        let server = try #require(PairedServer(
            from: ServerCredentials(
                host: "mac.example",
                port: 7749,
                token: "device-token",
                name: "Unindexed Mac",
                serverFingerprint: serverID
            ),
            sortOrder: 7
        ))
        let account = "\(SharedConstants.serverAccountPrefix)\(serverID)"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SharedConstants.keychainService,
            kSecAttrAccessGroup as String: SharedConstants.keychainAccessGroup,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var addQuery = query
        addQuery[kSecValueData as String] = try JSONEncoder().encode(server)
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let originalIDs = SharedConstants.sharedDefaults.stringArray(forKey: SharedConstants.pairedServerIdsKey)
        SharedConstants.sharedDefaults.removeObject(forKey: SharedConstants.pairedServerIdsKey)
        defer {
            SecItemDelete(query as CFDictionary)
            if let originalIDs {
                SharedConstants.sharedDefaults.set(originalIDs, forKey: SharedConstants.pairedServerIdsKey)
            } else {
                SharedConstants.sharedDefaults.removeObject(forKey: SharedConstants.pairedServerIdsKey)
            }
        }
        #expect(SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess)

        let loaded = try ShareQuickSessionCredentialStore.loadServers()

        #expect(!loaded.contains(server))
        #expect(SharedConstants.sharedDefaults.stringArray(forKey: SharedConstants.pairedServerIdsKey) == nil)

        SharedConstants.sharedDefaults.set([serverID], forKey: SharedConstants.pairedServerIdsKey)
        #expect(try ShareQuickSessionCredentialStore.loadServers() == [server])
    }

    @Test func fetchesWorkspacesWithPairedServerCredentials() async throws {
        let transport = ShareSenderStubTransport(responses: [
            .json(200, #"{"workspaces":[{"id":"ws-1","name":"Oppi"}]}"#),
        ])
        let sender = ShareQuickSessionSender(transport: transport)
        let server = try #require(PairedServer(
            from: ServerCredentials(
                host: "mac.example",
                port: 7749,
                token: "device-token",
                name: "Mac",
                serverFingerprint: "server-1"
            ),
            sortOrder: 0
        ))

        let workspaces = try await sender.fetchWorkspaces(server: server)

        #expect(workspaces == [ShareQuickSessionWorkspace(id: "ws-1", name: "Oppi", server: server)])
        let request = try #require(await transport.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path == "/workspaces")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer device-token")
    }

    @Test func sendsTextInIdempotentSessionCreationRequest() async throws {
        let transport = ShareSenderStubTransport(responses: [
            .json(201, #"{"session":{"id":"session-1"},"prompted":true}"#),
        ])
        let sender = ShareQuickSessionSender(transport: transport)
        let server = try #require(PairedServer(
            from: ServerCredentials(
                host: "mac.example",
                port: 7749,
                token: "device-token",
                name: "Mac",
                serverFingerprint: "server-1"
            ),
            sortOrder: 0
        ))
        let workspace = ShareQuickSessionWorkspace(id: "ws-1", name: "Oppi", server: server)

        let result = try await sender.send(
            payloadID: "share-123",
            text: "Review this URL",
            attachments: [],
            workspace: workspace
        )

        #expect(result == ShareQuickSessionSendResult(sessionID: "session-1", workspaceID: "ws-1", serverID: "server-1"))
        let request = try #require(await transport.requests.first)
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["prompt"] as? String == "Review this URL")
        #expect(json["launchIdempotencyKey"] as? String == "share-123")
    }

    /// A server can make the session and hold the text back; calling that sent would delete it.
    @Test func aTextTheServerDidNotSendFailsTheShare() async throws {
        let transport = ShareSenderStubTransport(responses: [.json(201, #"{"session":{"id":"session-5"},"prompted":false}"#)])
        let server = try #require(PairedServer(
            from: ServerCredentials(
                host: "mac.example", port: 7749, token: "device-token", name: "Mac", serverFingerprint: "server-1"
            ),
            sortOrder: 0
        ))
        do {
            _ = try await ShareQuickSessionSender(transport: transport).send(
                payloadID: "share-held",
                text: "Review this URL",
                attachments: [],
                workspace: ShareQuickSessionWorkspace(id: "ws-1", name: "Oppi", server: server)
            )
            Issue.record("A text that was not sent must fail the share")
        } catch ShareQuickSessionSendError.promptNotSent {}
    }

    /// A session created without a prompt is not started, and the server refuses a prompt for
    /// it, so a share with attachments starts the session before it uploads and prompts.
    @Test func startsTheSessionBeforeUploadingAndPrompting() async throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("shared file".utf8).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let transport = ShareSenderStubTransport(responses: [
            .json(201, #"{"session":{"id":"session-2"}}"#),
            .json(200, #"{"session":{"id":"session-2"}}"#),
            .json(201, #"{"uploadId":"upload-1","contentUrl":"/content","maxFileBytes":1000,"expiresAt":0}"#),
            .json(200, #"{"attachment":{"type":"file","id":"upload-1","source":"upload","name":"notes.txt","mimeType":"text/plain","sizeBytes":11,"sha256":null,"kind":"text","workspacePath":null}}"#),
            .json(200, #"{"messages":[{"type":"command_result","command":"prompt","requestId":"share-with-file","success":true}]}"#),
        ])
        let sender = ShareQuickSessionSender(transport: transport)
        let server = try #require(PairedServer(
            from: ServerCredentials(
                host: "mac.example",
                port: 7749,
                token: "device-token",
                name: "Mac",
                serverFingerprint: "server-1"
            ),
            sortOrder: 0
        ))
        let workspace = ShareQuickSessionWorkspace(id: "ws-1", name: "Oppi", server: server)
        let attachment = ShareQuickSessionDraftAttachment(
            name: "notes.txt",
            mimeType: "text/plain",
            fileURL: fileURL
        )

        _ = try await sender.send(
            payloadID: "share-with-file",
            text: "Summarize",
            attachments: [attachment],
            workspace: workspace
        )

        let requests = await transport.requests
        #expect(requests.map(\.url?.path) == [
            "/workspaces/ws-1/sessions",
            "/workspaces/ws-1/sessions/session-2/resume",
            "/workspaces/ws-1/sessions/session-2/attachments",
            "/workspaces/ws-1/sessions/session-2/attachments/upload-1/content",
            "/workspaces/ws-1/sessions/session-2/command",
        ])
        #expect(requests[3].httpBody == nil)
        #expect(await transport.uploadedFileURLs == [fileURL])
        let commandBody = try #require(requests[4].httpBody)
        let command = try #require(JSONSerialization.jsonObject(with: commandBody) as? [String: Any])
        #expect(command["type"] as? String == "prompt")
        #expect(command["message"] as? String == "Summarize")
        #expect(command["clientTurnId"] as? String == "share-with-file")
        #expect((command["attachments"] as? [[String: Any]])?.first?["id"] as? String == "upload-1")
    }

    /// The command route answers 200 with the socket frames; a refused prompt is a failed
    /// `command_result` there, and the share must fail rather than close as sent.
    @Test func aRefusedPromptFailsTheShare() async throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("shared file".utf8).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let transport = ShareSenderStubTransport(responses: [
            .json(201, #"{"session":{"id":"session-4"}}"#),
            .json(200, #"{"session":{"id":"session-4"}}"#),
            .json(201, #"{"uploadId":"upload-4","contentUrl":"/content","maxFileBytes":1000,"expiresAt":0}"#),
            .json(200, #"{"attachment":{"type":"file","id":"upload-4","source":"upload","name":"notes.txt","mimeType":"text/plain","sizeBytes":11,"sha256":null,"kind":"text","workspacePath":null}}"#),
            .json(200, #"{"messages":[{"type":"command_result","command":"prompt","requestId":"share-refused","success":false,"error":"Session not active: session-4"}]}"#),
        ])
        let sender = ShareQuickSessionSender(transport: transport)
        let server = try #require(PairedServer(
            from: ServerCredentials(
                host: "mac.example",
                port: 7749,
                token: "device-token",
                name: "Mac",
                serverFingerprint: "server-1"
            ),
            sortOrder: 0
        ))

        do {
            _ = try await sender.send(
                payloadID: "share-refused",
                text: "Summarize",
                attachments: [ShareQuickSessionDraftAttachment(name: "notes.txt", mimeType: "text/plain", fileURL: fileURL)],
                workspace: ShareQuickSessionWorkspace(id: "ws-1", name: "Oppi", server: server)
            )
            Issue.record("A refused prompt must fail the share")
        } catch ShareQuickSessionSendError.promptRefused(let message) {
            #expect(message == "Session not active: session-4")
        }
    }

    /// The server refuses a provider this device has not allowed. A text share makes no session
    /// there; a share with files made one for them, which goes again.
    @Test(arguments: [false, true])
    func aShareThatIsNotAllowedLeavesNoSession(hasFile: Bool) async throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("shared file".utf8).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let required = #""code":"ai_sharing_required","sharingRequired":{"provider":"lab","name":"Lab","host":"b.example.com","destination":{"kind":"cloud","name":"Lab"}}"#
        let transport = ShareSenderStubTransport(responses: hasFile ? [
            .json(201, #"{"session":{"id":"session-5"}}"#),
            .json(200, #"{"session":{"id":"session-5"}}"#),
            .json(201, #"{"uploadId":"upload-5","contentUrl":"/content","maxFileBytes":1000,"expiresAt":0}"#),
            .json(200, #"{"attachment":{"type":"file","id":"upload-5","source":"upload","name":"notes.txt","mimeType":"text/plain","sizeBytes":11,"sha256":null,"kind":"text","workspacePath":null}}"#),
            .json(200, #"{"messages":[{"type":"command_result","command":"prompt","requestId":"share-5","success":false,"error":"no",\#(required)}]}"#),
            .json(200, "{}"),
        ] : [.json(409, #"{"error":"no",\#(required)}"#)])
        let server = try #require(PairedServer(
            from: ServerCredentials(
                host: "mac.example", port: 7749, token: "device-token", name: "Mac", serverFingerprint: "server-1"
            ),
            sortOrder: 0
        ))
        do {
            _ = try await ShareQuickSessionSender(transport: transport).send(
                payloadID: "share-5",
                text: "Summarize",
                attachments: hasFile
                    ? [ShareQuickSessionDraftAttachment(name: "notes.txt", mimeType: "text/plain", fileURL: fileURL)] : [],
                workspace: ShareQuickSessionWorkspace(id: "ws-1", name: "Oppi", server: server),
                sharing: AISharing(providers: [], dictation: nil, liveVoice: nil)
            )
            Issue.record("A share that is not allowed must fail")
        } catch let error as ShareQuickSessionSendError {
            #expect(error.localizedDescription.contains("Lab"))
        }
        let last = try #require(await transport.requests.last)
        #expect(last.httpMethod == (hasFile ? "DELETE" : "POST"))
        #expect(last.url?.path == (hasFile ? "/workspaces/ws-1/sessions/session-5" : "/workspaces/ws-1/sessions"))
    }

    @Test func mapsServerSizeRejectionWithoutUploadingBytes() async throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("too large".utf8).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let transport = ShareSenderStubTransport(responses: [
            .json(201, #"{"session":{"id":"session-3"}}"#),
            .json(200, #"{"session":{"id":"session-3"}}"#),
            .json(413, #"{"error":"Upload exceeds this server's 1.0 KB file size limit (uploadStore.maxFileBytes)"}"#),
        ])
        let sender = ShareQuickSessionSender(transport: transport)
        let server = try #require(PairedServer(
            from: ServerCredentials(
                host: "mac.example",
                port: 7749,
                token: "device-token",
                name: "Mac",
                serverFingerprint: "server-1"
            ),
            sortOrder: 0
        ))
        let workspace = ShareQuickSessionWorkspace(id: "ws-1", name: "Oppi", server: server)

        do {
            _ = try await sender.send(
                payloadID: "share-server-rejected",
                text: "Review",
                attachments: [ShareQuickSessionDraftAttachment(
                    name: "large.txt",
                    mimeType: "text/plain",
                    fileURL: fileURL
                )],
                workspace: workspace
            )
            Issue.record("Expected server size rejection")
        } catch ShareQuickSessionSendError.server(let status, let message) {
            #expect(status == 413)
            #expect(message == "Upload exceeds this server's 1.0 KB file size limit (uploadStore.maxFileBytes)")
        }
        #expect(await transport.uploadedFileURLs.isEmpty)
        #expect(await transport.requests.map(\.httpMethod) == ["POST", "POST", "POST"])
    }

    @Test func deviceKeyShareRefreshesOnceAndPersistsAcrossAttachments() async throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("shared file".utf8).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let future = Int(Date().timeIntervalSince1970 * 1000) + 3_600_000
        let credential = DeviceCredential(
            deviceId: "dev-share",
            accessToken: "at_expired",
            expiresAt: Int64(Date().timeIntervalSince1970 * 1000) - 10_000, // already expired
            refreshChallenge: nil
        )
        let server = try #require(PairedServer(
            from: ServerCredentials(
                host: "mac.example",
                port: 7749,
                token: "",
                name: "Mac",
                serverFingerprint: "server-1",
                deviceCredential: credential
            ),
            sortOrder: 0
        ))

        final class PersistedCredentialBox: @unchecked Sendable {
            let lock = NSLock()
            var credentials: [DeviceCredential] = []
            func append(_ credential: DeviceCredential) {
                lock.lock()
                defer { lock.unlock() }
                credentials.append(credential)
            }
            func count() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return credentials.count
            }
        }
        let persisted = PersistedCredentialBox()

        let transport = ShareSenderStubTransport(responses: [
            // One challenge → one refresh, then the create/upload/command flow.
            .json(200, #"{"nonce":"nonce-1","audience":"oppi:refresh:v1","expiresAt":\#(future)}"#),
            .json(200, #"{"accessToken":"at_fresh","expiresAt":\#(future),"refreshChallenge":{"nonce":"nonce-2","audience":"oppi:refresh:v1","expiresAt":\#(future)}}"#),
            .json(201, #"{"session":{"id":"session-2"}}"#),
            .json(200, #"{"session":{"id":"session-2"}}"#),
            .json(201, #"{"uploadId":"upload-1","contentUrl":"/content","maxFileBytes":1000,"expiresAt":0}"#),
            .json(200, #"{"attachment":{"type":"file","id":"upload-1","source":"upload","name":"notes.txt","mimeType":"text/plain","sizeBytes":11,"sha256":null,"kind":"text","workspacePath":null}}"#),
            .json(200, #"{"messages":[]}"#),
        ])
        let sender = ShareQuickSessionSender(
            transport: transport,
            deviceKeyProvider: { InMemoryP256DeviceKey() },
            persistCredential: { _, credential in persisted.append(credential) }
        )
        let workspace = ShareQuickSessionWorkspace(id: "ws-1", name: "Oppi", server: server)

        _ = try await sender.send(
            payloadID: "share-device-key",
            text: "Summarize",
            attachments: [ShareQuickSessionDraftAttachment(
                name: "notes.txt",
                mimeType: "text/plain",
                fileURL: fileURL
            )],
            workspace: workspace
        )

        let requests = await transport.requests
        let challengeRequests = requests.filter { $0.url?.path == "/auth/challenge" }
        let refreshRequests = requests.filter { $0.url?.path == "/auth/refresh" }
        #expect(challengeRequests.count == 1)
        #expect(refreshRequests.count == 1)

        // Every non-auth request carries the single refreshed bearer.
        let authed = requests.filter { $0.url?.path.hasPrefix("/auth/") == false }
        #expect(authed.count == 5)
        for request in authed {
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer at_fresh")
        }
        #expect(persisted.count() == 1)
    }

    @Test func emptyDeviceTokenKeepsLeftoverStaticShareBearer() async throws {
        let credential = DeviceCredential(
            deviceId: "dev-share",
            accessToken: "",
            expiresAt: Int64(Date().timeIntervalSince1970 * 1000) + 3_600_000,
            refreshChallenge: nil
        )
        let server = try #require(PairedServer(
            from: ServerCredentials(
                host: "mac.example",
                port: 7749,
                token: "dt_leftover",
                name: "Mac",
                serverFingerprint: "server-1",
                deviceCredential: credential
            ),
            sortOrder: 0
        ))
        let transport = ShareSenderStubTransport(responses: [
            .json(200, #"{"workspaces":[{"id":"ws-1","name":"Oppi"}]}"#),
        ])
        let sender = ShareQuickSessionSender(
            transport: transport,
            deviceKeyProvider: { InMemoryP256DeviceKey() }
        )

        let workspaces = try await sender.fetchWorkspaces(server: server)

        #expect(workspaces.map(\.id) == ["ws-1"])
        let request = try #require(await transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer dt_leftover")
    }

    @Test func refreshRejectionDoesNotFallBackToLeftoverStaticShareBearer() async throws {
        let credential = DeviceCredential(
            deviceId: "dev-share",
            accessToken: "at_expired",
            expiresAt: Int64(Date().timeIntervalSince1970 * 1000) - 10_000,
            refreshChallenge: nil
        )
        let server = try #require(PairedServer(
            from: ServerCredentials(
                host: "mac.example",
                port: 7749,
                token: "dt_leftover",
                name: "Mac",
                serverFingerprint: "server-1",
                deviceCredential: credential
            ),
            sortOrder: 0
        ))
        let transport = ShareSenderStubTransport(responses: [
            .json(200, #"{"nonce":"nonce-1","audience":"oppi:refresh:v1","expiresAt":4102444800000}"#),
            .json(403, #"{"error":"revoked"}"#),
            .json(200, #"{"workspaces":[{"id":"ws-1","name":"Oppi"}]}"#),
        ])
        let sender = ShareQuickSessionSender(
            transport: transport,
            deviceKeyProvider: { InMemoryP256DeviceKey() }
        )

        do {
            _ = try await sender.fetchWorkspaces(server: server)
            Issue.record("expected refresh rejection to fail closed")
        } catch let error as DeviceAuthError {
            #expect(error == .pairingRefused(code: "revoked"))
        }

        let requests = await transport.requests
        #expect(requests.map { $0.url?.path } == ["/auth/challenge", "/auth/refresh"])
        #expect(requests.contains { $0.url?.path == "/workspaces" } == false)
    }

    @Test func challengeUnavailableFallsBackToLeftoverStaticShareBearer() async throws {
        let credential = DeviceCredential(
            deviceId: "dev-share",
            accessToken: "at_expired",
            expiresAt: Int64(Date().timeIntervalSince1970 * 1000) - 10_000,
            refreshChallenge: nil
        )
        let server = try #require(PairedServer(
            from: ServerCredentials(
                host: "mac.example",
                port: 7749,
                token: "dt_leftover",
                name: "Mac",
                serverFingerprint: "server-1",
                deviceCredential: credential
            ),
            sortOrder: 0
        ))
        let transport = ShareSenderStubTransport(responses: [
            .json(404, #"{"error":"not_found"}"#),
            .json(200, #"{"workspaces":[{"id":"ws-1","name":"Oppi"}]}"#),
        ])
        let sender = ShareQuickSessionSender(
            transport: transport,
            deviceKeyProvider: { InMemoryP256DeviceKey() }
        )

        let workspaces = try await sender.fetchWorkspaces(server: server)

        #expect(workspaces.map(\.id) == ["ws-1"])
        let requests = await transport.requests
        #expect(requests.map { $0.url?.path } == ["/auth/challenge", "/workspaces"])
        #expect(requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer dt_leftover")
    }
}

private actor ShareSenderStubTransport: ShareQuickSessionHTTPTransport {
    struct Response: Sendable {
        let status: Int
        let data: Data

        static func json(_ status: Int, _ value: String) -> Self {
            Self(status: status, data: Data(value.utf8))
        }
    }

    private var responses: [Response]
    private(set) var requests: [URLRequest] = []
    private(set) var uploadedFileURLs: [URL] = []

    init(responses: [Response]) {
        self.responses = responses
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        return try nextResponse(for: request)
    }

    func upload(for request: URLRequest, fromFile fileURL: URL) async throws -> (Data, URLResponse) {
        requests.append(request)
        uploadedFileURLs.append(fileURL)
        return try nextResponse(for: request)
    }

    private func nextResponse(for request: URLRequest) throws -> (Data, URLResponse) {
        let response = responses.removeFirst()
        let http = (try #require(HTTPURLResponse(
            url: request.url ?? URL(string: "https://invalid.example")!,
            statusCode: response.status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )))
        return (response.data, http)
    }
}

@Suite("Share payload order")
struct SharePayloadAccumulatorTests {
    /// "Compare the first and second screenshot" must not arrive with them swapped.
    @Test func keepsTheSharedOrderWhenItemsLoadOutOfOrder() {
        let accumulator = SharePayloadAccumulator()
        func screenshot(_ index: Int) -> ShareQuickSessionPayload.SharedFile {
            ShareQuickSessionPayload.SharedFile(
                name: "shot-\(index).png", relativePath: "p/shot-\(index).png", mimeType: "image/png"
            )
        }
        // Shared as: page title, URL, screenshot 2, screenshot 3. Loads finish in reverse.
        accumulator.setFile(screenshot(3), forItemAt: 3)
        accumulator.setFile(screenshot(2), forItemAt: 2)
        accumulator.setText("https://example.com", forItemAt: 1)
        accumulator.setText("Example page", forItemAt: 0)

        let snapshot = accumulator.snapshot()
        #expect(snapshot.textParts == ["Example page", "https://example.com"])
        #expect(snapshot.files.map(\.name) == ["shot-2.png", "shot-3.png"])
    }
}
