import Foundation
import Testing
@testable import Oppi

/// Serialized: the HTTP-fallback tests share `ModelSwitchURLProtocol.handler`.
@Suite("ServerConnection+ModelCommands", .serialized)
@MainActor
struct ServerConnectionModelCommandsTests {
    @Test func setModelSendsCorrectClientMessage() async throws {
        let (connection, _) = await makeTestConnection()
        await markFocusedSessionFullySubscribed(connection)
        defer { connection.streamConsumptionTask?.cancel() }
        let sink = CapturedClientMessages()
        connection._sendMessageForTesting = { message in
            await sink.append(message)
            guard case .setModel(_, _, let requestId, _) = message,
                  let requestId else {
                return
            }
            _ = connection.commands.resolveCommandResult(
                command: "set_model",
                requestId: requestId,
                success: true,
                data: ["provider": "anthropic", "id": "claude-sonnet-4"],
                error: nil
            )
        }

        try await connection.setModel(provider: "anthropic", modelId: "claude-sonnet-4", sessionId: "s1")

        let messages = await sink.messages
        let modelMessages = messages.compactMap { message -> (String, String, String)? in
            guard case .setModel(let provider, let modelId, let requestId, let persist) = message,
                  let requestId else { return nil }
            #expect(persist == nil)
            return (provider, modelId, requestId)
        }
        #expect(modelMessages.count == 1)
        let (provider, modelId, requestId) = try #require(modelMessages.first)
        #expect(provider == "anthropic")
        #expect(modelId == "claude-sonnet-4")
        #expect(!requestId.isEmpty)
    }

    @Test func setModelPersistSendsPersistFlag() async throws {
        let (connection, _) = await makeTestConnection()
        await markFocusedSessionFullySubscribed(connection)
        defer { connection.streamConsumptionTask?.cancel() }
        let sink = CapturedClientMessages()
        connection._sendMessageForTesting = { message in
            await sink.append(message)
            guard case .setModel(_, _, let requestId, _) = message,
                  let requestId else {
                return
            }
            _ = connection.commands.resolveCommandResult(
                command: "set_model",
                requestId: requestId,
                success: true,
                data: ["provider": "anthropic", "id": "claude-sonnet-4"],
                error: nil
            )
        }

        try await connection.setModel(provider: "anthropic", modelId: "claude-sonnet-4", sessionId: "s1", persist: true)

        let messages = await sink.messages
        guard case .setModel(_, _, _, let persist) = messages[0] else {
            Issue.record("Expected setModel")
            return
        }
        #expect(persist == true)
    }

