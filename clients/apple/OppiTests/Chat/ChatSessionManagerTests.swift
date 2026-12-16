import Foundation
import Testing
@testable import Oppi

@Suite("ChatSessionManager", .serialized)
@MainActor
struct ChatSessionManagerTests {

    private func makeImmediateReleaseScreenAwakeController() -> (
        controller: ScreenAwakeController,
        updates: () -> [Bool]
    ) {
        var captured: [Bool] = []
        let controller = ScreenAwakeController(
            timeoutProvider: { nil },
            idleTimerSetter: { captured.append($0) },
            isApplicationActive: { true },
            sleepFunction: { _ in }
        )
        return (controller, { captured })
    }

    @Test func staleTracePageFallsBackToFullSessionTrace() {
        let cases: [(status: Int, shouldFallback: Bool)] = [
            (409, true),
            (500, false),
        ]
        for item in cases {
            #expect(
                IOSChatSessionRuntimeAdapter.shouldFallbackToFullTrace(
                    APIError.server(status: item.status, message: "trace")
                ) == item.shouldFallback
            )
        }
    }

    @Test func onlyRegistryDeclaredSettingsCanApplyVoiceMode() async {
        let sessionId = "voice-fact-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(session: makeTestSession(id: sessionId, workspaceId: "w1", status: .busy))
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, historyPort: history, focusedStreamPort: focused)
        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())
        let store = SessionStore()
        store.upsert(makeTestSession(id: sessionId, workspaceId: "w1", status: .busy))
        defer { AppPreferenceStore.Voice.setSessionReplyMode(nil, for: sessionId) }
        let task = Task { @MainActor in await manager.connect(connection: connection, sessionStore: store) }
        #expect(await streams.waitForCreated(1))
        streams.yield(index: 0, message: .toolEnd(tool: "arbitrary_settings", toolCallId: "settings", details: ["kind": "voice_reply_mode", "mode": "manual"], isError: false, resultSegments: nil, outputPresentation: .init(kind: "structured", settingEffect: "voiceReplyMode")))
        #expect(await waitForTestCondition(timeoutMs: 1000) { await MainActor.run { AppPreferenceStore.Voice.sessionReplyMode(for: sessionId) == .manual } })
        streams.yield(index: 0, message: .toolEnd(tool: "voice_reply_mode", toolCallId: "unrelated", details: ["kind": "voice_reply_mode", "mode": "autoplay"], isError: false, resultSegments: nil))
        streams.finish(index: 0)
        await task.value
        #expect(AppPreferenceStore.Voice.sessionReplyMode(for: sessionId) == .manual)
    }

    @Test func initialState() {
        let manager = ChatSessionManager(sessionId: "test-123")
        #expect(manager.sessionId == "test-123")
        #expect(manager.connectionGeneration == 0)
        #expect(!manager.hasAppeared)
        #expect(manager.entryState == .idle)
        #expect(!manager.needsInitialScroll)
    }

    @Test func quietWorkClockRemainsDerivedFromAssistantTimestampAcrossReentry() throws {
        let manager = ChatSessionManager(sessionId: "quiet-clock")
        manager.reducer.loadSession([
            makeTraceEvent(
                id: "a1",
                type: .assistant,
                text: "Earlier",
                timestamp: "1970-01-01T01:23:20Z"
            ),
            makeTraceEvent(id: "tool-1", type: .toolCall, text: "", tool: "bash"),
        ])

        func liveClock() throws -> Date? {
            let projection = QuietTimelineProjection.make(
                items: manager.reducer.items,
                isQuiet: true,
                isBusy: true,
                expandedTurnIDs: []
            )
            let workLine = try #require(projection.rows.compactMap { row -> QuietTimelineWorkLine? in
                guard case .quietWork(let line) = row else { return nil }
                return line
            }.last)
            return workLine.liveStartedAt
        }

        let beforeReentry = try liveClock()
        manager.markAppeared()
        manager.markAppeared()
        let afterReentry = try liveClock()

        #expect(beforeReentry == Date(timeIntervalSince1970: 5_000))
        #expect(afterReentry == beforeReentry)
    }

    @Test func firstAppearDoesNotBumpGeneration() {
        let manager = ChatSessionManager(sessionId: "s1")
        #expect(manager.connectionGeneration == 0)
        #expect(!manager.hasAppeared)

        manager.markAppeared()

        #expect(manager.hasAppeared)
        #expect(manager.connectionGeneration == 0, "First appear should not bump generation")
    }

    @Test func subsequentAppearBumpsGeneration() {
        let manager = ChatSessionManager(sessionId: "s1")
        manager.markAppeared()
        #expect(manager.connectionGeneration == 0)

        manager.markAppeared()
        #expect(manager.connectionGeneration == 1, "Second appear should bump generation")

        manager.markAppeared()
        #expect(manager.connectionGeneration == 2, "Third appear should bump again")
    }

    @Test func cleanupAllowsSubsequentAppearToBumpGeneration() {
        let manager = ChatSessionManager(sessionId: "s1")
        manager.markAppeared()
        #expect(manager.connectionGeneration == 0)

        manager.cleanup()
        manager.markAppeared()
        #expect(manager.connectionGeneration == 1, "True leave must still bump generation")
    }

    @Test func swiftUITaskCancelDoesNotRestartConnectLoopWhileStreaming() async {
        let sessionId = "covered-loop-\(UUID().uuidString)"
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: FakeChatSessionHistory(), focusedStreamPort: focused)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, status: .ready))

        manager.markAppeared()
        let swiftUITask = Task { @MainActor in
            manager.ensureConnected(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId)))
        #expect(await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run { manager.entryState == .streaming }
        })
        #expect(manager.connectionGeneration == 0)

        manager.reducer.loadSession([
            makeTraceEvent(id: "kept-user", type: .user, text: "keep me"),
            makeTraceEvent(id: "kept-assistant", type: .assistant, text: "still here"),
        ])
        let itemIDsBefore = manager.reducer.items.map(\.id)
        #expect(!itemIDsBefore.isEmpty)

        swiftUITask.cancel()
        manager.markAppeared()
        manager.ensureConnected(connection: connection, sessionStore: sessionStore)
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(50))

        #expect(manager.connectionGeneration == 0, "Covered reappear must not bump generation while the loop is live")
        #expect(
            manager.entryState == .streaming,
            "Covered SwiftUI .task cancel must not kill the manager-owned connect loop"
        )
        #expect(streams.streamsCreated == 1, "ensureConnected must not open a second stream")
        #expect(
            manager.reducer.items.map(\.id) == itemIDsBefore,
            "Covered reappear must not reset a populated reducer"
        )

        streams.finish(index: 0)
        manager.cleanup()
        await swiftUITask.value
    }

    @Test func releasingRuntimeLeaseDisconnectsLiveConnectLoop() async {
        let sessionId = "lease-\(UUID().uuidString)"
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: FakeChatSessionHistory(), focusedStreamPort: focused)
        var lease: ChatSessionManagerLease? = ChatSessionManagerLease(manager: manager)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, status: .ready))

        manager.markAppeared()
        manager.ensureConnected(connection: connection, sessionStore: sessionStore)
        #expect(await streams.waitForCreated(1))
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId)))
        #expect(await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run { manager.entryState == .streaming }
        })

        lease = nil

        let disconnected = await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run {
                if case .disconnected(reason: .cancelled) = manager.entryState {
                    return true
                }
                return false
            }
        }
        #expect(disconnected, "Lease deinit must cleanup() the manager")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(streams.streamsCreated == 1, "Lease cleanup must cancel the loop, not restart it")

        streams.finish(index: 0)
        connection.disconnectStream()
    }

    @Test func releasingRuntimeLeaseForStoppedChatClearsStillOwnedFocus() async {
        let sessionId = "stopped-lease-\(UUID().uuidString)"
        var streamCreated = false
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in
            streamCreated = true
            return AsyncStream { $0.finish() }
        })
        let manager = ChatSessionManager(sessionId: sessionId, historyPort: FakeChatSessionHistory(), focusedStreamPort: focused)
        var lease: ChatSessionManagerLease? = ChatSessionManagerLease(manager: manager)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, status: .stopped))

        manager.markAppeared()
        manager.ensureConnected(connection: connection, sessionStore: sessionStore)

        let settled = await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run {
                manager.entryState == .stopped(historyLoaded: true)
                    && connection.focusedSessionId == sessionId
            }
        }
        #expect(settled, "Stopped connect must focus and settle history-only before destroy")
        #expect(!streamCreated, "Stopped connect must not open a WebSocket")

        // Covered destroy: lease deinit without ChatViewController onDisappear or a stream-loop tail.
        lease = nil

        let disconnected = await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run {
                guard connection.focusedSessionId == nil else { return false }
                if case .disconnected(reason: .cancelled) = manager.entryState {
                    return true
                }
                return false
            }
        }
        #expect(
            disconnected,
            "Lease cleanup must release still-owned focus after a stopped connect returns"
        )
        #expect(!streamCreated)

        connection.disconnectStream()
    }

    @Test func cleanupDoesNotStealNewerSessionFocusAfterStoppedConnect() async {
        let sessionId = "stopped-cleanup-\(UUID().uuidString)"
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in
            Issue.record("Stopped connect must not open a stream")
            return AsyncStream { $0.finish() }
        })
        let manager = ChatSessionManager(sessionId: sessionId, historyPort: FakeChatSessionHistory(), focusedStreamPort: focused)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, status: .stopped))

        manager.markAppeared()
        await manager.connect(connection: connection, sessionStore: sessionStore)
        #expect(manager.entryState == .stopped(historyLoaded: true))
        #expect(connection.focusedSessionId == sessionId)

        connection._setActiveSessionIdForTesting("newer-session")
        #expect(connection.focusedSessionId == "newer-session")

        manager.cleanup()

        #expect(connection.focusedSessionId == "newer-session")
        if case .disconnected(reason: .cancelled) = manager.entryState {
        } else {
            Issue.record("Expected disconnected after cleanup, got \(manager.entryState)")
        }

        connection.disconnectStream()
    }

    @Test func reconnectBumpsGeneration() {
        let manager = ChatSessionManager(sessionId: "s1")
        #expect(manager.connectionGeneration == 0)

        manager.reconnect()
        #expect(manager.connectionGeneration == 1)

        manager.reconnect()
        #expect(manager.connectionGeneration == 2)
    }

    @Test func forceHistoryReloadAppliesTheLatestTrace() async {
        let session = makeTestSession(id: "force-reload-success", workspaceId: "w1")
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(session: session, trace: [
            makeTraceEvent(id: "u1", type: .user, text: "Hello"),
            makeTraceEvent(id: "a1", text: "Hi"),
        ])
        let manager = ChatSessionManager(sessionId: session.id, historyPort: history)
        let sessionStore = SessionStore()
        sessionStore.upsert(session)

        let reloaded = await manager.forceHistoryReload(
            connection: ServerConnection(),
            sessionStore: sessionStore
        )

        #expect(reloaded)
        #expect(manager.reducer.items.map(\.id) == ["u1", "a1"])
    }

    @Test func forceHistoryReloadReturnsFalseWhenTheTraceFetchFails() async {
        let history = FakeChatSessionHistory()
        history.latestTrace = { throw URLError(.timedOut) }
        let manager = ChatSessionManager(
            sessionId: "force-reload-failure",
            workspaceIdHint: "w1",
            historyPort: history
        )

        let reloaded = await manager.forceHistoryReload(
            connection: ServerConnection(),
            sessionStore: SessionStore()
        )

        #expect(reloaded == false)
        #expect(history.latestTraceFetches == 1)
    }

    @Test func forceHistoryReloadFailsWithoutAPIClient() async {
        let manager = ChatSessionManager(sessionId: "force-reload-no-api")

        let reloaded = await manager.forceHistoryReload(
            connection: ServerConnection(),
            sessionStore: SessionStore()
        )

        #expect(reloaded == false)
    }

    @Test func connectSchedulesHistoryReloadWhenSessionStreamUnavailable() async {
        let sessionId = "history-fallback-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(session: makeTestSession(id: sessionId, workspaceId: "w1"))
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history)

        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.setSplitStreamCapabilitiesForTesting(sessionStream: false)
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "w1"))

        await manager.connect(connection: connection, sessionStore: sessionStore)

        let loaded = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { history.latestTraceFetches == 1 }
        }
        #expect(loaded, "History reload should still run when the session stream cannot open")
        if case .disconnected(let reason) = manager.entryState {
            #expect(reason == .fatalError)
        } else {
            Issue.record("Expected disconnected fatalError, got \(manager.entryState)")
        }
        manager.cleanup()
    }

    @Test(.timeLimit(.minutes(1)))
    func connectRetriesTemporaryStreamSetupWithoutErrorThenBinds() async {
        let sessionId = "stream-retry-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(session: makeTestSession(id: sessionId, workspaceId: "w1"))
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history)
        let routes = TestURLProtocol.routeScope { _ in throw URLError(.notConnectedToInternet) }
        defer { routes.end() }

        // No route yet: the first setup failed the way an unreachable server does.
        let connection = ServerConnection()
        await failTestConnectionSetupTemporarily(connection)
        connection._setActiveSessionIdForTesting(sessionId)
        connection._focusedStreamReadinessPollForTesting = .milliseconds(5)
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "w1"))

        var startedWait = false
        connection._onFocusedStreamReadinessWaitForTesting = {
            startedWait = true
        }
        let frames = ScriptedFrameStreamFactory()
        connection._connectStreamForTesting = {
            connection.wsClient?._setStatusForTesting(.connected)
            return frames.makeStream()
        }

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }
        defer {
            connectTask.cancel()
            manager.cleanup()
            connection.disconnectSession()
        }

        #expect(await waitForMainActorCondition {
            startedWait && connection.isFocusedSessionStreamRecovering
        })
        #expect(manager.entryState != .disconnected(reason: .fatalError))
        #expect(!manager.reducer.items.contains { item in
            if case .error(_, let message) = item {
                return message.contains("Session stream unavailable")
            }
            return false
        })

        // The route commits; the same connect binds on it.
        #expect(await configureTestConnection(connection, apiClient: makeTestURLProtocolClient(host: "localhost")))
        let bound = await waitForMainActorCondition(timeout: .seconds(2)) {
            if case .awaitingConnected = manager.entryState { return true }
            return manager.entryState == .streaming
        }
        #expect(bound, "The same connect task should bind once the focused stream is ready")
        #expect(await frames.waitForCreated(1, timeoutMs: 1_000))
        #expect(!connection.isFocusedSessionStreamRecovering)
        #expect(!manager.reducer.items.contains { item in
            if case .error = item { return true }
            return false
        })

        frames.finish(index: 0)
        connectTask.cancel()
        _ = await connectTask.value
    }

    @Test func connectMissingRouteStaysTerminalWithoutRetry() async {
        let sessionId = "missing-route-\(UUID().uuidString)"
        // No route: there is no history to read either.
        let manager = ChatSessionManager(sessionId: sessionId, historyPort: FakeChatSessionHistory())

        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.setSplitStreamCapabilitiesForTesting(sessionStream: true)
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: nil))

        await manager.connect(connection: connection, sessionStore: sessionStore)

        if case .disconnected(let reason) = manager.entryState {
            #expect(reason == .fatalError)
        } else {
            Issue.record("Expected disconnected fatalError, got \(manager.entryState)")
        }
        #expect(manager.reducer.items.contains { item in
            if case .error(_, let message) = item {
                return message.contains("Missing session route context")
            }
            return false
        })
        manager.cleanup()
    }

    @Test(.timeLimit(.minutes(1)))
    func connectTemporaryStreamSetupExhaustionDoesNotEmitFatalError() async {
        let sessionId = "stream-exhaust-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(session: makeTestSession(id: sessionId, workspaceId: "w1"))
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history)
        manager._focusedStreamSetupRetryDelayForTesting = .zero
        let routes = TestURLProtocol.routeScope { _ in throw URLError(.notConnectedToInternet) }
        defer { routes.end() }

        // The route never commits: the first setup failed the way an unreachable
        // server does, and no socket exists to open.
        let connection = ServerConnection()
        await failTestConnectionSetupTemporarily(connection)
        connection._setActiveSessionIdForTesting(sessionId)
        connection._connectStreamForTesting = {
            Issue.record("A route that never committed has no socket to open")
            return AsyncStream { $0.finish() }
        }
        connection._focusedStreamReadinessPollForTesting = .milliseconds(1)
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "w1"))

        await manager.connect(connection: connection, sessionStore: sessionStore)

        if case .disconnected(let reason) = manager.entryState {
            #expect(reason != .fatalError)
        } else {
            Issue.record("Expected disconnected after temporary exhaustion, got \(manager.entryState)")
        }
        #expect(!manager.reducer.items.contains { item in
            if case .error(_, let message) = item {
                return message.contains("Session stream unavailable")
            }
            return false
        })
        #expect(connection.isFocusedSessionStreamRecovering)
        #expect(await waitForMainActorCondition {
            manager.connectionGeneration >= 1
        })
        #expect(connection.wsClient == nil, "The route never committed, so no socket exists")
        manager.cleanup()
        connection.disconnectSession()
    }

    @Test func connectExternalOpenClaimDoesNotEmitFatalError() async {
        let sessionId = "claim-blocked-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(session: makeTestSession(id: sessionId, workspaceId: "w1"))
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history)

        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        // Avoid a real localhost:7749 probe; availability teardown would drop
        // the claim before connect() can observe it.
        connection.setAPIClientForTesting(nil)
        connection.setSplitStreamCapabilitiesForTesting(sessionStream: true)
        connection._connectStreamForTesting = { AsyncStream { $0.finish() } }
        await connection.prepareExternalSessionOpen(sessionId: "other-\(UUID().uuidString)")
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "w1"))

        await manager.connect(connection: connection, sessionStore: sessionStore)

        if case .disconnected(let reason) = manager.entryState {
            #expect(reason == .cancelled)
        } else {
            Issue.record("Expected cancelled while another session holds the open claim, got \(manager.entryState)")
        }
        #expect(!manager.reducer.items.contains { item in
            if case .error(_, let message) = item {
                return message.contains("Session stream unavailable")
            }
            return false
        })
        manager.cleanup()
        connection.disconnectSession()
    }

    @Test func forceHistoryReloadTreatsEmptyTreeTraceAsAuthoritative() async {
        let sessionId = "force-reload-empty-tree"
        let firstMessage = "Root prompt restored to the composer"
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(session: makeTestSession(
            id: sessionId,
            workspaceId: "w1",
            status: .ready,
            messageCount: 1,
            firstMessage: firstMessage
        ))
        let manager = ChatSessionManager(sessionId: sessionId, historyPort: history)
        manager.reducer.appendUserMessage("stale abandoned branch")

        let connection = ServerConnection()
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(
            id: sessionId,
            workspaceId: "w1",
            status: .ready,
            messageCount: 1,
            firstMessage: firstMessage
        ))

        let reloaded = await manager.forceHistoryReload(
            connection: connection,
            sessionStore: sessionStore
        )

        #expect(reloaded)
        #expect(manager.reducer.items.isEmpty)
    }

    @Test func forceHistoryReloadFallsBackToFullTraceWhenTracePageCursorIsStale() async {
        defer { TestURLProtocol.handler = nil }

        let sessionId = "trace-page-fallback"
        let manager = ChatSessionManager(sessionId: sessionId)
        let connection = ServerConnection()
        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "localhost", scheme: "http"))
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "w1"))

        TestURLProtocol.handler = { request in
            if request.url?.path == "/workspaces/w1/sessions/\(sessionId)/trace-page" {
                return try mockJSONResponse(status: 409, json: #"{"error":"Stale cursor"}"#, for: request)
            }

            #expect(request.url?.path == "/workspaces/w1/sessions/\(sessionId)")
            #expect(request.url?.query == "view=full")
            return try mockJSONResponse(json: """
            {
                "session":{"id":"\(sessionId)","workspaceId":"w1","status":"ready","createdAt":0,"lastActivity":0,"messageCount":2,"tokens":{"input":10,"output":5},"cost":0},
                "trace":[
                    {"id":"u1","type":"user","timestamp":"2025-01-01T00:00:00Z","text":"Stale page"},
                    {"id":"a1","type":"assistant","timestamp":"2025-01-01T00:00:01Z","text":"Full trace"}
                ]
            }
            """, for: request)
        }

        let reloaded = await manager.forceHistoryReload(
            connection: connection,
            sessionStore: sessionStore
        )

        #expect(reloaded)
        #expect(manager.tracePage == nil)
        #expect(manager.reducer.items.map(\.id) == ["u1", "a1"])
    }

    @Test func unexpectedConnectedStreamExitSchedulesReconnect() async {
        let sessionId = "auto-reconnect"
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: FakeChatSessionHistory(), focusedStreamPort: focused)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())

        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId)))
        streams.finish(index: 0)
        await connectTask.value

        #expect(await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run { manager.connectionGeneration == 1 }
        })
        #expect(manager.entryState == .disconnected(reason: .streamEnded))

        manager.cleanup()
    }

    /// A frame over the socket's inbound limit fails it with EMSGSIZE. The server sends the same
    /// frame (a conversation snapshot) to every new socket, so the chat must not reconnect on its
    /// own: it stops and shows why, and an explicit send or reopen tries again.
    @Test func oversizedFrameStopsReconnectingAndShowsError() async throws {
        let sessionId = "oversized"
        let sockets = ScriptedFocusedWebSocketFactory()
        let connection = ServerConnection()
        connection._focusedWebSocketFactoryForTesting = { request in sockets.makeTransport(for: request) }
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())
        let client = try #require(connection.wsClient)
        client.setStreamURL(URL(string: "ws://127.0.0.1:7749/session/stream")!)
        let frames = client.connect()

        let focused = ScriptedFocusedStreamPort(streamEvents: { _ in
            AsyncStream { continuation in
                let relay = Task { @MainActor in
                    for await frame in frames {
                        continuation.yield(SessionStreamEvent(
                            sessionId: frame.sessionId ?? sessionId,
                            message: frame.message,
                            meta: frame.meta
                        ))
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in relay.cancel() }
            }
        })
        let manager = ChatSessionManager(
            sessionId: sessionId,
            workspaceIdHint: "w1",
            historyPort: FakeChatSessionHistory(),
            focusedStreamPort: focused
        )
        let sessionStore = connection.sessionStore

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { sockets.sockets.count == 1 })
        let socket = try #require(sockets.sockets.first)
        socket.yield(.string("""
        {"type":"connected","session":{"id":"\(sessionId)","status":"ready",\
        "createdAt":1800000000000,"lastActivity":1800000000000,"messageCount":0,\
        "tokens":{"input":0,"output":0},"cost":0}}
        """))
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { manager.entryState == .streaming })
        socket.fail(
            NSError(domain: NSPOSIXErrorDomain, code: Int(EMSGSIZE)),
            responseStatusCode: 101,
            closeCode: .invalid
        )
        await connectTask.value

        #expect(manager.entryState == .disconnected(reason: .fatalError))
        #expect(manager.reducer.items.contains { item in
            if case .error(_, let message) = item { return message == ChatSessionManager.oversizedMessageError }
            return false
        })
        // Past the first reconnect backoff (500 ms, +25% jitter): nothing reopened.
        try await Task.sleep(for: .milliseconds(900))
        #expect(sockets.sockets.count == 1)
        #expect(manager.connectionGeneration == 0)

        manager.cleanup()
    }

    /// The chat learns the socket is gone only when its session stream ends. After an oversized
    /// frame the socket does not reconnect by itself, so the connection must end that stream;
    /// left open, the chat waited on a dead socket behind a stale timeline.
    @Test func oversizedFrameEndsTheSessionStream() async throws {
        let sessionId = "oversized-route"
        let sockets = ScriptedFocusedWebSocketFactory()
        let connection = ServerConnection()
        connection._focusedWebSocketFactoryForTesting = { request in sockets.makeTransport(for: request) }
        // The socket connects when this test yields its first frame, after `streamSession` returns:
        // the wait for it (ten seconds) only runs out here.
        connection._connectedStreamWaitTimeoutForTesting = .milliseconds(200)
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())

        let stream = try #require(await connection.streamSession(sessionId, workspaceId: "w1"))
        let ended = Task { @MainActor in
            for await _ in stream {}
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { sockets.sockets.count == 1 })
        let socket = try #require(sockets.sockets.first)
        socket.yield(.string(#"{"type":"stream_connected","userName":"alex","serverDictationAvailable":false}"#))
        socket.yield(.string("""
        {"type":"connected","session":{"id":"\(sessionId)","workspaceId":"w1","status":"ready",\
        "createdAt":1800000000000,"lastActivity":1800000000000,"messageCount":0,\
        "tokens":{"input":0,"output":0},"cost":0}}
        """))
        socket.fail(
            NSError(domain: NSPOSIXErrorDomain, code: Int(EMSGSIZE)),
            responseStatusCode: 101,
            closeCode: .invalid
        )

        let closed = await waitForMainActorCondition(timeout: .seconds(2)) {
            connection.sessionEventContinuations[sessionId] == nil
        }
        #expect(closed)
        if !closed { ended.cancel() }
        // The chat's loop over the stream returns.
        await ended.value
        #expect(connection.wsClient?.closedForOversizedMessage == true)
        #expect(sockets.sockets.count == 1)
    }

    /// A stop that won the start this stream opened: the server sends the stopped row and closes
    /// 1008. The socket must not reopen (a reopen starts the session again) and the chat must not
    /// schedule its own reconnect.
    @Test func stoppedRowThenPolicyCloseLeavesChatStoppedWithoutReconnect() async throws {
        let sessionId = "stop-won-start"
        let sockets = ScriptedFocusedWebSocketFactory()
        let client = WebSocketClient(
            credentials: makeTestCredentials(),
            webSocketFactory: { request in sockets.makeTransport(for: request) }
        )
        client.setStreamURL(URL(string: "ws://127.0.0.1:7749/session/stream")!)
        let frames = client.connect()

        let focused = ScriptedFocusedStreamPort(streamEvents: { _ in
            AsyncStream { continuation in
                let relay = Task { @MainActor in
                    for await frame in frames {
                        continuation.yield(SessionStreamEvent(
                            sessionId: frame.sessionId ?? sessionId,
                            message: frame.message,
                            meta: frame.meta
                        ))
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in relay.cancel() }
            }
        })
        let manager = ChatSessionManager(
            sessionId: sessionId,
            historyPort: FakeChatSessionHistory(),
            focusedStreamPort: focused
        )

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())
        let sessionStore = connection.sessionStore
        sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "w1", status: .starting))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { sockets.sockets.count == 1 })
        let socket = try #require(sockets.sockets.first)
        socket.yield(.string("""
        {"type":"state","sessionId":"\(sessionId)","session":{"id":"\(sessionId)",\
        "workspaceId":"w1","status":"stopped","createdAt":1800000000000,\
        "lastActivity":1800000000000,"messageCount":0,\
        "tokens":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0},"cost":0}}
        """))
        socket.fail(
            NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTCONN)),
            responseStatusCode: 101,
            closeCode: .policyViolation
        )
        await connectTask.value

        #expect(sessionStore.session(id: sessionId)?.status == .stopped)
        #expect(client.status == .disconnected)
        // Past the first reconnect backoff (500 ms, +25% jitter): nothing reopened.
        try await Task.sleep(for: .milliseconds(900))
        #expect(sockets.sockets.count == 1)
        #expect(manager.connectionGeneration == 0)
        #expect(manager.entryState == .disconnected(reason: .streamEnded))

        manager.cleanup()
    }

    @Test func cancelledStreamExitDoesNotScheduleReconnect() async {
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: "cancelled-exit", workspaceIdHint: "w1", focusedStreamPort: focused)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())

        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))

        connectTask.cancel()
        streams.finish(index: 0)
        await connectTask.value

        #expect(manager.connectionGeneration == 0)
        #expect(manager.entryState == .disconnected(reason: .cancelled))

        manager.cleanup()
    }

    @Test func defocusedStreamExitDoesNotScheduleReconnect() async {
        let focusedId = "focused-session"
        let otherId = "other-session"
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: focusedId, historyPort: FakeChatSessionHistory(), focusedStreamPort: focused)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())

        let sessionStore = connection.sessionStore
        sessionStore.upsert(makeTestSession(id: focusedId, workspaceId: "w1", status: .busy))
        sessionStore.upsert(makeTestSession(id: otherId, workspaceId: "w1", status: .busy))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: focusedId, workspaceId: "w1")))

        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { manager.entryState == .streaming }
        })

        connection.focusSession(otherId)
        streams.finish(index: 0)
        await connectTask.value
        try? await Task.sleep(for: .milliseconds(400))

        #expect(manager.connectionGeneration == 0)
        #expect(manager.entryState == .disconnected(reason: .streamEnded))

        manager.cleanup()
        connection.disconnectSession()
    }

    @Test func stoppedSessionDoesNotOpenWebSocket() async {
        let sessionId = "stopped-session"
        let history = FakeChatSessionHistory()
        history.latestTrace = { throw URLError(.timedOut) }
        var streamCreated = false
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in
            streamCreated = true
            return AsyncStream { $0.finish() }
        })
        let manager = ChatSessionManager(sessionId: sessionId, historyPort: history, focusedStreamPort: focused)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())

        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "w1", status: .stopped))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        await connectTask.value

        // Stopped session should NOT open a WebSocket stream
        #expect(!streamCreated, "Stopped session should not open a WebSocket stream")
        // But should still load history
        #expect(history.latestTraceFetches == 1, "Stopped session should still load history")
        #expect(manager.connectionGeneration == 0)
        #expect(manager.entryState == .stopped(historyLoaded: true))

        manager.cleanup()
    }

    @Test func staleSessionConnectYieldsToExternalSessionOpen() async {
        let staleId = "stale-\(UUID().uuidString)"
        let targetId = "target-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.latestTrace = { throw URLError(.timedOut) }
        var streamCreated = false
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in
            streamCreated = true
            return AsyncStream { $0.finish() }
        })
        let manager = ChatSessionManager(sessionId: staleId, historyPort: history, focusedStreamPort: focused)

        let (connection, _) = await makeTestConnection(sessionId: staleId)
        connection.setSplitStreamCapabilitiesForTesting(sessionStream: true)
        connection.sessionStore.upsert(makeTestSession(id: staleId, workspaceId: "w1", status: .busy))
        connection.sessionStore.upsert(makeTestSession(id: targetId, workspaceId: "w1", status: .busy))
        connection._connectStreamForTesting = { AsyncStream { _ in } }
        // The claim, not its expiry: the production window (5 s) is a deadline a
        // loaded host can pass before the stale connect reads the claim.
        // `externalOpenClaimExpiresSoUnboundTargetCannotPinFocus` covers expiry.
        connection._externalSessionOpenClaimWindowForTesting = .seconds(3_600)

        await connection.prepareExternalSessionOpen(sessionId: targetId)

        await manager.connect(connection: connection, sessionStore: connection.sessionStore)

        #expect(!streamCreated, "A stale session must not open a stream over the notification target")
        #expect(history.latestTraceFetches == 0)
        #expect(connection.focusedSessionId == targetId)
        #expect(connection.sessionStore.activeSessionId == targetId)
        #expect(manager.entryState == .disconnected(reason: .cancelled))

        manager.cleanup()
        connection.disconnectStream()
    }

    /// History reload always runs on entry, even when cache is present.
    /// Cache provides instant display; reload provides ground truth.
    @Test func initialConnectAlwaysSchedulesHistoryReloadWithCache() async {
        let sessionId = "cache-reload-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.cache([makeTraceEvent(id: "cached-1")])
        history.latestTrace = { throw URLError(.timedOut) }
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history, focusedStreamPort: focused)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())

        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        try? await Task.sleep(for: .milliseconds(120))

        if case .awaitingConnected = manager.entryState {
            // good
        } else {
            #expect(Bool(false), "Expected awaitingConnected state")
        }
        #expect(history.latestTraceFetches >= 1, "History reload must run even with cache present")

        streams.finish(index: 0)
        await connectTask.value
        #expect(manager.entryState == .disconnected(reason: .streamEnded))
    }

    @Test func unchangedStoppedFreshTraceInterruptsOldOpenTool() async {
        let sessionId = "unchanged-stopped-tool-\(UUID().uuidString)"
        let workspaceId = "w1"
        let toolId = "tool-without-result"
        let openToolTrace = [
            TraceEvent(
                id: toolId,
                type: .toolCall,
                timestamp: "2026-02-11T00:00:00Z",
                tool: "read",
                args: ["path": .string("README.md")]
            ),
        ]

        let history = FakeChatSessionHistory()
        history.cache(openToolTrace)
        history.serveLatestTrace(
            session: makeTestSession(id: sessionId, workspaceId: workspaceId, status: .stopped),
            trace: openToolTrace
        )
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, historyPort: history, focusedStreamPort: focused)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())

        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy)))

        #expect(await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run {
                guard case .toolCall(let id, _, _, let preview, _, let isError, let isDone) = manager.reducer.items.first else {
                    return false
                }
                return id == toolId
                    && isDone
                    && !isError
                    && manager.reducer.isToolInterrupted(toolId)
                    && preview.isEmpty
            }
        })

        streams.finish(index: 0)
        await connectTask.value
    }

    /// With per-session reducers, each connect() resets the reducer and
    /// loads from cache. Verify that cache loads correctly on reconnect.
    @Test func reconnectLoadsFromCache() async {
        let sessionId = "reentry-cache-\(UUID().uuidString)"
        // The app's own history port: this connection has no API client, so it reads only
        // the timeline cache.
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", focusedStreamPort: focused)

        // Cache with 2 events (user + assistant).
        await TimelineCache.shared.saveTrace(sessionId, serverId: testTraceCacheServerId, events: [
            makeTraceEvent(id: "u1", type: .user, text: "first message"),
            makeTraceEvent(id: "a1", type: .assistant, text: "first response"),
        ])

        let connection = ServerConnection()
        let sessionStore = SessionStore()
        sessionStore.switchServer(to: testTraceCacheServerId)
        sessionStore.activeSessionId = sessionId

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        try? await Task.sleep(for: .milliseconds(120))

        // Reducer should have loaded from cache
        #expect(manager.reducer.items.count == 2, "Cache should be loaded on connect")

        streams.finish(index: 0)
        await connectTask.value
        await TimelineCache.shared.removeTrace(sessionId, serverId: testTraceCacheServerId)
    }

    @Test func connectWithoutCacheTransitionsToAwaitingConnectedWithoutCachedHistory() async {
        let sessionId = "state-no-cache-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.latestTrace = {
            try await Task.sleep(for: .milliseconds(250))
            throw URLError(.timedOut)
        }
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history, focusedStreamPort: focused)

        let connection = ServerConnection()
        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run {
                if case .awaitingConnected = manager.entryState {
                    return true
                }
                return false
            }
        })

        streams.finish(index: 0)
        await connectTask.value
        #expect(manager.entryState == .disconnected(reason: .streamEnded))
    }

    @Test func generationChangeDuringStreamingLeavesReplacementStateUntouched() async {
        let sessionId = "state-generation-\(UUID().uuidString)"
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: FakeChatSessionHistory(), focusedStreamPort: focused)

        let connection = ServerConnection()
        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, status: .ready)))

        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run {
                manager.entryState == .streaming
            }
        })

        manager.reconnect()
        streams.yield(index: 0, message: .state(session: makeTestSession(id: sessionId, status: .busy)))
        streams.finish(index: 0)

        await connectTask.value

        #expect(manager.connectionGeneration == 1)
        #expect(manager.entryState == .streaming, "Stale events and stream tail must not write entryState")
        manager.cleanup()
    }

    /// History reload always runs to completion on first connect — it is
    /// never cancelled by catch-up outcomes or state transitions. This is
    /// the fix for blank timelines when entering a READY session without cache.
    @Test func firstConnectAlwaysCompletesHistoryReload() async {
        let sessionId = "first-connect-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(session: makeTestSession(id: sessionId, workspaceId: "w1"))
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history, focusedStreamPort: focused)

        // Simulate server at currentSeq=5 — first connect seeds seq directly.
        var inboundMetaQueue: [WebSocketClient.InboundMeta?] = [
            .init(seq: nil, currentSeq: 5),
        ]
        focused.consumeInboundMeta = {
            guard !inboundMetaQueue.isEmpty else { return nil }
            return inboundMetaQueue.removeFirst()
        }

        let connection = ServerConnection()
        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        try? await Task.sleep(for: .milliseconds(50))

        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId)))
        try? await Task.sleep(for: .milliseconds(200))

        // History reload must complete regardless of WS/catch-up state.
        #expect(history.latestTraceFetches == 1, "History reload must complete on first connect")
        #expect(UserDefaults.standard.integer(forKey: "chat.lastSeenSeq.\(sessionId)") == 5)
        #expect(manager.entryState == .streaming)

        streams.finish(index: 0)
        await connectTask.value
    }

    /// With the persisted lastSeenSeq matching server currentSeq (the exact
    /// scenario that caused blank timelines), history reload still completes.
    @Test func firstConnectNoGapStillCompletesHistoryReload() async {
        let sessionId = "nogap-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(session: makeTestSession(id: sessionId, workspaceId: "w1"))
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history, focusedStreamPort: focused)

        // currentSeq == 0, lastSeenSeq == 0 → noGap in old code would cancel reload.
        var inboundMetaQueue: [WebSocketClient.InboundMeta?] = [
            .init(seq: nil, currentSeq: 0),
        ]
        focused.consumeInboundMeta = {
            guard !inboundMetaQueue.isEmpty else { return nil }
            return inboundMetaQueue.removeFirst()
        }

        let connection = ServerConnection()
        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        try? await Task.sleep(for: .milliseconds(50))

        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId)))
        try? await Task.sleep(for: .milliseconds(200))

        #expect(history.latestTraceFetches == 1, "History reload must complete even with noGap")
        #expect(manager.entryState == .streaming)

        streams.finish(index: 0)
        await connectTask.value
    }

    @Test func emptyFreshTraceUsesSessionFirstMessageFallback() async {
        let sessionId = "empty-trace-first-message-\(UUID().uuidString)"
        let workspaceId = "w1"
        let firstMessage = "help me pull couple of data from the workspace"
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(session: makeTestSession(
            id: sessionId,
            workspaceId: workspaceId,
            status: .ready,
            messageCount: 1,
            firstMessage: firstMessage
        ))
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, historyPort: history, focusedStreamPort: focused)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())

        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(
            id: sessionId,
            workspaceId: workspaceId,
            status: .ready,
            messageCount: 1,
            firstMessage: firstMessage
        ))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        streams.yield(index: 0, message: .connected(session: makeTestSession(
            id: sessionId,
            workspaceId: workspaceId,
            status: .ready,
            messageCount: 1,
            firstMessage: firstMessage
        )))

        let showedFirstMessage = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run {
                manager.reducer.items.contains { item in
                    if case .userMessage(_, let text, _, _, _) = item {
                        return text == firstMessage
                    }
                    return false
                }
            }
        }
        #expect(showedFirstMessage, "Non-live sessions with an empty fresh trace should still show the recorded first user message")

        streams.finish(index: 0)
        await connectTask.value
    }

    @Test func agentMessageIsItsOwnRowOnceLiveAndAfterTheTrace() async {
        let sessionId = "agent-message-\(UUID().uuidString)"
        let text = "Verdict: correct"
        let origin = MessageOrigin(kind: "session", sessionId: "child-1", name: "Review", intent: "report")
        // A live session whose fresh trace is still empty: history defers to the live stream.
        let session = makeTestSession(
            id: sessionId,
            workspaceId: "w1",
            status: .busy,
            messageCount: 1,
            firstMessage: "Delegate the review"
        )
        let history = FakeChatSessionHistory()
        history.latestTrace = {
            try await Task.sleep(for: .milliseconds(120))
            return ChatSessionTraceSnapshot(session: session, trace: [], page: nil)
        }
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, historyPort: history, focusedStreamPort: focused)
        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())
        let sessionStore = SessionStore()
        sessionStore.upsert(session)
        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        func rows() -> (user: [String], agent: [String]) {
            var user: [String] = []
            var agent: [String] = []
            for item in manager.reducer.items {
                if case .userMessage(_, let text, _, _, _) = item { user.append(text) }
                if case .agentMessage(let id, let text, let rowOrigin, _) = item, rowOrigin == origin {
                    agent.append("\(id):\(text)")
                }
            }
            return (user, agent)
        }

        #expect(await streams.waitForCreated(1))
        streams.yield(index: 0, message: .connected(session: session))
        // The user typed the same words earlier; the child's report is still its own row,
        // and a replayed message_end for the same entry does not add another.
        streams.yield(index: 0, message: .messageEnd(role: "user", content: text))
        streams.yield(index: 0, message: .messageEnd(role: "user", content: text, entryId: "42", origin: origin))
        streams.yield(index: 0, message: .messageEnd(role: "user", content: text, entryId: "42", origin: origin))
        #expect(await waitForMainActorCondition { manager.needsInitialScroll })
        #expect(await waitForMainActorCondition { rows().agent == ["42:\(text)"] })
        #expect(rows().user == [text])

        // A cached trace from before the report keeps the live row; the caught-up trace replaces it.
        manager.reducer.loadSession([
            TraceEvent(id: "41", type: .user, timestamp: "2026-01-01T00:00:00.000Z", text: text),
        ])
        #expect(rows().agent == ["42:\(text)"])
        manager.reducer.loadSession([
            TraceEvent(id: "41", type: .user, timestamp: "2026-01-01T00:00:00.000Z", text: text),
            TraceEvent(id: "42", type: .user, timestamp: "2026-01-01T00:00:01.000Z", text: text, origin: origin),
        ])
        #expect(rows().user == [text])
        #expect(rows().agent == ["42:\(text)"])

        streams.finish(index: 0)
        await connectTask.value
    }

    @Test func liveEmptyFreshTracePreservesFullStreamUserMessage() async {
        let sessionId = "live-empty-trace-\(UUID().uuidString)"
        let workspaceId = "w1"
        let firstMessage = String(repeating: "partial ", count: 25)
        let fullMessage = firstMessage + "authoritative stream suffix"
        let history = FakeChatSessionHistory()
        history.latestTrace = {
            try await Task.sleep(for: .milliseconds(120))
            return ChatSessionTraceSnapshot(
                session: makeTestSession(
                    id: sessionId,
                    workspaceId: workspaceId,
                    status: .busy,
                    messageCount: 1,
                    firstMessage: firstMessage
                ),
                trace: [],
                page: nil
            )
        }
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, historyPort: history, focusedStreamPort: focused)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())

        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(
            id: sessionId,
            workspaceId: workspaceId,
            status: .busy,
            messageCount: 1,
            firstMessage: firstMessage
        ))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        streams.yield(index: 0, message: .connected(session: makeTestSession(
            id: sessionId,
            workspaceId: workspaceId,
            status: .busy,
            messageCount: 1,
            firstMessage: firstMessage
        )))
        streams.yield(index: 0, message: .messageEnd(role: "user", content: fullMessage))

        #expect(await waitForMainActorCondition {
            manager.reducer.items.contains { item in
                if case .userMessage(_, let text, _, _, _) = item { return text == fullMessage }
                return false
            }
        })
        #expect(await waitForMainActorCondition {
            manager.needsInitialScroll
        }, "Empty live history should finish without rebuilding the live timeline")

        let userMessages = manager.reducer.items.compactMap { item -> String? in
            guard case .userMessage(_, let text, _, _, _) = item else { return nil }
            return text
        }
        #expect(userMessages == [fullMessage])
        #expect(!userMessages.contains(firstMessage), "Live sessions must not synthesize the partial firstMessage fallback")

        streams.finish(index: 0)
        await connectTask.value
    }

    /// Validates that when catch-up fails on first connect (seq regression),
    /// the scheduled full history reload is NOT cancelled.
    @Test func firstConnectSeqRegressionKeepsHistoryReload() async {
        let sessionId = "regress-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(session: makeTestSession(id: sessionId, workspaceId: "w1"))
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history, focusedStreamPort: focused)

        // Persist a lastSeenSeq that is AHEAD of currentSeq to trigger regression.
        UserDefaults.standard.set(100, forKey: "chat.lastSeenSeq.\(sessionId)")

        var inboundMetaQueue: [WebSocketClient.InboundMeta?] = [
            .init(seq: nil, currentSeq: 5),
        ]
        focused.consumeInboundMeta = {
            guard !inboundMetaQueue.isEmpty else { return nil }
            return inboundMetaQueue.removeFirst()
        }

        let connection = ServerConnection()
        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))

        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId)))

        // Wait for the regression-triggered reload to complete.
        #expect(
            await waitForMainActorCondition { history.latestTraceFetches >= 1 },
            "Seq regression should trigger history reload"
        )
        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { manager.entryState == .streaming }
        })

        streams.finish(index: 0)
        await connectTask.value

        // Clean up persisted seq.
        UserDefaults.standard.removeObject(forKey: "chat.lastSeenSeq.\(sessionId)")
    }

    // MARK: - Lifecycle race harness

    @Test func staleGenerationCleanupDoesNotDisconnectNewerReconnectStream() async {
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: "s1", workspaceIdHint: "w1", focusedStreamPort: focused)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())

        let sessionStore = SessionStore()

        let firstConnect = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        let firstReady = await streams.waitForCreated(1)
        #expect(firstReady)
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: "s1")))
        #expect(await waitForMainActorCondition { manager.entryState == .streaming })
        connection._setActiveSessionIdForTesting("s1")

        manager.reconnect()
        #expect(manager.connectionGeneration == 1)

        let secondConnect = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        let secondReady = await streams.waitForCreated(2)
        #expect(secondReady)
        streams.yield(index: 1, message: .connected(session: makeTestSession(id: "s1")))
        #expect(await waitForMainActorCondition { manager.entryState == .streaming })
        #expect(connection.silenceWatchdog.onReconnect != nil)
        connection._setActiveSessionIdForTesting("s1")

        // Force-drop stale stream #1 while stream #2 is active.
        streams.finish(index: 0)
        await firstConnect.value

        #expect(manager.entryState == .streaming, "Stale stream tail must not overwrite the replacement")
        #expect(connection.silenceWatchdog.onReconnect != nil, "Stale stream tail must not clear the replacement's watchdog")
        #expect(
            connection.focusedSessionId == "s1",
            "Stale generation cleanup must not disconnect newer stream"
        )

        streams.finish(index: 1)
        await secondConnect.value

        // The focus claim lives as long as the runtime, not the stream: a loop
        // exit keeps it (no vacancy before reconnect); only cleanup releases.
        #expect(connection.focusedSessionId == "s1")
        manager.cleanup()
        #expect(connection.focusedSessionId == nil, "Cleanup releases the runtime's claim")
    }

    @Test func staleCleanupSkipsDisconnectWhenSocketOwnershipMoved() async {
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: "s1", workspaceIdHint: "w1", focusedStreamPort: focused)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())

        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        let ready = await streams.waitForCreated(1)
        #expect(ready)

        // Simulate another session taking ownership before stale cleanup runs.
        connection._setActiveSessionIdForTesting("s2")

        streams.finish(index: 0)
        await connectTask.value

        #expect(
            connection.focusedSessionId == "s2",
            "Cleanup must not disconnect socket owned by a different session"
        )
    }

    /// A reconnect reloads the trace against the one last loaded: unchanged, the timeline
    /// is kept as it is instead of rebuilt (and scrolled to the bottom).
    @Test func reconnectReloadUsesLatestTraceSignature() async {
        let sessionId = "sig-\(UUID().uuidString)"
        let session = makeTestSession(id: sessionId, workspaceId: "w1")
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(session: session, trace: [
            makeTraceEvent(id: "u1", type: .user, text: "Hello"),
            makeTraceEvent(id: "a1", text: "Hi"),
        ])
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history, focusedStreamPort: focused)

        let connection = ServerConnection()
        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        // The entry load rebuilds the empty timeline from the trace, then caches it.
        #expect(await waitForMainActorCondition { history.savedTraces.count == 1 })
        #expect(manager.reducer.items.map(\.id) == ["u1", "a1"])
        #expect(manager.needsInitialScroll)
        manager.needsInitialScroll = false

        streams.yield(index: 0, message: .connected(session: session))
        streams.yield(index: 0, message: .connected(session: session))

        #expect(await waitForMainActorCondition { history.savedTraces.count == 2 })
        #expect(history.latestTraceFetches == 2)
        #expect(!manager.needsInitialScroll, "An unchanged trace must not rebuild the timeline")
        #expect(manager.reducer.items.map(\.id) == ["u1", "a1"])

        streams.finish(index: 0)
        await connectTask.value
    }

    @Test func liveStateReadyFinalizesTerminalTimelineArtifacts() async {
        let sessionId = "live-state-recovery-\(UUID().uuidString)"
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, historyPort: FakeChatSessionHistory(), focusedStreamPort: focused)

        let (screenAwakeController, updates) = makeImmediateReleaseScreenAwakeController()
        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())
        connection.screenAwakeController = screenAwakeController

        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "w1", status: .busy))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, workspaceId: "w1", status: .busy)))

        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { manager.entryState == .streaming }
        })

        // agent_start carries no status now; a busy state frame is what drives screen-awake.
        streams.yield(index: 0, message: .state(session: makeTestSession(id: sessionId, workspaceId: "w1", status: .busy)))
        streams.yield(index: 0, message: .agentStart)
        streams.yield(index: 0, message: .thinkingDelta(delta: "thinking..."))

        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run {
                screenAwakeController.isPreventingSleep && connection.silenceWatchdog.lastEventTime != nil
            }
        })

        streams.yield(index: 0, message: .state(session: makeTestSession(id: sessionId, workspaceId: "w1", status: .ready)))

        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run {
                !screenAwakeController.isPreventingSleep && connection.silenceWatchdog.lastEventTime == nil
            }
        })

        manager.coalescer.flushNow()

        let thinkingStates = manager.reducer.items.compactMap { item -> Bool? in
            guard case .thinking(_, _, _, let isDone) = item else { return nil }
            return isDone
        }

        #expect(thinkingStates.count == 1)
        #expect(thinkingStates[0], "Terminal recovery must stop unresolved timeline artifacts")
        #expect(updates().last == false)

        streams.finish(index: 0)
        await connectTask.value
    }

    @Test func reconnectCatchUpStateReadyFinalizesTerminalTimelineArtifacts() async {
        let sessionId = "catchup-state-recovery-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, historyPort: history, focusedStreamPort: focused)

        // One meta entry per stream message: connected, state(busy), agentStart,
        // thinkingDelta, then the reconnecting connected.
        var inboundMetaQueue: [WebSocketClient.InboundMeta?] = [
            .init(seq: nil, currentSeq: 0, runtimeEpoch: "epoch-1"),
            nil,
            nil,
            nil,
            .init(seq: nil, currentSeq: 2, runtimeEpoch: "epoch-1"),
        ]
        focused.consumeInboundMeta = {
            guard !inboundMetaQueue.isEmpty else { return nil }
            return inboundMetaQueue.removeFirst()
        }

        history.catchUp = { _ in
            ChatSessionCatchUpResponse(
                events: [
                    .init(seq: 2, message: .state(session: makeTestSession(id: sessionId, workspaceId: "w1", status: .ready))),
                ],
                currentSeq: 2,
                session: makeTestSession(id: sessionId, workspaceId: "w1", status: .ready),
                catchUpComplete: true
            )
        }

        let (screenAwakeController, updates) = makeImmediateReleaseScreenAwakeController()
        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())
        connection.screenAwakeController = screenAwakeController

        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "w1", status: .busy))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))

        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, workspaceId: "w1", status: .busy)))
        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { manager.entryState == .streaming }
        })

        // agent_start carries no status now; a busy state frame is what drives screen-awake.
        streams.yield(index: 0, message: .state(session: makeTestSession(id: sessionId, workspaceId: "w1", status: .busy)))
        streams.yield(index: 0, message: .agentStart)
        streams.yield(index: 0, message: .thinkingDelta(delta: "thinking..."))

        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run {
                screenAwakeController.isPreventingSleep && connection.silenceWatchdog.lastEventTime != nil
            }
        })

        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, workspaceId: "w1", status: .ready)))

        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run {
                !screenAwakeController.isPreventingSleep
                    && connection.silenceWatchdog.lastEventTime == nil
                    && sessionStore.sessions.first(where: { $0.id == sessionId })?.status == .ready
            }
        })

        manager.coalescer.flushNow()

        let thinkingStates = manager.reducer.items.compactMap { item -> Bool? in
            guard case .thinking(_, _, _, let isDone) = item else { return nil }
            return isDone
        }

        #expect(thinkingStates.count == 1)
        #expect(thinkingStates[0], "Catch-up terminal recovery must stop unresolved artifacts")
        #expect(UserDefaults.standard.integer(forKey: "chat.lastSeenSeq.\(sessionId)") == 2)
        #expect(updates().last == false)

        streams.finish(index: 0)
        await connectTask.value
    }

    @Test func reconnectWithSequencedCatchUpSkipsFullHistoryReload() async {
        let sessionId = "seq-catchup-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(session: makeTestSession(id: sessionId, workspaceId: "w1"))
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history, focusedStreamPort: focused)

        var inboundMetaQueue: [WebSocketClient.InboundMeta?] = [
            .init(seq: nil, currentSeq: 0, runtimeEpoch: "epoch-1"),
            .init(seq: nil, currentSeq: 2, runtimeEpoch: "epoch-1"),
        ]
        focused.consumeInboundMeta = {
            guard !inboundMetaQueue.isEmpty else { return nil }
            return inboundMetaQueue.removeFirst()
        }

        history.catchUp = { _ in
            ChatSessionCatchUpResponse(
                events: [
                    .init(seq: 1, message: .state(session: makeTestSession(id: sessionId, status: .busy))),
                    .init(seq: 2, message: .state(session: makeTestSession(id: sessionId, status: .ready))),
                ],
                currentSeq: 2,
                session: makeTestSession(id: sessionId, status: .ready),
                catchUpComplete: true
            )
        }

        let connection = ServerConnection()
        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        #expect(await waitForMainActorCondition { history.latestTraceFetches == 1 })

        let session = makeTestSession(id: sessionId)
        // First .connected → streaming (seeds seq=0).
        streams.yield(index: 0, message: .connected(session: session))
        try? await Task.sleep(for: .milliseconds(50))
        // Second .connected → reconnection catch-up.
        streams.yield(index: 0, message: .connected(session: session))
        try? await Task.sleep(for: .milliseconds(200))

        #expect(history.latestTraceFetches == 1, "Sequenced catch-up should avoid full history reload")
        #expect(history.catchUpRequests.count == 1)
        #expect(UserDefaults.standard.integer(forKey: "chat.lastSeenSeq.\(sessionId)") == 2)

        streams.finish(index: 0)
        await connectTask.value
    }

    @Test func reconnectReloadCancelsStaleInFlightTasks() async {
        let sessionId = "cancel-\(UUID().uuidString)"
        let session = makeTestSession(id: sessionId, workspaceId: "w1")
        let history = FakeChatSessionHistory()
        var cancellations = 0
        var completions = 0
        history.latestTrace = {
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                cancellations += 1
                throw error
            }
            completions += 1
            return ChatSessionTraceSnapshot(session: session, trace: [], page: nil)
        }
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history, focusedStreamPort: focused)

        let connection = ServerConnection()
        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        #expect(await waitForMainActorCondition { history.latestTraceFetches == 1 })

        streams.yield(index: 0, message: .connected(session: session))
        streams.yield(index: 0, message: .connected(session: session))
        try? await Task.sleep(for: .milliseconds(20))
        streams.yield(index: 0, message: .connected(session: session))

        #expect(await waitForMainActorCondition { history.latestTraceFetches == 3 })

        try? await Task.sleep(for: .milliseconds(260))

        #expect(cancellations >= 2)
        #expect(completions == 1)

        streams.finish(index: 0)
        await connectTask.value
    }

    @Test func stateSyncRequestedOnConnectedMessagesOnly() async {
        let sessionId = "state-\(UUID().uuidString)"
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: FakeChatSessionHistory(), focusedStreamPort: focused)
        let counter = StateSyncCounter()

        let connection = ServerConnection()
        connection._sendMessageForTesting = { message in
            await counter.record(message: message)
        }

        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await counter.count() == 0)

        let session = makeTestSession(id: sessionId)
        streams.yield(index: 0, message: .connected(session: session))
        #expect(await waitForTestCondition(timeoutMs: 500) { await counter.count() == 1 })

        streams.yield(index: 0, message: .connected(session: session))
        #expect(await waitForTestCondition(timeoutMs: 500) { await counter.count() == 2 })

        streams.finish(index: 0)
        await connectTask.value
    }

    @Test func busyHistoryReloadAppliesTraceAndPreservesLiveRows() async {
        let sessionId = "busy-reload-\(UUID().uuidString)"
        let workspaceId = "w-live"
        let history = FakeChatSessionHistory()
        // Seed cache so replay buffering activates — the buffer captures live
        // events while the trace fetch is in flight, then replays them on top
        // of the freshly loaded trace.
        history.cache([
            makeTraceEvent(
                id: "cached-old",
                text: "cached content",
                timestamp: "2026-02-10T00:00:00Z"
            ),
        ])
        history.latestTrace = {
            try await Task.sleep(for: .milliseconds(120))
            return ChatSessionTraceSnapshot(
                session: makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy),
                trace: [
                    makeTraceEvent(id: "trace-assistant", text: "TRACE_RELOAD_MARKER"),
                ],
                page: nil
            )
        }
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, historyPort: history, focusedStreamPort: focused)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())

        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))

        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy)))
        streams.yield(index: 0, message: .agentStart)
        streams.yield(index: 0, message: .thinkingDelta(delta: "live thinking"))
        streams.yield(index: 0, message: .toolStart(tool: "read", args: [:], toolCallId: "tc-live", callSegments: nil))

        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run {
                manager.reducer.items.contains { item in
                    if case .toolCall(let id, _, _, _, _, _, _) = item {
                        return id == "tc-live"
                    }
                    return false
                }
            }
        })

        // Wait for trace fetch + replay to complete.
        try? await Task.sleep(for: .milliseconds(220))

        // Live tool call preserved via replay buffer
        #expect(manager.reducer.items.contains { item in
            if case .toolCall(let id, _, _, _, _, _, _) = item {
                return id == "tc-live"
            }
            return false
        })

        // Trace content now appears (was previously deferred)
        #expect(manager.reducer.items.contains { item in
            if case .assistantMessage(_, let text, _) = item {
                return text.contains("TRACE_RELOAD_MARKER")
            }
            return false
        })

        streams.finish(index: 0)
        await connectTask.value
    }

    @Test func busyHistoryReloadWithoutCachePreservesLiveRows() async {
        let sessionId = "busy-reload-no-cache-\(UUID().uuidString)"
        let workspaceId = "w-live"
        let history = FakeChatSessionHistory()
        history.latestTrace = {
            try await Task.sleep(for: .milliseconds(120))
            return ChatSessionTraceSnapshot(
                session: makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy),
                trace: [
                    makeTraceEvent(id: "trace-assistant", text: "HISTORY_WITHOUT_CACHE"),
                ],
                page: nil
            )
        }
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, historyPort: history, focusedStreamPort: focused)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())

        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))

        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy)))
        streams.yield(index: 0, message: .agentStart)
        streams.yield(index: 0, message: .textDelta(delta: "LIVE_WITHOUT_CACHE"))

        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run {
                manager.reducer.items.contains { item in
                    if case .assistantMessage(_, let text, _) = item {
                        return text.contains("LIVE_WITHOUT_CACHE")
                    }
                    return false
                }
            }
        })

        try? await Task.sleep(for: .milliseconds(220))

        #expect(manager.reducer.items.contains { item in
            if case .assistantMessage(_, let text, _) = item {
                return text.contains("HISTORY_WITHOUT_CACHE")
            }
            return false
        })
        #expect(manager.reducer.items.contains { item in
            if case .assistantMessage(_, let text, _) = item {
                return text.contains("LIVE_WITHOUT_CACHE")
            }
            return false
        })

        streams.finish(index: 0)
        await connectTask.value
    }

    @Test func reconnectCatchUpReplaysStopConfirmedDeterministically() async {
        let sessionId = "catch-stop-ok-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history, focusedStreamPort: focused)

        // First .connected seeds seq=0, second triggers reconnect catch-up.
        var inboundMetaQueue: [WebSocketClient.InboundMeta?] = [
            .init(seq: nil, currentSeq: 0, runtimeEpoch: "epoch-1"),
            .init(seq: nil, currentSeq: 2, runtimeEpoch: "epoch-1"),
        ]
        focused.consumeInboundMeta = {
            guard !inboundMetaQueue.isEmpty else { return nil }
            return inboundMetaQueue.removeFirst()
        }

        history.catchUp = { _ in
            ChatSessionCatchUpResponse(
                events: [
                    .init(seq: 1, message: .stopRequested(source: .user, reason: "Stopping current turn")),
                    .init(seq: 2, message: .stopConfirmed(source: .user, reason: nil)),
                ],
                currentSeq: 2,
                session: makeTestSession(id: sessionId, status: .ready),
                catchUpComplete: true
            )
        }

        let connection = ServerConnection()
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, status: .busy))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))

        // First .connected → transitions to streaming (no catch-up).
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, status: .busy)))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(manager.entryState == .streaming)

        // Second .connected → reconnection, triggers catch-up.
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, status: .ready)))

        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run {
                sessionStore.sessions.first(where: { $0.id == sessionId })?.status == .ready
            }
        })

        #expect(history.catchUpRequests.count == 1)
        #expect(UserDefaults.standard.integer(forKey: "chat.lastSeenSeq.\(sessionId)") == 2)

        streams.finish(index: 0)
        await connectTask.value
    }

    @Test func reconnectCatchUpStopFailedLeavesNoStuckStoppingState() async {
        let sessionId = "catch-stop-fail-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history, focusedStreamPort: focused)

        // First .connected seeds seq=0, second triggers reconnect catch-up.
        var inboundMetaQueue: [WebSocketClient.InboundMeta?] = [
            .init(seq: nil, currentSeq: 0, runtimeEpoch: "epoch-1"),
            .init(seq: nil, currentSeq: 2, runtimeEpoch: "epoch-1"),
        ]
        focused.consumeInboundMeta = {
            guard !inboundMetaQueue.isEmpty else { return nil }
            return inboundMetaQueue.removeFirst()
        }

        history.catchUp = { _ in
            ChatSessionCatchUpResponse(
                events: [
                    .init(seq: 1, message: .stopRequested(source: .user, reason: "Stopping current turn")),
                    .init(seq: 2, message: .stopFailed(source: .timeout, reason: "Stop timed out after 8000ms")),
                ],
                currentSeq: 2,
                session: makeTestSession(id: sessionId, status: .busy),
                catchUpComplete: true
            )
        }

        let connection = ServerConnection()
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, status: .stopping))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))

        // First .connected → streaming.
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, status: .stopping)))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(manager.entryState == .streaming)

        // Second .connected → reconnection catch-up with stop_failed.
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, status: .busy)))

        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run {
                sessionStore.sessions.first(where: { $0.id == sessionId })?.status == .busy
            }
        })

        #expect(!sessionStore.sessions.contains(where: { $0.id == sessionId && $0.status == .stopping }))
        #expect(history.catchUpRequests.count == 1)
        #expect(UserDefaults.standard.integer(forKey: "chat.lastSeenSeq.\(sessionId)") == 2)

        streams.finish(index: 0)
        await connectTask.value
    }

    @Test func reconnectCatchUpRingMissForcesFullHistoryReload() async {
        let sessionId = "catch-gap-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(
            session: makeTestSession(id: sessionId, workspaceId: "w1", status: .busy),
            trace: [makeTraceEvent(id: "u1", type: .user, text: "Hello")]
        )
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history, focusedStreamPort: focused)

        // First .connected seeds seq=0, second triggers reconnect with ring miss.
        var inboundMetaQueue: [WebSocketClient.InboundMeta?] = [
            .init(seq: nil, currentSeq: 0, runtimeEpoch: "epoch-1"),
            .init(seq: nil, currentSeq: 5, runtimeEpoch: "epoch-1"),
        ]
        focused.consumeInboundMeta = {
            guard !inboundMetaQueue.isEmpty else { return nil }
            return inboundMetaQueue.removeFirst()
        }

        history.catchUp = { _ in
            ChatSessionCatchUpResponse(
                events: [],
                currentSeq: 5,
                session: makeTestSession(id: sessionId, status: .busy),
                catchUpComplete: false
            )
        }

        let connection = ServerConnection()
        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        // Wait for initial history reload (always runs on entry).
        #expect(await waitForMainActorCondition { history.savedTraces.count == 1 })
        manager.needsInitialScroll = false

        // First .connected → streaming.
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, status: .busy)))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(manager.entryState == .streaming)

        // Second .connected → reconnection, ring miss → forces new history reload.
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, status: .busy)))

        // In full: the timeline is rebuilt from the trace even though it did not change.
        #expect(await waitForMainActorCondition { history.savedTraces.count == 2 })
        #expect(history.latestTraceFetches == 2)
        #expect(manager.needsInitialScroll, "A ring miss must rebuild from the trace, not compare it with the last load")
        #expect(UserDefaults.standard.integer(forKey: "chat.lastSeenSeq.\(sessionId)") == 5)

        streams.finish(index: 0)
        await connectTask.value
    }

    @Test func reconnectCatchUpInactiveSessionReloadsHistoryWithoutPersistingCursor() async {
        let sessionId = "catch-inactive-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(
            session: makeTestSession(id: sessionId, workspaceId: "w1", status: .stopped),
            trace: [makeTraceEvent(id: "u1", type: .user, text: "Hello")]
        )
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history, focusedStreamPort: focused)

        var inboundMetaQueue: [WebSocketClient.InboundMeta?] = [
            .init(seq: nil, currentSeq: 4, runtimeEpoch: "epoch-1"),
            .init(seq: nil, currentSeq: 4, runtimeEpoch: "epoch-1"),
        ]
        focused.consumeInboundMeta = {
            guard !inboundMetaQueue.isEmpty else { return nil }
            return inboundMetaQueue.removeFirst()
        }

        history.catchUp = { _ in
            ChatSessionCatchUpResponse(
                events: [],
                currentSeq: 99,
                session: makeTestSession(id: sessionId, status: .stopped),
                catchUpComplete: false,
                live: false
            )
        }

        let connection = ServerConnection()
        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        #expect(await waitForMainActorCondition { history.savedTraces.count == 1 })

        // Each not-live answer reloads the trace in full: rebuilt, not compared with the last load.
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, status: .stopped)))
        #expect(await waitForMainActorCondition { history.savedTraces.count == 2 })
        manager.needsInitialScroll = false

        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, status: .stopped)))
        #expect(await waitForMainActorCondition { history.savedTraces.count == 3 })

        #expect(history.latestTraceFetches == 3)
        #expect(manager.needsInitialScroll)
        #expect(UserDefaults.standard.integer(forKey: "chat.lastSeenSeq.\(sessionId)") == 0)

        streams.finish(index: 0)
        await connectTask.value
    }

    @Test func duplicateSeqEventsAreDroppedAfterReconnect() async {
        let sessionId = "seq-dedupe-\(UUID().uuidString)"
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: FakeChatSessionHistory(), focusedStreamPort: focused)

        var inboundMetaQueue: [WebSocketClient.InboundMeta?] = [
            .init(seq: nil, currentSeq: nil),
            .init(seq: 5, currentSeq: nil),
            .init(seq: 5, currentSeq: nil),
        ]
        focused.consumeInboundMeta = {
            guard !inboundMetaQueue.isEmpty else { return nil }
            return inboundMetaQueue.removeFirst()
        }

        let connection = ServerConnection()
        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, status: .ready)))
        streams.yield(index: 0, message: .state(session: makeTestSession(id: sessionId, status: .busy)))

        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run {
                connection.sessionStore.sessions.first(where: { $0.id == sessionId })?.status == .busy
            }
        })

        streams.yield(index: 0, message: .state(session: makeTestSession(id: sessionId, status: .ready)))
        try? await Task.sleep(for: .milliseconds(50))

        #expect(connection.sessionStore.sessions.first(where: { $0.id == sessionId })?.status == .busy)
        #expect(UserDefaults.standard.integer(forKey: "chat.lastSeenSeq.\(sessionId)") == 5)

        streams.finish(index: 0)
        await connectTask.value
    }

    /// Reproduces blank-timeline bug after fresh install.
    ///
    /// Scenario: no cache, session is busy, live stream populates a few reducer
    /// items before the history trace fetch completes. The old code deferred the
    /// trace rebuild because `session.status == .busy && !manager.reducer.items.isEmpty`,
    /// leaving only the last streamed message visible.
    ///
    /// Fix: only defer when the reducer was previously loaded from cache — live
    /// stream items alone are not a valid reason to skip history.
    @Test func noCacheBusySessionAppliesHistoryDespiteLiveStreamItems() async {
        let sessionId = "no-cache-busy-\(UUID().uuidString)"
        let workspaceId = "w-fresh"
        let history = FakeChatSessionHistory()
        // Trace fetch returns busy session with full history.
        // Add a small delay so live stream items arrive first.
        history.latestTrace = {
            try await Task.sleep(for: .milliseconds(150))
            return ChatSessionTraceSnapshot(
                session: makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy),
                trace: [
                    makeTraceEvent(
                        id: "trace-user-1",
                        type: .user,
                        text: "HISTORY_USER_MSG"
                    ),
                    makeTraceEvent(
                        id: "trace-assistant-1",
                        text: "HISTORY_ASSISTANT_MSG",
                        timestamp: "2026-02-11T00:00:01Z"
                    ),
                ],
                page: nil
            )
        }
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, historyPort: history, focusedStreamPort: focused)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())

        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy))

        // No cache → scheduleHistoryReload fires before WS
        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))

        // Deliver .connected then live stream events (before trace fetch completes)
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy)))
        streams.yield(index: 0, message: .agentStart)
        streams.yield(index: 0, message: .thinkingDelta(delta: "live thinking"))

        // Wait for reducer to have live items
        #expect(await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { !manager.reducer.items.isEmpty }
        })

        // Wait for history trace fetch to complete (150ms delay + margin)
        try? await Task.sleep(for: .milliseconds(300))

        // History MUST be applied despite busy status + non-empty reducer,
        // because there was no cache — only live stream items.
        let hasHistoryContent = manager.reducer.items.contains { item in
            if case .assistantMessage(_, let text, _) = item {
                return text.contains("HISTORY_ASSISTANT_MSG")
            }
            return false
        }
        #expect(hasHistoryContent, "Fresh install with busy session must apply history trace, not defer it")

        streams.finish(index: 0)
        await connectTask.value
    }

    @Test func cleanupIsSafe() {
        let manager = ChatSessionManager(sessionId: "s1")
        manager.cleanup()
        manager.cleanup() // idempotent
    }

    @Test func cancelReconciliationIsSafe() {
        let manager = ChatSessionManager(sessionId: "s1")
        manager.cancelReconciliation()
        manager.cancelReconciliation() // idempotent
    }

    /// A manager for snapshot flushes whose history serves `trace` as the latest trace.
    private func makeFlushManager(trace: [TraceEvent]) -> (ChatSessionManager, FakeChatSessionHistory) {
        let sessionId = "flush-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(session: makeTestSession(id: sessionId, workspaceId: "w1"), trace: trace)
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history)
        return (manager, history)
    }

    @Test func flushSnapshotPersistsTraceWhenAvailable() async {
        let trace = [makeTraceEvent(id: "evt-1"), makeTraceEvent(id: "evt-2")]
        let (manager, history) = makeFlushManager(trace: trace)

        await manager.flushSnapshotIfNeeded(connection: ServerConnection(), force: true)

        #expect(history.latestTraceFetches == 1)
        #expect(history.savedTraces == [trace])
    }

    @Test func flushSnapshotDebouncesBackToBackCalls() async {
        let (manager, history) = makeFlushManager(trace: [makeTraceEvent(id: "evt-1")])

        await manager.flushSnapshotIfNeeded(connection: ServerConnection())
        await manager.flushSnapshotIfNeeded(connection: ServerConnection())

        #expect(history.latestTraceFetches == 1)
        #expect(history.savedTraces.count == 1)
    }

    @Test func flushSnapshotForceBypassesDebounceWindow() async {
        let (manager, history) = makeFlushManager(trace: [makeTraceEvent(id: "evt-1")])

        await manager.flushSnapshotIfNeeded(connection: ServerConnection())
        await manager.flushSnapshotIfNeeded(connection: ServerConnection(), force: true)

        #expect(history.latestTraceFetches == 2)
        #expect(history.savedTraces.count == 2)
    }

    /// An empty trace never replaces the cached timeline.
    @Test func flushSnapshotSkipsSaveWhenTraceMissing() async {
        let (manager, history) = makeFlushManager(trace: [])

        await manager.flushSnapshotIfNeeded(connection: ServerConnection(), force: true)

        #expect(history.latestTraceFetches == 1)
        #expect(history.savedTraces.isEmpty)
    }

    // MARK: - Presentation pause gating

    @Test func pausedDirectMutationsMarkReloadAndDoNotMutateReducer() async {
        let sessionId = "pause-gate-\(UUID().uuidString)"
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: FakeChatSessionHistory(), focusedStreamPort: focused)

        let connection = ServerConnection()
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, status: .busy))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, status: .busy)))
        let reachedStreaming = await waitForMainActorCondition {
            manager.entryState == .streaming
        }
        #expect(reachedStreaming)

        // Seed one visible item while presentation is active.
        streams.yield(index: 0, message: .messageEnd(role: "user", content: "before-pause"))
        #expect(await waitForMainActorCondition {
            manager.reducer.items.contains { item in
                if case .userMessage(_, let text, _, _, _) = item { return text == "before-pause" }
                return false
            }
        })
        let itemCountBeforePause = manager.reducer.items.count

        manager.coalescer.pause()

        streams.yield(index: 0, message: .messageEnd(role: "user", content: "while-paused"))
        streams.yield(index: 0, message: .queueItemStarted(
            kind: .followUp,
            item: MessageQueueItem(id: "q1", message: "queued-while-paused", createdAt: 1),
            queueVersion: 1
        ))
        streams.yield(index: 0, message: .stopRequested(source: .user, reason: "Stopping…"))
        streams.yield(index: 0, message: .stopConfirmed(source: .user, reason: "Stop confirmed"))
        streams.yield(index: 0, message: .stopFailed(source: .user, reason: "nope"))
        streams.yield(
            index: 0,
            message: .state(session: makeTestSession(id: sessionId, status: .ready))
        )

        try? await Task.sleep(for: .milliseconds(80))

        #expect(manager.reducer.items.count == itemCountBeforePause)
        #expect(!manager.reducer.items.contains { item in
            if case .userMessage(_, let text, _, _, _) = item {
                return text == "while-paused" || text.contains("queued-while-paused")
            }
            if case .systemEvent(_, let message) = item {
                return message.contains("Stopping")
                    || message.contains("Stop confirmed")
                    || message.contains("Stop failed")
            }
            if case .error(_, let message) = item {
                return message.contains("Stop failed")
            }
            return false
        })
        #expect(
            manager.coalescer.needsPresentationTraceReload,
            "Paused direct mutations must arm authoritative reload"
        )
        #expect(manager.coalescer.resume())

        streams.finish(index: 0)
        await connectTask.value
        manager.cleanup()
    }

    @Test func queuedPlacementDoesNotDuplicateTheOpenUserTurn() async {
        let sessionId = "queue-dedupe-\(UUID().uuidString)"
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: FakeChatSessionHistory(), focusedStreamPort: focused)

        let connection = ServerConnection()
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, status: .busy))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, status: .busy)))
        #expect(await waitForMainActorCondition { manager.entryState == .streaming })

        let steer = "use pi directly"
        streams.yield(index: 0, message: .messageEnd(role: "user", content: steer))
        streams.yield(
            index: 0,
            message: .queueItemStarted(
                kind: .steer,
                item: MessageQueueItem(id: "placed-1", message: steer, createdAt: 1),
                queueVersion: 2
            )
        )
        #expect(await waitForMainActorCondition {
            Self.userMessageTexts(manager) == [steer]
        })

        streams.yield(index: 0, message: .messageEnd(role: "assistant", content: "Launching with pi."))
        #expect(await waitForMainActorCondition {
            manager.reducer.items.contains { item in
                if case .assistantMessage(_, let text, _) = item { return text == "Launching with pi." }
                return false
            }
        })

        streams.yield(
            index: 0,
            message: .queueItemStarted(
                kind: .steer,
                item: MessageQueueItem(id: "placed-2", message: steer, createdAt: 2),
                queueVersion: 3
            )
        )
        #expect(await waitForMainActorCondition {
            Self.userMessageTexts(manager) == [steer, steer]
        })

        streams.finish(index: 0)
        await connectTask.value
        manager.cleanup()
    }

    /// A user `message_end` paints its own row unless that row is already there: the
    /// optimistic prompt still waiting for its turn, or the trace entry it was loaded as.
    /// Earlier messages with the same words are other messages.
    @Test func userEchoSkipsOnlyItsOwnRow() async {
        let sessionId = "user-echo-\(UUID().uuidString)"
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: FakeChatSessionHistory(), focusedStreamPort: focused)

        let connection = ServerConnection()
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, status: .busy))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, status: .busy)))
        #expect(await waitForMainActorCondition { manager.entryState == .streaming })

        // An earlier "continue" and its answer.
        streams.yield(index: 0, message: .messageEnd(role: "user", content: "continue", entryId: "e1"))
        streams.yield(index: 0, message: .messageEnd(role: "assistant", content: "Done."))
        #expect(await waitForMainActorCondition {
            manager.reducer.items.contains { item in
                if case .assistantMessage(_, let text, _) = item { return text == "Done." }
                return false
            }
        })

        // A busy send the server prompted after its turn ended: no optimistic row, only this echo.
        streams.yield(index: 0, message: .messageEnd(role: "user", content: "continue", entryId: "e2"))
        #expect(await waitForMainActorCondition {
            Self.userMessageTexts(manager) == ["continue", "continue"]
        })

        // An idle send's optimistic row takes its own echo.
        manager.reducer.appendUserMessage("ship it")
        streams.yield(index: 0, message: .messageEnd(role: "user", content: "ship it", entryId: "e3"))
        streams.yield(index: 0, message: .messageEnd(role: "assistant", content: "Shipping."))
        #expect(await waitForMainActorCondition {
            manager.reducer.items.contains { item in
                if case .assistantMessage(_, let text, _) = item { return text == "Shipping." }
                return false
            }
        })
        #expect(Self.userMessageTexts(manager) == ["continue", "continue", "ship it"])

        // A fresh trace already holds entry e4 and its answer; its replayed echo adds nothing.
        manager.reducer.loadSession([
            TraceEvent(id: "e4", type: .user, timestamp: "2026-01-01T00:00:00.000Z", text: "again"),
            TraceEvent(id: "a4", type: .assistant, timestamp: "2026-01-01T00:00:01.000Z", text: "Again done."),
        ])
        streams.yield(index: 0, message: .messageEnd(role: "user", content: "again", entryId: "e4"))
        streams.yield(index: 0, message: .messageEnd(role: "user", content: "after", entryId: "e5"))
        #expect(await waitForMainActorCondition {
            Self.userMessageTexts(manager).last == "after"
        })
        #expect(Self.userMessageTexts(manager).filter { $0 == "again" }.count == 1)

        streams.finish(index: 0)
        await connectTask.value
        manager.cleanup()
    }

    private static func userMessageTexts(_ manager: ChatSessionManager) -> [String] {
        manager.reducer.items.compactMap { item in
            guard case .userMessage(_, let text, _, _, _) = item else { return nil }
            return text
        }
    }

    @Test func connectWhilePresentationPausedAppliesCacheAndHistoryWithoutLivePublication() async {
        let sessionId = "paused-connect-\(UUID().uuidString)"
        let workspaceId = "paused-workspace"
        let cachedText = "CACHED_TIMELINE"
        let historyText = "AUTHORITATIVE_TIMELINE"
        let history = FakeChatSessionHistory()
        history.cache([makeTraceEvent(id: "cached-assistant", text: cachedText)])
        history.latestTrace = {
            try await Task.sleep(for: .milliseconds(60))
            return ChatSessionTraceSnapshot(
                session: makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy),
                trace: [
                    makeTraceEvent(id: "history-user", type: .user, text: "history prompt"),
                    makeTraceEvent(id: "history-assistant", text: historyText),
                ],
                page: nil
            )
        }
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, historyPort: history, focusedStreamPort: focused)
        manager.coalescer.pause()

        let connection = ServerConnection()
        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "localhost", scheme: "http"))
        // The connection's own connected-time refreshes (models, slash commands) are not what this test is
        // about, and the double fails a request no test answers: answer them here, and wait for the model
        // preload below before the handler goes away.
        TestURLProtocol.handler = { request in
            switch request.url?.path {
            case "/models": return try mockJSONResponse(json: #"{"models":[]}"#, for: request)
            default: return try mockJSONResponse(json: "{}", for: request)
            }
        }
        defer { TestURLProtocol.handler = nil }
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        #expect(await waitForMainActorCondition {
            manager.reducer.items.contains { item in
                if case .assistantMessage(_, let text, _) = item { return text == cachedText }
                return false
            }
        }, "Paused connect should still apply cached timeline state")

        streams.yield(index: 0, message: .connected(
            session: makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy)
        ))
        #expect(await waitForMainActorCondition {
            manager.reducer.items.contains { item in
                if case .assistantMessage(_, let text, _) = item { return text == historyText }
                return false
            }
        }, "Paused connect should still apply authoritative history")

        streams.yield(index: 0, message: .textDelta(delta: "LIVE_WHILE_PAUSED"))
        try? await Task.sleep(for: .milliseconds(80))
        #expect(!manager.reducer.items.contains { item in
            if case .assistantMessage(_, let text, _) = item {
                return text.contains("LIVE_WHILE_PAUSED")
            }
            return false
        }, "Live deltas must remain unpublished while paused")
        #expect(!manager.coalescer.needsPresentationTraceReload)

        #expect(!manager.coalescer.resume())
        #expect(await waitForMainActorCondition {
            manager.reducer.items.contains { item in
                if case .assistantMessage(_, let text, _) = item {
                    return text.contains("LIVE_WHILE_PAUSED")
                }
                return false
            }
        })

        streams.finish(index: 0)
        await connectTask.value
        // The model preload is the connection's own, started by the connected message, and it is the one
        // request this connect adds beyond history. Wait for it while TestURLProtocol still answers
        // /models: the double hands a request to its handler only when URLSession starts it, which can
        // land well after the test's own work. `cleanup()` cancels the preload and drops the handle, so a
        // wait placed after it covers nothing and leaves the request to reach a handler nobody owns.
        let modelPrefetch = connection.chatState.modelPrefetchTask
        #expect(modelPrefetch != nil, "The connected message should start the connection's model preload")
        await modelPrefetch?.value
        manager.cleanup()
    }

    @Test func historyJumpAppliesReducerWhilePresentationPaused() async throws {
        defer { TestURLProtocol.handler = nil }

        let sessionId = "paused-trace-page-\(UUID().uuidString)"
        let workspaceId = "w1"
        let session = makeTestSession(id: sessionId, workspaceId: workspaceId, status: .ready)
        let currentTrace = [makeTraceEvent(id: "current", text: "current page")]
        let olderTrace = [makeTraceEvent(id: "older", type: .user, text: "older page")]
        let initialPage = TracePageMetadata(
            hasOlder: true,
            olderCursor: "older-cursor",
            traceVersion: "v1",
            previewBytes: 4_096,
            staleCursor: false
        )
        let olderPage = TracePageMetadata(
            hasOlder: false,
            olderCursor: nil,
            traceVersion: "v1",
            previewBytes: 4_096,
            staleCursor: false
        )
        let metrics = TracePageMetrics(
            rawEntryCount: 1,
            traceEventCount: 1,
            selectedRawEntryCount: 1,
            jsonlBytes: 1,
            scannedBytes: 1,
            readMs: 0,
            parseMs: 0,
            selectMs: 0,
            formatMs: 0,
            previewMs: 0
        )
        struct TracePagePayload: Encodable {
            let session: Session
            let trace: [TraceEvent]
            let page: TracePageMetadata
            let metrics: TracePageMetrics
        }
        let encodedInitial = try JSONEncoder().encode(
            TracePagePayload(session: session, trace: currentTrace, page: initialPage, metrics: metrics)
        )
        let encodedOlder = try JSONEncoder().encode(
            TracePagePayload(session: session, trace: olderTrace, page: olderPage, metrics: metrics)
        )
        let initialResponse = (try #require(HTTPURLResponse(
            url: URL(string: "http://localhost:7749")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )))
        TestURLProtocol.handler = { request in
            #expect(request.url?.path == "/workspaces/\(workspaceId)/sessions/\(sessionId)/trace-page")
            if request.url?.query?.contains("cursor=older-cursor") == true {
                return (encodedOlder, initialResponse)
            }
            return (encodedInitial, initialResponse)
        }

        let manager = ChatSessionManager(sessionId: sessionId)
        let connection = ServerConnection()
        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "localhost", scheme: "http"))
        let sessionStore = SessionStore()
        sessionStore.upsert(session)

        #expect(await manager.forceHistoryReload(connection: connection, sessionStore: sessionStore))
        manager.coalescer.pause()

        let loaded = await manager.loadOlderHistory(
            through: "older",
            connection: connection,
            sessionStore: sessionStore
        )

        #expect(loaded == .reached)
        #expect(manager.coalescer.isPresentationPaused)
        #expect(!manager.coalescer.needsPresentationTraceReload)
        #expect(manager.reducer.items.contains { $0.id == "older" })
    }

    @Test func resumeAfterOverflowAutomaticallyRetriesFailedHistoryReload() async {
        let sessionId = "overflow-retry-\(UUID().uuidString)"
        let session = makeTestSession(id: sessionId, workspaceId: "w1", status: .busy)
        let history = FakeChatSessionHistory()
        // The second load (the first overflow reload) fails; the others succeed.
        var loads = 0
        history.latestTrace = {
            loads += 1
            if loads == 2 { throw URLError(.timedOut) }
            return ChatSessionTraceSnapshot(session: session, trace: [], page: nil)
        }
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history, focusedStreamPort: focused)
        manager._presentationReloadRetryDelayForTesting = .milliseconds(20)

        let connection = ServerConnection()
        let sessionStore = SessionStore()
        sessionStore.upsert(makeTestSession(id: sessionId, status: .busy))

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, status: .busy)))
        #expect(await waitForMainActorCondition { manager.entryState == .streaming })
        #expect(await waitForMainActorCondition { history.latestTraceFetches == 1 })

        manager.coalescer.pause()
        // Exceed the paused event-count bound so resume requires full reload.
        for _ in 0...512 {
            manager.coalescer.receive(.textDelta(sessionId: sessionId, delta: "x"))
        }
        #expect(manager.coalescer.needsPresentationTraceReload)

        #expect(manager.coalescer.resume())
        manager.reloadTimelineAfterPresentationOverflow(
            connection: connection,
            sessionStore: sessionStore
        )

        #expect(await waitForMainActorCondition { history.latestTraceFetches == 2 })
        #expect(
            manager.coalescer.needsPresentationTraceReload,
            "Failed overflow reload must keep the pending reload armed"
        )

        // The production overflow path retries without another scene callback.
        #expect(await waitForMainActorCondition { history.latestTraceFetches == 3 })
        let completed = await waitForMainActorCondition {
            !manager.coalescer.needsPresentationTraceReload
        }
        #expect(completed, "Successful overflow reload must clear the pending reload arm")
        #expect(!manager.coalescer.resume())

        streams.finish(index: 0)
        await connectTask.value
        manager.cleanup()
    }

    @Test func overflowHistoryRetryStopsAtBoundAndCancelsWithLifecycle() async {
        let history = FakeChatSessionHistory()
        history.latestTrace = { throw URLError(.timedOut) }
        let manager = ChatSessionManager(
            sessionId: "overflow-retry-bound-\(UUID().uuidString)",
            workspaceIdHint: "w1",
            historyPort: history
        )
        manager._presentationReloadRetryDelayForTesting = .milliseconds(20)

        let connection = ServerConnection()
        let sessionStore = SessionStore()
        manager.coalescer.pause()
        manager.coalescer.markPresentationNeedsTraceReload()
        #expect(manager.coalescer.resume())
        manager.reloadTimelineAfterPresentationOverflow(
            connection: connection,
            sessionStore: sessionStore
        )

        #expect(await waitForMainActorCondition { history.latestTraceFetches == 3 })
        try? await Task.sleep(for: .milliseconds(80))
        #expect(history.latestTraceFetches == 3, "Overflow repair must use a bounded retry policy")

        manager._presentationReloadRetryDelayForTesting = .milliseconds(200)
        manager.coalescer.pause()
        manager.coalescer.markPresentationNeedsTraceReload()
        #expect(manager.coalescer.resume())
        manager.reloadTimelineAfterPresentationOverflow(
            connection: connection,
            sessionStore: sessionStore
        )
        #expect(await waitForMainActorCondition(timeout: .milliseconds(500)) { history.latestTraceFetches == 4 })
        manager.cleanup()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(history.latestTraceFetches == 4, "Cleanup must cancel a pending overflow retry")
    }

    @Test func pausedToolStartUpdateResumeSetsToolStartTimeWithoutReload() {
        let manager = ChatSessionManager(sessionId: "pause-tool-start-\(UUID().uuidString)")

        manager.coalescer.pause()
        manager.coalescer.receive(.toolStart(
            sessionId: manager.sessionId,
            toolEventId: "tool-1",
            tool: "bash",
            args: ["command": "echo hi"]
        ))
        manager.coalescer.receive(.toolUpdate(
            sessionId: manager.sessionId,
            toolEventId: "tool-1",
            tool: "bash",
            args: ["command": "echo hello"]
        ))

        #expect(!manager.coalescer.resume())
        #expect(manager.reducer.toolStartTime(for: "tool-1") != nil)
    }

    // MARK: - Older history while live

    /// A busy session's manager on a scripted 60-event trace, its latest 10 loaded,
    /// with an optimistic prompt and a streaming answer after them.
    private struct LivePagingHarness {
        let manager: ChatSessionManager
        let history: ScriptedTraceHistory
        let connection: ServerConnection
        let liveIDs: [String]
    }

    /// The newest 10 of `eventCount` events loaded, then a prompt and a streaming answer.
    private func makeLivePagingHarness(eventCount: Int = 60) async throws -> LivePagingHarness {
        let sessionId = "live-paging-\(UUID().uuidString)"
        let session = makeTestSession(id: sessionId, workspaceId: "w1", status: .busy)
        let history = ScriptedTraceHistory(session: session, events: (0..<eventCount).map { index in
            makeTraceEvent(
                id: "e\(index)",
                type: index.isMultiple(of: 2) ? .user : .assistant,
                text: "event \(index)"
            )
        })
        let connection = ServerConnection()
        connection.sessionStore.upsert(session)
        let adapter = IOSChatSessionRuntimeAdapter()
        adapter.bind(connection: connection, sessionStore: connection.sessionStore)
        let manager = ChatSessionManager(
            sessionId: sessionId,
            routeScope: .workspace("w1"),
            historyPort: history,
            focusedStreamPort: adapter,
            effectsStatePort: adapter,
            reducer: TimelineReducer(),
            coalescer: DeltaCoalescer()
        )
        #expect(await manager.forceHistoryReload())
        #expect(manager.reducer.items.map(\.id) == (eventCount - 10..<eventCount).map { "e\($0)" })

        let promptID = manager.reducer.appendUserMessage("next")
        manager.reducer.processBatch([
            .agentStart(sessionId: sessionId),
            .textDelta(sessionId: sessionId, delta: "streaming"),
        ])
        let streamingID = try #require(manager.reducer.streamingAssistantID)
        return LivePagingHarness(manager: manager, history: history, connection: connection, liveIDs: [promptID, streamingID])
    }

    @Test func olderHistoryPageLoadsAfterLiveEventsAndKeepsLiveRows() async throws {
        let harness = try await makeLivePagingHarness()
        let manager = harness.manager
        let connection = harness.connection
        let liveIDs = harness.liveIDs
        defer { manager.cleanup(); connection.disconnectStream() }

        #expect(manager.hasOlderTracePage)
        #expect(await manager.loadOlderTracePage())

        #expect(manager.reducer.items.map(\.id) == (40..<60).map { "e\($0)" } + liveIDs)
        manager.reducer.processBatch([.textDelta(sessionId: manager.sessionId, delta: " on")])
        guard case .assistantMessage(liveIDs[1], let text, _) = manager.reducer.items.last else {
            Issue.record("The streaming answer must stay the last row")
            return
        }
        #expect(text == "streaming on")
    }

    @Test func outlineJumpPagesBackContiguouslyAndKeepsTheBeginningReachable() async throws {
        let harness = try await makeLivePagingHarness()
        let manager = harness.manager
        let history = harness.history
        let connection = harness.connection
        let liveIDs = harness.liveIDs
        defer { manager.cleanup(); connection.disconnectStream() }

        // Several pages older than the loaded range (the server caps each page at 15).
        #expect(await manager.loadOlderHistory(through: "e7") == .reached)
        #expect(manager.reducer.items.map(\.id) == (5..<60).map { "e\($0)" } + liveIDs)
        #expect(history.requestedCursors == ["c50", "c35", "c20"])

        // Scrolling up afterwards still reaches the first entry, with no gap or repeat.
        #expect(manager.hasOlderTracePage)
        #expect(await manager.loadOlderTracePage())
        #expect(!manager.hasOlderTracePage)
        #expect(!(await manager.loadOlderTracePage()))
        #expect(manager.reducer.items.map(\.id) == (0..<60).map { "e\($0)" } + liveIDs)
    }

    @Test func outlineJumpDuringAScrollLoadWaitsForThatPageAndLands() async throws {
        let harness = try await makeLivePagingHarness()
        let manager = harness.manager
        let history = harness.history
        let connection = harness.connection
        let liveIDs = harness.liveIDs
        defer { manager.cleanup(); connection.disconnectStream() }

        history.holdsNextOlderPage = true
        let scroll = Task { await manager.loadOlderTracePage() }
        for _ in 0..<100 where history.requestedCursors.isEmpty { await Task.yield() }
        // The jump arrives while the scroll's page is still loading.
        let jump = Task { await manager.loadOlderHistory(through: "e7") }
        for _ in 0..<10 { await Task.yield() }
        history.releaseHeldPage()

        #expect(await scroll.value)
        #expect(await jump.value == .reached)
        #expect(history.requestedCursors == ["c50", "c40", "c25", "c10"])
        #expect(manager.reducer.items.map(\.id) == (0..<60).map { "e\($0)" } + liveIDs)
    }

    /// The outline lists the whole session, so a jump to its first row pages back through
    /// all of it, however many pages that takes (a long chat is thousands of entries).
    @Test func outlineJumpReachesTheFirstEntryOfAVeryLongSession() async throws {
        // 600 events at 15 a page: 40 pages back to the first.
        let harness = try await makeLivePagingHarness(eventCount: 600)
        let manager = harness.manager
        defer { manager.cleanup(); harness.connection.disconnectStream() }

        #expect(await manager.loadOlderHistory(through: "e0") == .reached)
        #expect(manager.reducer.items.map(\.id) == (0..<600).map { "e\($0)" } + harness.liveIDs)
        #expect(harness.history.requestedCursors.count == 40)

        // With everything loaded, an entry that is not in it says so.
        #expect(await manager.loadOlderHistory(through: "gone") == .notInHistory)
    }

    /// A page the server does not deliver ends the jump as a failure the chat reports,
    /// not as a missing entry.
    @Test func outlineJumpWhosePageFailsIsAFailure() async throws {
        let harness = try await makeLivePagingHarness()
        let manager = harness.manager
        defer { manager.cleanup(); harness.connection.disconnectStream() }

        harness.history.failsOlderPages = true
        #expect(await manager.loadOlderHistory(through: "e7") == .failed)
        harness.history.failsOlderPages = false
        #expect(await manager.loadOlderHistory(through: "e7") == .reached)
    }

    // MARK: - Helpers

    private func makeTraceEvent(
        id: String,
        type: TraceEventType = .assistant,
        text: String = "offline snapshot",
        timestamp: String = "2026-02-11T00:00:00Z",
        tool: String? = nil
    ) -> TraceEvent {
        TraceEvent(
            id: id,
            type: type,
            timestamp: timestamp,
            text: text,
            tool: tool,
            args: nil,
            output: nil,
            toolCallId: nil,
            toolName: nil,
            isError: nil,
            thinking: nil
        )
    }

    // MARK: - WSS Connect Dispatch Lag

    /// Reproduces the ~8s `session_loop_dispatch` lag observed in production.
    ///
    /// Root cause: `streamSession()` used to block on connection setup + queue sync
    /// while `.connected` sat buffered in the per-session AsyncStream. The session
    /// loop in `ChatSessionManager.connect()` can't consume until `streamSession()`
    /// returns.
    ///
    /// This test verifies that `.connected` is processed promptly after the stream
    /// starts, rather than being delayed by upstream blocking.
    @Test func connectedMessageIsProcessedWithoutExcessiveDispatchLag() async {
        let sessionId = "dispatch-lag-test"
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: FakeChatSessionHistory(), focusedStreamPort: focused)

        let connection = ServerConnection()
        _ = await configureTestConnection(connection, credentials: makeTestCredentials())

        let sessionStore = SessionStore()

        let connectStartMs = Date.nowMs()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        // Wait for stream to be created
        #expect(await streams.waitForCreated(1))

        // Yield .connected with inbound meta (simulating WS receive)
        let connectedYieldMs = Date.nowMs()
        focused.consumeInboundMeta = {
            WebSocketClient.InboundMeta(seq: nil, currentSeq: 0, receivedAtMs: connectedYieldMs)
        }
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId)))

        // Wait for streaming state
        let reachedStreaming = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { manager.entryState == .streaming }
        }
        let streamingReachedMs = Date.nowMs()
        let dispatchLagMs = streamingReachedMs - connectedYieldMs
        let totalMs = streamingReachedMs - connectStartMs

        #expect(reachedStreaming, "Should reach .streaming state")

        // The dispatch lag from connected-yield to streaming-state should be well under 1s.
        // With test seams (no real WS), it should be near-instant.
        #expect(dispatchLagMs < 500, "Dispatch lag was \(dispatchLagMs)ms — connected message should be processed promptly")
        #expect(totalMs < 2_000, "Total connect time was \(totalMs)ms — should be fast with scripted stream")

        streams.finish(index: 0)
        await connectTask.value
        manager.cleanup()
    }

    // MARK: - Meta race regression: nil currentSeq preserves history reload

    /// Regression test for the blank timeline bug.
    ///
    /// When the stream metadata race drops `currentSeq`, catch-up is skipped.
    /// The safety net is that the pending
    /// history reload stays alive. This test ensures that safety net holds:
    /// nil `currentSeq` → history reload preserved → timeline populated.
    @Test func nilCurrentSeqPreservesHistoryReloadAsSafetyNet() async {
        let sessionId = "meta-race-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(session: makeTestSession(id: sessionId, workspaceId: "w1"))
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history, focusedStreamPort: focused)

        // Simulate the old race: inboundMeta has nil currentSeq.
        focused.consumeInboundMeta = {
            WebSocketClient.InboundMeta(seq: nil, currentSeq: nil)
        }

        // Catch-up should NOT be called — verify via absence of call.
        history.catchUp = { _ in
            ChatSessionCatchUpResponse(
                events: [],
                currentSeq: 0,
                session: makeTestSession(id: sessionId),
                catchUpComplete: true
            )
        }

        let connection = ServerConnection()
        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))

        // Deliver .connected with nil currentSeq (the race scenario).
        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId, status: .ready)))

        // History reload should complete (not be cancelled).
        #expect(
            await waitForMainActorCondition { history.latestTraceFetches == 1 },
            "Nil currentSeq must preserve history reload as safety net"
        )
        #expect(history.catchUpRequests.isEmpty, "Catch-up should not run when currentSeq is nil")
        let reachedStreaming = await waitForMainActorCondition {
            manager.entryState == .streaming
        }
        #expect(reachedStreaming, "Connected stream should enter streaming after the history reload safety net completes")

        streams.finish(index: 0)
        await connectTask.value
    }

    /// Complement of the nil-meta test: when `currentSeq` is available (the
    /// fix working), catch-up runs and the slow history reload is cancelled.
    /// This validates that the pre-track fix provides the fast path.
    /// First connect seeds seq from the server's currentSeq. History reload
    /// runs independently and is never cancelled by the seq seeding.
    @Test func availableCurrentSeqSeedsSeqAndHistoryReloadCompletes() async {
        let sessionId = "meta-fixed-\(UUID().uuidString)"
        let history = FakeChatSessionHistory()
        history.serveLatestTrace(session: makeTestSession(id: sessionId, workspaceId: "w1"))
        let streams = ScriptedStreamFactory()
        let focused = ScriptedFocusedStreamPort(streamSession: { _ in streams.makeStream() })
        let manager = ChatSessionManager(sessionId: sessionId, workspaceIdHint: "w1", historyPort: history, focusedStreamPort: focused)

        var inboundMetaQueue: [WebSocketClient.InboundMeta?] = [
            .init(seq: nil, currentSeq: 10),
        ]
        focused.consumeInboundMeta = {
            guard !inboundMetaQueue.isEmpty else { return nil }
            return inboundMetaQueue.removeFirst()
        }

        let connection = ServerConnection()
        let sessionStore = SessionStore()

        let connectTask = Task { @MainActor in
            await manager.connect(connection: connection, sessionStore: sessionStore)
        }

        #expect(await streams.waitForCreated(1))
        try? await Task.sleep(for: .milliseconds(50))

        streams.yield(index: 0, message: .connected(session: makeTestSession(id: sessionId)))
        try? await Task.sleep(for: .milliseconds(200))

        #expect(history.latestTraceFetches == 1, "History reload must complete on first connect")
        #expect(UserDefaults.standard.integer(forKey: "chat.lastSeenSeq.\(sessionId)") == 10)
        #expect(manager.entryState == .streaming)

        streams.finish(index: 0)
        await connectTask.value
    }
}

