import Foundation
import Testing
import UserNotifications
@testable import Oppi

@Suite("AttentionNotificationService", .serialized)
@MainActor
struct AttentionNotificationServiceTests {

    @Test func notifiesWhenAppIsBackgrounded() {
        #expect(
            AttentionNotificationService.shouldNotify(
                isAppActive: false,
                requestSessionId: "s1",
                activeSessionId: "s1"
            )
        )
    }

    @Test func notifiesWhenForegroundedForDifferentSession() {
        #expect(
            AttentionNotificationService.shouldNotify(
                isAppActive: true,
                requestSessionId: "s2",
                activeSessionId: "s1"
            )
        )
    }

    @Test func doesNotNotifyWhenForegroundedForActiveSession() {
        #expect(
            !AttentionNotificationService.shouldNotify(
                isAppActive: true,
                requestSessionId: "s1",
                activeSessionId: "s1"
            )
        )
    }

    @Test func notifiesWhenForegroundedWithoutActiveSession() {
        #expect(
            AttentionNotificationService.shouldNotify(
                isAppActive: true,
                requestSessionId: "s1",
                activeSessionId: nil
            )
        )
    }

    @Test func navigationSessionIdReadsAskAndRemoteSessionPayloads() {
        #expect(
            AttentionNotificationService.navigationSessionId(
                categoryIdentifier: AttentionNotificationService.askCategoryId,
                userInfo: ["sessionId": "ask-session"]
            ) == "ask-session"
        )
        #expect(
            AttentionNotificationService.navigationSessionId(
                categoryIdentifier: AttentionNotificationPolicy.agentMessageCategoryId,
                userInfo: ["sessionId": "message-session"]
            ) == "message-session"
        )
        #expect(
            AttentionNotificationService.navigationSessionId(
                categoryIdentifier: AttentionNotificationPolicy.sessionFailedCategoryId,
                userInfo: ["sessionId": "failed-session"]
            ) == "failed-session"
        )
        #expect(
            AttentionNotificationService.navigationSessionId(
                categoryIdentifier: AttentionNotificationService.sessionBlockedCategoryId,
                userInfo: ["sessionId": "blocked-session", "event": "blocked", "kind": "permission"]
            ) == "blocked-session"
        )
        #expect(
            AttentionNotificationService.navigationSessionId(
                categoryIdentifier: AttentionNotificationService.askCategoryId,
                userInfo: ["sessionId": "  "]
            ) == nil
        )
        #expect(
            AttentionNotificationService.navigationSessionId(
                categoryIdentifier: "OTHER",
                userInfo: ["sessionId": "ignored"]
            ) == nil
        )
    }

    @Test func openingASessionClearsOnlyThatSessionsNotificationsOnItsServer() {
        func notification(_ id: String, category: String, _ userInfo: [String: String]) -> UNNotificationRequest {
            let content = UNMutableNotificationContent()
            content.categoryIdentifier = category
            content.userInfo = userInfo
            return UNNotificationRequest(identifier: id, content: content, trigger: nil)
        }
        let message = AttentionNotificationPolicy.agentMessageCategoryId
        let delivered = [
            notification("push-message", category: message, ["serverId": "a", "sessionId": "s1"]),
            notification("push-blocked", category: AttentionNotificationService.sessionBlockedCategoryId, ["serverId": "a", "sessionId": "s1"]),
            notification("local-ask", category: AttentionNotificationService.askCategoryId, ["sessionId": "s1"]),
            notification("other-session", category: message, ["serverId": "a", "sessionId": "s2"]),
            notification("other-server", category: message, ["serverId": "b", "sessionId": "s1"]),
            notification("pairing", category: AttentionNotificationService.pairingApprovalCategoryId, ["serverId": "a"]),
        ]

        #expect(AttentionNotificationService.sessionNotificationIdentifiers(
            in: delivered,
            serverId: "a",
            sessionIds: ["s1"]
        ) == ["push-message", "push-blocked", "local-ask"])
    }

    @Test func becomingActiveClearsOnlyFallbackAlerts() {
        func notification(_ id: String, title: String, body: String, category: String = "") -> UNNotificationRequest {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.categoryIdentifier = category
            return UNNotificationRequest(identifier: id, content: content, trigger: nil)
        }
        let fallback = PushAlertPresentation.fallback
        let delivered = [
            notification("fallback", title: fallback.title, body: fallback.body),
            notification(
                "agent-message",
                title: "Oppi",
                body: "Release notes are ready.",
                category: AttentionNotificationPolicy.agentMessageCategoryId
            ),
            notification(
                "question",
                title: "Question",
                body: fallback.body,
                category: AttentionNotificationService.sessionBlockedCategoryId
            ),
        ]

        #expect(AttentionNotificationService.fallbackNotificationIdentifiers(in: delivered) == ["fallback"])
    }

    /// The agent's own message shows over its chat; other session alerts stay quiet there.
    @Test func onlyAnAgentsMessageAndAPushFallbackShowOverTheChatOnScreen() {
        func options(
            _ category: String,
            title: String = "Build finished",
            body: String = "All checks passed.",
            onScreen: Bool
        ) -> UNNotificationPresentationOptions {
            AttentionNotificationService.foregroundPresentationOptions(
                categoryIdentifier: category,
                title: title,
                body: body,
                sessionIsOnScreen: onScreen
            )
        }

        #expect(options(AttentionNotificationPolicy.agentMessageCategoryId, onScreen: true) == [.banner, .list, .sound])
        #expect(options(AttentionNotificationPolicy.agentMessageCategoryId, onScreen: false) == [.banner, .list, .sound])
        #expect(options(AttentionNotificationService.pluginDisabledCategoryId, onScreen: false) == [.banner, .list, .sound])
        for category in [
            AttentionNotificationPolicy.sessionFailedCategoryId,
            AttentionNotificationPolicy.liveStreamStartedCategoryId,
        ] {
            #expect(options(category, onScreen: true).isEmpty)
            #expect(options(category, onScreen: false) == [.banner, .list, .sound])
        }
        #expect(options(AttentionNotificationPolicy.sessionBlockedCategoryId, onScreen: false).isEmpty)

        // A push the extension could not open may be the agent's message to this chat.
        let fallback = PushAlertPresentation.fallback
        #expect(options(fallback.categoryIdentifier, title: fallback.title, body: fallback.body, onScreen: false) == [.banner])
        #expect(options("", onScreen: false).isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func replayedAskRequestThroughCoordinatorSchedulesNoBannerWhileLiveAskDoes() async throws {
        let service = AttentionNotificationService.shared
        let previousState = service._applicationStateForTesting
        let previousSkip = service._skipSchedulingForTesting
        let previousAuthorize = service._authorizeForTesting
        let previousDeliver = service._deliverForTesting
        defer {
            service._applicationStateForTesting = previousState
            service._skipSchedulingForTesting = previousSkip
            service._authorizeForTesting = previousAuthorize
            service._deliverForTesting = previousDeliver
        }
        service._applicationStateForTesting = .background
        service._skipSchedulingForTesting = false
        service._authorizeForTesting = nil

        let connection = ServerConnection()
        #expect(await configureTestConnection(connection, credentials: makeTestCredentials(
            host: "replay-ask.example",
            fingerprint: "sha256:replay-ask"
        )))
        connection._listPairingApprovalsForTesting = { [] }

        var deliveredIdentifiers: [String] = []
        var liveBannerContinuation: CheckedContinuation<Void, Never>?
        service._deliverForTesting = { request in
            deliveredIdentifiers.append(request.identifier)
            if request.identifier == AttentionNotificationPolicy.askRequestIdentifier(sessionId: "s-live") {
                liveBannerContinuation?.resume()
                liveBannerContinuation = nil
            }
        }

        let coordinator = AppEventStreamCoordinator { _, _ in true }
        defer { coordinator.disconnect() }

        let sockets = NotificationReplaySocketFactory()
        let url = try #require(URL(string: "ws://127.0.0.1:7749/app/events/stream"))
        let client = AppEventStreamClient(
            url: url,
            token: "test-token",
            resumePoint: { [weak coordinator] in coordinator?.resumePoint },
            reconnectDelay: { _ in 0 },
            webSocketFactory: { request in sockets.make(request) }
        )

        coordinator.start(connection: connection, client: client, streamURL: url)
        let first = try await sockets.socket(0)
        first.yield(#"{"type":"app_events_connected","serverTime":100,"snapshotRequired":true,"streamEpoch":"boot-1","cursor":1}"#)
        #expect(await waitForMainActorCondition {
            coordinator.resumePoint == AppEventResumePoint(streamEpoch: "boot-1", cursor: 1)
        })

        // Drop and reopen: cursors 2..4 are replayed (<= connected cursor 4); cursor 5 is live.
        first.fail(URLError(.networkConnectionLost))
        let resumed = try await sockets.socket(1)
        resumed.yield(#"{"type":"app_events_connected","serverTime":200,"snapshotRequired":false,"streamEpoch":"boot-1","cursor":4}"#)
        resumed.yield(Self.askRequestFrameJSON(id: "ask-replayed-settled", sessionId: "s-settled", cursor: 2))
        resumed.yield(#"{"type":"extension_ui_settled","id":"ask-replayed-settled","sessionId":"s-settled","workspaceId":"w1","emittedAt":203,"cursor":3}"#)
        resumed.yield(Self.askRequestFrameJSON(id: "ask-replayed-pending", sessionId: "s-pending", cursor: 4))
        resumed.yield(Self.askRequestFrameJSON(id: "ask-live", sessionId: "s-live", cursor: 5))

        await withCheckedContinuation { continuation in
            if deliveredIdentifiers.contains(AttentionNotificationPolicy.askRequestIdentifier(sessionId: "s-live")) {
                continuation.resume()
            } else {
                liveBannerContinuation = continuation
            }
        }

        #expect(coordinator.resumePoint == AppEventResumePoint(streamEpoch: "boot-1", cursor: 5))
        #expect(connection.askRequestStore.pending(for: "s-settled") == nil)
        #expect(connection.askRequestStore.pending(for: "s-pending")?.id == "ask-replayed-pending")
        #expect(connection.askRequestStore.pending(for: "s-live")?.id == "ask-live")
        #expect(deliveredIdentifiers == [AttentionNotificationPolicy.askRequestIdentifier(sessionId: "s-live")])
    }

    @Test(.timeLimit(.minutes(1)))
    func replayedSettlementOfFirstLiveAskDeliversSecondLiveAsksBanner() async throws {
        let service = AttentionNotificationService.shared
        let previousState = service._applicationStateForTesting
        let previousSkip = service._skipSchedulingForTesting
        let previousAuthorize = service._authorizeForTesting
        let previousDeliver = service._deliverForTesting
        let previousAppLock = service._appLockEnabledForTesting
        defer {
            service._applicationStateForTesting = previousState
            service._skipSchedulingForTesting = previousSkip
            service._authorizeForTesting = previousAuthorize
            service._deliverForTesting = previousDeliver
            service._appLockEnabledForTesting = previousAppLock
        }
        service._applicationStateForTesting = .background
        service._authorizeForTesting = nil
        service._appLockEnabledForTesting = false

        let connection = ServerConnection()
        #expect(await configureTestConnection(connection, credentials: makeTestCredentials(
            host: "replay-next-ask.example",
            fingerprint: "sha256:replay-next-ask"
        )))
        connection._listPairingApprovalsForTesting = { [] }

        let coordinator = AppEventStreamCoordinator { _, _ in true }
        defer { coordinator.disconnect() }

        let sockets = NotificationReplaySocketFactory()
        let url = try #require(URL(string: "ws://127.0.0.1:7749/app/events/stream"))
        let client = AppEventStreamClient(
            url: url,
            token: "test-token",
            resumePoint: { [weak coordinator] in coordinator?.resumePoint },
            reconnectDelay: { _ in 0 },
            webSocketFactory: { request in sockets.make(request) }
        )

        // Two asks arrive live in the same session before the socket drops.
        service._skipSchedulingForTesting = true
        coordinator.start(connection: connection, client: client, streamURL: url)
        let first = try await sockets.socket(0)
        first.yield(#"{"type":"app_events_connected","serverTime":100,"snapshotRequired":true,"streamEpoch":"boot-1","cursor":1}"#)
        first.yield(Self.askRequestFrameJSON(id: "ask-first", sessionId: "s-pair", cursor: 2, question: "First question?"))
        first.yield(Self.askRequestFrameJSON(id: "ask-second", sessionId: "s-pair", cursor: 3, question: "Second question?"))
        #expect(await waitForMainActorCondition {
            coordinator.resumePoint == AppEventResumePoint(streamEpoch: "boot-1", cursor: 3)
                && connection.askRequestStore.pending(for: "s-pair")?.id == "ask-first"
                && connection.askRequestStore.contains(id: "ask-second", for: "s-pair")
        })

        // Reconnect and settle the first ask via replay; the still-waiting live second ask must re-post its banner.
        var delivered: (identifier: String, body: String)?
        var deliveredContinuation: CheckedContinuation<(identifier: String, body: String), Never>?
        service._deliverForTesting = { request in
            let entry = (identifier: request.identifier, body: request.content.body)
            delivered = entry
            deliveredContinuation?.resume(returning: entry)
            deliveredContinuation = nil
        }
        service._skipSchedulingForTesting = false

        first.fail(URLError(.networkConnectionLost))
        let resumed = try await sockets.socket(1)
        resumed.yield(#"{"type":"app_events_connected","serverTime":200,"snapshotRequired":false,"streamEpoch":"boot-1","cursor":4}"#)
        resumed.yield(#"{"type":"extension_ui_settled","id":"ask-first","sessionId":"s-pair","workspaceId":"w1","emittedAt":204,"cursor":4}"#)

        let banner: (identifier: String, body: String) = await withCheckedContinuation { continuation in
            if let delivered {
                continuation.resume(returning: delivered)
            } else {
                deliveredContinuation = continuation
            }
        }

        #expect(coordinator.resumePoint == AppEventResumePoint(streamEpoch: "boot-1", cursor: 4))
        #expect(connection.askRequestStore.pending(for: "s-pair")?.id == "ask-second")
        #expect(banner.identifier == AttentionNotificationPolicy.askRequestIdentifier(sessionId: "s-pair"))
        #expect(banner.body == "Second question?")
    }

    @Test(.timeLimit(.minutes(1)))
    func settledAskDuringAuthorizationAwaitDeliversNoBanner() async throws {
        let service = AttentionNotificationService.shared
        let previousState = service._applicationStateForTesting
        let previousSkip = service._skipSchedulingForTesting
        let previousAuthorize = service._authorizeForTesting
        let previousDeliver = service._deliverForTesting
        defer {
            service._applicationStateForTesting = previousState
            service._skipSchedulingForTesting = previousSkip
            service._authorizeForTesting = previousAuthorize
            service._deliverForTesting = previousDeliver
        }
        service._applicationStateForTesting = .background
        service._skipSchedulingForTesting = false

        let connection = ServerConnection()
        #expect(await configureTestConnection(connection, credentials: makeTestCredentials(
            host: "ask-auth-race.example",
            fingerprint: "sha256:ask-auth-race"
        )))

        var authEntered = false
        var authEnteredContinuation: CheckedContinuation<Void, Never>?
        var authResumeContinuation: CheckedContinuation<Bool, Never>?
        var isFirstAuthorization = true
        service._authorizeForTesting = {
            if isFirstAuthorization {
                isFirstAuthorization = false
                authEntered = true
                authEnteredContinuation?.resume()
                authEnteredContinuation = nil
                return await withCheckedContinuation { continuation in
                    authResumeContinuation = continuation
                }
            }
            return true
        }

        let controlId = AttentionNotificationPolicy.askRequestIdentifier(sessionId: "s-control")
        var deliveredIdentifiers: [String] = []
        var controlDeliveredContinuation: CheckedContinuation<Void, Never>?
        service._deliverForTesting = { request in
            deliveredIdentifiers.append(request.identifier)
            if request.identifier == controlId {
                controlDeliveredContinuation?.resume()
                controlDeliveredContinuation = nil
            }
        }

        // Live ask arrives and suspends inside the authorization await.
        connection.handleAppEvent(.extensionUIRequest(
            request: Self.makeAskUIRequest(id: "ask-race", sessionId: "s-race"),
            workspaceId: "w1",
            emittedAt: 100
        ))
        await withCheckedContinuation { continuation in
            if authEntered {
                continuation.resume()
            } else {
                authEnteredContinuation = continuation
            }
        }

        // Ask settles before authorization resolves.
        connection.handleAppEvent(.extensionUISettled(
            id: "ask-race",
            sessionId: "s-race",
            workspaceId: "w1",
            emittedAt: 101
        ))
        #expect(connection.askRequestStore.pending(for: "s-race") == nil)

        // Authorization now finishes with granted=true; the settled ask must not deliver.
        authResumeContinuation?.resume(returning: true)
        authResumeContinuation = nil

        // A live control ask proves delivery still works and flushes MainActor scheduling tasks.
        connection.handleAppEvent(.extensionUIRequest(
            request: Self.makeAskUIRequest(id: "ask-control", sessionId: "s-control"),
            workspaceId: "w1",
            emittedAt: 102
        ))
        await withCheckedContinuation { continuation in
            if deliveredIdentifiers.contains(controlId) {
                continuation.resume()
            } else {
                controlDeliveredContinuation = continuation
            }
        }

        #expect(deliveredIdentifiers == [controlId])
    }

    /// A live ask whose banner still waits on authorization when the socket drops, and whose
    /// settlement then arrives by replay: the replayed settlement withdraws the waiting banner.
    @Test(.timeLimit(.minutes(1)))
    func replayedSettlementDuringAuthorizationAwaitDeliversNoBanner() async throws {
        let service = AttentionNotificationService.shared
        let previousState = service._applicationStateForTesting
        let previousSkip = service._skipSchedulingForTesting
        let previousAuthorize = service._authorizeForTesting
        let previousDeliver = service._deliverForTesting
        defer {
            service._applicationStateForTesting = previousState
            service._skipSchedulingForTesting = previousSkip
            service._authorizeForTesting = previousAuthorize
            service._deliverForTesting = previousDeliver
        }
        service._applicationStateForTesting = .background
        service._skipSchedulingForTesting = false

        let connection = ServerConnection()
        #expect(await configureTestConnection(connection, credentials: makeTestCredentials(
            host: "replay-settle-auth.example",
            fingerprint: "sha256:replay-settle-auth"
        )))
        connection._listPairingApprovalsForTesting = { [] }

        var authEntered = false
        var authEnteredContinuation: CheckedContinuation<Void, Never>?
        var authResumeContinuation: CheckedContinuation<Bool, Never>?
        var isFirstAuthorization = true
        service._authorizeForTesting = {
            if isFirstAuthorization {
                isFirstAuthorization = false
                authEntered = true
                authEnteredContinuation?.resume()
                authEnteredContinuation = nil
                return await withCheckedContinuation { continuation in
                    authResumeContinuation = continuation
                }
            }
            return true
        }

        let controlId = AttentionNotificationPolicy.askRequestIdentifier(sessionId: "s-control")
        var deliveredIdentifiers: [String] = []
        var controlDeliveredContinuation: CheckedContinuation<Void, Never>?
        service._deliverForTesting = { request in
            deliveredIdentifiers.append(request.identifier)
            if request.identifier == controlId {
                controlDeliveredContinuation?.resume()
                controlDeliveredContinuation = nil
            }
        }

        let coordinator = AppEventStreamCoordinator { _, _ in true }
        defer { coordinator.disconnect() }

        let sockets = NotificationReplaySocketFactory()
        let url = try #require(URL(string: "ws://127.0.0.1:7749/app/events/stream"))
        let client = AppEventStreamClient(
            url: url,
            token: "test-token",
            resumePoint: { [weak coordinator] in coordinator?.resumePoint },
            reconnectDelay: { _ in 0 },
            webSocketFactory: { request in sockets.make(request) }
        )

        // A live ask arrives and its banner suspends inside the authorization await.
        coordinator.start(connection: connection, client: client, streamURL: url)
        let first = try await sockets.socket(0)
        first.yield(#"{"type":"app_events_connected","serverTime":100,"snapshotRequired":true,"streamEpoch":"boot-1","cursor":1}"#)
        first.yield(Self.askRequestFrameJSON(id: "ask-race", sessionId: "s-race", cursor: 2))
        await withCheckedContinuation { continuation in
            if authEntered {
                continuation.resume()
            } else {
                authEnteredContinuation = continuation
            }
        }
        #expect(coordinator.resumePoint == AppEventResumePoint(streamEpoch: "boot-1", cursor: 2))

        // The socket drops; the resume replays the settlement (cursor 3 <= connected cursor 3).
        first.fail(URLError(.networkConnectionLost))
        let resumed = try await sockets.socket(1)
        resumed.yield(#"{"type":"app_events_connected","serverTime":200,"snapshotRequired":false,"streamEpoch":"boot-1","cursor":3}"#)
        resumed.yield(#"{"type":"extension_ui_settled","id":"ask-race","sessionId":"s-race","workspaceId":"w1","emittedAt":203,"cursor":3}"#)
        #expect(await waitForMainActorCondition {
            coordinator.resumePoint == AppEventResumePoint(streamEpoch: "boot-1", cursor: 3)
                && connection.askRequestStore.pending(for: "s-race") == nil
        })

        // Authorization now finishes with granted=true; the settled ask must not deliver.
        authResumeContinuation?.resume(returning: true)
        authResumeContinuation = nil

        // A live control ask proves delivery still works and flushes MainActor scheduling tasks.
        resumed.yield(Self.askRequestFrameJSON(id: "ask-control", sessionId: "s-control", cursor: 4))
        await withCheckedContinuation { continuation in
            if deliveredIdentifiers.contains(controlId) {
                continuation.resume()
            } else {
                controlDeliveredContinuation = continuation
            }
        }

        #expect(deliveredIdentifiers == [controlId])
    }

    @Test(.timeLimit(.minutes(1)))
    func askNoLongerPendingAfterAuthorizationAwaitDeliversNoBanner() async {
        let service = AttentionNotificationService.shared
        let previousState = service._applicationStateForTesting
        let previousSkip = service._skipSchedulingForTesting
        let previousAuthorize = service._authorizeForTesting
        let previousDeliver = service._deliverForTesting
        defer {
            service._applicationStateForTesting = previousState
            service._skipSchedulingForTesting = previousSkip
            service._authorizeForTesting = previousAuthorize
            service._deliverForTesting = previousDeliver
        }
        service._applicationStateForTesting = .background
        service._skipSchedulingForTesting = false

        var authEntered = false
        var authEnteredContinuation: CheckedContinuation<Void, Never>?
        var authResumeContinuation: CheckedContinuation<Bool, Never>?
        var isFirstAuthorization = true
        service._authorizeForTesting = {
            if isFirstAuthorization {
                isFirstAuthorization = false
                authEntered = true
                authEnteredContinuation?.resume()
                authEnteredContinuation = nil
                return await withCheckedContinuation { continuation in
                    authResumeContinuation = continuation
                }
            }
            return true
        }

        let controlId = AttentionNotificationPolicy.askRequestIdentifier(sessionId: "s-direct-control")
        var deliveredIdentifiers: [String] = []
        var controlDeliveredContinuation: CheckedContinuation<Void, Never>?
        service._deliverForTesting = { request in
            deliveredIdentifiers.append(request.identifier)
            if request.identifier == controlId {
                controlDeliveredContinuation?.resume()
                controlDeliveredContinuation = nil
            }
        }

        var stillPending = true
        let staleAsk = AskRequest(
            id: "ask-stale",
            sessionId: "s-direct-stale",
            questions: [AskQuestion(id: "q1", question: "Proceed?", options: [], multiSelect: false)],
            allowCustom: true,
            timeout: nil
        )
        service.notifyAskIfNeeded(
            staleAsk,
            serverId: nil,
            activeSessionId: nil,
            hidesQuestionText: { false },
            isStillPending: { stillPending }
        )

        await withCheckedContinuation { continuation in
            if authEntered {
                continuation.resume()
            } else {
                authEnteredContinuation = continuation
            }
        }

        stillPending = false
        authResumeContinuation?.resume(returning: true)
        authResumeContinuation = nil

        let controlAsk = AskRequest(
            id: "ask-direct-control",
            sessionId: "s-direct-control",
            questions: [AskQuestion(id: "q1", question: "Proceed?", options: [], multiSelect: false)],
            allowCustom: true,
            timeout: nil
        )
        service.notifyAskIfNeeded(
            controlAsk,
            serverId: nil,
            activeSessionId: nil,
            hidesQuestionText: { false },
            isStillPending: { true }
        )
        await withCheckedContinuation { continuation in
            if deliveredIdentifiers.contains(controlId) {
                continuation.resume()
            } else {
                controlDeliveredContinuation = continuation
            }
        }

        #expect(deliveredIdentifiers == [controlId])
    }

    @Test func aWaitingRequestShowsOverAnotherChatAndNotOverItsOwnOrOnceSettled() async throws {
        let service = AttentionNotificationService.shared
        defer {
            service._applicationStateForTesting = nil
            service._deliverForTesting = nil
            service._appLockEnabledForTesting = nil
            service._skipSchedulingForTesting = false
        }
        service._skipSchedulingForTesting = false
        service._applicationStateForTesting = .active
        service._appLockEnabledForTesting = false
        var delivered: [UNNotificationRequest] = []
        service._deliverForTesting = { delivered.append($0) }
        let conn = ServerConnection()
        _ = await configureTestConnection(conn, credentials: makeTestCredentials(fingerprint: "sha256:waiting-requests"))
        let serverId = try #require(conn.currentServerId)
        func waits(_ id: String, in session: String, _ more: String = "") throws -> AppEventMessage {
            try .decode(from: #"{"type":"request_waiting","id":"\#(id)","kind":"permission","sessionId":"\#(session)","title":"Make an agent Admin","emittedAt":1\#(more)}"#)
        }
        conn.focusedSessionStore.focus(sessionId: "here")
        conn.handleAppEvent(try waits("own", in: "here"))
        conn.handleAppEvent(try waits("replayed", in: "there"), isReplay: true)
        conn.handleAppEvent(try waits("settled", in: "there"))
        conn.handleAppEvent(try .decode(from: #"{"type":"request_settled","id":"settled","emittedAt":2}"#))
        conn.handleAppEvent(try waits("shown", in: "there"))
        conn.handleAppEvent(try waits("page", in: "place", #","link":"oppi://panel?id=oppi.inbox""#))
        #expect(await waitForMainActorCondition { delivered.count == 2 })
        #expect(delivered.map(\.identifier) == ["request-shown", "request-page"])
        let banner = try #require(delivered.first?.content)
        #expect([banner.title, banner.body] == ["Needs Approval", "Make an agent Admin"])
        #expect(AttentionNotificationService.foregroundPresentationOptions(
            categoryIdentifier: banner.categoryIdentifier, title: banner.title, body: banner.body, sessionIsOnScreen: false
        ).contains(.banner))
        let taps = delivered.map { request in
            AttentionNotificationService.openRequest(
                categoryIdentifier: request.content.categoryIdentifier, actionIdentifier: UNNotificationDefaultActionIdentifier,
                userInfo: AttentionNotificationService.stringUserInfo(request.content.userInfo)
            )
        }
        #expect(taps[0] == .session(SessionOpen(serverId: serverId, sessionId: "there", origin: .external)))
        #expect(taps[1] == .pane(PaneLink(server: serverId, route: .panel(session: nil, id: "oppi.inbox")), sourceServerID: serverId))

        // A lock leaves only what kind of thing waits.
        service._appLockEnabledForTesting = true
        conn.handleAppEvent(try waits("locked", in: "there"))
        #expect(await waitForMainActorCondition { delivered.count == 3 })
        #expect(delivered.last?.content.body == "Waiting for your approval.")
    }

    /// Its server keeps the project private: the banner has none of the question's words, whichever way it came.
    @Test func aQuestionOfAPrivateProjectShowsWithoutItsWords() throws {
        func bodies(_ mark: String) throws -> [String] {
            let fields = #""id":"q","sessionId":"there","method":"ask","questions":[{"id":"q0","question":"Open the vault?","options":[]}]\#(mark)"#
            guard case .extensionUIRequest(let request, _, _) = try AppEventMessage.decode(from: "{\"type\":\"extension_ui_request\",\"emittedAt\":1,\(fields)}") else { return [] }
            let decoder = JSONDecoder()
            let snapshot = try decoder.decode(ExtensionUIRequest.DialogSnapshot.self, from: Data("{\(fields)}".utf8))
            let listed = try decoder.decode(AskRequest.self, from: Data("{\(fields)}".utf8))
            return [request.askRequest, ExtensionUIRequest.fromDialogSnapshot(snapshot, sessionId: "there", workspaceId: nil).askRequest, listed]
                .compactMap { $0.map { AttentionNotificationPolicy.askPayload(for: $0).body } }
        }
        #expect(try bodies("") == Array(repeating: "Open the vault?", count: 3))
        #expect(try bodies(#","isPrivate":true"#) == Array(repeating: "Open Oppi to answer a question.", count: 3))
    }

    private static func askRequestFrameJSON(
        id: String,
        sessionId: String,
        cursor: Int,
        question: String = "Approve?"
    ) -> String {
        #"{"type":"extension_ui_request","id":"\#(id)","sessionId":"\#(sessionId)","workspaceId":"w1","emittedAt":202,"method":"ask","questions":[{"id":"q1","question":"\#(question)","options":[{"value":"yes","label":"Yes"}],"multiSelect":false}],"allowCustom":false,"cursor":\#(cursor)}"#
    }

    private static func makeAskUIRequest(id: String, sessionId: String) -> ExtensionUIRequest {
        ExtensionUIRequest(
            id: id,
            sessionId: sessionId,
            method: "ask",
            title: "Approve?",
            askQuestions: [
                AskQuestion(
                    id: "q1",
                    question: "Approve?",
                    options: [AskOption(value: "yes", label: "Yes")],
                    multiSelect: false
                ),
            ],
            allowCustom: false
        )
    }
}

@MainActor
private final class NotificationReplaySocketFactory {
    private var sockets: [NotificationReplaySocket] = []
    private var waiters: [(index: Int, continuation: CheckedContinuation<NotificationReplaySocket, Never>)] = []

    func make(_: URLRequest) -> PersistentWebSocketTransport {
        let socket = NotificationReplaySocket()
        sockets.append(socket)
        let count = sockets.count
        var remaining: [(index: Int, continuation: CheckedContinuation<NotificationReplaySocket, Never>)] = []
        for waiter in waiters {
            if waiter.index < count {
                waiter.continuation.resume(returning: sockets[waiter.index])
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
        return socket.transport
    }

    func socket(_ index: Int) async throws -> NotificationReplaySocket {
        if index < sockets.count {
            return sockets[index]
        }
        return await withCheckedContinuation { continuation in
            waiters.append((index, continuation))
        }
    }
}

@MainActor
private final class NotificationReplaySocket {
    private var queued: [Result<URLSessionWebSocketTask.Message, Error>] = []
    private var pending: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?

    lazy var transport = PersistentWebSocketTransport(
        identity: self,
        resume: {},
        receive: { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.receive()
        },
        sendPing: { $0(nil) },
        cancel: { [weak self] _, _ in self?.resolve(.failure(CancellationError())) },
        response: { nil },
        closeCode: { .invalid }
    )

    func yield(_ text: String) {
        resolve(.success(.string(text)))
    }

    func fail(_ error: Error) {
        resolve(.failure(error))
    }

    private func receive() async throws -> URLSessionWebSocketTask.Message {
        if !queued.isEmpty { return try queued.removeFirst().get() }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }

    private func resolve(_ result: Result<URLSessionWebSocketTask.Message, Error>) {
        if let pending {
            self.pending = nil
            pending.resume(with: result)
        } else {
            queued.append(result)
        }
    }
}

@Suite("Invite pairing gate")
struct InvitePairingGateTests {
    @Test func secondInviteProceedsWhilePreviousAttemptIsInFlight() {
        var gate = InvitePairingGate()
        let first = gate.beginIncoming()
        gate.markStarted(first)
        #expect(gate.inFlight)

        let second = gate.beginIncoming()
        #expect(gate.shouldRun(second))
        #expect(!gate.shouldRun(first))

        gate.markStarted(second)
        #expect(gate.inFlight)
        gate.markFinished(first)
        #expect(gate.inFlight)
        gate.markFinished(second)
        #expect(!gate.inFlight)
    }
}

@Suite("Session deep-link session resolution")
struct SessionDeepLinkSessionResolutionTests {
    @Test func fetchServerIdsPrefersActiveThenAskOwners() {
        #expect(
            SessionDeepLinkSessionResolution.fetchServerIds(
                activeServerId: "active",
                serverIdsWithPendingAsk: ["ask-owner", "active"]
            ) == ["active", "ask-owner"]
        )
        #expect(
            SessionDeepLinkSessionResolution.fetchServerIds(
                activeServerId: nil,
                serverIdsWithPendingAsk: ["ask-owner"]
            ) == ["ask-owner"]
        )
        #expect(
            SessionDeepLinkSessionResolution.fetchServerIds(
                activeServerId: "active",
                serverIdsWithPendingAsk: []
            ) == ["active"]
        )
    }
}