    @Test func setModelSurfacesAuthoritativeRejection() async throws {
        let (connection, _) = await makeTestConnection()
        await markFocusedSessionFullySubscribed(connection)
        defer { connection.streamConsumptionTask?.cancel() }
        connection._sendMessageForTesting = { message in
            guard case .setModel(_, _, let requestId, _) = message,
                  let requestId else {
                return
            }
            _ = connection.commands.resolveCommandResult(
                command: "set_model",
                requestId: requestId,
                success: false,
                data: nil,
                error: "model unavailable"
            )
        }

        await #expect(throws: CommandRequestError.self) {
            try await connection.setModel(provider: "anthropic", modelId: "missing", sessionId: "s1")
        }
    }

    /// A reconnect sends `stream_connected`, then the runtime fails to start and
    /// `connected` never follows. The switch must go over HTTP, not into the dropped stream.
    @Test func setModelUsesHTTPWhenTheSessionNeverBootstraps() async throws {
        let (connection, _) = await makeTestConnection(fingerprint: "sha256:model-switch")
        connection._sessionBootstrapWaitTimeoutForTesting = .milliseconds(200)
        await markFocusedSessionFullySubscribed(connection)
        defer {
            connection.streamConsumptionTask?.cancel()
            ModelSwitchURLProtocol.handler = nil
        }
        connection.sessionStore.upsert(makeTestSession(workspaceId: "w1"))
        connection.routeStreamMessage(StreamMessage(
            sessionId: nil,
            seq: nil,
            currentSeq: nil,
            message: .streamConnected(userName: "test", serverDictationAvailable: false)
        ))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelSwitchURLProtocol.self]
        connection.setAPIClientForTesting(APIClient(
            baseURL: URL(string: "http://localhost:7749")!,
            token: "sk_test",
            configuration: config
        ))
        let streamSink = CapturedClientMessages()
        connection._sendMessageForTesting = { message in await streamSink.append(message) }
        let requests = CapturedRequests()
        ModelSwitchURLProtocol.handler = { request in
            requests.append(request)
            let body = Data(#"{"messages":[{"type":"command_result","command":"set_model","success":true}]}"#.utf8)
            let response = (try #require(HTTPURLResponse(
                url: (testUnwrap(request.url)),
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )))
            return (body, response)
        }

        try await connection.setModel(provider: "openai", modelId: "gpt-6.1-sol", sessionId: "s1")

        let streamedModelSwitches = await streamSink.messages.filter {
            if case .setModel = $0 { return true }
            return false
        }
        #expect(streamedModelSwitches.isEmpty)
        let request = try #require(requests.all.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/workspaces/w1/sessions/s1/command")
        let payload = try #require(request.bodyData.flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        })
        #expect(payload["type"] as? String == "set_model")
        #expect(payload["provider"] as? String == "openai")
        #expect(payload["modelId"] as? String == "gpt-6.1-sol")
        #expect((payload["requestId"] as? String)?.isEmpty == false)
        #expect(payload["sharing"] != nil, "without it the server takes this for an older app's")
    }

    /// The question comes at the switch: Allow makes it and settles the next send too, Not Now
    /// leaves the chat on its model. A server that refuses what was just allowed is a failure, said once.
    @Test(arguments: [(allows: true, refusesAll: false), (allows: false, refusesAll: false), (allows: true, refusesAll: true)])
    func aSwitchToANewProviderAsksThenAndNotAtTheNextSend(allows: Bool, refusesAll: Bool) async throws {
        let shown = allows && !refusesAll ? "lab/m" : "old/m"
        let defaults = try #require(UserDefaults(suiteName: "AISharingSwitch.\(UUID().uuidString)"))
        let consent = AISharingConsent(defaults: defaults)
        let serverId = "sha256:switch"
        let required = AISharingRequired(
            provider: "lab", feature: nil, target: nil, host: "b.example.com",
            destination: .init(kind: "cloud", name: "Lab")
        )
        let (connection, _) = await makeTestConnection()
        await markFocusedSessionFullySubscribed(connection)
        defer { connection.streamConsumptionTask?.cancel() }
        let model = ModelInfo(id: "lab/m", name: "M", provider: "lab", contextWindow: 1000, endpointHost: "b.example.com")
        connection.chatState.cachedModels = [model]
        var asked = 0
        connection.sender.aiSharing = AISharingGate(serverId: serverId) { recipient in
            asked += 1
            if allows { consent.grant(recipient, serverId: serverId) }
            return allows
        }
        var switches: [String] = []
        connection._sendMessageForTesting = { [weak connection] message in
            guard case .setModel(let provider, let modelId, let requestId, _) = message else { return }
            switches.append("\(provider)/\(modelId)")
            let reply: ServerMessage = refusesAll || consent.sharing(serverId: serverId).providers.isEmpty
                ? .sharingRequired(command: "set_model", requestId: requestId, required: required)
                : .commandResult(command: "set_model", requestId: requestId, success: true, data: nil, error: nil)
            connection?.routeStreamMessage(StreamFrameEvent(sessionId: "s1", message: reply, meta: nil))
        }
        let store = SessionStore()
        store.upsert(makeTestSession(id: "s1", model: "old/m"))
        let reducer = TimelineReducer()

        ChatActionHandler().setModel(model, connection: connection, reducer: reducer, sessionStore: store, sessionId: "s1")

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            asked == 1 && switches.count == (allows ? 2 : 1) && store.session(id: "s1")?.model == shown
        })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) {
            asked == 1 && switches == Array(repeating: "lab/m", count: allows ? 2 : 1)
                && store.session(id: "s1")?.model == shown
        })
        let errors = reducer.items.count { if case .error = $0 { true } else { false } }
        #expect(errors == (refusesAll ? 1 : 0), "Not Now is an answer, not a failure")
        #expect(AISharingConsentPrompt.allowsModelSharing(
            modelId: "lab/m", serverId: serverId, connection: connection, consent: consent
        ) == allows, "after Allow the next send has nothing to ask")
    }

    /// The star saves a default first, and a question can wait: another chat can be open by then.
    @Test(arguments: [true, false])
    func setModelReachesItsOwnChatOnceAnotherIsOpen(duringTheQuestion: Bool) async throws {
        let (connection, _) = await makeTestConnection(fingerprint: "sha256:model-switch")
        await markFocusedSessionFullySubscribed(connection)
        defer {
            connection.streamConsumptionTask?.cancel()
            ModelSwitchURLProtocol.handler = nil
        }
        connection.sessionStore.upsert(makeTestSession(id: "s1", workspaceId: "w1"))
        connection.sessionStore.upsert(makeTestSession(id: "s2", workspaceId: "w1"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelSwitchURLProtocol.self]
        connection.setAPIClientForTesting(APIClient(
            baseURL: URL(string: "http://localhost:7749")!,
            token: "sk_test",
            configuration: config
        ))
        connection.sender.aiSharing = AISharingGate(serverId: "sha256:model-switch") { _ in
            connection._setActiveSessionIdForTesting("s2")
            return true
        }
        if !duringTheQuestion { connection._setActiveSessionIdForTesting("s2") }
        var streamed = 0
        connection._sendMessageForTesting = { [weak connection] message in
            guard let connection, case .setModel(_, _, let requestId, _) = message else { return }
            // The socket is bound to one session.
            guard connection.isFocusedSession("s1") else { throw WebSocketError.notConnected }
            streamed += 1
            connection.routeStreamMessage(StreamFrameEvent(
                sessionId: "s1",
                message: .sharingRequired(
                    command: "set_model", requestId: requestId,
                    required: AISharingRequired(provider: "lab", feature: nil, target: nil, host: nil, destination: nil)
                ),
                meta: nil
            ))
        }
        let requests = CapturedRequests()
        ModelSwitchURLProtocol.handler = { request in
            requests.append(request)
            return try mockJSONResponse(
                json: #"{"messages":[{"type":"command_result","command":"set_model","success":true}]}"#, for: request
            )
        }

        try await connection.setModel(provider: "lab", modelId: "m", sessionId: "s1")

        #expect(streamed == (duringTheQuestion ? 1 : 0))
        #expect(requests.all.map { $0.url?.path } == ["/workspaces/w1/sessions/s1/command"])
    }

    /// A rename can finish after the user opened another session. Renaming an
    /// unfocused session must address it over HTTP, not ride the focused stream.
    @Test func setSessionNameForUnfocusedSessionUsesItsHTTPCommandRoute() async throws {
        let (connection, _) = await makeTestConnection(sessionId: "s2")
        defer { ModelSwitchURLProtocol.handler = nil }
        connection.sessionStore.upsert(makeTestSession(id: "s1", workspaceId: "w1"))
        connection.sessionStore.upsert(makeTestSession(id: "s2", workspaceId: "w1"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelSwitchURLProtocol.self]
        connection.setAPIClientForTesting(APIClient(
            baseURL: URL(string: "http://localhost:7749")!,
            token: "sk_test",
            configuration: config
        ))
        let streamSink = CapturedClientMessages()
        connection._sendMessageForTesting = { message in await streamSink.append(message) }
        let requests = CapturedRequests()
        ModelSwitchURLProtocol.handler = { request in
            requests.append(request)
            let body = Data(#"{"messages":[{"type":"command_result","command":"set_session_name","success":true}]}"#.utf8)
            let response = (try #require(HTTPURLResponse(
                url: (testUnwrap(request.url)),
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )))
            return (body, response)
        }

        try await connection.setSessionName("Review Gliff Architecture", sessionId: "s1")

        #expect(await streamSink.messages.isEmpty)
        let request = try #require(requests.all.first)
        #expect(request.url?.path == "/workspaces/w1/sessions/s1/command")
        let payload = try #require(request.bodyData.flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        })
        #expect(payload["type"] as? String == "set_session_name")
        #expect(payload["name"] as? String == "Review Gliff Architecture")
    }

    /// Socket N's `connected` can finish downstream handling after socket N+1's
    /// `stream_connected`. Only the new socket's own `connected` may mark readiness.
    @Test func lateConnectedHandlingDoesNotRestoreBootstrapAfterReconnect() async {
        let (connection, _) = await makeTestConnection()
        await markFocusedSessionFullySubscribed(connection)
        defer { connection.streamConsumptionTask?.cancel() }
        let session = makeTestSession(workspaceId: "w1")
        let streamConnected = StreamMessage(
            sessionId: nil,
            seq: nil,
            currentSeq: nil,
            message: .streamConnected(userName: "test", serverDictationAvailable: false)
        )

        connection.routeStreamMessage(streamConnected)
        connection.handleConnected(session)
        #expect(!connection.sessionStreamCoordinator.hasSessionBootstrap(sessionId: "s1"))

        connection.routeStreamMessage(StreamMessage(
            sessionId: "s1",
            seq: nil,
            currentSeq: nil,
            message: .connected(session: session)
        ))
        #expect(connection.sessionStreamCoordinator.hasSessionBootstrap(sessionId: "s1"))
    }

    @Test func setThinkingLevelSendsClientMessage() async throws {
        let (connection, _) = await makeTestConnection()
        await markFocusedSessionFullySubscribed(connection)
        defer { connection.streamConsumptionTask?.cancel() }
        let sink = CapturedClientMessages()
        connection._sendMessageForTesting = { message in
            await sink.append(message)
        }

        try await connection.setThinkingLevel(.high)

        let messages = await sink.messages
        let thinkingMessages = messages.filter { message in
            if case .setThinkingLevel = message { return true }
            return false
        }
        #expect(thinkingMessages.count == 1)

        guard case .setThinkingLevel(let level, _, _) = thinkingMessages[0] else {
            Issue.record("Expected setThinkingLevel client message")
            return
        }
        #expect(level == .high)
    }

    @Test func sessionCommandsSendCorrectClientMessages() async throws {
        let (connection, _) = await makeTestConnection()
        let sink = CapturedClientMessages()
        connection._sendMessageForTesting = { message in
            await sink.append(message)
        }

        try await connection.setSessionName("rename me", sessionId: "s1")
        try await connection.compact(instructions: "keep important stuff")

        async let shareTask = connection.shareSession()
        #expect(await waitForMainActorCondition { !connection.commands.pendingCommandsByRequestId.isEmpty })

        let requestId = try #require(connection.commands.pendingCommandsByRequestId.keys.first)
        _ = connection.commands.resolveCommandResult(
            command: "share_session",
            requestId: requestId,
            success: true,
            data: [
                "shareUrl": "https://pi.dev/session/#abc123",
                "gistUrl": "https://gist.github.com/demo-user/abc123",
                "gistId": "abc123",
            ],
            error: nil
        )
        _ = try await shareTask

        let messages = await sink.messages
        #expect(messages.count == 3)

        guard case .setSessionName(let name, _) = messages[0] else {
            Issue.record("Expected setSessionName client message")
            return
        }
        #expect(name == "rename me")
        guard case .compact(let instructions, _) = messages[1] else {
            Issue.record("Expected compact client message")
            return
        }
        #expect(instructions == "keep important stuff")

        guard case .shareSession = messages[2] else {
            Issue.record("Expected shareSession client message")
            return
        }
    }

    @Test func syncsMaxThinkingLevelFromSessionState() async {
        let connection = await makeTestConnection().conn
        let session = makeTestSession(thinkingLevel: "max")

        connection.syncThinkingLevel(from: session)

        #expect(connection.chatState.thinkingLevel == .max)
    }

    @Test func syncThinkingLevelUpdatesOnlyForValidChangedValues() async {
        let (connection, _) = await makeTestConnection()
        var session = makeTestSession(thinkingLevel: "high")

        connection.syncThinkingLevel(from: session)
        #expect(connection.chatState.thinkingLevel == .high)

        session.thinkingLevel = "high"
        connection.syncThinkingLevel(from: session)
        #expect(connection.chatState.thinkingLevel == .high)

        session.thinkingLevel = "definitely_not_real"
        connection.syncThinkingLevel(from: session)
        #expect(connection.chatState.thinkingLevel == .high)

        session.thinkingLevel = nil
        connection.syncThinkingLevel(from: session)
        #expect(connection.chatState.thinkingLevel == .high)
    }

    @Test func refreshSlashCommandsSkipsWarmMatchingCache() async {
        let (connection, _) = await makeTestConnection()
        let session = makeTestSession(id: "s1", workspaceId: "w1")
        connection.chatState.slashCommands = [
            Self.slashCommand(name: "compact", description: nil, source: .prompt)
        ]
        connection.chatState.slashCommandsCacheKey = connection.slashCommandCacheKey(for: session)

        var sendCount = 0
        connection._sendMessageForTesting = { _ in
            sendCount += 1
        }

        await connection.refreshSlashCommands(for: session, force: false)

        #expect(sendCount == 0)
        #expect(connection.chatState.slashCommandsRequestId == nil)
    }

    @Test func refreshSlashCommandsSendsCommandAndTracksRequestId() async {
        let (connection, _) = await makeTestConnection()
        let session = makeTestSession(id: "s1", workspaceId: "w1")
        let sink = CapturedClientMessages()
        connection._sendMessageForTesting = { message in
            await sink.append(message)
        }

        await connection.refreshSlashCommands(for: session, force: true)

        let messages = await sink.messages
        #expect(messages.count == 1)
        guard case .getCommands(let requestId) = messages[0] else {
            Issue.record("Expected getCommands message")
            return
        }
        #expect(!(requestId ?? "").isEmpty)
        #expect(connection.chatState.slashCommandsRequestId == requestId)
    }

    @Test func refreshSlashCommandsClearsRequestIdWhenSendFails() async {
        let (connection, _) = await makeTestConnection()
        let session = makeTestSession(id: "s1", workspaceId: "w1")
        struct SendFailure: Error {}

        connection._sendMessageForTesting = { _ in
            throw SendFailure()
        }

        await connection.refreshSlashCommands(for: session, force: true)

        #expect(connection.chatState.slashCommandsRequestId == nil)
    }

    @Test func handleSlashCommandsResultIgnoresMismatchedRequestId() async {
        let (connection, _) = await makeTestConnection()
        let session = makeTestSession(id: "s1", workspaceId: "w1")
        connection.sessionStore.upsert(session)
        connection.chatState.slashCommandsRequestId = "expected"
        connection.chatState.slashCommands = [
            Self.slashCommand(name: "existing", description: nil, source: .prompt)
        ]

        connection.handleSlashCommandsResult(
            requestId: "wrong",
            success: true,
            data: makeSlashCommandsPayload(),
            error: nil,
            sessionId: session.id
        )

        #expect(connection.chatState.slashCommands.map(\.name) == ["existing"])
        #expect(connection.chatState.slashCommandsRequestId == "expected")
    }

    @Test func handleSlashCommandsResultUpdatesCommandsAndCacheKey() async {
        let (connection, _) = await makeTestConnection()
        let session = makeTestSession(id: "s1", workspaceId: "w1")
        connection.sessionStore.upsert(session)
        connection.chatState.slashCommandsRequestId = "expected"

        connection.handleSlashCommandsResult(
            requestId: "expected",
            success: true,
            data: makeSlashCommandsPayload(),
            error: nil,
            sessionId: session.id
        )

        #expect(connection.chatState.slashCommands.map(\.name) == ["compact", "share", "skill:lint"])
        #expect(connection.chatState.slashCommandsCacheKey == connection.slashCommandCacheKey(for: session))
        #expect(connection.chatState.slashCommandsRequestId == nil)
    }

    @Test func handleSlashCommandsFailureClearsOnlyRequestTracking() async {
        let (connection, _) = await makeTestConnection()
        connection.chatState.slashCommandsRequestId = "expected"
        connection.chatState.slashCommands = [Self.slashCommand(name: "existing", description: nil, source: .prompt)]

        connection.handleSlashCommandsResult(
            requestId: "expected",
            success: false,
            data: makeSlashCommandsPayload(),
            error: "boom",
            sessionId: "s1"
        )

        #expect(connection.chatState.slashCommands.map(\.name) == ["existing"])
        #expect(connection.chatState.slashCommandsRequestId == nil)
    }

    @Test func refocusingTheFocusedSessionKeepsItsSlashCommandsButAnotherSessionDropsThem() async {
        let (connection, _) = await makeTestConnection()
        let session = makeTestSession(id: "s1", workspaceId: "w1")
        connection.chatState.slashCommands = [Self.slashCommand(name: "existing", description: nil, source: .prompt)]
        connection.chatState.slashCommandsCacheKey = connection.slashCommandCacheKey(for: session)

        connection.focusSession("s1")
        #expect(connection.chatState.slashCommands.map(\.name) == ["existing"])

        connection.focusSession("s2")
        #expect(connection.chatState.slashCommands.isEmpty)
    }

    @Test func handleSlashCommandsResultIgnoresAnotherSessionsAnswer() async {
        let (connection, _) = await makeTestConnection()
        connection.chatState.slashCommands = [Self.slashCommand(name: "existing", description: nil, source: .prompt)]

        connection.handleSlashCommandsResult(
            requestId: nil,
            success: true,
            data: makeSlashCommandsPayload(),
            error: nil,
            sessionId: "another-session"
        )

        #expect(connection.chatState.slashCommands.map(\.name) == ["existing"])
    }

    @Test func parseSlashCommandsDedupesCaseInsensitivelyAndSorts() {
        let commands = ServerConnection.parseSlashCommands(from: [
            "commands": [
                ["name": "Skill:Lint", "description": "later duplicate", "source": "skill"],
                ["name": "compact", "description": "compact context", "source": "prompt"],
                ["name": "skill:lint", "description": "first wins", "source": "extension"],
                ["name": "", "description": "invalid", "source": "skill"],
                ["name": "explain", "description": "explain", "source": "prompt"],
            ]
        ])

        #expect(commands.map(\.name) == ["compact", "explain", "Skill:Lint"])
        #expect(commands.last?.source == .skill)
        #expect(commands.last?.description == "later duplicate")
    }

    private static func slashCommand(
        name: String,
        description: String?,
        source: SlashCommand.Source
    ) -> SlashCommand {
        guard let command = SlashCommand(.object([
            "name": .string(name),
            "description": description.map(JSONValue.string) ?? .null,
            "source": .string(source.rawValue),
        ])) else {
            fatalError("Invalid test slash command")
        }
        return command
    }

    @Test func parseSharedSessionLinkParsesPayload() {
        let link = ServerConnection.parseSharedSessionLink(from: [
            "shareUrl": "https://pi.dev/session/#abc123",
            "gistUrl": "https://gist.github.com/user/abc123",
            "gistId": "abc123",
        ])

        #expect(link == SharedSessionLink(
            shareURL: "https://pi.dev/session/#abc123",
            gistURL: "https://gist.github.com/user/abc123",
            gistID: "abc123"
        ))
    }

    @Test func parseShareErrorEnvelopeExtractsCodeAndMessage() {
        let parsed = ServerConnection.parseShareErrorEnvelope(
            "[share:gh_not_authenticated] GitHub CLI is not logged in."
        )

        #expect(parsed.code == "gh_not_authenticated")
        #expect(parsed.message == "GitHub CLI is not logged in.")
    }

    @Test func parseSharedSessionLinkParsesStructuredPayload() {
        let link = ServerConnection.parseSharedSessionLink(from: [
            "phase": "published",
            "share": [
                "url": "https://pi.dev/session/#abc123",
                "providerRef": [
                    "gistUrl": "https://gist.github.com/user/abc123",
                    "gistId": "abc123",
                ],
            ],
        ])

        #expect(link == SharedSessionLink(
            shareURL: "https://pi.dev/session/#abc123",
            gistURL: "https://gist.github.com/user/abc123",
            gistID: "abc123"
        ))
    }

    @Test func parseShareSessionRedactionReportParsesPayload() {
        let report = ServerConnection.parseShareSessionRedactionReport(from: [
            "redaction": [
                "policy": [
                    "secrets": true,
                    "emails": true,
                    "phones": false,
                    "userPaths": true,
                    "ipAddresses": true,
                    "jwtAndBearer": true,
                    "namesHeuristic": false,
                ],
                "totalReplacements": 3,
                "findings": [
                    [
                        "kind": "openai_api_key",
                        "count": 1,
                        "replacement": "[REDACTED_OPENAI_API_KEY]",
                        "samples": ["sk-A…ZZZZ"],
                    ],
                    [
                        "kind": "email_address",
                        "count": 2,
                        "replacement": "[REDACTED_EMAIL]",
                        "samples": ["a***@example.com"],
                    ],
                ],
            ],
        ])

        #expect(report == ShareSessionRedactionReport(
            policy: ShareSessionRedactionPolicy(
                secrets: true,
                emails: true,
                phones: false,
                userPaths: true,
                ipAddresses: true,
                jwtAndBearer: true,
                namesHeuristic: false,
                skills: true
            ),
            totalReplacements: 3,
            findings: [
                ShareSessionRedactionFinding(
                    kind: "openai_api_key",
                    count: 1,
                    replacement: "[REDACTED_OPENAI_API_KEY]",
                    samples: ["sk-A…ZZZZ"]
                ),
                ShareSessionRedactionFinding(
                    kind: "email_address",
                    count: 2,
                    replacement: "[REDACTED_EMAIL]",
                    samples: ["a***@example.com"]
                ),
            ]
        ))
    }

    @Test func parseShareSessionPublishResultParsesLinkAndRedaction() {
        let result = ServerConnection.parseShareSessionPublishResult(from: [
            "phase": "published",
            "share": [
                "url": "https://pi.dev/session/#abc123",
                "providerRef": [
                    "gistUrl": "https://gist.github.com/user/abc123",
                    "gistId": "abc123",
                ],
            ],
            "redaction": [
                "totalReplacements": 1,
                "findings": [
                    [
                        "kind": "email_address",
                        "count": 1,
                        "replacement": "[REDACTED_EMAIL]",
                        "samples": ["a***@example.com"],
                    ],
                ],
            ],
        ])

        #expect(result == SharedSessionPublishResult(
            link: SharedSessionLink(
                shareURL: "https://pi.dev/session/#abc123",
                gistURL: "https://gist.github.com/user/abc123",
                gistID: "abc123"
            ),
            redaction: ShareSessionRedactionReport(
                policy: nil,
                totalReplacements: 1,
                findings: [
                    ShareSessionRedactionFinding(
                        kind: "email_address",
                        count: 1,
                        replacement: "[REDACTED_EMAIL]",
                        samples: ["a***@example.com"]
                    ),
                ]
            )
        ))
    }

    @Test func parseShareSessionPrepareResultParsesPayload() {
        let prepared = ServerConnection.parseShareSessionPrepareResult(from: [
            "phase": "prepared",
            "canPublish": false,
            "artifact": ["bytes": 1234],
            "scan": [
                "blocked": true,
                "findings": [
                    ["kind": "openai_api_key", "count": 2],
                ],
            ],
            "redaction": [
                "totalReplacements": 2,
                "findings": [
                    [
                        "kind": "phone_number",
                        "count": 2,
                        "replacement": "[REDACTED_PHONE]",
                        "samples": ["+1…0199"],
                    ],
                ],
            ],
        ])

        #expect(prepared == ShareSessionPrepareResult(
            canPublish: false,
            blocked: true,
            findings: [ShareSessionScanFinding(kind: "openai_api_key", count: 2)],
            artifactBytes: 1234,
            redaction: ShareSessionRedactionReport(
                policy: nil,
                totalReplacements: 2,
                findings: [
                    ShareSessionRedactionFinding(
                        kind: "phone_number",
                        count: 2,
                        replacement: "[REDACTED_PHONE]",
                        samples: ["+1…0199"]
                    ),
                ]
            )
        ))
    }

    @Test func normalizeShareSessionErrorMapsStructuredCodes() {
        let normalized = ServerConnection.normalizeShareSessionError(
            .rejected(
                command: "share_session",
                reason: "[share:gh_not_installed] GitHub CLI (gh) is missing"
            )
        )

        switch normalized {
        case .failed(let message):
            #expect(message.contains("GitHub CLI"))
            #expect(!message.contains("[share:"))
        case .timedOut:
            Issue.record("Expected mapped .failed share error")
        }
    }

    @Test func normalizeShareSessionErrorMapsTimeouts() {
        let normalized = ServerConnection.normalizeShareSessionError(
            .timeout(command: "share_session")
        )

        switch normalized {
        case .timedOut:
            #expect(true)
        case .failed:
            Issue.record("Expected .timedOut share error")
        }
    }

    @Test func parseSessionStatsParsesStringsAndFallsBackTotal() {
        let stats = ServerConnection.parseSessionStats(from: [
            "tokens": [
                "input": "12",
                "output": 34,
                "cacheRead": "5",
                "cacheWrite": 6,
            ],
            "cost": "1.25",
            "cacheWaste": [
                "missedTokens": "20000",
                "missedCost": "0.15",
                "missCount": 2,
            ],
            "modelBreakdown": [
                ["provider": "anthropic", "model": "claude-sonnet", "tokens": "40", "cost": "0.75"],
                ["provider": "openai-codex", "model": "gpt-5.6-sol", "tokens": 17, "cost": 0.5],
                ["model": "Tools & summaries", "tokens": 9, "cost": 0.1],
            ],
            "contextComposition": [
                "piSystemPromptChars": "100",
                "piSystemPromptTokens": 20,
                "agentsChars": 30,
                "agentsTokens": "4",
                "agentsFiles": [
                    ["path": "/tmp/AGENTS.md", "chars": "40", "tokens": 8],
                    ["chars": 1, "tokens": 1],
                ],
                "skillsListingChars": "50",
                "skillsListingTokens": 9,
            ],
        ])

        #expect(stats?.tokens.input == 12)
        #expect(stats?.tokens.output == 34)
        #expect(stats?.tokens.cacheRead == 5)
        #expect(stats?.tokens.cacheWrite == 6)
        #expect(stats?.tokens.total == 57)
        #expect(stats?.cost == 1.25)
        #expect(stats?.cacheWaste == SessionCacheWasteSnapshot(
            missedTokens: 20_000,
            missedCost: 0.15,
            missCount: 2
        ))
        #expect(stats?.modelBreakdown == [
            SessionModelUsageSnapshot(provider: "anthropic", model: "claude-sonnet", tokens: 40, cost: 0.75),
            SessionModelUsageSnapshot(provider: "openai-codex", model: "gpt-5.6-sol", tokens: 17, cost: 0.5),
            SessionModelUsageSnapshot(provider: nil, model: "Tools & summaries", tokens: 9, cost: 0.1),
        ])
        #expect(stats?.contextComposition?.agentsFiles == [
            ContextFileTokenSnapshot(path: "/tmp/AGENTS.md", chars: 40, tokens: 8)
        ])
    }

    @Test func getSessionStatsResolvesCommandResultPayload() async throws {
        let (connection, _) = await makeTestConnection()
        let sink = CapturedClientMessages()
        connection._sendMessageForTesting = { message in
            await sink.append(message)
        }

        async let statsTask = connection.getSessionStats()
        #expect(await waitForMainActorCondition { !connection.commands.pendingCommandsByRequestId.isEmpty })

        let requestId = try #require(connection.commands.pendingCommandsByRequestId.keys.first)
        _ = connection.commands.resolveCommandResult(
            command: "get_session_stats",
            requestId: requestId,
            success: true,
            data: [
                "tokens": [
                    "input": 1,
                    "output": 2,
                    "cacheRead": 3,
                    "cacheWrite": 4,
                    "total": 10,
                ],
                "cost": 0.5,
            ],
            error: nil
        )

        let stats = try await statsTask
        let messages = await sink.messages

        #expect(messages.count == 1)
        guard case .getSessionStats(let sentRequestId) = messages[0] else {
            Issue.record("Expected getSessionStats message")
            return
        }
        #expect(sentRequestId == requestId)
        #expect(stats?.tokens.total == 10)
        #expect(stats?.cost == 0.5)
    }
}

