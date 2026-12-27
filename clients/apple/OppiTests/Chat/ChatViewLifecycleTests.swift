import SwiftUI
import Testing
import UIKit
@testable import Oppi

@Suite("Chat screen lifecycle")
@MainActor
struct ChatViewLifecycleTests {
    @Test func inactiveAndBackgroundPauseTimelinePresentation() {
        #expect(ChatViewController.shouldPauseTimelinePresentation(for: .inactive))
        #expect(ChatViewController.shouldPauseTimelinePresentation(for: .background))
        #expect(!ChatViewController.shouldPauseTimelinePresentation(for: .active))
    }

    @Test func onAppearPreparesSessionReentryBeforeAsyncConnectLoop() async {
        let parentId = "parent-\(UUID().uuidString)"
        let childId = "child-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: childId)

        connection.sessionStore.upsert(makeTestSession(id: parentId, status: .ready))

        // Simulate the session having been torn down during navigation.
        connection.disconnectSession()
        connection.wsClient?._setStatusForTesting(.disconnected)
        connection.streamConsumptionTask = nil

        #expect(connection.focusedSessionId == nil)

        var preparedSessionIds: [String] = []
        connection._onPrepareForSessionReentryForTesting = { sessionId in
            preparedSessionIds.append(sessionId)
        }

        let host = makeHost(connection: connection, sessionId: parentId)

        let prepared = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { preparedSessionIds == [parentId] }
        }

        #expect(prepared, "Expected ChatViewController.onAppear to prepare session re-entry")
        #expect(connection.focusedSessionId == parentId)