/// Trace history paged by cursor like the server: `c<n>` asks for the events before
/// event `n`, newest first, at most 15 per page whatever the requested size.
@MainActor
private final class ScriptedTraceHistory: ChatSessionHistoryPort {
    let session: Session
    let events: [TraceEvent]
    private(set) var requestedCursors: [String] = []
    /// When set, the next older page waits for `releaseHeldPage()`.
    var holdsNextOlderPage = false
    /// When set, every older page fails as a refused request does.
    var failsOlderPages = false
    private var heldPage: CheckedContinuation<Void, Never>?
    var canFetchRemoteHistory: Bool { true }

    func releaseHeldPage() {
        heldPage?.resume()
        heldPage = nil
    }
    var canFetchCatchUp: Bool { false }

    init(session: Session, events: [TraceEvent]) {
        self.session = session
        self.events = events
    }

    func loadCachedTrace(sessionId: String) async -> ChatSessionCachedTrace? { nil }
    func saveCachedTrace(sessionId: String, events: [TraceEvent], page: TracePageMetadata?) async {}

    func fetchLatestTrace(scope: SessionRouteScope, sessionId: String, previewBytes: Int) async throws -> ChatSessionTraceSnapshot {
        page(before: events.count, size: 10)
    }

    func fetchOlderTracePage(
        scope: SessionRouteScope,
        sessionId: String,
        cursor: String,
        targetEvents: Int?,
        previewBytes: Int
    ) async throws -> ChatSessionTraceSnapshot {
        requestedCursors.append(cursor)
        if failsOlderPages { throw URLError(.badServerResponse) }
        if holdsNextOlderPage {
            holdsNextOlderPage = false
            await withCheckedContinuation { heldPage = $0 }
        }
        let end = try #require(Int(cursor.dropFirst()))
        return page(before: end, size: min(targetEvents ?? 10, 15))
    }

    func fetchCatchUp(scope: SessionRouteScope, sessionId: String, since: Int) async throws -> ChatSessionCatchUpResponse {
        throw URLError(.unsupportedURL)
    }

    private func page(before end: Int, size: Int) -> ChatSessionTraceSnapshot {
        let start = max(0, end - size)
        return ChatSessionTraceSnapshot(
            session: session,
            trace: Array(events[start..<end]),
            page: TracePageMetadata(
                hasOlder: start > 0,
                olderCursor: start > 0 ? "c\(start)" : nil,
                traceVersion: "v1",
                previewBytes: 4_096,
                staleCursor: false
            )
        )
    }
}

private actor StateSyncCounter {
    private var value = 0

    func record(message: ClientMessage) {
        if case .getState = message {
            value += 1
        }
    }

    func count() -> Int {
        value
    }
}