@MainActor
/// Focused stream is up and the server's `connected` bootstrap arrived (live runtime).
private func markFocusedSessionFullySubscribed(_ connection: ServerConnection, sessionId: String = "s1") async {
    connection.wsClient?._setStatusForTesting(.connected)
    connection.streamConsumptionTask = makeCancellableNeverCompletingTaskForTesting()
    connection._setActiveSessionIdForTesting(sessionId)
    connection.focusedStreamBinder._setEndpointKindForTesting("split_session")
    connection.routeStreamMessage(StreamMessage(
        sessionId: sessionId,
        seq: nil,
        currentSeq: nil,
        message: .connected(session: makeTestSession(id: sessionId, workspaceId: "w1"))
    ))
    _ = await connection.sessionStreamCoordinator.streamSession(
        connection: connection,
        sessionId: sessionId,
        routeScope: .workspace("w1")
    )
    connection.sessionStreamCoordinator.noteSessionBootstrapped(sessionId: sessionId)
}

private final class CapturedRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []

    func append(_ request: URLRequest) {
        lock.withLock { requests.append(request) }
    }

    var all: [URLRequest] { lock.withLock { requests } }
}

/// Private handler so this suite never races other suites on `TestURLProtocol.handler`.
private final class ModelSwitchURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Data, HTTPURLResponse))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (data, response) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private extension URLRequest {
    /// URLProtocol receives POST bodies as a stream, not `httpBody`.
    var bodyData: Data? {
        if let httpBody { return httpBody }
        guard let stream = httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private actor CapturedClientMessages {
    private var storage: [ClientMessage] = []

    func append(_ message: ClientMessage) {
        storage.append(message)
    }

    var messages: [ClientMessage] { storage }
}

private func makeSlashCommandsPayload() -> JSONValue {
    [
        "commands": [
            ["name": "compact", "description": "Compact context", "source": "prompt"],
            ["name": "share", "description": "Share session", "source": "builtin"],
            ["name": "skill:lint", "description": "Run linter", "source": "skill"],
        ]
    ]
}