        host.teardown()
        connection.disconnectSession()
        connection.disconnectStream()
    }

    @Test func chatLoadsFileIndexForItsSession() async {
        let sessionId = "chat-files-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "w1", status: .ready))

        let host = makeHost(connection: connection, sessionId: sessionId)

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            connection.fileIndexStore.sessionId == sessionId
                && connection.fileIndexStore.workspaceId == "w1"
        })
        host.teardown()
        connection.disconnectSession()
        connection.disconnectStream()
    }

    @Test func stoppedSessionBecomingBusyReconnectsFocusedStream() async {
        let sessionId = "parent-\(UUID().uuidString)"
        let workspaceId = "w1"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.setSplitStreamCapabilitiesForTesting(sessionStream: true)
        connection.sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: nil, status: .stopped))
        connection.disconnectSession()
        connection.wsClient?._setStatusForTesting(.disconnected)
        connection.streamConsumptionTask = nil

        let frames = ScriptedFrameStreamFactory()
        connection._connectStreamForTesting = { [weak connection] in
            connection?.wsClient?._setStatusForTesting(.connected)
            return frames.makeStream()
        }

        let host = makeHost(connection: connection, sessionId: sessionId)

        let enteredStoppedSession = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run {
                connection.sessionStore.activeSessionId == sessionId
                    && connection.focusedSessionId == sessionId
                    && frames.streamsCreated == 0
            }
        }
        #expect(enteredStoppedSession, "Stopped re-entry should focus the session without opening a WebSocket")
        try? await Task.sleep(for: .milliseconds(100))
        #expect(frames.streamsCreated == 0, "The stopped-session connect path must settle without subscribing")

        connection.sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy))

        #expect(await frames.waitForCreated(1, timeoutMs: 1_000),
                "When a visible stopped session becomes busy externally, ChatViewController should reconnect so live parent output is subscribed")

        frames.finish(index: 0)
        host.teardown()
        connection.disconnectStream()
    }

    /// The server of an open chat is paired again and does not answer at first. The chat keeps its
    /// connection, so its stream opens again once the server answers the new device.
    @Test func anOpenChatGoesOnAfterItsServerIsPairedAgainWhileOutOfReach() async throws {
        let scope = TestURLProtocol.routeScope { try mockJSONResponse(status: 404, json: "{}", for: $0) }
        defer { scope.end() }
        let serverId = "sha256:chat-repair"
        func server(device: String) throws -> PairedServer {
            try #require(PairedServer(from: ServerCredentials(
                host: "studio.example.test", port: 7749, token: "", name: "Studio", scheme: .https, serverFingerprint: serverId,
                deviceCredential: DeviceCredential(
                    deviceId: device, accessToken: "at_\(device)", expiresAt: 4_102_444_800_000, refreshChallenge: nil
                )
            ), sortOrder: 0))
        }
        let store = ServerStore(loadServers: { .init(records: [], unreadableIds: []) }, saveServer: { _, _ in })
        store.load()
        let coordinator = ConnectionCoordinator(serverStore: store)
        coordinator.networkPathType = { "wifi" }
        coordinator._initialLANEndpointForTesting = { _ in nil }
        coordinator._apiClientFactoryForTesting = { _, _ in makeTestURLProtocolClient() }
        coordinator._serverInfoBootstrapForTesting = { _, _ in makeTestServerInfo() }
        let clock = ManualRetryClock()
        coordinator.initialSetupRetrySleep = { try await clock.sleep($0) }
        coordinator.sceneDidBecomeActive()
        let attempt = coordinator.beginPairingAttempt
        #expect(await coordinator.addEnrolledServer(try server(device: "old"), attempt: attempt()) == .selected)

        let connection = try #require(coordinator.connection(for: serverId))
        let sessionId = "session-\(UUID().uuidString)"
        let session = makeTestSession(id: sessionId, workspaceId: "w1", status: .busy)
        connection.sessionStore.upsert(session)
        let frames = ScriptedFrameStreamFactory()
        connection._connectStreamForTesting = { [weak connection] in
            connection?.wsClient?._setStatusForTesting(.connected)
            return frames.makeStream()
        }
        let host = makeHost(connection: connection, sessionId: sessionId)
        #expect(await frames.waitForCreated(1, timeoutMs: 3_000))
        frames.yield(index: 0, event: StreamFrameEvent(sessionId: sessionId, message: .connected(session: session), meta: nil))
        let chat = try #require(host.controller)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { chat.sessionManager.entryState == .streaming })

        coordinator._serverInfoBootstrapForTesting = { _, _ in throw URLError(.timedOut) }
        #expect(await coordinator.addEnrolledServer(try server(device: "new"), attempt: attempt()) == .selected)
        coordinator._serverInfoBootstrapForTesting = { _, _ in makeTestServerInfo() }
        #expect(await clock.waitForSleepers(1))
        await clock.fire()

        #expect(await frames.waitForCreated(2, timeoutMs: 15_000), "the open chat opens its stream again")
        frames.yield(index: 1, event: StreamFrameEvent(sessionId: sessionId, message: .connected(session: session), meta: nil))
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { chat.sessionManager.entryState == .streaming })
        #expect(chat.connection.credentials?.deviceCredential?.deviceId == "new")

        coordinator.sceneDidResignActive()
        frames.finish(index: 0)
        frames.finish(index: 1)
        host.teardown()
        connection.disconnectStream()
        connection.disconnectAppEventStream()
        _ = await scope.settle()
    }

    /// An already-busy session is busy on its first layout, before it appears: the
    /// runtime is bound to the app's store when the chat is built, so the composer
    /// offers Stop and the timeline shows the working row from the first frame. The
    /// session status stays an Observation dependency after that.
    @Test func alreadyBusySessionShowsStopAndWorkingRowFromTheFirstLayout() async throws {
        let sessionId = "session-\(UUID().uuidString)"
        let workspaceId = "w1"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.setSplitStreamCapabilitiesForTesting(sessionStream: true)
        connection.sessionStore.upsert(
            makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy)
        )
        let frames = ScriptedFrameStreamFactory()
        connection._connectStreamForTesting = { [weak connection] in
            connection?.wsClient?._setStatusForTesting(.connected)
            return frames.makeStream()
        }

        let chat = ChatViewController(
            sessionId: sessionId,
            connection: connection,
            navigation: SceneNavigation(),
            historyPort: FakeChatSessionHistory()
        )
        chat.loadViewIfNeeded()

        #expect(!chat.sessionManager.hasAppeared, "The busy read must not wait for appearance")
        #expect(
            chat.sessionManager.isBusy,
            "A session the server already reports busy read as idle before the chat appeared"
        )

        // The chat's leaves and timeline need the app root; a window in the app's
        // scene runs `updateProperties()` for the stores the screen reads.
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = makeTestAppRoot()
        window.rootViewController = chat
        window.makeKeyAndVisible()
        chat.view.setNeedsLayout()
        chat.view.layoutIfNeeded()
        defer {
            window.rootViewController = UIViewController()
            window.isHidden = true
            chat.sessionManager.cleanup()
            frames.finish(index: 0)
            connection.disconnectStream()
        }

        let collectionView = try #require(chat.timelineView)
        let coordinator = try #require(collectionView.delegate as? ChatTimelineController)
        #expect(await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in
            coordinator.currentIDs.contains(ChatTimelineController.workingIndicatorID)
        }, "The busy session never showed its working row")
        #expect(
            timelineAllViews(in: chat.view).contains { $0.accessibilityIdentifier == "chat.stop" },
            "The composer offered Send instead of Stop for a session that was already busy"
        )

        // Not a value read once at bind time: the status itself is observed.
        connection.sessionStore.upsert(
            makeTestSession(id: sessionId, workspaceId: workspaceId, status: .ready)
        )
        #expect(await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in
            !coordinator.isTimelineBusy
        }, "The timeline did not follow the session status to idle")
        #expect(await waitForMainActorCondition {
            timelineAllViews(in: chat.view).contains { $0.accessibilityIdentifier == "chat.send" }
        }, "The composer did not return to Send when the run ended")
    }

    @Test func onDisappearWithoutPlaybackDisconnectsFocusedSession() async {
        let sessionId = "session-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.sessionStore.upsert(makeTestSession(id: sessionId, status: .ready))

        let host = makeHost(connection: connection, sessionId: sessionId)

        let appeared = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { connection.focusedSessionId == sessionId }
        }
        #expect(appeared)

        host.hide()

        let disconnected = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { connection.focusedSessionId == nil }
        }
        #expect(disconnected)

        host.teardown()
        connection.disconnectStream()
    }

    @Test func coveredNavigationPushRetainsFocusedSession() async {
        let sessionId = "session-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.sessionStore.upsert(makeTestSession(id: sessionId, status: .ready))

        let appNavigation = SceneNavigation()
        appNavigation.open(.chat(WorkspaceSessionNavTarget(
                serverId: connection.currentServerId ?? "server-1",
                sessionId: sessionId
            )))
        let (host, stack) = makeStackedHost(
            connection: connection,
            sessionId: sessionId,
            appNavigation: appNavigation
        )

        let appeared = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { connection.focusedSessionId == sessionId }
        }
        #expect(appeared)

        let reader = ChatReaderNavTarget(id: UUID())
        appNavigation.open(.page(.chatReader(reader)))
        #expect(appNavigation.isCoveringChat(sessionId: sessionId))

        stack.pushViewController(UIViewController(), animated: false)
        stack.view.layoutIfNeeded()
        #expect(host.controller?.viewIfLoaded?.window == nil, "Covered-alive proof requires the chat to leave the window")

        let retained = await waitForMainActorConditionToStayTrue(for: .milliseconds(120)) {
            connection.focusedSessionId == sessionId
        }
        #expect(
            retained,
            "Covered ChatViewController must stay alive under a real reader push"
        )

        host.teardown()
        connection.disconnectStream()
    }

    /// AVKit full screen from an inline video is a full-screen modal over the
    /// stack. Leaving the chat there dropped its stream; the reconnect on
    /// return reloaded history and the reconfigured reply row tore down the
    /// player that had just come back from full screen.
    @Test func inlineVideoFullScreenRetainsFocusedSession() async {
        let sessionId = "session-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.sessionStore.upsert(makeTestSession(id: sessionId, status: .ready))

        let appNavigation = SceneNavigation()
        appNavigation.open(.chat(WorkspaceSessionNavTarget(
                serverId: connection.currentServerId ?? "server-1",
                sessionId: sessionId
            )))
        let (host, stack) = makeStackedHost(
            connection: connection,
            sessionId: sessionId,
            appNavigation: appNavigation
        )

        let appeared = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { connection.focusedSessionId == sessionId }
        }
        #expect(appeared)

        // The inline player's full-screen begin, then AVKit's modal.
        appNavigation.beginMediaOverlay(activeServerId: connection.currentServerId)
        let fullScreen = UIViewController()
        fullScreen.modalPresentationStyle = .fullScreen
        stack.present(fullScreen, animated: false)
        let covered = await waitForMainActorCondition {
            host.controller?.viewIfLoaded?.window == nil
        }
        #expect(covered, "Full-screen proof requires the chat to leave the window")

        let retained = await waitForMainActorConditionToStayTrue(for: .milliseconds(120)) {
            connection.focusedSessionId == sessionId
        }
        #expect(retained, "Inline video full screen must not end the chat's session stream")

        stack.dismiss(animated: false)
        appNavigation.endMediaOverlay(currentServerId: connection.currentServerId)
        host.teardown()
        connection.disconnectStream()
    }

    /// The full-screen flag keeps a covered chat on screen, but popping the
    /// chat while it is set is still leaving: a flag that outlives its full
    /// screen must not keep a closed chat's stream.
    @Test func poppingTheChatDuringFullScreenReleasesFocusedSession() async {
        let sessionId = "session-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.sessionStore.upsert(makeTestSession(id: sessionId, status: .ready))

        let appNavigation = SceneNavigation()
        let chat = makeChat(connection: connection, sessionId: sessionId, appNavigation: appNavigation)
        let stack = UINavigationController(rootViewController: UIViewController())
        stack.pushViewController(chat, animated: false)
        let host = show(chat, in: stack)

        let appeared = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { connection.focusedSessionId == sessionId }
        }
        #expect(appeared)

        appNavigation.beginMediaOverlay(activeServerId: connection.currentServerId)
        stack.popViewController(animated: false)
        stack.view.layoutIfNeeded()

        let released = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { connection.focusedSessionId == nil }
        }
        #expect(released, "A popped chat must end its session stream even while the full-screen flag is set")

        // Alive until here, so the release came from leaving, not from the
        // freed chat's session lease.
        withExtendedLifetime(chat) {}
        appNavigation.endMediaOverlay(currentServerId: connection.currentServerId)
        host.teardown()
        connection.disconnectStream()
    }

    @Test func destroyingCoveredChatViewDisconnectsFocusedSession() async {
        let sessionId = "session-\(UUID().uuidString)"
        let workspaceId = "w1"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.setSplitStreamCapabilitiesForTesting(sessionStream: true)
        connection.sessionStore.upsert(
            makeTestSession(id: sessionId, workspaceId: workspaceId, status: .ready)
        )

        let frames = ScriptedFrameStreamFactory()
        connection._connectStreamForTesting = { [weak connection] in
            connection?.wsClient?._setStatusForTesting(.connected)
            return frames.makeStream()
        }

        let appNavigation = SceneNavigation()
        appNavigation.open(.chat(WorkspaceSessionNavTarget(
                serverId: connection.currentServerId ?? "server-1",
                sessionId: sessionId,
                workspaceId: workspaceId
            )))
        var host: HostHarness? = makeHost(
            connection: connection,
            sessionId: sessionId,
            appNavigation: appNavigation
        )

        let appeared = await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run {
                connection.focusedSessionId == sessionId && frames.streamsCreated >= 1
            }
        }
        #expect(appeared, "Covered destroy proof needs a live focused stream")

        appNavigation.open(.page(.chatReader(ChatReaderNavTarget(id: UUID()))))
        #expect(appNavigation.isCoveringChat(sessionId: sessionId))

        host?.hide()
        host?.window.rootViewController = nil
        host?.window.isHidden = true
        host = nil
        await Task.yield()

        let disconnected = await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run { connection.focusedSessionId == nil }
        }
        #expect(
            disconnected,
            "Destroying a covered ChatViewController must still release the focused session"
        )

        frames.finish(index: 0)
        connection.disconnectStream()
    }

    @Test func destroyingCoveredStoppedChatViewDisconnectsFocusedSession() async {
        let sessionId = "session-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.setSplitStreamCapabilitiesForTesting(sessionStream: true)
        connection.sessionStore.upsert(makeTestSession(id: sessionId, status: .stopped))
        connection.disconnectSession()
        connection.wsClient?._setStatusForTesting(.disconnected)
        connection.streamConsumptionTask = nil

        var streamsCreated = 0
        connection._connectStreamForTesting = {
            streamsCreated += 1
            return AsyncStream { _ in }
        }

        let appNavigation = SceneNavigation()
        appNavigation.open(.chat(WorkspaceSessionNavTarget(
                serverId: connection.currentServerId ?? "server-1",
                sessionId: sessionId
            )))
        var host: HostHarness? = makeHost(
            connection: connection,
            sessionId: sessionId,
            appNavigation: appNavigation
        )

        let appeared = await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run {
                connection.focusedSessionId == sessionId && streamsCreated == 0
            }
        }
        #expect(appeared, "Stopped re-entry should focus the session without opening a WebSocket")

        appNavigation.open(.page(.chatReader(ChatReaderNavTarget(id: UUID()))))
        #expect(appNavigation.isCoveringChat(sessionId: sessionId))

        host?.hide()
        host?.window.rootViewController = nil
        host?.window.isHidden = true
        host = nil
        await Task.yield()

        let disconnected = await waitForTestCondition(timeoutMs: 1_000) {
            await MainActor.run { connection.focusedSessionId == nil }
        }
        #expect(
            disconnected,
            "Destroying a covered stopped ChatViewController must still release the focused session"
        )
        #expect(streamsCreated == 0, "Stopped covered destroy must not open a stream")

        connection.disconnectStream()
    }

    @Test func onDisappearDoesNotDisconnectPrefocusedNotificationTargetSession() async {
        let previousSessionId = "previous-\(UUID().uuidString)"
        let targetSessionId = "target-\(UUID().uuidString)"
        let workspaceId = "w1"
        let (connection, _) = await makeTestConnection(sessionId: previousSessionId)
        connection.setSplitStreamCapabilitiesForTesting(sessionStream: true)
        connection.sessionStore.upsert(makeTestSession(id: previousSessionId, workspaceId: workspaceId, status: .busy))
        connection.sessionStore.upsert(makeTestSession(id: targetSessionId, workspaceId: workspaceId, status: .busy))

        let host = makeHost(connection: connection, sessionId: previousSessionId)

        let appeared = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { connection.focusedSessionId == previousSessionId }
        }
        #expect(appeared)

        // Regression: notification/deep-link navigation pre-focuses the target
        // before the old chat view disappears. The disappearing old view must
        // not disconnect the newly focused stream.
        connection.prepareForSessionReentry(targetSessionId)
        #expect(connection.focusedSessionId == targetSessionId)

        host.hide()
        try? await Task.sleep(for: .milliseconds(120))

        #expect(
            connection.focusedSessionId == targetSessionId,
            "Old ChatViewController disappearance must not clear the notification target session"
        )

        host.teardown()
        connection.disconnectStream()
    }

    @Test func staleChatViewAppearDoesNotStealNotificationTargetStream() async {
        let staleSessionId = "stale-\(UUID().uuidString)"
        let targetSessionId = "target-\(UUID().uuidString)"
        let workspaceId = "w1"
        let (connection, _) = await makeTestConnection(sessionId: staleSessionId)
        connection.setAPIClientForTesting(nil)
        connection.setSplitStreamCapabilitiesForTesting(sessionStream: true)
        connection.sessionStore.upsert(makeTestSession(id: staleSessionId, workspaceId: workspaceId, status: .busy))
        connection.sessionStore.upsert(makeTestSession(id: targetSessionId, workspaceId: workspaceId, status: .busy))

        var streamConnects = 0
        connection._connectStreamForTesting = {
            streamConnects += 1
            return AsyncStream { _ in }
        }

        // Notification tap binds the target stream before navigation commits.
        await connection.prepareExternalSessionOpen(sessionId: targetSessionId)
        #expect(connection.focusedSessionId == targetSessionId)
        #expect(streamConnects == 1)

        // The previous session's ChatViewController is still mounted and appears again
        // while the tapped session's socket is still connecting.
        let host = makeHost(connection: connection, sessionId: staleSessionId)
        try? await Task.sleep(for: .milliseconds(200))

        #expect(
            connection.focusedSessionId == targetSessionId,
            "A stale ChatViewController appearing must not steal focus from the notification target"
        )
        #expect(
            connection.focusedStreamBinder.streamURL?.path
                == "/workspaces/\(workspaceId)/sessions/\(targetSessionId)/stream"
        )
        #expect(streamConnects == 1, "The notification target's socket must survive the stale appear")

        host.teardown()
        connection.disconnectStream()
    }

    @Test func onDisappearDuringLocalPlaybackDisconnectsFocusedSession() async {
        let sessionId = "session-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.sessionStore.upsert(makeTestSession(id: sessionId, status: .ready))

        let host = makeHost(connection: connection, sessionId: sessionId)

        let appeared = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { connection.focusedSessionId == sessionId }
        }
        #expect(appeared)

        connection.audioPlayer.setSessionContext(makeTestSession(id: sessionId, status: .ready))
        connection.audioPlayer._setPlaybackStateForTesting(playing: "voice-1", loading: nil)
        host.hide()

        let disconnected = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { connection.focusedSessionId == nil }
        }
        #expect(disconnected, "Local playback should not keep session focus/subscription lifecycle pinned")
        #expect(connection.audioPlayer.hasActivePlayback, "Expected local playback to survive ChatViewController disappearance")

        connection.audioPlayer._setPlaybackStateForTesting(playing: nil, loading: nil)

        host.teardown()
        connection.disconnectStream()
    }

    @Test func onDisappearDuringLiveAudioStreamDefersDisconnectUntilStreamDone() async {
        let sessionId = "session-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.sessionStore.upsert(makeTestSession(id: sessionId, status: .ready))

        let host = makeHost(connection: connection, sessionId: sessionId)

        let appeared = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { connection.focusedSessionId == sessionId }
        }
        #expect(appeared)

        connection.audioPlayer._setLiveTransportPlaybackForTesting(sessionID: sessionId)
        host.hide()
        try? await Task.sleep(for: .milliseconds(120))

        #expect(connection.focusedSessionId == sessionId)
        #expect(connection.audioPlayer.hasActiveLiveTransportPlayback)

        connection.audioPlayer._setLiveTransportPlaybackForTesting(sessionID: sessionId, receivedDone: true)

        let disconnected = await waitForTestCondition(timeoutMs: 500) {
            await MainActor.run { connection.focusedSessionId == nil }
        }
        #expect(disconnected, "Expected deferred disconnect after live stream no longer needs transport")

        connection.audioPlayer._setLiveTransportPlaybackForTesting(sessionID: nil)
        host.teardown()
        connection.disconnectStream()
    }

    /// Quick Session sends the new session's first message from its chat. The
    /// server took it, but its ack was slow and the chat was left first. The sent
    /// message must not come back as the session's draft (2026-10-31: the first
    /// prompt of a quick session sat in the composer when the chat was reopened),
    /// and the review comments it carried must not stay staged for the next send.
    @Test func quickSessionMessageSentBeforeLeavingDoesNotComeBackAsDraft() async throws {
        let sessionId = "quick-\(UUID().uuidString)"
        let workspaceId = "w1"
        let message = "Compare how these multiplexers bind agents"

        // A review comment staged on this session rides along with the message.
        let reviewStorageKey = ReviewCommentStore.makeStorageKey(
            prefix: "reviewComments.localDrafts.v1",
            workspaceId: workspaceId,
            sessionId: sessionId
        )
        defer { UserDefaults.standard.removeObject(forKey: reviewStorageKey) }
        let stagedComment = try ReviewCommentStore().create(
            workspaceId: workspaceId,
            sessionId: sessionId,
            body: "Check the pane protocol",
            reference: ReviewCommentReference(
                source: .file, label: nil, path: "README.md", side: nil,
                startLine: 1, endLine: 1, selectedText: nil, languageHint: nil,
                toolCallId: nil, timelineItemId: nil, url: nil
            )
        )

        let connection = ServerConnection()
        await configureTestConnection(connection, credentials: makeTestCredentials(fingerprint: "sha256:draft-lifetime"))
        connection._setActiveSessionIdForTesting(sessionId)
        connection.setSplitStreamCapabilitiesForTesting(sessionStream: true, promptContext: true)
        connection._sendAckTimeoutForTesting = .milliseconds(300)
        connection._turnSendRetryDelayForTesting = .milliseconds(1)
        connection.sessionStore.upsert(
            makeTestSession(id: sessionId, workspaceId: workspaceId, status: .ready)
        )
        let frames = ScriptedFrameStreamFactory()
        connection._connectStreamForTesting = { [weak connection] in
            connection?.wsClient?._setStatusForTesting(.connected)
            return frames.makeStream()
        }
        // The server holds the ack: the prompt frame goes out and nothing answers it.
        var promptsSent = 0
        var sentContext: [PromptContextItem]?
        connection._sendMessageForTesting = { sent in
            if case .prompt(_, _, let context, _, _, _) = sent {
                promptsSent += 1
                sentContext = context
            }
        }

        let draftStore = ComposerDraftStore(
            fileURL: FileManager.default.temporaryDirectory
                .appending(path: "quick-draft-\(UUID().uuidString).json", directoryHint: .notDirectory),
            saveDelay: .seconds(60)
        )
        let appNavigation = SceneNavigation()
        appNavigation.pendingQuickSessionMessage = message
        var chat: ChatViewController? = ChatViewController(
            sessionId: sessionId,
            connection: connection,
            navigation: appNavigation,
            historyPort: FakeChatSessionHistory()
        )
        let host = try #require(chat.map { chat in
            return show(chat, in: chat, appRoot: makeTestAppRoot(composerDraftStore: draftStore))
        })
        let key = try #require(chat?.composerDraftKey)

        #expect(await frames.waitForCreated(1))
        frames.yield(index: 0, event: StreamFrameEvent(
            sessionId: sessionId,
            message: .connected(session: makeTestSession(id: sessionId, workspaceId: workspaceId, status: .ready)),
            meta: nil
        ))
        #expect(
            await waitForMainActorCondition(timeout: .seconds(3)) { promptsSent == 1 },
            "The quick session message was never sent"
        )
        #expect(sentContext?.map(\.note) == [stagedComment.body], "The staged review comment rides with the message")
        #expect(chat?.composerDraftController.text.isEmpty == true, "A dispatched send leaves the field")
        #expect(
            draftStore.record(for: key)?.payload.text == message,
            "Until the ack, the stored draft keeps the message for crash recovery"
        )

        // Leave before the ack. Nothing else holds the chat.
        chat = nil
        host.teardown()
        #expect(
            await waitForMainActorCondition { host.controller == nil },
            "The left chat must go away for this proof"
        )
        // The session's next chat stages a new comment before the ack lands.
        let laterComment = try ReviewCommentStore().create(
            workspaceId: workspaceId,
            sessionId: sessionId,
            body: "Newer comment",
            reference: stagedComment.reference
        )

        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) { draftStore.record(for: key) == nil },
            "A message that left on the wire before the chat closed came back as the session's draft"
        )
        let reopened = ReviewCommentStore()
        reopened.load(workspaceId: workspaceId, sessionId: sessionId)
        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) {
                reopened.load(workspaceId: workspaceId, sessionId: sessionId)
                return !reopened.comments.contains { $0.id == stagedComment.id }
            },
            "A review comment sent before the chat closed stayed staged for the next message"
        )
        #expect(
            reopened.comments.map(\.id) == [laterComment.id],
            "Settling the sent comments must keep one staged after the chat left"
        )
        connection.disconnectStream()
    }

    /// Switching chats mid-take: the take ends as Stop would end it, and its final text
    /// lands in the draft of the chat it was spoken into, not the next chat's.
    @Test func leavingAChatFinishesItsDictationIntoItsOwnDraft() async throws {
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .apple))
        defer { AppPreferences.Voice.setEngineSelection(.init(mode: .remote, onDeviceModel: .apple)) }
        let sessionId = "session-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.sessionStore.upsert(makeTestSession(id: sessionId, status: .ready))
        let voiceSession = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in voiceSession }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess(),
            noticeEnvironment: .neverExpiring,
            showsFinalPassChanges: { true }
        )
        let chat = ChatViewController(
            sessionId: sessionId,
            connection: connection,
            navigation: SceneNavigation(),
            voiceInputManager: manager
        )
        let host = show(chat, in: chat)

        try await chat.composer.startVoice(keyboardLanguage: "en-US", owner: .inlineComposer, baseText: "")
        try #require(manager.isRecording)
        voiceSession.yieldEvent(.replaceFinalTranscript("check Tintarat", committedText: "check Tintarat", activeText: ""))
        #expect(await waitForMainActorCondition { manager.currentTranscript == "check Tintarat" })
        voiceSession.stopHandler = { @MainActor [weak voiceSession] in
            voiceSession?.yieldEvent(.replaceFinalTranscript(
                "check Tintoret", snap: true, committedText: "check Tintoret", activeText: ""
            ))
            voiceSession?.finishEvents()
        }

        host.hide()

        #expect(await waitForMainActorCondition { chat.composerDraftController.text == "check Tintoret" })
        #expect(voiceSession.stopCallCount == 1)
        #expect(voiceSession.cancelCallCount == 0)
        #expect(manager._testState == .idle)
        #expect(chat.model.composerTextBeforeRecording == nil)
        host.teardown()
        connection.disconnectStream()
    }

    /// Closing a chat for good empties the shared media caches it filled. They
    /// outlive the screen and `NSCache` returns their memory only under a
    /// warning, so a media-heavy chat kept the footprint it raised until relaunch.
    @Test func closingAChatEmptiesTheSharedMediaCaches() async throws {
        let sessionId = "session-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.sessionStore.upsert(makeTestSession(id: sessionId, status: .ready))
        let appNavigation = SceneNavigation()
        appNavigation.open(.chat(WorkspaceSessionNavTarget(
                serverId: connection.currentServerId ?? "server-1",
                sessionId: sessionId
            )))
        let media = try await fillChatMedia()
        defer { media.restore() }

        let (host, stack) = makeStackedHost(
            connection: connection,
            sessionId: sessionId,
            appNavigation: appNavigation
        )
        #expect(MarkdownMediaCaches.cachedRaster(for: media.image) != nil)

        // The chat leaves the stack, as a pop or a dismiss removes it.
        stack.setViewControllers([UIViewController()], animated: false)
        #expect(
            await waitForMainActorCondition(timeout: .seconds(3)) { host.controller == nil },
            "The closed chat must go away for this proof"
        )
        // The close body runs on the main actor as the chat deallocates, and a
        // weak reference clears at that start, so wait for the caches instead
        // of reading them one turn after the controller is gone.
        #expect(
            await waitForMainActorCondition(timeout: .seconds(3)) {
                MarkdownMediaCaches.cachedRaster(for: media.image) == nil
                    && InlineVideoStillFrameStore.shared.lastImage(for: media.video, maxPixelSize: media.size) == nil
            },
            "Closing a chat must empty the shared media caches it filled"
        )
        connection.disconnectStream()
    }

    /// A reader pushed over the chat is a cover, not a close: the chat and the
    /// media it decoded are still wanted when the reader pops.
    @Test func aReaderPushedOverTheChatKeepsItsMedia() async throws {
        let sessionId = "session-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.sessionStore.upsert(makeTestSession(id: sessionId, status: .ready))
        let appNavigation = SceneNavigation()
        appNavigation.open(.chat(WorkspaceSessionNavTarget(
                serverId: connection.currentServerId ?? "server-1",
                sessionId: sessionId
            )))
        let media = try await fillChatMedia()
        defer { media.restore() }

        let (host, stack) = makeStackedHost(
            connection: connection,
            sessionId: sessionId,
            appNavigation: appNavigation
        )

        appNavigation.open(.page(.chatReader(ChatReaderNavTarget(id: UUID()))))
        stack.pushViewController(UIViewController(), animated: false)
        stack.view.layoutIfNeeded()
        #expect(host.controller?.viewIfLoaded?.window == nil, "A covered chat must leave the window for this proof")

        let kept = await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) {
            host.controller != nil
                && MarkdownMediaCaches.cachedRaster(for: media.image) != nil
                && InlineVideoStillFrameStore.shared.lastImage(for: media.video, maxPixelSize: media.size) != nil
        }
        #expect(kept, "A reader over the chat must keep the media the chat filled")

        host.teardown()
        connection.disconnectStream()
    }

    private func makeHost(
        connection: ServerConnection,
        sessionId: String,
        appNavigation: SceneNavigation = SceneNavigation()
    ) -> HostHarness {
        let chat = makeChat(connection: connection, sessionId: sessionId, appNavigation: appNavigation)
        return show(chat, in: chat)
    }

    /// The chat at the root of a UIKit navigation stack, as the shell hosts it.
    private func makeStackedHost(
        connection: ServerConnection,
        sessionId: String,
        appNavigation: SceneNavigation
    ) -> (HostHarness, UINavigationController) {
        let chat = makeChat(connection: connection, sessionId: sessionId, appNavigation: appNavigation)
        let stack = UINavigationController(rootViewController: chat)
        return (show(chat, in: stack), stack)
    }

    private func show(
        _ chat: ChatViewController,
        in windowRoot: UIViewController,
        appRoot: AppRootEnvironment = makeTestAppRoot()
    ) -> HostHarness {
        // A window in the app's scene, so UIKit runs the chat's
        // `updateProperties()` when the stores it reads change.
        let window = makeSceneWindow()
        // The chat's leaves and the timeline's empty state need the app root.
        window.traitOverrides.appRootEnvironment = appRoot
        window.rootViewController = windowRoot
        window.makeKeyAndVisible()

        windowRoot.view.setNeedsLayout()
        windowRoot.view.layoutIfNeeded()
        return HostHarness(controller: chat, window: window)
    }

    private func makeChat(
        connection: ServerConnection,
        sessionId: String,
        appNavigation: SceneNavigation
    ) -> ChatViewController {
        ChatViewController(sessionId: sessionId, connection: connection, navigation: appNavigation)
    }

    /// What a chat's timeline has cached by the time it closes: one decoded
    /// image and one inline video still frame.
    private struct FilledChatMedia {
        let image: FileVersion
        let video: AuthenticatedMediaSource
        let size: CGSize
        let previousStillFrameStore: InlineVideoStillFrameStore

        @MainActor
        func restore() {
            _ = MarkdownMediaCaches.trim()
            InlineVideoStillFrameStore.installForTesting(previousStillFrameStore)
        }
    }

    private func fillChatMedia() async throws -> FilledChatMedia {
        _ = MarkdownMediaCaches.trim()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let imageSize = CGSize(width: 200, height: 100)
        let image = UIGraphicsImageRenderer(size: imageSize, format: format).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(origin: .zero, size: imageSize))
        }
        let imageVersion = FileVersion(location: "https://example.com/media/chat-close.png", etag: "\"v1\"")
        MarkdownMediaCaches.cacheRaster(image, for: imageVersion)

        let previousStore = InlineVideoStillFrameStore.shared
        let store = InlineVideoStillFrameStore(generator: { _, _ in
            UIGraphicsImageRenderer(size: CGSize(width: 64, height: 32)).image { context in
                UIColor.systemTeal.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
            }
        }, readVersion: { source, _ in FileVersion(location: source.url.absoluteString, etag: "\"v1\"") })
        InlineVideoStillFrameStore.installForTesting(store)
        let size = CGSize(width: 64, height: 32)
        let video = AuthenticatedMediaSource(
            url: URL(string: "https://example.com/clips/chat-close.mp4")!,
            authorizationHeaderValue: "Bearer token",
            tlsCertFingerprint: nil,
            contentTypeHint: "video/mp4",
            sourceFileExtension: "mp4"
        )
        _ = await store.image(for: video, maxPixelSize: size)
        return FilledChatMedia(
            image: imageVersion,
            video: video,
            size: size,
            previousStillFrameStore: previousStore
        )
    }
}

@MainActor
private struct HostHarness {
    weak var controller: ChatViewController?
    let window: UIWindow

    /// Takes the chat out of the window, the way a pop removes it.
    func hide() {
        window.rootViewController = UIViewController()
        window.layoutIfNeeded()
    }

    func teardown() {
        hide()
        window.isHidden = true
        window.rootViewController = nil
    }
}
