import CryptoKit
import Foundation
import LocalAuthentication
import os
import Testing
import UserNotifications
@testable import Oppi

/// Every entry point delivers one `AppOpenRequest` to one owner. These tests
/// drive the owner through each entry point and assert the route, the server,
/// and the parking, never which closure ran.
@Suite("AppOpener")
@MainActor
struct AppOpenerTests {
    // MARK: - Entry point → request

    @Test func localAskBannerTapCarriesItsServer() throws {
        let request = try #require(AttentionNotificationService.openRequest(
            categoryIdentifier: AttentionNotificationService.askCategoryId,
            actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier",
            userInfo: [
                "kind": "ask",
                "askId": "ask-1",
                "sessionId": "child",
                "serverId": "server-b",
            ]
        ))

        #expect(request == .session(SessionOpen(
            serverId: "server-b",
            sessionId: "child",
            origin: .external
        )))
    }

    @Test func remotePushTapCarriesItsServerAndWorkspace() throws {
        let request = try #require(AttentionNotificationService.openRequest(
            categoryIdentifier: AttentionNotificationService.sessionBlockedCategoryId,
            actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier",
            userInfo: [
                "event": "session.status",
                "serverId": "server-b",
                "sessionId": "child",
                "workspaceId": "workspace-b",
            ]
        ))

        #expect(request == .session(SessionOpen(
            serverId: "server-b",
            sessionId: "child",
            workspaceId: "workspace-b",
            origin: .external
        )))
    }

    /// Deny acts without opening Oppi, so only on an alert the push extension tagged: APNs shows
    /// a forged push that skips the extension with whatever category and fields it names.
    @Test func pairingNotificationMapsOpenApproveAndOnlyAnExtensionTaggedDeny() throws {
        let pushKey = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let keyId = Data(repeating: 7, count: PushEnvelope.keyIdLength)
        let keys = { (id: Data) -> PushKeyMaterial? in
            id == keyId ? PushKeyMaterial(privateKey: pushKey, kem: .x25519, serverPublicKey: Data(), serverId: "server-a") : nil
        }
        let forged = [
            "serverId": "server-a",
            "approvalId": "approval-1",
        ]
        let base = forged.merging(
            PushActionTag(keyId: keyId, privateKey: pushKey).userInfo(serverId: "server-a", approvalId: "approval-1")
        ) { _, tag in tag }
        func request(_ action: String, _ userInfo: [String: String]) -> AppOpenRequest? {
            AttentionNotificationService.openRequest(
                categoryIdentifier: AttentionNotificationService.pairingApprovalCategoryId,
                actionIdentifier: action,
                userInfo: userInfo,
                pushKey: keys
            )
        }
        let open = try #require(AttentionNotificationService.openRequest(
            categoryIdentifier: AttentionNotificationService.pairingApprovalCategoryId,
            actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier",
            userInfo: base
        ))
        let approve = try #require(AttentionNotificationService.openRequest(
            categoryIdentifier: AttentionNotificationService.pairingApprovalCategoryId,
            actionIdentifier: AttentionNotificationService.pairingApproveActionId,
            userInfo: base
        ))
        let deny = try #require(request(AttentionNotificationService.pairingDenyActionId, base))

        #expect(open == .pairing(serverId: "server-a", approvalId: "approval-1", action: .open))
        #expect(approve == .pairing(serverId: "server-a", approvalId: "approval-1", action: .approve))
        #expect(deny == .pairing(serverId: "server-a", approvalId: "approval-1", action: .deny))

        // Opening Oppi is all an untagged alert can do; the approval sheet shows what the server lists.
        #expect(request(AttentionNotificationService.pairingApproveActionId, forged)
            == .pairing(serverId: "server-a", approvalId: "approval-1", action: .approve))
        #expect(request(AttentionNotificationService.pairingDenyActionId, forged) == nil)
        // A tag binds its server and approval, and only this device's key for that server makes one.
        var otherApproval = base
        otherApproval["approvalId"] = "approval-2"
        #expect(request(AttentionNotificationService.pairingDenyActionId, otherApproval) == nil)
        var otherServer = base
        otherServer["serverId"] = "server-b"
        #expect(request(AttentionNotificationService.pairingDenyActionId, otherServer) == nil)
        let foreignKey = forged.merging(
            PushActionTag(keyId: keyId, privateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
                .userInfo(serverId: "server-a", approvalId: "approval-1")
        ) { _, tag in tag }
        #expect(request(AttentionNotificationService.pairingDenyActionId, foreignKey) == nil)
        #expect(AttentionNotificationService.openRequest(
            categoryIdentifier: AttentionNotificationService.deviceEnrolledCategoryId,
            actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier",
            userInfo: ["serverId": "server-a"]
        ) == nil)
        #expect(AttentionNotificationService.openRequest(
            categoryIdentifier: AttentionNotificationService.pluginDisabledCategoryId,
            actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier",
            userInfo: ["serverId": "server-a", "plugin": "flaky-plugin"]
        ) == .serverExtensions(serverId: "server-a"))
        #expect(AttentionNotificationService.openRequest(
            categoryIdentifier: AttentionNotificationService.pluginDisabledCategoryId,
            actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier",
            userInfo: ["plugin": "flaky-plugin"]
        ) == nil)
    }

    /// A request that no chat shows names its place, which is no chat: a tap opens the page the push names,
    /// on the server that sent it.
    @Test func aPushThatNamesAPageOpensItAndNoChat() throws {
        func tap(_ link: String) throws -> AppOpenRequest? {
            let plaintext = try JSONDecoder().decode(PushPlaintext.self, from: Data(
                #"{"v":1,"ts":1,"event":"blocked","kind":"question","sessionId":"place","workspaceId":"place","link":"\#(link)","title":"Question","body":"New schedule?"}"#.utf8
            ))
            let alert = PushAlertPresentation.make(serverId: "server-a", plaintext: plaintext, redacted: true, actionTag: nil)
            return AttentionNotificationService.openRequest(
                categoryIdentifier: alert.categoryIdentifier, actionIdentifier: UNNotificationDefaultActionIdentifier, userInfo: alert.userInfo
            )
        }
        let inbox = PaneLink(server: "server-a", route: .panel(session: nil, id: "oppi.inbox"))
        #expect(try tap("oppi://panel?id=oppi.inbox") == .pane(inbox, sourceServerID: "server-a"))
        #expect(try tap("oppi://panel?id=oppi.inbox&server=other") == .pane(inbox, sourceServerID: "server-a"))
        // Only a page: nothing else a push names is opened.
        let chat = AppOpenRequest.session(SessionOpen(serverId: "server-a", sessionId: "place", workspaceId: "place", origin: .external))
        #expect(try tap("oppi://connect?invite=x") == chat)
        #expect(try tap("https://example.com") == chat)
    }

    @Test func urlsMapToTheirOneRequest() throws {
        func request(_ raw: String) throws -> AppOpenRequest {
            AppOpenRequest(url: try #require(URL(string: raw)), origin: .external)
        }

        #expect(try request("oppi://session/a%20b") == .session(SessionOpen(
            sessionId: "a b",
            origin: .external
        )))
        // A URL must not choose the session's workspace (or its lock scope).
        #expect(try request("oppi://session/child?workspaceId=w1") == .session(SessionOpen(
            sessionId: "child",
            origin: .external
        )))
        #expect(try request("oppi://workspace?path=/tmp/project&name=Project") == .createWorkspace(
            WorkspaceDeepLink.Payload(path: "/tmp/project", name: "Project", serverFingerprint: nil)
        ))
        #expect(try request("oppi://connect?v=3&invite=abc") == .invite(
            URL(string: "oppi://connect?v=3&invite=abc")!
        ))
        #expect(try request("https://example.com/docs") == .webLink(
            URL(string: "https://example.com/docs")!
        ))
        #expect(try request("mailto:support@example.com") == .system(
            URL(string: "mailto:support@example.com")!
        ))

        let reference = ResourceReference(
            target: "Build Notes",
            sourceServerID: "server-a",
            workspaceID: "workspace-a",
            sourceSessionID: "source",
            fileCandidatePath: "Build Notes.md"
        )
        let referenceURL = try #require(ResourceReferenceURL.make(reference))
        #expect(try request(referenceURL.absoluteString) == .resourceReference(reference))
    }

    @Test func paneLinksDecodeThroughTheCodec() throws {
        func request(_ raw: String) throws -> AppOpenRequest {
            AppOpenRequest(url: try #require(URL(string: raw)), origin: .external)
        }
        // A session link may name its server; the open goes there.
        #expect(try request("oppi://session/child?server=sha256:aa") == .session(SessionOpen(
            serverId: "sha256:aa", sessionId: "child", origin: .external
        )))
        #expect(try request("oppi://files?workspace=w1&path=src") == .pane(
            PaneLink(server: nil, route: .files(workspace: "w1", path: "src")), sourceServerID: nil
        ))
        // The codec's stricter rules: a nested session path, a repeated or
        // unknown parameter on a pane link.
        for raw in ["oppi://session/a/b", "oppi://session/a?server=x&server=y", "oppi://files?workspace=w1&sort=name"] {
            let url = try #require(URL(string: raw))
            #expect(AppOpenRequest(url: url, origin: .external) == .invalidLink(url), Comment(rawValue: raw))
        }
    }

    /// Only connect and pair start pairing; any other route Oppi does not know
    /// (a typo, a newer app's link) says it cannot open instead.
    @Test func onlyInviteRoutesStartPairing() throws {
        for raw in ["oppi://connect?v=3&invite=abc", "oppi:///connect?v=3&invite=abc", "oppi://pair?v=3&invite=abc", "OPPI://Connect"] {
            let url = try #require(URL(string: raw))
            #expect(AppOpenRequest(url: url, origin: .external) == .invite(url), Comment(rawValue: raw))
        }
        for raw in ["oppi://nonsense", "oppi://models", "oppi://sesion/abc", "oppi://connected?v=3", "oppi://", "oppi:"] {
            let url = try #require(URL(string: raw))
            #expect(AppOpenRequest(url: url, origin: .external) == .unsupportedLink(url), Comment(rawValue: raw))
            #expect(AppOpenRequest.unsupportedLinkMessage(url) == "Oppi can\u{2019}t open this link")
        }
    }

    /// An agent's internal URLs: `history://` and `agent://` name a session
    /// on the server the link came from; the rest say why they do not open.
    @Test func agentInternalURLsMapToASessionOrSayWhy() throws {
        func request(_ raw: String, source: String? = "server-a") throws -> AppOpenRequest {
            AppOpenRequest(url: try #require(URL(string: raw)), origin: .link, sourceServerID: source)
        }
        for raw in ["history://3f2a", "agent://3f2a", "agent://3f2a/", "AGENT://3f2a", "history://%203f2a%20"] {
            #expect(try request(raw) == .sessionPrefix(SessionOpen(
                serverId: "server-a", sessionId: "3f2a", origin: .link
            )), Comment(rawValue: raw))
        }
        #expect(try request("history://3f2a", source: nil) == .sessionPrefix(SessionOpen(
            sessionId: "3f2a", origin: .link
        )))
        // A bare scheme lists sessions for the agent; a sub-path or query is
        // not a session.
        for raw in ["history://", "agent://3f2a/answer", "history://3f2a?full=1", "agent://3f2a#end", "agent://u@3f2a"] {
            let url = try #require(URL(string: raw))
            #expect(try request(raw) == .unsupportedLink(url), Comment(rawValue: raw))
            #expect(AppOpenRequest.unsupportedLinkMessage(url) == "Oppi can\u{2019}t open this link")
        }
        let messages = [
            "proc://job-7": "Oppi can\u{2019}t open proc:// links here",
            "mcp://docs/readme": "Oppi can\u{2019}t open mcp:// links here",
            "ssh://mini/~/notes.md": "Oppi can\u{2019}t open ssh:// links here",
        ]
        for (raw, message) in messages {
            let url = try #require(URL(string: raw))
            #expect(try request(raw) == .unsupportedLink(url), Comment(rawValue: raw))
            #expect(AppOpenRequest.unsupportedLinkMessage(url) == message, Comment(rawValue: raw))
        }
    }

    /// `oppi://pins` opens the Pinned screen and takes nothing else.
    @Test func pinsLinkOpensPinnedAndTakesNoParameters() throws {
        for raw in ["oppi://pins", "oppi:///pins", "OPPI://Pins"] {
            let url = try #require(URL(string: raw))
            #expect(AppOpenRequest(url: url, origin: .external) == .pinned, Comment(rawValue: raw))
        }
        for raw in ["oppi://pins?server=sha256:aa", "oppi://pins/extra", "oppi://pins#top", "oppi://user@pins"] {
            let url = try #require(URL(string: raw))
            #expect(AppOpenRequest(url: url, origin: .external) == .invalidLink(url), Comment(rawValue: raw))
        }
    }

    // MARK: - Warm and cold

    @Test func pushTapOpensTheSessionAndItsAskCard() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("child", workspaceId: "w1", to: "server-a")
        harness.setAskDialog(sessionId: "child", on: "server-a")

        harness.opener.follow(try #require(AttentionNotificationService.openRequest(
            categoryIdentifier: AttentionNotificationService.askCategoryId,
            actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier",
            userInfo: ["sessionId": "child", "serverId": "server-a"]
        )))
        await harness.settle()

        harness.expectSessionRoute(serverId: "server-a", sessionId: "child")
        #expect(harness.coordinator.activeServerId == "server-a")
        #expect(harness.connection("server-a").focusedSessionId == "child")
        #expect(harness.connection("server-a").askRequestStore.pending(for: "child") != nil)
    }

    @Test func pluginDisabledPushTapSwitchesServerAndOpensExtensions() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a"), makeServer("server-b")])

        harness.opener.follow(try #require(AttentionNotificationService.openRequest(
            categoryIdentifier: AttentionNotificationService.pluginDisabledCategoryId,
            actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier",
            userInfo: ["serverId": "server-b", "plugin": "flaky-plugin"]
        )))
        await harness.settle()

        #expect(harness.navigation.activeServerId(in: harness.coordinator) == "server-b")
        #expect(harness.navigation.workspaceStackRouteElements.last == .utility(.extensions))
    }

    @Test func coldLaunchParksTheRequestUntilLaunchFinishes() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")], launch: false)
        harness.addSession("child", workspaceId: "w1", to: "server-a")

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "child",
            origin: .external
        )))
        await harness.settle()

        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
        #expect(harness.opener._parkedRequestForTesting != nil)

        harness.opener.launchDidFinish()
        harness.opener.sceneDidBecomeActive()
        await harness.settle()

        harness.expectSessionRoute(serverId: "server-a", sessionId: "child")
    }

    /// A cold-launch link to a server this device has not paired answers as a
    /// warm one does once launch ends, instead of vanishing with the parked slot.
    @Test func aColdLaunchLinkToAnUnpairedServerOpensTheMissingState() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")], launch: false)

        harness.opener.follow(AppOpenRequest(
            url: try #require(URL(string: "oppi://session/child?server=unpaired-server")),
            origin: .external
        ))
        await harness.settle()
        #expect(harness.opener._parkedRequestForTesting != nil)

        harness.opener.launchDidFinish()
        harness.opener.sceneDidBecomeActive()
        await harness.settle()

        #expect(harness.navigation.workspaceStackRouteElements == [
            .entry(PaneStackEntry(serverId: "unpaired-server", route: .session("child"))),
        ])
        #expect(harness.opener._parkedRequestForTesting == nil)
    }

    @Test func aRequestParkedBeforeThePairingListIsReadStillOpens() async throws {
        // A locked launch has not read the pairing list yet: its server is
        // unread, not removed, however often the root redraws.
        let harness = await OpenerHarness(servers: [makeServer("server-a")], launch: false, loadsServers: false)
        harness.addSession("child", workspaceId: "w1", to: "server-a")

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "child",
            origin: .external
        )))
        await harness.settle()
        harness.opener.sceneDidBecomeActive()
        harness.opener.presentationDidUpdate()
        #expect(harness.opener._parkedRequestForTesting != nil)

        harness.serverStore.load()
        harness.opener.launchDidFinish()
        await harness.settle()

        harness.expectSessionRoute(serverId: "server-a", sessionId: "child")
    }

    @Test func twoRequestsBeforeLaunchOpenOnlyTheLast() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")], launch: false)
        harness.addSession("first", workspaceId: "w1", to: "server-a")
        harness.addSession("second", workspaceId: "w1", to: "server-a")

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "first",
            origin: .external
        )))
        await harness.settle()
        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "second",
            origin: .external
        )))
        await harness.settle()
        harness.opener.launchDidFinish()
        harness.opener.sceneDidBecomeActive()
        await harness.settle()

        harness.expectSessionRoute(serverId: "server-a", sessionId: "second")
    }

    @Test func workspaceURLAtColdLaunchOpensTheCreateFormOnItsServer() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")], launch: false)
        let url = try #require(URL(string: "oppi://workspace?path=/tmp/project&name=Project"))

        harness.opener.follow(AppOpenRequest(url: url, origin: .external))
        await harness.settle()
        #expect(harness.navigation.pendingWorkspaceDeepLink == nil)

        harness.opener.launchDidFinish()
        harness.opener.sceneDidBecomeActive()
        await harness.settle()

        let payload = try #require(harness.navigation.pendingWorkspaceDeepLink)
        #expect(payload.path == "/tmp/project")
        #expect(payload.name == "Project")
        #expect(payload.resolvedServerId == "server-a")
        #expect(harness.coordinator.activeServerId == "server-a")
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
    }

    @Test func inAppSessionLinkAtColdLaunchParksUntilLaunch() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")], launch: false)
        harness.addSession("source", workspaceId: "w1", to: "server-a")
        harness.addSession("target", workspaceId: "w1", to: "server-a")
        harness.navigation.open(.chat(.init(
            serverId: "server-a",
            sessionId: "source",
            workspaceId: "w1"
        )))

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "target",
            origin: .link
        )))
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.count == 1)

        harness.opener.launchDidFinish()
        harness.opener.sceneDidBecomeActive()
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.count == 2)
    }

    @Test func sceneSessionURLWaitsForUnlock() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a")],
            appLockTimeout: .immediately
        )
        harness.addSession("child", workspaceId: "w1", to: "server-a")
        let url = try #require(URL(string: "oppi://session/child"))

        harness.opener.follow(AppOpenRequest(url: url, origin: .external))
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)

        #expect(await harness.appLock.unlock())
        await harness.settle()
        harness.expectSessionRoute(serverId: "server-a", sessionId: "child")
    }

    // MARK: - In-app links

    @Test func timelineSessionLinkKeepsTheBackStackAndPreparesTheTarget() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("source", workspaceId: "w1", to: "server-a")
        harness.addSession("target", workspaceId: "w1", to: "server-a")
        harness.setAskDialog(sessionId: "target", on: "server-a")
        harness.navigation.open(.chat(.init(
            serverId: "server-a",
            sessionId: "source",
            workspaceId: "w1"
        )))

        harness.opener.follow(AppOpenRequest(
            url: try #require(URL(string: "oppi://session/target")),
            origin: .link,
            sourceServerID: "server-a"
        ))
        await harness.settle()

        #expect(harness.navigation.workspaceStackRouteElements.count == 2)
        harness.expectSessionRoute(serverId: "server-a", sessionId: "target")
        #expect(harness.connection("server-a").askRequestStore.pending(for: "target") != nil)
    }

    @Test func extensionSurfaceSessionLinkNavigatesLikeATimelineLink() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("source", workspaceId: "chat-workspace", to: "server-a")
        harness.addSession("target", workspaceId: "chat-workspace", to: "server-a")
        harness.navigation.open(.chat(.init(
            serverId: "server-a",
            sessionId: "source",
            workspaceId: "chat-workspace"
        )))

        // A widget's `oppi://session/<id>` link from the chat carries the
        // chat's server and workspace, exactly like a timeline link.
        harness.opener.follow(AppOpenRequest(
            url: try #require(URL(string: "oppi://session/target?workspaceId=chat-workspace")),
            origin: .link,
            sourceServerID: "server-a"
        ))
        await harness.settle()

        #expect(harness.navigation.workspaceStackRouteElements.count == 2)
        let route = try #require(harness.lastSessionRoute)
        #expect(route.sessionId == "target")
        #expect(route.workspaceId == "chat-workspace")
    }

    @Test func selfLinkToTheVisibleChatDoesNothing() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("source", workspaceId: "w1", to: "server-a")
        harness.navigation.open(.chat(.init(
            serverId: "server-a",
            sessionId: "source",
            workspaceId: "w1"
        )))
        let connection = harness.connection("server-a")
        connection.setSplitStreamCapabilitiesForTesting(sessionStream: true)
        connection.focusSession("source")

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "source",
            origin: .link
        )))
        await harness.settle()

        #expect(harness.navigation.workspaceStackRouteElements.count == 1)
    }

    @Test func staleInAppLinkIsDroppedInsteadOfGuessed() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a"), makeServer("server-b")])
        harness.addSession("other", workspaceId: "w1", to: "server-b")
        harness.addSession("target", workspaceId: "w1", to: "server-b")

        // The source server does not have the session: do not fall back to a
        // global guess.
        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "target",
            origin: .link
        )))
        await harness.settle()

        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
        #expect(harness.coordinator.activeServerId == "server-a")
    }

    /// Tool output, thinking and user rows have no chat context: their web and
    /// internal links open in Oppi; a session link and `mailto:` still go
    /// through the system, which hands an `oppi://` link back as a scene URL.
    @MainActor @Test func aRowWithoutAChatContextKeepsInternalURLsInOppi() throws {
        func request(_ raw: String) throws -> AppOpenRequest? {
            MarkdownLinkInteractionSupport.contextFreeRequest(for: try #require(URL(string: raw)))
        }
        #expect(try request("agent://3f2a") == .sessionPrefix(SessionOpen(sessionId: "3f2a", origin: .link)))
        let proc = try #require(URL(string: "proc://job-7"))
        #expect(try request("proc://job-7") == .unsupportedLink(proc))
        let page = try #require(URL(string: "https://example.com"))
        #expect(try request("https://example.com") == .webLink(page))
        #expect(try request("oppi://session/abc") == nil)
        #expect(try request("mailto:support@example.com") == nil)
    }

    @Test func anInAppLinkToASessionOlderThanTheRecentListAsksItsServer() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a"), makeServer("server-b")])
        var asked: [String] = []
        harness.coordinator._getSessionRecordForTesting = { serverId, id in
            asked.append(serverId)
            guard serverId == "server-a", id == "old" else { throw APIError.server(status: 404, message: "Not found") }
            return makeTestSession(id: "old", workspaceId: "w1", status: .stopped)
        }

        harness.opener.follow(.session(SessionOpen(serverId: "server-a", sessionId: "old", origin: .link)))
        await harness.settle()

        harness.expectSessionRoute(serverId: "server-a", sessionId: "old")
        #expect(asked == ["server-a"])
    }

    @Test func anInAppLinkToASessionNoServerHasSaysSoAndStaysPut() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.coordinator._getSessionRecordForTesting = { _, _ in throw APIError.server(status: 404, message: "Not found") }

        harness.opener.follow(.session(SessionOpen(serverId: "server-a", sessionId: "gone", origin: .link)))
        await harness.settle()

        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
        #expect(harness.connection("server-a").extensionToast == "Oppi can\u{2019}t find this session")
    }

    /// `history://<prefix>` opens the one loaded session of the link's server
    /// whose id begins with it; an exact id wins over a longer one it begins.
    @Test func aSessionPrefixOpensTheOneSessionItBegins() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a"), makeServer("server-b")])
        harness.addSession("3f2a-1111", workspaceId: "w1", to: "server-a")
        harness.addSession("9c1d-2222", workspaceId: "w1", to: "server-a")
        // Another server's session with the same prefix is not this link's.
        harness.addSession("3f2a-3333", workspaceId: "w1", to: "server-b")

        harness.opener.follow(.sessionPrefix(SessionOpen(serverId: "server-a", sessionId: "3f2a", origin: .link)))
        await harness.settle()
        harness.expectSessionRoute(serverId: "server-a", sessionId: "3f2a-1111")

        harness.addSession("9c1d", workspaceId: "w1", to: "server-a")
        harness.opener.follow(.sessionPrefix(SessionOpen(serverId: "server-a", sessionId: "9c1d", origin: .link)))
        await harness.settle()
        harness.expectSessionRoute(serverId: "server-a", sessionId: "9c1d")
    }

    @Test func anAmbiguousSessionPrefixSaysSoAndOpensNothing() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("3f2a-1111", workspaceId: "w1", to: "server-a")
        harness.addSession("3f2a-2222", workspaceId: "w1", to: "server-a")

        harness.opener.follow(.sessionPrefix(SessionOpen(serverId: "server-a", sessionId: "3f2a", origin: .link)))
        await harness.settle()

        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
        #expect(harness.connection("server-a").extensionToast == "More than one session starts with 3f2a")
    }

    @Test func anUnsupportedLinkSaysWhyAndOpensNothing() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        let url = try #require(URL(string: "proc://job-7"))

        harness.opener.follow(AppOpenRequest(url: url, origin: .link, sourceServerID: "server-a"))
        await harness.settle()

        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
        #expect(harness.recorder.systemURLs.isEmpty)
        #expect(harness.opener.invitePairingTask == nil)
        #expect(harness.connection("server-a").extensionToast == "Oppi can\u{2019}t open proc:// links here")
    }

    /// An internal URL tapped in a session opens that session's viewer, and only where its server
    /// shows the scheme; elsewhere it says it can't.
    @Test func anInternalURLInASessionOpensItsViewerWhereTheServerShowsIt() async throws {
        let url = try #require(URL(string: "proc://bash-3"))
        let request = AppOpenRequest(url: url, origin: .link, sourceServerID: "server-a", sourceSessionID: "s1")
        #expect(request == .pane(
            PaneLink(server: nil, route: .read(session: "s1", url: "proc://bash-3")),
            sourceServerID: "server-a"
        ))

        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("s1", workspaceId: "w1", to: "server-a")
        harness.opener.follow(request)
        await harness.settle()
        #expect(harness.connection("server-a").extensionToast == "Oppi can\u{2019}t open proc:// links here")
        #expect(harness.navigation.panes.pendingPanel(for: "s1") == nil)

        harness.connection("server-a").setInternalURLViewSchemesForTesting(["proc"])
        harness.opener.follow(request)
        await harness.settle()
        // The chat opens, with the viewer waiting to open beside it.
        #expect(harness.navigation.panes.pendingPanel(for: "s1") == .read(session: "s1", url: "proc://bash-3"))
    }

    @Test func inAppLinkWithoutASourceUsesTheUniqueMatch() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a"), makeServer("server-b")])
        harness.addSession("target", workspaceId: "w1", to: "server-b")

        harness.opener.follow(.session(SessionOpen(
            sessionId: "target",
            origin: .link
        )))
        await harness.settle()

        harness.expectSessionRoute(serverId: "server-b", sessionId: "target")
    }

    // MARK: - Servers

    @Test func pushForAnotherServerSwitchesAndRoutesThere() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a"), makeServer("server-b")])
        harness.addSession("child", workspaceId: "workspace-b", to: "server-b")
        #expect(harness.coordinator.activeServerId == "server-a")

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-b",
            sessionId: "child",
            origin: .external
        )))
        await harness.settle()

        #expect(harness.coordinator.activeServerId == "server-b")
        harness.expectSessionRoute(serverId: "server-b", sessionId: "child")
    }

    @Test func sceneSessionURLResolvesThroughTheCachedStores() async throws {
        // A session created by the share extension is not in memory until the
        // app asks its server for it.
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.coordinator._getSessionRecordForTesting = { _, id in
            makeTestSession(id: id, workspaceId: "w1", status: .busy)
        }

        harness.opener.follow(AppOpenRequest(
            url: try #require(URL(string: "oppi://session/shared-session")),
            origin: .external
        ))
        await harness.settle()

        harness.expectSessionRoute(serverId: "server-a", sessionId: "shared-session")
    }

    /// X10: a session link naming a server this device has not paired opens
    /// the pane's missing state rather than guessing another server.
    @Test func anUnpairedServerOpensTheMissingStateAndDropsTheRequest() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])

        harness.opener.follow(AppOpenRequest(
            url: try #require(URL(string: "oppi://session/child?server=unpaired-server")),
            origin: .external
        ))
        await harness.settle()

        #expect(harness.navigation.workspaceStackRouteElements == [
            .entry(PaneStackEntry(serverId: "unpaired-server", route: .session("child"))),
        ])
        #expect(harness.opener._parkedRequestForTesting == nil)
    }

    // MARK: - Thread links

    @Test func threadURLsMapToAThreadRequestWithTheSessionLinksValidation() throws {
        func request(_ raw: String, origin: OpenOrigin = .external, server: String? = nil) throws -> AppOpenRequest {
            AppOpenRequest(url: try #require(URL(string: raw)), origin: origin, sourceServerID: server)
        }

        #expect(try request("oppi://thread/root-1") == .thread(SessionOpen(sessionId: "root-1", origin: .external)))
        #expect(try request("oppi://thread/a%20b") == .thread(SessionOpen(sessionId: "a b", origin: .external)))
        // A URL must not choose the session's workspace (or its lock scope).
        #expect(try request("oppi://thread/child?workspaceId=w1") == .thread(SessionOpen(sessionId: "child", origin: .external)))
        // A link inside Oppi carries its source server.
        #expect(try request("oppi://thread/child", origin: .link, server: "server-a") == .thread(SessionOpen(
            serverId: "server-a", sessionId: "child", origin: .link
        )))
        for raw in ["oppi://thread", "oppi://thread/", "oppi://thread/a/b"] {
            let url = try #require(URL(string: raw))
            #expect(AppOpenRequest(url: url, origin: .external) == .invalidLink(url), Comment(rawValue: raw))
        }
    }

    @Test func aThreadLinkToADescendantOpensItsRootsThreadInTheList() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("root", workspaceId: "w1", to: "server-a")
        harness.addSession("child", parent: "root", workspaceId: "w1", to: "server-a")
        harness.addSession("grandchild", parent: "child", workspaceId: "w1", to: "server-a")

        harness.opener.follow(.thread(SessionOpen(serverId: "server-a", sessionId: "grandchild", origin: .external)))
        await harness.settle()

        #expect(harness.navigation.pendingThreadFocus == .init(serverId: "server-a", rootId: "root"))
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty, "The link lands on the list, not a chat")
        #expect(harness.connection("server-a").extensionToast == nil)

        // The root's own link opens its own thread.
        harness.navigation.pendingThreadFocus = nil
        harness.opener.follow(.thread(SessionOpen(serverId: "server-a", sessionId: "root", origin: .external)))
        await harness.settle()
        #expect(harness.navigation.pendingThreadFocus == .init(serverId: "server-a", rootId: "root"))
    }

    @Test func aThreadLinkReadsAncestorsThatAreNotLoadedToFindTheRoot() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("grandchild", parent: "child", workspaceId: "w1", to: "server-a")
        harness.connection("server-a")._getSessionRecordForTesting = { id in
            var session = makeTestSession(id: id, workspaceId: "w1", status: .stopped)
            session.parentSessionId = ["grandchild": "child", "child": "root"][id]
            return session
        }

        harness.opener.follow(.thread(SessionOpen(serverId: "server-a", sessionId: "grandchild", origin: .external)))
        await harness.settle()

        #expect(harness.navigation.pendingThreadFocus == .init(serverId: "server-a", rootId: "root"))
    }

    @Test func aThreadLinkSwitchesToTheServerThatHasTheSession() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a"), makeServer("server-b")])
        harness.addSession("root", workspaceId: "w1", to: "server-b")
        harness.addSession("child", parent: "root", workspaceId: "w1", to: "server-b")

        harness.opener.follow(.thread(SessionOpen(serverId: "server-b", sessionId: "child", origin: .external)))
        await harness.settle()

        #expect(harness.coordinator.activeServerId == "server-b")
        #expect(harness.navigation.pendingThreadFocus == .init(serverId: "server-b", rootId: "root"))
    }

    @Test func aThreadLinkToAnUnknownSessionShowsTheListAndANotice() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        // The server answers 404: it does not have the session.
        harness.connection("server-a")._getSessionRecordForTesting = { _ in throw APIError.server(status: 404, message: "Not found") }
        harness.coordinator._getSessionRecordForTesting = { _, _ in throw APIError.server(status: 404, message: "Not found") }

        // Named server, and a link that names none.
        harness.opener.follow(.thread(SessionOpen(serverId: "server-a", sessionId: "gone", origin: .external)))
        await harness.settle()
        #expect(harness.navigation.pendingThreadFocus == nil)
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
        #expect(harness.connection("server-a").extensionToast == "Session not found for this thread link")

        harness.connection("server-a").extensionToast = nil
        harness.opener.follow(.thread(SessionOpen(sessionId: "gone", origin: .external)))
        await harness.settle()
        #expect(harness.navigation.pendingThreadFocus == nil)
        #expect(harness.connection("server-a").extensionToast == "Session not found for this thread link")
    }

    /// A server that did not answer is not a session that does not exist: no "not found" notice, the list
    /// stays where it was, and the request waits for the next foreground like an unreachable session link.
    @Test func aThreadLinkThatCouldNotAskTheServerIsNotANotFound() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.connection("server-a")._getSessionRecordForTesting = { _ in throw URLError(.notConnectedToInternet) }
        harness.coordinator._getSessionRecordForTesting = { _, _ in throw URLError(.notConnectedToInternet) }
        harness.navigation.open(.chat(.init(serverId: "server-a", sessionId: "current", workspaceId: "w1")))

        for link in [
            SessionOpen(serverId: "server-a", sessionId: "gone", origin: .external),
            SessionOpen(sessionId: "gone", origin: .external),
        ] {
            harness.connection("server-a").extensionToast = nil
            harness.opener.follow(.thread(link))
            await harness.settle()

            #expect(harness.navigation.pendingThreadFocus == nil)
            #expect(!harness.navigation.workspaceStackRouteElements.isEmpty, "The screen is not reset for a link that did not resolve")
            #expect(harness.connection("server-a").extensionToast == "Could not reach server-a")
            #expect(harness.opener._parkedRequestForTesting == .thread(link))
        }
    }

    /// A newer open supersedes a thread link that is still reading an ancestor: the older link must not
    /// open its thread when the read returns.
    @Test func aNewerLinkWinsOverAThreadLinkStillReadingAnAncestor() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("grandchild", parent: "child", workspaceId: "w1", to: "server-a")
        harness.addSession("other-root", workspaceId: "w1", to: "server-a")
        var release: CheckedContinuation<Void, Never>?
        harness.connection("server-a")._getSessionRecordForTesting = { id in
            if id == "child" { await withCheckedContinuation { release = $0 } }
            var session = makeTestSession(id: id, workspaceId: "w1", status: .stopped)
            session.parentSessionId = ["grandchild": "child", "child": "root"][id]
            return session
        }

        harness.opener.follow(.thread(SessionOpen(serverId: "server-a", sessionId: "grandchild", origin: .external)))
        for _ in 0..<500 where release == nil { await Task.yield() }
        #expect(release != nil, "The first link should be reading its missing ancestor")

        harness.opener.follow(.thread(SessionOpen(serverId: "server-a", sessionId: "other-root", origin: .external)))
        await harness.settle()
        #expect(harness.navigation.pendingThreadFocus == .init(serverId: "server-a", rootId: "other-root"))

        harness.navigation.pendingThreadFocus = nil
        release?.resume()
        for _ in 0..<200 { await Task.yield() }
        #expect(harness.navigation.pendingThreadFocus == nil, "The superseded link must not open its thread")
    }

    /// The lock gate is the session link's: a record that names a locked workspace is refused after it loads.
    @Test func aThreadLinkToASessionInALockedWorkspaceIsRefusedAndRestoresTheServer() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a"), makeServer("server-b")],
            authOutcomes: [.cancelled]
        )
        let target = harness.connection("server-b")
        // Only the loaded record names the locked workspace, so the gate before the switch cannot know it.
        target._getSessionRecordForTesting = { id in makeTestSession(id: id, workspaceId: "w2", status: .busy) }
        harness.scopedLock.sessionLookup = { [weak harness] serverId, sessionId in
            harness?.connection(serverId).sessionStore.session(id: sessionId)
        }
        harness.scopedLock.lock(.workspace(serverId: "server-b", workspaceId: "w2"))

        harness.opener.follow(.thread(SessionOpen(serverId: "server-b", sessionId: "locked", origin: .external)))
        await harness.settle()

        #expect(harness.coordinator.activeServerId == "server-a")
        #expect(harness.navigation.pendingThreadFocus == nil)
    }

    // MARK: - Loaded sessions open before the network answers

    /// A slow network (Tailscale SOCKS) must not hold a link to a session the phone already has: the
    /// route is up while the record refresh is still out, and the refresh lands behind it.
    @Test func aLoadedSessionLinkPushesBeforeTheRecordRefreshReturns() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("child", workspaceId: "w1", to: "server-a")
        let connection = harness.connection("server-a")
        var release: CheckedContinuation<Void, Never>?
        connection._getSessionRecordForTesting = { id in
            await withCheckedContinuation { release = $0 }
            return makeTestSession(id: id, workspaceId: "w1", status: .stopped)
        }
        var dialogReads = 0
        connection._getSessionDialogsForTesting = { _ in
            dialogReads += 1
            return APIClient.SessionDialogsResponse(dialogs: [], serverNow: 1)
        }
        var logged: [String: String] = [:]
        harness.opener._linkOpenedForTesting = { logged = $0 }

        harness.opener.follow(.session(SessionOpen(serverId: "server-a", sessionId: "child", origin: .link)))
        for _ in 0..<500 where release == nil || harness.lastSessionRoute == nil { await Task.yield() }

        harness.expectSessionRoute(serverId: "server-a", sessionId: "child")
        #expect(release != nil, "The refresh is still out when the route is up")
        #expect(dialogReads == 0)
        #expect(connection.sessionStore.session(id: "child")?.status == .busy, "The chat opens from the cached record")
        #expect(logged["path"] == "cached")
        #expect(logged["recordRefreshMs"] == nil)

        release?.resume()
        await harness.settle()
        #expect(connection.sessionStore.session(id: "child")?.status == .stopped, "The refresh still lands")
        #expect(dialogReads == 1, "Pending dialogs still hydrate behind the route")
        #expect(harness.traceReads == 0, "The chat loads its own timeline; a late prefetch could overwrite its cache")
    }

    /// Only a record that names its workspace gives the lock scope; any other session still waits for
    /// the record before it is pushed, so a locked workspace can never be shown early.
    @Test func aSessionThatIsNotLoadedStillWaitsForItsRecordBeforeTheRoute() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        let connection = harness.connection("server-a")
        var release: CheckedContinuation<Void, Never>?
        connection._getSessionRecordForTesting = { id in
            await withCheckedContinuation { release = $0 }
            return makeTestSession(id: id, workspaceId: "w1", status: .busy)
        }
        var logged: [String: String] = [:]
        harness.opener._linkOpenedForTesting = { logged = $0 }

        harness.opener.follow(.session(SessionOpen(serverId: "server-a", sessionId: "fresh", origin: .external)))
        for _ in 0..<500 where release == nil { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }
        #expect(release != nil)
        #expect(harness.lastSessionRoute == nil, "No record yet: nothing to gate on")

        release?.resume()
        await harness.settle()
        harness.expectSessionRoute(serverId: "server-a", sessionId: "fresh")
        #expect(logged["path"] == "blocking")
    }

    /// The cached record names a locked workspace: the prompt comes before the route and before the
    /// refresh, and a cancel leaves focus, the claim, and the route untouched.
    @Test func aLoadedSessionInALockedWorkspaceAsksBeforeItOpensAndCancelLeavesNothing() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")], authOutcomes: [.cancelled])
        harness.addSession("locked", workspaceId: "w2", to: "server-a")
        let connection = harness.connection("server-a")
        var refreshes = 0
        connection._getSessionRecordForTesting = { id in
            refreshes += 1
            return makeTestSession(id: id, workspaceId: "w2", status: .busy)
        }
        harness.scopedLock.sessionLookup = { [weak harness] serverId, sessionId in
            harness?.connection(serverId).sessionStore.session(id: sessionId)
        }
        harness.scopedLock.lock(.workspace(serverId: "server-a", workspaceId: "w2"))

        harness.opener.follow(.session(SessionOpen(serverId: "server-a", sessionId: "locked", origin: .link)))
        await harness.settle()

        #expect(harness.lastSessionRoute == nil)
        #expect(refreshes == 0)
        #expect(connection.sessionStore.activeSessionId == nil)
        #expect(connection.focusedSessionId == nil)
        #expect(!connection.focusedStreamBinder.externalOpenClaimBlocks("other"))
    }

    /// A successful unlock opens the loaded session without waiting for the network either.
    @Test func aLoadedSessionInALockedWorkspaceOpensAfterUnlockBeforeTheRefreshReturns() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")], authOutcomes: [.success])
        harness.addSession("locked", workspaceId: "w2", to: "server-a")
        let connection = harness.connection("server-a")
        var release: CheckedContinuation<Void, Never>?
        connection._getSessionRecordForTesting = { id in
            await withCheckedContinuation { release = $0 }
            return makeTestSession(id: id, workspaceId: "w2", status: .busy)
        }
        harness.scopedLock.sessionLookup = { [weak harness] serverId, sessionId in
            harness?.connection(serverId).sessionStore.session(id: sessionId)
        }
        harness.scopedLock.lock(.workspace(serverId: "server-a", workspaceId: "w2"))

        harness.opener.follow(.session(SessionOpen(serverId: "server-a", sessionId: "locked", origin: .link)))
        for _ in 0..<500 where release == nil || harness.lastSessionRoute == nil { await Task.yield() }

        harness.expectSessionRoute(serverId: "server-a", sessionId: "locked")
        #expect(release != nil)
        release?.resume()
        await harness.settle()
    }

    /// A refreshed record can move the session (a re-import into another workspace, a terminal
    /// takeover) into a locked workspace the cache did not know. The route is taken off the stack when
    /// the prompt is cancelled, the server the open switched away from comes back, and nothing else
    /// about the session loads.
    @Test func aLockDiscoveredOnlyByTheRefreshTakesTheOpenedSessionBackOffScreen() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a"), makeServer("server-b")],
            authOutcomes: [.cancelled]
        )
        harness.addSession("child", workspaceId: "w1", to: "server-b")
        let connection = harness.connection("server-b")
        var release: CheckedContinuation<Void, Never>?
        var dialogReads = 0
        connection._getSessionRecordForTesting = { id in
            await withCheckedContinuation { release = $0 }
            return makeTestSession(id: id, workspaceId: "w2", status: .busy)
        }
        connection._getSessionDialogsForTesting = { _ in
            dialogReads += 1
            return APIClient.SessionDialogsResponse(dialogs: [], serverNow: 1)
        }
        harness.lockWorkspace("w2", on: "server-b")

        harness.opener.follow(.session(SessionOpen(serverId: "server-b", sessionId: "child", origin: .external)))
        for _ in 0..<500 where release == nil || harness.lastSessionRoute == nil { await Task.yield() }
        harness.expectSessionRoute(serverId: "server-b", sessionId: "child")

        release?.resume()
        await harness.settle()

        #expect(harness.lastSessionRoute == nil, "The locked workspace's session is not left on screen")
        #expect(harness.coordinator.activeServerId == "server-a")
        #expect(dialogReads == 0, "Nothing else about the session loads after the cancel")
        #expect(connection.sessionStore.activeSessionId == nil)
        #expect(!connection.focusedStreamBinder.externalOpenClaimBlocks("other"))
    }

    /// An open a newer one replaced asks nobody (the route's own gate covers the moved session), but
    /// its refresh still lands: the store must hold the session's new workspace for that gate, and for
    /// Back to the chat later. A real request is cancelled with its task, so the stub fails when it is.
    @Test func aSupersededLoadedOpenStillLandsItsRefreshButNeverPrompts() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")], authOutcomes: [.cancelled])
        harness.addSession("child", workspaceId: "w1", to: "server-a")
        harness.addSession("other", workspaceId: "w1", to: "server-a")
        let connection = harness.connection("server-a")
        var release: CheckedContinuation<Void, Never>?
        connection._getSessionRecordForTesting = { id in
            if id == "child" {
                await withCheckedContinuation { release = $0 }
                try Task.checkCancellation()
            }
            return makeTestSession(id: id, workspaceId: id == "child" ? "w2" : "w1", status: .busy)
        }
        harness.lockWorkspace("w2", on: "server-a")

        harness.opener.follow(.session(SessionOpen(serverId: "server-a", sessionId: "child", origin: .link)))
        for _ in 0..<500 where release == nil || harness.lastSessionRoute == nil { await Task.yield() }
        harness.opener.follow(.session(SessionOpen(serverId: "server-a", sessionId: "other", origin: .link)))
        for _ in 0..<500 where harness.lastSessionRoute?.sessionId != "other" { await Task.yield() }
        harness.expectSessionRoute(serverId: "server-a", sessionId: "other")

        release?.resume()
        for _ in 0..<500 where connection.sessionStore.session(id: "child")?.workspaceId != "w2" { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }

        #expect(connection.sessionStore.session(id: "child")?.workspaceId == "w2", "The refresh lands in the store")
        #expect(harness.authenticator.prompts == 0, "A replaced open must not prompt")
        #expect(harness.stackSessionIds == ["child", "other"], "The newer open's screen is untouched")
    }

    /// The prompt is already up when a newer open replaces this one. A refusal still takes the locked
    /// session's route off the stack, so Back from the newer screen never reaches its chat, and it
    /// leaves the newer screen (and the server it is on) alone.
    @Test func aRefusedLockTakesTheSessionOffTheStackEvenIfAnotherOpenReplacedItWhileAsking() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a"), makeServer("server-b")],
            authOutcomes: [.cancelled]
        )
        harness.addSession("child", workspaceId: "w1", to: "server-b")
        harness.addSession("other", workspaceId: "w1", to: "server-b")
        let connection = harness.connection("server-b")
        var release: CheckedContinuation<Void, Never>?
        connection._getSessionRecordForTesting = { id in
            if id == "child" { await withCheckedContinuation { release = $0 } }
            return makeTestSession(id: id, workspaceId: id == "child" ? "w2" : "w1", status: .busy)
        }
        harness.lockWorkspace("w2", on: "server-b")
        harness.authenticator.holdsPrompts = true

        harness.opener.follow(.session(SessionOpen(serverId: "server-b", sessionId: "child", origin: .link)))
        for _ in 0..<500 where release == nil || harness.lastSessionRoute == nil { await Task.yield() }
        release?.resume()
        for _ in 0..<500 where !harness.authenticator.isAsking { await Task.yield() }
        #expect(harness.authenticator.isAsking, "The refreshed lock scope asks")

        harness.opener.follow(.session(SessionOpen(serverId: "server-b", sessionId: "other", origin: .link)))
        for _ in 0..<500 where harness.lastSessionRoute?.sessionId != "other" { await Task.yield() }
        harness.expectSessionRoute(serverId: "server-b", sessionId: "other")

        harness.authenticator.answer(.cancelled)
        for _ in 0..<500 where harness.stackSessionIds.contains("child") { await Task.yield() }

        #expect(harness.stackSessionIds == ["other"], "Back must not reach the locked session")
        #expect(harness.coordinator.activeServerId == "server-b", "The newer open owns the server")
    }

    /// The person tapped another screen themselves (the opener never heard of it) before the refused
    /// prompt: the locked session's route goes, the screen they chose and its server stay.
    @Test func aRefusedLockAfterTheUserNavigatedOnLeavesTheirScreenAndServerAlone() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a"), makeServer("server-b")],
            authOutcomes: [.cancelled]
        )
        harness.addSession("child", workspaceId: "w1", to: "server-b")
        let connection = harness.connection("server-b")
        var release: CheckedContinuation<Void, Never>?
        connection._getSessionRecordForTesting = { id in
            await withCheckedContinuation { release = $0 }
            return makeTestSession(id: id, workspaceId: "w2", status: .busy)
        }
        harness.lockWorkspace("w2", on: "server-b")

        harness.opener.follow(.session(SessionOpen(serverId: "server-b", sessionId: "child", origin: .link)))
        for _ in 0..<500 where release == nil || harness.lastSessionRoute == nil { await Task.yield() }
        harness.navigation.open(.chat(WorkspaceSessionNavTarget(
            serverId: "server-b",
            sessionId: "manual",
            workspaceId: "w1"
        )), from: .link)

        release?.resume()
        await harness.settle()

        #expect(harness.stackSessionIds == ["manual"])
        #expect(harness.coordinator.activeServerId == "server-b", "Only a session still on screen restores the server")
    }

    @Test func aLoadedThreadLinkOpensBeforeTheRecordRefreshReturns() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("root", workspaceId: "w1", to: "server-a")
        harness.addSession("child", parent: "root", workspaceId: "w1", to: "server-a")
        let connection = harness.connection("server-a")
        var release: CheckedContinuation<Void, Never>?
        connection._getSessionRecordForTesting = { id in
            await withCheckedContinuation { release = $0 }
            var session = makeTestSession(id: id, workspaceId: "w1", status: .busy)
            session.parentSessionId = "root"
            return session
        }

        harness.opener.follow(.thread(SessionOpen(serverId: "server-a", sessionId: "child", origin: .external)))
        for _ in 0..<500 where release == nil || harness.navigation.pendingThreadFocus == nil { await Task.yield() }

        #expect(harness.navigation.pendingThreadFocus == .init(serverId: "server-a", rootId: "root"))
        #expect(release != nil, "The refresh is still out when the thread is open")
        release?.resume()
        await harness.settle()
    }

    /// The thread is already open when the refresh says the session is gone: a notice, not a silent miss.
    @Test func aLoadedThreadLinkToASessionTheRefreshSaysIsGoneToastsAfterOpening() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("root", workspaceId: "w1", to: "server-a")
        harness.addSession("child", parent: "root", workspaceId: "w1", to: "server-a")
        harness.connection("server-a")._getSessionRecordForTesting = { _ in
            throw APIError.server(status: 404, message: "Not found")
        }

        harness.opener.follow(.thread(SessionOpen(serverId: "server-a", sessionId: "child", origin: .external)))
        await harness.settle()

        #expect(harness.navigation.pendingThreadFocus == .init(serverId: "server-a", rootId: "root"))
        #expect(harness.connection("server-a").extensionToast == "Session not found for this thread link")
    }

    /// The refresh moves a thread's session into a locked workspace and the prompt is refused: while
    /// the list the link opened is still showing, the server comes back; once the person has gone on
    /// to another screen, nothing of theirs moves.
    @Test(arguments: [false, true])
    func aRefusedLockAfterAThreadOpensRestoresTheServerOnlyWhileTheListIsShowing(navigatedOn: Bool) async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a"), makeServer("server-b")],
            authOutcomes: [.cancelled]
        )
        harness.addSession("root", workspaceId: "w1", to: "server-b")
        harness.addSession("child", parent: "root", workspaceId: "w1", to: "server-b")
        var release: CheckedContinuation<Void, Never>?
        harness.connection("server-b")._getSessionRecordForTesting = { id in
            await withCheckedContinuation { release = $0 }
            var session = makeTestSession(id: id, workspaceId: "w2", status: .busy)
            session.parentSessionId = id == "child" ? "root" : nil
            return session
        }
        harness.lockWorkspace("w2", on: "server-b")

        harness.opener.follow(.thread(SessionOpen(serverId: "server-b", sessionId: "child", origin: .external)))
        for _ in 0..<500 where release == nil || harness.navigation.pendingThreadFocus == nil { await Task.yield() }
        if navigatedOn {
            harness.navigation.open(.chat(WorkspaceSessionNavTarget(
                serverId: "server-b",
                sessionId: "manual",
                workspaceId: "w1"
            )), from: .link)
        }
        release?.resume()
        await harness.settle()

        #expect(harness.coordinator.activeServerId == (navigatedOn ? "server-b" : "server-a"))
        #expect(harness.stackSessionIds == (navigatedOn ? ["manual"] : []))
    }

    @Test func unreachableServerKeepsTheRequestAndRetriesOnTheNextForeground() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("child", workspaceId: "w1", to: "server-a")
        harness.unreachableServers = ["server-a"]

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "child",
            origin: .external
        )))
        await harness.settle()

        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
        #expect(harness.connection("server-a").extensionToast == "Could not reach server-a")
        #expect(harness.opener._parkedRequestForTesting != nil)

        // Still down: one more foreground attempt, still parked.
        harness.opener.sceneDidBecomeActive()
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)

        harness.unreachableServers = []
        harness.opener.sceneDidBecomeActive()
        await harness.settle()

        harness.expectSessionRoute(serverId: "server-a", sessionId: "child")
        #expect(harness.opener._parkedRequestForTesting == nil)
    }

    @Test func aNewerRequestReplacesTheParkedOne() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("first", workspaceId: "w1", to: "server-a")
        harness.addSession("second", workspaceId: "w1", to: "server-a")
        harness.unreachableServers = ["server-a"]

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "first",
            origin: .external
        )))
        await harness.settle()
        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "second",
            origin: .external
        )))
        await harness.settle()

        harness.unreachableServers = []
        harness.opener.sceneDidBecomeActive()
        await harness.settle()

        harness.expectSessionRoute(serverId: "server-a", sessionId: "second")
    }

    // MARK: - App Lock and scoped locks

    @Test(arguments: [
        AppLockUnlockOutcome.success,
        AppLockUnlockOutcome.cancelled,
        AppLockUnlockOutcome.backgrounded,
    ])
    func lockedOpenWaitsForUnlock(_ outcome: AppLockUnlockOutcome) async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a")],
            appLockTimeout: .immediately,
            authOutcomes: outcome == .success ? [.success] : [.cancelled]
        )
        harness.addSession("child", workspaceId: "w1", to: "server-a")

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "child",
            origin: .external
        )))
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)

        switch outcome {
        case .success:
            #expect(await harness.appLock.unlock())
            await harness.settle()
            harness.expectSessionRoute(serverId: "server-a", sessionId: "child")
        case .cancelled:
            #expect(!(await harness.appLock.unlock()))
            await harness.settle()
            #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
        case .backgrounded:
            harness.appLock.appDidEnterBackground()
            await harness.settle()
            #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
        }
    }

    @Test func aLockedOpenNeverPairsOrNavigatesBehindTheCover() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a")],
            appLockTimeout: .immediately
        )
        harness.addSession("child", workspaceId: "w1", to: "server-a")

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "child",
            origin: .external
        )))
        harness.opener.follow(.webLink(try #require(URL(string: "https://example.com/docs"))))
        await harness.settle()

        #expect(harness.recorder.browserURLs.isEmpty)
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
    }

    @Test func cancelledScopedUnlockLeavesServerAndRouteAlone() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a"), makeServer("server-b")],
            authOutcomes: [.cancelled]
        )
        harness.addSession("current", workspaceId: "w1", to: "server-a")
        harness.addSession("locked", workspaceId: "w2", to: "server-b")
        harness.navigation.open(.chat(.init(
            serverId: "server-a",
            sessionId: "current",
            workspaceId: "w1"
        )))
        harness.scopedLock.lock(.session(serverId: "server-b", sessionId: "locked"), workspaceId: "w2")

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-b",
            sessionId: "locked",
            origin: .external
        )))
        await harness.settle()

        #expect(harness.coordinator.activeServerId == "server-a")
        harness.expectSessionRoute(serverId: "server-a", sessionId: "current")
        #expect(harness.opener._parkedRequestForTesting == nil)
    }

    // MARK: - Invites

    @Test func inviteRunsDuringLaunchWithoutWaiting() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")], launch: false)
        let url = try #require(URL(string: "oppi://connect?v=3&invite=bogus"))

        harness.opener.follow(.invite(url))
        await harness.settle()

        #expect(harness.connection("server-a").extensionToast == "This is not an Oppi pairing link.")
    }

    @Test func aNewerInviteEndsTheWaitOfTheOneBefore() async throws {
        // The newer link has no pairing in it, so only taking over ends the wait.
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("child", workspaceId: "w1", to: "server-a")
        let attempt = harness.opener.invitePairingGate.beginIncoming()
        harness.opener.invitePairingGate.markStarted(attempt)
        let withdrawals = Withdrawals()
        let server = try #require(URL(string: "https://studio.example.com"))
        let pairing = Task { @MainActor in
            _ = try? await PairingEnrollment.complete(
                at: server,
                start: .approvalRequired(PairingApprovalRequired(
                    status: "approval_required", approvalId: "pa_1", pendingToken: "pw_1", expiresAt: 4_102_444_800_000
                )),
                poll: { _, _ in .pending(expiresAt: 4_102_444_800_000) },
                withdraw: withdrawals.record
            )
        }
        harness.opener.invitePairingTask = pairing
        harness.opener.invitePairingWait = PairingWait(host: "studio.example.com", expiresAt: 4_102_444_800_000, approvalCode: "482913")

        harness.opener.follow(.invite(try #require(URL(string: "oppi://connect?v=3&invite=bogus"))))
        await harness.settle()
        await pairing.value

        #expect(withdrawals.all == ["pa_1 pw_1"], "the other devices go on asking for the old request")
        #expect(harness.opener.invitePairingWait == nil)
        #expect(pairing.isCancelled, "only a cancelled attempt revokes a credential that still arrives")
        #expect(!harness.opener.invitePairingGate.inFlight)

        harness.opener.follow(.session(SessionOpen(serverId: "server-a", sessionId: "child", origin: .external)))
        await harness.settle()
        harness.expectSessionRoute(serverId: "server-a", sessionId: "child")
    }

    @Test func sessionRequestDuringInviteBootstrapOpensAfterItFinishes() async throws {
        // The invite holds the app; a session tap that arrives then must not be
        // lost. This is the regression for the one-shot launch consume.
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("child", workspaceId: "w1", to: "server-a")

        let attempt = harness.opener.invitePairingGate.beginIncoming()
        harness.opener.invitePairingGate.markStarted(attempt)

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "child",
            origin: .external
        )))
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)

        harness.opener.invitePairingGate.markFinished(attempt)
        harness.opener.drainParkedIfPossible()
        await harness.settle()

        harness.expectSessionRoute(serverId: "server-a", sessionId: "child")
    }

    @Test func workspaceLinkWaitsForUnlock() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a")],
            appLockTimeout: .immediately
        )
        harness.navigation.app.launchPhase = .ready
        harness.navigation.app.showOnboarding = false
        let url = try #require(URL(string: "oppi://workspace?path=/tmp/project&name=Locked"))

        harness.opener.follow(AppOpenRequest(url: url, origin: .external))
        await harness.settle()
        #expect(harness.navigation.pendingWorkspaceDeepLink == nil)

        #expect(await harness.appLock.unlock())
        await harness.settle()
        #expect(harness.navigation.pendingWorkspaceDeepLink?.path == "/tmp/project")
    }

    @Test func inviteWaitsForThePairingList() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")], launch: false)
        var releaseLoad: CheckedContinuation<Void, Never>?
        harness.opener.awaitPairedServers = {
            await withCheckedContinuation { releaseLoad = $0 }
        }

        harness.opener.follow(.invite(try #require(URL(string: "oppi://connect?v=3&invite=bogus"))))
        for _ in 0..<1_000 where releaseLoad == nil {
            await Task.yield()
        }
        let release = try #require(releaseLoad)
        #expect(harness.connection("server-a").extensionToast == nil)

        release.resume()
        await harness.settle()
        #expect(harness.connection("server-a").extensionToast == "This is not an Oppi pairing link.")
    }

    /// Another server becomes active while the paired one's lists are read: each list keeps its own.
    @Test func aPairedServersSessionsStayInItsOwnList() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a"), makeServer("server-b")])
        harness.addSession("in-a", workspaceId: "w1", to: "server-a")
        let paired = harness.connection("server-b")
        harness.listings.withLock {
            $0["/workspaces"] = #"{"workspaces":[{"id":"w2","name":"B","skills":[],"createdAt":0,"updatedAt":0}]}"#
            $0["/skills"] = #"{"skills":[]}"#
            $0["/sessions/recent"] = #"""
            {"sessions":[{"id":"in-b","workspaceId":"w2","status":"ready","createdAt":0,"lastActivity":1000,"messageCount":1,"tokens":{"input":0,"output":0},"cost":0}]}
            """#
        }
        #expect(harness.coordinator.restoreActiveServer("server-b"))
        paired._onRefreshEventForTesting = { message, _, _ in
            if message == "session_list.start" { #expect(harness.coordinator.restoreActiveServer("server-a")) }
        }

        await harness.opener.showPaired(.init(serverId: "server-b", name: "B", selected: true))

        #expect(harness.coordinator.activeServerId == "server-a")
        #expect(harness.connection("server-a").sessionStore.sessions.map(\.id) == ["in-a"])
        #expect(paired.sessionStore.sessions.map(\.id) == ["in-b"])
        #expect(harness.navigation.chosenServerId == "server-b")
    }

    @Test func inviteWaitsForUnlock() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a")],
            appLockTimeout: .immediately,
            launch: false
        )
        harness.opener.follow(.invite(try #require(URL(string: "oppi://connect?v=3&invite=bogus"))))
        await harness.settle()
        #expect(harness.connection("server-a").extensionToast == nil)

        #expect(await harness.appLock.unlock())
        await harness.settle()
        #expect(harness.connection("server-a").extensionToast == "This is not an Oppi pairing link.")
    }

    @Test func quickSessionWaitsForUnlock() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a")],
            appLockTimeout: .immediately,
            launch: false
        )
        harness.navigation.app.launchPhase = .ready
        harness.navigation.app.showOnboarding = false
        harness.opener.launchDidFinish()

        harness.opener.follow(.quickSession(QuickSessionStart(mode: .message)))
        await harness.settle()
        #expect(!harness.navigation.showQuickSession)

        #expect(await harness.appLock.unlock())
        await harness.settle()
        #expect(harness.navigation.showQuickSession)
    }

    // MARK: - Siri and Quick Session

    @Test func siriReceiptOpensWithTheCreatedRowAndDraft() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        let receipt = IntentSessionOpenTrigger.Receipt(
            requestID: harness.intentTrigger.issueRequestID(),
            serverId: "server-a",
            sessionId: "created",
            workspaceId: "w1",
            unsentPrompt: "Write the release notes",
            session: makeTestSession(id: "created", workspaceId: "w1", status: .busy)
        )
        harness.intentTrigger.enqueue(receipt)

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "created",
            workspaceId: "w1",
            origin: .external,
            startedSessionRequestID: receipt.requestID
        )))
        await harness.settle()

        harness.expectSessionRoute(serverId: "server-a", sessionId: "created")
        #expect(harness.connection("server-a").sessionStore.session(id: "created") != nil)
        let key = try #require(ComposerDraftKey(
            serverID: "server-a",
            workspaceID: "w1",
            sessionID: "created"
        ))
        #expect(harness.composerDraftStore.record(for: key)?.payload.text == "Write the release notes")
        #expect(harness.intentTrigger.peek() == nil)
    }

    @Test func aMessageAnIntentCouldNotSendWaitsAsTheSessionsDraft() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        #expect(await harness.opener.keepUnsentPrompt("Water the plants", serverId: "server-a", sessionId: "held", workspaceId: "w1"))
        let key = try #require(ComposerDraftKey(serverID: "server-a", workspaceID: "w1", sessionID: "held"))
        #expect(harness.composerDraftStore.record(for: key)?.payload.text == "Water the plants")
    }

    @Test func leftoverSiriReceiptOpensAtLaunch() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")], launch: false)
        harness.addSession("created", workspaceId: "w1", to: "server-a")
        harness.intentTrigger.enqueue(IntentSessionOpenTrigger.Receipt(
            requestID: harness.intentTrigger.issueRequestID(),
            serverId: "server-a",
            sessionId: "created",
            workspaceId: "w1",
            unsentPrompt: nil,
            session: nil
        ))

        harness.opener.launchDidFinish()
        harness.opener.sceneDidBecomeActive()
        await harness.settle()

        harness.expectSessionRoute(serverId: "server-a", sessionId: "created")
    }

    @Test func quickSessionWaitsForLaunchAndDropsWhenOneIsShowing() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")], launch: false)
        harness.navigation.app.launchPhase = .ready
        harness.navigation.app.showOnboarding = false

        harness.opener.follow(.quickSession(QuickSessionStart(mode: .dictation)))
        await harness.settle()
        #expect(!harness.navigation.showQuickSession)

        harness.opener.launchDidFinish()
        harness.opener.sceneDidBecomeActive()
        await harness.settle()
        #expect(harness.navigation.showQuickSession)
        #expect(harness.navigation.pendingQuickSessionStart?.mode == .dictation)

        // A second request while the sheet is up is dropped, never queued.
        harness.opener.follow(.quickSession(QuickSessionStart(mode: .liveVoice)))
        await harness.settle()
        #expect(harness.navigation.pendingQuickSessionStart?.mode == .dictation)
    }

    // MARK: - Repair: App Lock, lock scope, lifetime

    @Test func parkedRequestWaitsForUnlockBeforeDraining() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a")],
            authOutcomes: [.cancelled, .success],
            launch: false
        )
        harness.addSession("child", workspaceId: "w1", to: "server-a")

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "child",
            origin: .external
        )))
        await harness.settle()
        #expect(harness.opener._parkedRequestForTesting != nil)

        // The request is parked for launch; lock the app before launch finishes.
        harness.appLock.setTimeout(.immediately)
        harness.appLock.appDidEnterBackground()
        harness.opener.sceneDidEnterBackground()
        harness.opener.launchDidFinish()

        // Foreground auto-prompts once; cancel it and stay locked.
        if let autoUnlock = harness.appLock.sceneDidBecomeActive() {
            #expect(await autoUnlock.value == false)
        }
        harness.opener.sceneDidBecomeActive()
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)

        #expect(await harness.appLock.unlock())
        await harness.settle()
        harness.expectSessionRoute(serverId: "server-a", sessionId: "child")
    }

    @Test func scopedLockedTargetBehindAppLockStillAsks() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a")],
            appLockTimeout: .immediately,
            authOutcomes: [.success, .success]
        )
        harness.addSession("child", workspaceId: "w1", to: "server-a")
        harness.scopedLock.lock(
            .session(serverId: "server-a", sessionId: "child"),
            workspaceId: "w1"
        )

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "child",
            origin: .external
        )))
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)

        #expect(await harness.appLock.unlock())
        await harness.settle()
        // App Lock's deferred request ran the scoped gate, which asked and
        // succeeded; it was not silently dropped behind the lock.
        harness.expectSessionRoute(serverId: "server-a", sessionId: "child")
    }

    @Test func urlWorkspaceHintCannotChooseTheScopedLockScope() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a"), makeServer("server-b")],
            authOutcomes: [.cancelled]
        )
        // The session lives on the non-active server, so a pre-switch pass
        // would also switch servers.
        harness.addSession("child", workspaceId: "w1", to: "server-b")
        harness.scopedLock.sessionLookup = { [weak harness] serverId, sessionId in
            harness?.connection(serverId).sessionStore.session(id: sessionId)
        }
        // The session's workspace is locked.
        harness.scopedLock.lock(
            .workspace(serverId: "server-b", workspaceId: "w1")
        )

        // A URL hint must not move the lock scope off that workspace.
        harness.opener.follow(AppOpenRequest(
            url: try #require(URL(string: "oppi://session/child?workspaceId=other")),
            origin: .external
        ))
        await harness.settle()

        #expect(harness.coordinator.activeServerId == "server-a")
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
    }

    @Test func quickSessionParkedDuringOnboardingOpensWhenItClears() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.navigation.app.launchPhase = .ready
        harness.navigation.app.showOnboarding = true

        harness.opener.follow(.quickSession(QuickSessionStart(mode: .message)))
        await harness.settle()
        #expect(!harness.navigation.showQuickSession)

        harness.navigation.app.showOnboarding = false
        harness.opener.presentationDidUpdate()
        await harness.settle()
        #expect(harness.navigation.showQuickSession)
    }

    @Test func staleParkedRequestIsDropped() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("child", workspaceId: "w1", to: "server-a")
        harness.unreachableServers = ["server-a"]

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "child",
            origin: .external
        )))
        await harness.settle()
        #expect(harness.opener._parkedRequestForTesting != nil)

        let later = Date().addingTimeInterval(601)
        harness.opener._nowForTesting = { later }
        harness.unreachableServers = []
        harness.opener.sceneDidBecomeActive()
        await harness.settle()

        #expect(harness.opener._parkedRequestForTesting == nil)
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
    }

    @Test func removingTheServerDropsAParkedRequest() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("child", workspaceId: "w1", to: "server-a")
        harness.unreachableServers = ["server-a"]

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "child",
            origin: .external
        )))
        await harness.settle()
        #expect(harness.opener._parkedRequestForTesting != nil)

        harness.serverStore.remove(id: "server-a")
        harness.opener.sceneDidBecomeActive()
        await harness.settle()

        #expect(harness.opener._parkedRequestForTesting == nil)
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
    }

    @Test func aNewerOpenAbandonsTheParkedSiriReceipt() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.addSession("created", workspaceId: "w1", to: "server-a")
        harness.opener._browserLinkPreferenceForTesting = .inApp
        let receipt = IntentSessionOpenTrigger.Receipt(
            requestID: harness.intentTrigger.issueRequestID(),
            serverId: "server-a",
            sessionId: "created",
            workspaceId: "w1",
            unsentPrompt: "Do the thing",
            session: nil
        )
        harness.intentTrigger.enqueue(receipt)
        harness.unreachableServers = ["server-a"]

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "created",
            workspaceId: "w1",
            origin: .external,
            startedSessionRequestID: receipt.requestID
        )))
        await harness.settle()
        #expect(harness.opener._parkedRequestForTesting != nil)

        let url = try #require(URL(string: "https://example.com/newer"))
        harness.opener.follow(.webLink(url))
        await harness.settle()

        // The newer request wins, and the superseded Siri receipt will not
        // replay at a later launch.
        #expect(harness.intentTrigger.peek() == nil)
        #expect(harness.recorder.browserURLs == [url])
        #expect(harness.opener._parkedRequestForTesting == nil)
    }

    @Test func aReceiptForAnUnpairedServerIsTakenAndForgotten() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.intentTrigger.enqueue(IntentSessionOpenTrigger.Receipt(
            requestID: harness.intentTrigger.issueRequestID(),
            serverId: "server-gone",
            sessionId: "created",
            workspaceId: "w1",
            unsentPrompt: nil,
            session: nil
        ))

        harness.opener.launchDidFinish()
        await harness.settle()

        #expect(harness.intentTrigger.peek() == nil)
        #expect(harness.connection("server-a").extensionToast == "Server not found for this session link")
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
    }

    // MARK: - Repair 2: deferred opens, receipts, destination scope

    @Test func aLockedReceiptDoesNotTakeTheUsersTap() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a")],
            appLockTimeout: .immediately,
            launch: false
        )
        harness.addSession("created", workspaceId: "w1", to: "server-a")
        harness.addSession("tapped", workspaceId: "w1", to: "server-a")
        let receipt = IntentSessionOpenTrigger.Receipt(
            requestID: harness.intentTrigger.issueRequestID(),
            serverId: "server-a",
            sessionId: "created",
            workspaceId: "w1",
            unsentPrompt: nil,
            session: nil
        )
        harness.intentTrigger.enqueue(receipt)

        // Cold + locked: the leftover receipt waits behind App Lock.
        harness.opener.launchDidFinish()
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)

        // The user's tap arrives while the receipt is still deferred.
        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "tapped",
            origin: .external
        )))
        await harness.settle()
        // Newest wins, and the superseded receipt must not replay later.
        #expect(harness.intentTrigger.peek() == nil)

        #expect(await harness.appLock.unlock())
        await harness.settle()
        harness.expectSessionRoute(serverId: "server-a", sessionId: "tapped")
    }

    @Test func cancelledUnlockThenUnlockStillDrainsTheParkedRequest() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a")],
            authOutcomes: [.cancelled, .cancelled, .success],
            launch: false
        )
        harness.addSession("child", workspaceId: "w1", to: "server-a")
        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "child",
            origin: .external
        )))
        await harness.settle()

        harness.appLock.setTimeout(.immediately)
        harness.appLock.appDidEnterBackground()
        harness.opener.sceneDidEnterBackground()
        harness.opener.launchDidFinish()

        // Foreground auto-prompts; cancel it and stay locked.
        if let autoUnlock = harness.appLock.sceneDidBecomeActive() {
            #expect(await autoUnlock.value == false)
        }
        // Arm the deferred drain, then cancel an explicit unlock: App Lock
        // drops its one deferred action.
        harness.opener.sceneDidBecomeActive()
        #expect(!(await harness.appLock.unlock()))
        // A second foreground must re-arm it; the old flag would skip this.
        harness.opener.sceneDidBecomeActive()
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)

        #expect(await harness.appLock.unlock())
        await harness.settle()
        harness.expectSessionRoute(serverId: "server-a", sessionId: "child")
    }

    // MARK: - Repair 3: dropped unlocks, stale choices, loaded scope, old receipts

    @Test func aCancelledUnlockKeepsTheDeferredSiriReceiptAndPrompt() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a")],
            appLockTimeout: .immediately,
            authOutcomes: [.cancelled],
            launch: false
        )
        harness.addSession("created", workspaceId: "w1", to: "server-a")
        harness.opener._browserLinkPreferenceForTesting = .inApp
        harness.intentTrigger.enqueue(IntentSessionOpenTrigger.Receipt(
            requestID: harness.intentTrigger.issueRequestID(),
            serverId: "server-a",
            sessionId: "created",
            workspaceId: "w1",
            unsentPrompt: "Write the release notes",
            session: nil
        ))

        // Cold + locked: the leftover receipt's open waits behind App Lock.
        harness.opener.launchDidFinish()
        await harness.settle()
        // Cancelling Face ID drops that open; the receipt was never superseded.
        #expect(!(await harness.appLock.unlock()))

        harness.opener.follow(.webLink(try #require(URL(string: "https://example.com/later"))))
        await harness.settle()

        #expect(harness.intentTrigger.peek()?.unsentPrompt == "Write the release notes")
    }

    @Test func aStaleResourceChoiceCannotCancelANewerOpen() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a"), makeServer("server-b")])
        harness.addSession("shared-id", workspaceId: "w1", to: "server-a")
        harness.addSession("shared-id", workspaceId: "w2", to: "server-b")
        harness.addSession("child", workspaceId: "w1", to: "server-a")
        harness.opener.follow(.resourceReference(ambiguousSessionReference("shared-id")))
        await harness.settle()
        #expect(harness.opener.pendingResourceReferenceChoice?.matches.count == 2)

        // A notification tap opens a session while the choice sheet is up,
        // and the stale sheet's Cancel lands before that open finishes.
        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "child",
            origin: .external
        )))
        harness.opener.cancelResourceReferenceRequest()
        await harness.settle()

        harness.expectSessionRoute(serverId: "server-a", sessionId: "child")
        #expect(harness.opener.pendingResourceReferenceChoice == nil)
    }

    @Test func aChosenMatchOnAnUnreachableServerParksForTheNextForeground() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a"), makeServer("server-b")])
        harness.addSession("shared-id", workspaceId: "w1", to: "server-a")
        harness.addSession("shared-id", workspaceId: "w2", to: "server-b")
        let reference = ambiguousSessionReference("shared-id")
        harness.opener.follow(.resourceReference(reference))
        await harness.settle()
        let choice = try #require(harness.opener.pendingResourceReferenceChoice)
        let serverBMatch = try #require(choice.matches.first {
            if case .session(let session) = $0 { return session.serverID == "server-b" }
            return false
        })

        harness.unreachableServers = ["server-b"]
        harness.opener.startOpeningResourceReferenceMatch(serverBMatch)
        await harness.settle()

        #expect(harness.connection("server-a").extensionToast == "Could not reach server-b")
        #expect(harness.opener._parkedRequestForTesting == .resourceReference(reference))
    }

    @Test func cancellingTheLoadedWorkspaceLockRestoresTheServerAndActiveSession() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a"), makeServer("server-b")],
            authOutcomes: [.cancelled]
        )
        harness.addSession("current", workspaceId: "w1", to: "server-a")
        harness.navigation.open(.chat(.init(
            serverId: "server-a",
            sessionId: "current",
            workspaceId: "w1"
        )))
        // The session is not cached: only its loaded record names the locked
        // workspace, so the gate before the switch cannot know it.
        let target = harness.connection("server-b")
        target._getSessionRecordForTesting = { id in
            makeTestSession(id: id, workspaceId: "w2", status: .busy)
        }
        harness.scopedLock.sessionLookup = { [weak harness] serverId, sessionId in
            harness?.connection(serverId).sessionStore.session(id: sessionId)
        }
        harness.scopedLock.lock(.workspace(serverId: "server-b", workspaceId: "w2"))

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-b",
            sessionId: "locked",
            origin: .external
        )))
        await harness.settle()

        #expect(harness.coordinator.activeServerId == "server-a")
        harness.expectSessionRoute(serverId: "server-a", sessionId: "current")
        #expect(target.sessionStore.activeSessionId == nil)
        // The abandoned open no longer refuses another session's focus.
        #expect(!target.focusedStreamBinder.externalOpenClaimBlocks("other"))
    }

    @Test func aSiriReceiptOlderThanAParkedRequestKeepsItsPromptButDoesNotOpen() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")], launch: false)
        harness.addSession("created", workspaceId: "w1", to: "server-a")
        harness.intentTrigger.enqueue(IntentSessionOpenTrigger.Receipt(
            requestID: harness.intentTrigger.issueRequestID(),
            serverId: "server-a",
            sessionId: "created",
            workspaceId: "w1",
            unsentPrompt: "Write the release notes",
            session: nil
        ))

        // The receipt lost its launch slot; a launch 10 minutes later is not
        // the moment the person asked Siri.
        let later = Date().addingTimeInterval(601)
        harness.opener._nowForTesting = { later }
        harness.opener.launchDidFinish()
        await harness.settle()

        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
        #expect(harness.intentTrigger.peek() == nil)
        let key = try #require(ComposerDraftKey(
            serverID: "server-a",
            workspaceID: "w1",
            sessionID: "created"
        ))
        #expect(harness.composerDraftStore.record(for: key)?.payload.text == "Write the release notes")
    }

    @Test func cancellingTheWorkspaceLockOnTheSameServerKeepsTheVisibleChatFocused() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a")],
            authOutcomes: [.cancelled]
        )
        harness.addSession("current", workspaceId: "w1", to: "server-a")
        harness.navigation.open(.chat(.init(
            serverId: "server-a",
            sessionId: "current",
            workspaceId: "w1"
        )))
        let connection = harness.connection("server-a")
        connection.focusSession("current")
        // Not cached: only the loaded record names the locked workspace.
        connection._getSessionRecordForTesting = { id in
            makeTestSession(id: id, workspaceId: "w2", status: .busy)
        }
        harness.scopedLock.sessionLookup = { [weak harness] serverId, sessionId in
            harness?.connection(serverId).sessionStore.session(id: sessionId)
        }
        harness.scopedLock.lock(.workspace(serverId: "server-a", workspaceId: "w2"))

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "locked",
            origin: .external
        )))
        await harness.settle()

        harness.expectSessionRoute(serverId: "server-a", sessionId: "current")
        // Focus (command routing and the stream) stays on the chat on screen,
        // and the locked session never becomes the viewed (seen) one.
        #expect(connection.focusedSessionId == "current")
        #expect(connection.sessionStore.viewingSessionId == "current")
    }

    @Test func cancellingALockOnlyDialogsRevealReturnsFocusToTheVisibleChat() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a")],
            authOutcomes: [.cancelled]
        )
        harness.addSession("current", workspaceId: "w1", to: "server-a")
        harness.navigation.open(.chat(.init(
            serverId: "server-a",
            sessionId: "current",
            workspaceId: "w1"
        )))
        let connection = harness.connection("server-a")
        connection.focusSession("current")
        stubLockedWorkspaceOnlyInDialogs(on: connection, harness: harness)

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "locked",
            origin: .external
        )))
        await harness.settle()

        // The open focused the locked session before its dialogs named the
        // workspace; the cancel hands focus and the stream back.
        harness.expectSessionRoute(serverId: "server-a", sessionId: "current")
        #expect(connection.focusedSessionId == "current")
        #expect(connection.focusedStreamBinder.streamURL?.path == "/workspaces/w1/sessions/current/stream")
    }

    @Test func cancellingALockOnlyDialogsRevealClosesTheLockedStream() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a")],
            authOutcomes: [.cancelled]
        )
        let connection = harness.connection("server-a")
        #expect(connection.focusedSessionId == nil)
        stubLockedWorkspaceOnlyInDialogs(on: connection, harness: harness)

        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "locked",
            origin: .external
        )))
        await harness.settle()

        // Nothing was focused before: the locked session's focus and stream close.
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
        #expect(connection.focusedSessionId == nil)
        #expect(connection.focusedStreamBinder.streamURL == nil)
        #expect(connection.sessionStore.viewingSessionId == nil)
    }

    /// The session's record and timeline do not load; only its pending ask
    /// (from `/dialogs`) names its workspace, `w2`, which is locked.
    private func stubLockedWorkspaceOnlyInDialogs(on connection: ServerConnection, harness: OpenerHarness) {
        connection._connectStreamForTesting = { AsyncStream { _ in } }
        connection._getSessionRecordForTesting = { _ in throw URLError(.timedOut) }
        connection._getSessionDialogsForTesting = { _ in
            APIClient.SessionDialogsResponse(
                dialogs: [
                    ExtensionUIRequest.DialogSnapshot(
                        id: "ask-locked",
                        method: "ask",
                        workspaceId: "w2",
                        questions: [
                            AskQuestion(id: "q1", question: "Answer me", options: [], multiSelect: false),
                        ],
                        allowCustom: true
                    ),
                ],
                serverNow: 1
            )
        }
        harness.scopedLock.sessionLookup = { [weak harness] serverId, sessionId in
            harness?.connection(serverId).sessionStore.session(id: sessionId)
        }
        harness.scopedLock.lock(.workspace(serverId: "server-a", workspaceId: "w2"))
    }

    @Test func aReceiptForAnUnreadableServerSurvivesLaunchAndParks() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a")],
            unreadableServerIds: ["server-b"],
            launch: false
        )
        let receipt = IntentSessionOpenTrigger.Receipt(
            requestID: harness.intentTrigger.issueRequestID(),
            serverId: "server-b",
            sessionId: "created",
            workspaceId: "w1",
            unsentPrompt: "Write the release notes",
            session: nil
        )
        harness.intentTrigger.enqueue(receipt)

        harness.opener.launchDidFinish()
        await harness.settle()

        // server-b is still paired; only its record could not be read. The
        // receipt and its prompt stay, and the open waits for a later try.
        #expect(harness.intentTrigger.peek()?.unsentPrompt == "Write the release notes")
        #expect(harness.opener._parkedRequestForTesting == .session(SessionOpen(
            serverId: "server-b",
            sessionId: "created",
            workspaceId: "w1",
            origin: .external,
            startedSessionRequestID: receipt.requestID
        )))
        #expect(harness.connection("server-a").extensionToast
            == "Can\u{2019}t read this server\u{2019}s saved pairing right now")

        // The next foreground keeps it parked rather than dropping it as removed.
        harness.opener.sceneDidBecomeActive()
        await harness.settle()
        #expect(harness.opener._parkedRequestForTesting != nil)
        #expect(harness.intentTrigger.peek() != nil)
    }

    @Test func destinationWorkspaceComesFromLoadedDataNotTheRequestHint() async throws {
        let harness = await OpenerHarness(
            servers: [makeServer("server-a")],
            authOutcomes: [.cancelled]
        )
        let connection = harness.connection("server-a")
        connection.askRequestStore.set(AskRequest(
            id: "ask-1",
            sessionId: "child",
            questions: [],
            allowCustom: true,
            timeout: nil,
            workspaceId: "w1"
        ), for: "child")
        // The session record cannot load (refresh fails); only the ask names
        // its workspace.
        harness.scopedLock.sessionLookup = { [weak harness] serverId, sessionId in
            harness?.connection(serverId).sessionStore.session(id: sessionId)
        }
        harness.scopedLock.lock(.workspace(serverId: "server-a", workspaceId: "w1"))

        // The request carries a hint for an unlocked workspace.
        harness.opener.follow(.session(SessionOpen(
            serverId: "server-a",
            sessionId: "child",
            workspaceId: "other",
            origin: .external
        )))
        await harness.settle()

        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
        #expect(harness.coordinator.activeServerId == "server-a")
    }

    // MARK: - Web and system links

    @Test func webLinkFollowsTheBrowserPreference() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        let url = try #require(URL(string: "https://example.com/docs"))

        harness.opener._browserLinkPreferenceForTesting = .inApp
        harness.opener.follow(.webLink(url))
        await harness.settle()

        harness.opener._browserLinkPreferenceForTesting = .external
        harness.opener.follow(.webLink(url))
        await harness.settle()

        #expect(harness.recorder.browserURLs == [url])
        #expect(harness.recorder.systemURLs == [url])
    }

    /// `oppi://browser?url=` opens its page as a tapped web link does, by the
    /// Browser setting, and never moves the window to another server; a
    /// loopback page is no link at all.
    @Test func browserLinkOpensItsPageLikeAWebLinkWithoutSwitchingServers() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a"), makeServer("server-b")])
        harness.opener._browserLinkPreferenceForTesting = .inApp
        let link = try #require(URL(string: "oppi://browser?url=https%3A%2F%2Fexample.com%2Fdocs%3Fq%3D1&server=server-b"))

        harness.opener.follow(AppOpenRequest(url: link, origin: .external))
        await harness.settle()

        #expect(harness.recorder.browserURLs == [try #require(URL(string: "https://example.com/docs?q=1"))])
        #expect(harness.coordinator.activeServerId == "server-a")
        let loopback = try #require(URL(string: "oppi://browser?url=http%3A%2F%2Flocalhost%3A5173%2F"))
        #expect(AppOpenRequest(url: loopback, origin: .external) == .invalidLink(loopback))
    }

    /// A chat link opens as what it names: a file in the file viewer, a
    /// folder (no file has its name) in the File Browser at that folder, and
    /// a web page in the browser. A name the checkout has neither of opens
    /// nothing.
    @Test func aLinkOpensAsTheFileFolderOrPageItNames() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.connection("server-a").workspaceStore.workspaces = [makeTestWorkspace(id: "w1")]
        harness.listings.withLock {
            $0 = [
                "/workspaces/w1/contents": #"""
                {"path":"","truncated":false,"entries":[
                {"name":"Sources","path":"Sources/","type":"directory","size":0,"modifiedAt":0},
                {"name":"Route.md","path":"Route.md","type":"file","size":4,"modifiedAt":0}]}
                """#,
                "/workspaces/w1/contents/Sources": #"{"path":"Sources/","truncated":false,"entries":[]}"#,
            ]
        }
        func open(_ path: String) async {
            harness.opener.follow(.resourceReference(ResourceReference(
                target: path, sourceServerID: "server-a", workspaceID: "w1", sourceSessionID: nil, fileCandidatePath: path
            )))
            await harness.settle()
        }

        await open("Route.md")
        guard case .linkedFile(let file)? = harness.navigation.workspaceStackRouteElements.last,
              case .workspaceFile(let path, _) = file.kind else {
            Issue.record("no file opened: \(harness.navigation.workspaceStackRouteElements)")
            return
        }
        #expect(path == "Route.md")

        await open("Sources/")
        #expect(harness.navigation.workspaceStackRouteElements.last
            == .fileBrowser(FileBrowserNavTarget(serverId: "server-a", workspaceId: "w1", path: "Sources/")))

        let before = harness.navigation.workspaceStackRouteElements
        await open("Missing/")
        #expect(harness.navigation.workspaceStackRouteElements == before, "nothing by that name")

        let page = try #require(URL(string: "https://example.com/docs"))
        harness.opener._browserLinkPreferenceForTesting = .inApp
        harness.opener.follow(.webLink(page))
        await harness.settle()
        #expect(harness.recorder.browserURLs == [page])
    }

    // MARK: - Wiki links to files, notes and folders

    /// An extensionless wiki target resolves in order: the file as written,
    /// its `.md` note, then a folder of that name, which opens in the File
    /// Browser. Hidden segments (`.internal`) take the same path as any other.
    @Test(arguments: ["live", ".internal/designs/vega-lite/live"])
    func anExtensionlessWikiLinkToAFolderOpensItInTheFileBrowser(folderPath: String) async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.connection("server-a").workspaceStore.workspaces = [makeTestWorkspace(id: "w1")]
        let parent = (folderPath as NSString).deletingLastPathComponent
        let folderParent = parent.isEmpty ? "" : "/" + parent
        harness.listings.withLock {
            $0 = [
                "/workspaces/w1/contents\(folderParent)": contentsListing([
                    ((folderPath as NSString).lastPathComponent, "directory"),
                ]),
                "/workspaces/w1/contents/\(folderPath)": contentsListing([("recipe.md", "file")]),
            ]
        }

        harness.opener.follow(.resourceReference(
            try wikiLinkReference("[[\(folderPath)|the live folder]]")
        ))
        await harness.settle()

        #expect(harness.navigation.workspaceStackRouteElements.last
            == .fileBrowser(FileBrowserNavTarget(
                serverId: "server-a",
                workspaceId: "w1",
                path: folderPath + "/"
            )))
        #expect(harness.connection("server-a").extensionToast == nil)
    }

    /// Obsidian-style notes keep working: an extensionless target opens the
    /// `.md` file beside it when the folder has no file of that exact name.
    @Test func anExtensionlessWikiLinkOpensItsMarkdownNote() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.connection("server-a").workspaceStore.workspaces = [makeTestWorkspace(id: "w1")]
        harness.listings.withLock {
            $0 = ["/workspaces/w1/contents/notes": contentsListing([("topic.md", "file")])]
        }

        harness.opener.follow(.resourceReference(try wikiLinkReference("[[notes/topic|the topic]]")))
        await harness.settle()

        #expect(harness.openedWorkspaceFilePath == "notes/topic.md")
    }

    /// A file that already has no extension wins over the note of the same
    /// name, so a `Makefile` link never opens `Makefile.md`.
    @Test func anExtensionlessWikiLinkOpensTheFileOfThatNameBeforeItsNote() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.connection("server-a").workspaceStore.workspaces = [makeTestWorkspace(id: "w1")]
        harness.listings.withLock {
            $0 = ["/workspaces/w1/contents": contentsListing([
                ("Makefile", "file"),
                ("Makefile.md", "file"),
            ])]
        }

        harness.opener.follow(.resourceReference(try wikiLinkReference("[[Makefile]]")))
        await harness.settle()

        #expect(harness.openedWorkspaceFilePath == "Makefile")
    }

    /// A name the checkout has neither as a file, a note, nor a folder still
    /// says it cannot resolve, and opens nothing.
    @Test func aWikiLinkNamingNothingOpensNothingAndSaysSo() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.connection("server-a").workspaceStore.workspaces = [makeTestWorkspace(id: "w1")]
        harness.listings.withLock {
            $0 = ["/workspaces/w1/contents/notes": contentsListing([("other.md", "file")])]
        }
        let before = harness.navigation.workspaceStackRouteElements

        harness.opener.follow(.resourceReference(try wikiLinkReference("[[notes/missing|a missing note]]")))
        await harness.settle()

        #expect(harness.navigation.workspaceStackRouteElements == before)
        #expect(harness.connection("server-a").extensionToast == "notes/missing was not found")
    }

    /// A git-ignored folder exists only on the main checkout, exactly as such a
    /// file does: a worktree session's link opens the folder from main.
    @Test func aGitIgnoredFolderInAWorktreeSessionOpensFromMain() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        let connection = harness.connection("server-a")
        connection.workspaceStore.workspaces = [makeTestWorkspace(id: "w1")]
        var session = makeTestSession(id: "session-source", workspaceId: "w1")
        session.worktreeId = "wt_feature"
        connection.sessionStore.upsert(session)
        let vegaLite = ".internal/designs/vega-lite"
        harness.listings.withLock {
            $0 = [
                "/workspaces/w1/contents/\(vegaLite)": contentsListing([("live", "directory")]),
                "/workspaces/w1/contents/\(vegaLite)/live": contentsListing([("recipe.md", "file")]),
            ]
        }
        // The worktree checks out no `.internal`: both of its listings are a
        // folder the server does not have.
        harness.missingListings.withLock {
            $0 = [
                "/workspaces/w1/contents/\(vegaLite)?worktreeId=wt_feature",
                "/workspaces/w1/contents/\(vegaLite)/live?worktreeId=wt_feature",
            ]
        }

        harness.opener.follow(.resourceReference(
            try wikiLinkReference("[[\(vegaLite)/live|the live folder]]")
        ))
        await harness.settle()

        #expect(harness.navigation.workspaceStackRouteElements.last
            == .fileBrowser(FileBrowserNavTarget(
                serverId: "server-a",
                workspaceId: "w1",
                path: "\(vegaLite)/live/"
            )))
        #expect(harness.connection("server-a").extensionToast == nil, "\(harness.contentsRequests.withLock { $0 })")
    }

    /// A file past the first page of a large folder's listing still opens:
    /// the lookup reads the pages after it until the name turns up.
    @Test func aLinkFindsAFileOnALaterPageOfItsFolder() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.connection("server-a").workspaceStore.workspaces = [makeTestWorkspace(id: "w1")]
        harness.listings.withLock {
            $0 = [
                "/workspaces/w1/contents": #"""
                {"path":"","truncated":true,"next":"a.md","entries":[
                {"name":"a.md","type":"file","size":1,"modifiedAt":0}]}
                """#,
                "/workspaces/w1/contents?after=a.md": #"""
                {"path":"","truncated":false,"next":null,"entries":[
                {"name":"zed.md","type":"file","size":1,"modifiedAt":0}]}
                """#,
            ]
        }

        harness.opener.follow(.resourceReference(ResourceReference(
            target: "zed.md", sourceServerID: "server-a", workspaceID: "w1", sourceSessionID: nil, fileCandidatePath: "zed.md"
        )))
        await harness.settle()

        guard case .linkedFile(let file)? = harness.navigation.workspaceStackRouteElements.last,
              case .workspaceFile(let path, _) = file.kind else {
            Issue.record("no file opened: \(harness.navigation.workspaceStackRouteElements)")
            return
        }
        #expect(path == "zed.md")
    }

    // MARK: - Paths in code spans

    /// A server that says what a path names (`capabilities.namedPaths`) is asked once at the tap, with the path as
    /// written and its chat, and what it answers opens: a file at its line, a folder in the File Browser.
    @Test func aPathOpensAsTheFileOrFolderTheServerSaysItNames() async throws {
        let harness = await namedPathHarness([
            "install.md": #"{"matches":[{"origin":"session","path":"docs/install.md","kind":"file"}]}"#,
            "docs/": #"{"matches":[{"origin":"workspace","path":"docs","kind":"directory"}]}"#,
            "/Users/ann/notes/plan.md": #"{"matches":[{"origin":"session","path":"/Users/ann/notes/plan.md","kind":"file"}]}"#,
            "../other/": #"{"matches":[{"origin":"session","path":"../other","kind":"directory"}]}"#,
        ])
        harness.opener.follow(.resourceReference(try pathReference("install.md:12")))
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.last == .linkedFile(.sessionFile(
            serverId: "server-a", workspaceId: "w1", sessionId: "chat", path: "docs/install.md",
            lineAnchor: SourceLineAnchor(startLine: 12, endLine: 12), headingAnchor: nil, sourceSessionId: "chat"
        )))
        #expect(harness.namedPathRequests.withLock { $0 } == ["path=install.md&sessionId=chat"])

        harness.opener.follow(.resourceReference(try pathReference("docs/")))
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.last
            == .fileBrowser(FileBrowserNavTarget(serverId: "server-a", workspaceId: "w1", path: "docs/")))

        // One outside the folders, which a message names: the chat's own read of it.
        harness.opener.follow(.resourceReference(try pathReference("/Users/ann/notes/plan.md")))
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.last == .linkedFile(.sessionFile(
            serverId: "server-a", workspaceId: "w1", sessionId: "chat", path: "/Users/ann/notes/plan.md",
            lineAnchor: nil, headingAnchor: nil, sourceSessionId: "chat"
        )))
        #expect(harness.contentsRequests.withLock { $0 } == [], "no folder is listed for it")
        #expect(harness.connection("server-a").extensionToast == nil)
    }

    /// Several matches come up as the choice a wiki link has, each by its whole path.
    @Test func aPathThatEndsSeveralAsksWhich() async throws {
        let harness = await namedPathHarness([
            "a.md": #"{"matches":[{"origin":"session","path":"web/a.md","kind":"file"},{"origin":"session","path":"docs/a.md","kind":"file"},{"origin":"session","path":"a.md","kind":"directory"}]}"#,
        ])
        harness.opener.follow(.resourceReference(try pathReference("a.md")))
        await harness.settle()
        let choice = try #require(harness.opener.pendingResourceReferenceChoice)
        #expect(choice.matches.map(\.choiceLabel).sorted() == ["a.md/", "docs/a.md", "web/a.md"])
        harness.opener.startOpeningResourceReferenceMatch(try #require(choice.matches.first { $0.choiceLabel == "web/a.md" }))
        await harness.settle()
        #expect(harness.openedSessionFilePath == "web/a.md")
    }

    /// Nothing there, something the server won't open, and a server that doesn't answer each say so in a few words, and
    /// keep nothing: the next tap asks again.
    @Test func aPathThatNamesNothingSaysSoAndIsAskedAgain() async throws {
        let harness = await namedPathHarness([
            "plan.md": #"{"matches":[]}"#,
            "/etc/hosts": #"{"matches":[],"outside":true}"#,
        ])
        harness.refusedListings.withLock { $0 = ["/workspaces/w1/named-path?path=.env": "This file holds credentials, so it isn't shown here."] }
        let connection = harness.connection("server-a")
        for (written, words) in [
            ("plan.md", "plan.md was not found"),
            ("/etc/hosts", "On your computer, outside this chat\u{2019}s folders: /etc/hosts"),
            (".env", "This file holds credentials, so it isn't shown here."),
            ("other.md", "Could not look for other.md right now"),
        ] {
            connection.extensionToast = nil
            harness.opener.follow(.resourceReference(try pathReference(written)))
            await harness.settle()
            #expect(connection.extensionToast == words)
        }
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)

        harness.listings.withLock { $0["/workspaces/w1/named-path?path=plan.md"] = #"{"matches":[{"origin":"session","path":"plan.md","kind":"file"}]}"# }
        harness.opener.follow(.resourceReference(try pathReference("plan.md")))
        await harness.settle()
        #expect(harness.openedSessionFilePath == "plan.md")
    }

    /// A document opened from a chat reads its files through the session. A pane and a tap still open what the server says.
    @Test func aPaneOpensWhatTheTapDoes() async throws {
        let harness = await namedPathHarness([
            "install.md": #"{"matches":[{"origin":"session","path":"docs/install.md","kind":"file"}]}"#,
            "docs/": #"{"matches":[{"origin":"session","path":"docs","kind":"directory"}]}"#,
        ])
        let file = try pathReference("install.md")
        let expected = WorkspaceLinkedFileNavTarget.sessionFile(
            serverId: "server-a", workspaceId: "w1", sessionId: "chat", path: "docs/install.md",
            lineAnchor: nil, headingAnchor: nil, sourceSessionId: "chat"
        )
        for request in [AppOpenRequest.sessionFile(file), .resourceReference(file)] {
            #expect(await harness.opener.paneContent(for: request)?.route == PaneOpenContent(file: expected).route)
            harness.opener.follow(request)
            await harness.settle()
            #expect(harness.navigation.workspaceStackRouteElements.last == .linkedFile(expected))
        }
        let folder = await harness.opener.paneContent(for: .sessionFile(try pathReference("docs/")))
        #expect(folder?.route == PaneOpenContent(
            folder: FileBrowserNavTarget(serverId: "server-a", scope: .session(workspaceId: "w1", sessionId: "chat"), path: "docs/")
        ).route)
    }

    /// The lock of the project holds for a file and a folder a path names, as for a wiki link's.
    @Test(arguments: ["file", "directory"])
    func aPathInALockedProjectAsksFirst(kind: String) async throws {
        let harness = await namedPathHarness(
            ["docs/a.md": #"{"matches":[{"origin":"workspace","path":"docs/a.md","kind":"\#(kind)"}]}"#],
            authOutcomes: [.cancelled, .success]
        )
        harness.scopedLock.lock(.workspace(serverId: "server-a", workspaceId: "w1"))
        let reference = try pathReference("docs/a.md")
        harness.opener.follow(.resourceReference(reference))
        await harness.settle()
        #expect(harness.authenticator.prompts == 1)
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
        harness.opener.follow(.resourceReference(reference))
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.count == 1)
    }

    /// A server without that capability, as an Oppi server: the lookups a wiki link has, by the path alone.
    @Test func aPathOnAnOppiServerIsLookedUpAsAWikiLinkIs() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.connection("server-a").workspaceStore.workspaces = [makeTestWorkspace(id: "w1")]
        harness.listings.withLock {
            $0 = [
                "/workspaces/w1/contents/.internal": contentsListing([("plan.md", "file")]),
                "/workspaces/w1/contents": contentsListing([("docs", "directory"), (".gitignore.md", "file")]),
                "/workspaces/w1/contents/docs": contentsListing([("a.md", "file")]),
            ]
        }
        harness.opener.follow(.resourceReference(try pathReference(".internal/plan.md", session: nil)))
        await harness.settle()
        #expect(harness.openedWorkspaceFilePath == ".internal/plan.md")
        harness.opener.follow(.resourceReference(try pathReference("docs/", session: nil)))
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.last
            == .fileBrowser(FileBrowserNavTarget(serverId: "server-a", workspaceId: "w1", path: "docs/")))
        // No note's name: `.gitignore` is never `.gitignore.md`.
        harness.opener.follow(.resourceReference(try pathReference(".gitignore", session: nil)))
        await harness.settle()
        #expect(harness.connection("server-a").extensionToast == ".gitignore was not found")
        #expect(harness.namedPathRequests.withLock { $0 } == [])
    }

    /// A host document's link to a folder opens it in the home folder's File Browser: its full path, as the reader has
    /// it, is one the server lists below its home.
    @Test func aHostDocumentsFolderOpensInTheFileBrowser() async throws {
        let harness = await OpenerHarness(servers: [makeServer("server-a")])
        harness.listings.withLock {
            for folder in ["/Users/ann", "/Users/ann/skills/prune/references", "skills/prune/references"] {
                $0["/host/contents/" + folder] = contentsListing([])
            }
        }
        harness.refusedListings.withLock { $0 = ["/host/contents//Users": "Path is outside the home folder"] }
        harness.missingListings.withLock {
            $0 = Set(["", ".md"].map { "/files/current?path=/Users/ann/skills/prune/references" + $0 })
        }
        harness.opener.follow(.resourceReference(ResourceReference(
            target: "references/", sourceServerID: "server-a", workspaceID: "", sourceSessionID: nil,
            fileCandidatePath: "/Users/ann/skills/prune/references", kind: .hostFile
        )))
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.last == .fileBrowser(
            FileBrowserNavTarget(serverId: "server-a", scope: .hostHome, path: "skills/prune/references/")
        ), "not answered: \(harness.contentsRequests.withLock { $0 })")
    }

    /// The file beside a skill of a Pi Roam's project: the server says it is there, by its full path, and it opens there
    /// once the project's lock allows. Without a chat, the words name none.
    @Test func aFileBesideASkillOpensByItsFullPath() async throws {
        let path = "/Users/ann/skills/prune/references/read-only.md"
        let harness = await namedPathHarness([
            path: #"{"matches":[{"origin":"workspace","path":"\#(path)","kind":"file"}]}"#,
            "/etc/hosts": #"{"matches":[],"outside":true}"#,
        ], authOutcomes: [.cancelled, .success])
        harness.scopedLock.lock(.workspace(serverId: "server-a", workspaceId: "w1"))
        func reference(_ target: String, _ path: String) -> ResourceReference {
            ResourceReference(
                target: target, sourceServerID: "server-a", workspaceID: "w1", sourceSessionID: nil,
                fileCandidatePath: path, kind: .hostFile
            )
        }
        harness.opener.follow(.resourceReference(reference("references/read-only.md", path)))
        await harness.settle()
        #expect(harness.navigation.workspaceStackRouteElements.isEmpty)
        harness.opener.follow(.resourceReference(reference("references/read-only.md", path)))
        await harness.settle()
        #expect(harness.openedWorkspaceFilePath == path)

        harness.opener.follow(.resourceReference(reference("../my%20hosts", "/etc/hosts")))
        await harness.settle()
        #expect(harness.connection("server-a").extensionToast == "On your computer, outside this project\u{2019}s folder: ../my hosts")
    }

    private func namedPathHarness(
        _ answers: [String: String],
        authOutcomes: [DeviceOwnerAuthentication.Outcome] = [.success]
    ) async -> OpenerHarness {
        let harness = await OpenerHarness(servers: [makeServer("server-a")], authOutcomes: authOutcomes)
        harness.connection("server-a").workspaceStore.workspaces = [makeTestWorkspace(id: "w1")]
        harness.connection("server-a").serverCapabilities = ServerInfo.Capabilities(
            sessionStream: .init(version: 1),
            dictationStream: nil,
            appEventStream: .init(version: 1),
            namedPaths: .init(version: 1)
        )
        harness.listings.withLock {
            for (path, answer) in answers { $0["/workspaces/w1/named-path?path=\(path)"] = answer }
        }
        return harness
    }

    /// The request a code span's link makes in chat `session`.
    private func pathReference(_ written: String, session: String? = "chat") throws -> ResourceReference {
        let blocks = MarkdownWikiLinkRewriter.rewrite(
            blocks: [.paragraph([.code(written)])],
            serverID: "server-a", workspaceID: "w1", sessionID: session, sourceDirectory: nil
        )
        guard case .paragraph(let inlines)? = blocks.first, case .link(_, let destination?)? = inlines.first,
              let url = URL(string: destination),
              case .resourceReference(let reference)? = MarkdownLinkInteractionSupport.classify(
                  url, serverID: "server-a", workspaceID: "w1", sessionID: session
              ) else {
            throw CocoaError(.coderInvalidValue)
        }
        return reference
    }

    @Test func webLinkAndSystemLinkNeverWaitForLaunch() async throws {
        let harness = await OpenerHarness(servers: [], launch: false)
        let web = try #require(URL(string: "https://example.com/docs"))
        let mail = try #require(URL(string: "mailto:support@example.com"))
        harness.opener._browserLinkPreferenceForTesting = .external

        harness.opener.follow(.webLink(web))
        await harness.settle()
        harness.opener.follow(.system(mail))
        await harness.settle()

        #expect(harness.recorder.systemURLs == [web, mail])
        #expect(harness.opener._parkedRequestForTesting == nil)
    }

    @Test("a link to a subagent of a locked parent session asks to unlock before opening")
    func subagentLinkFromLockedParentSessionIsGated() async throws {
        let server = makeServer("srv-subagent-lock")
        let harness = await OpenerHarness(servers: [server], authOutcomes: [.cancelled, .success])
        harness.addSession("parent-1", workspaceId: "w1", to: server.id)
        // Subagent is not loaded locally yet: the server's session record supplies its parentSessionId.
        let makeRecord: @MainActor (String) -> Session = { id in
            var session = makeTestSession(id: id, workspaceId: "w1", status: .ready)
            if id == "parent-1.2" { session.parentSessionId = "parent-1" }
            return session
        }
        harness.coordinator._getSessionRecordForTesting = { serverId, id in
            guard serverId == server.id else { throw APIError.server(status: 404, message: "Not found") }
            return makeRecord(id)
        }
        harness.connection(server.id)._getSessionRecordForTesting = { id in makeRecord(id) }
        harness.scopedLock.sessionLookup = { [weak harness] serverId, sessionId in
            harness?.connection(serverId).sessionStore.session(id: sessionId)
        }
        harness.scopedLock.lock(.session(serverId: server.id, sessionId: "parent-1"))

        let link = try #require(URL(string: "oppi://session/parent-1.2"))

        // Cancelled authentication keeps the subagent closed.
        harness.opener.follow(AppOpenRequest(url: link, origin: .link, sourceServerID: server.id))
        await harness.settle()
        #expect(harness.authenticator.prompts == 1)
        #expect(harness.stackSessionIds.isEmpty)

        // Successful authentication unlocks the parent and opens the subagent.
        harness.opener.follow(AppOpenRequest(url: link, origin: .link, sourceServerID: server.id))
        await harness.settle()
        #expect(harness.authenticator.prompts == 2)
        #expect(harness.stackSessionIds == ["parent-1.2"])
    }

    @Test("an outside link to an unknown session returns unreachable instead of opening when the server has a session lock")
    func unknownSessionLinkIsUnreachableWhenServerCannotAnswerAndHasSessionLock() async throws {
        let server = makeServer("srv-offline-lock")
        let harness = await OpenerHarness(servers: [server], authOutcomes: [.cancelled])
        harness.connection(server.id)._getSessionRecordForTesting = { _ in
            throw URLError(.notConnectedToInternet)
        }
        harness.scopedLock.sessionLookup = { [weak harness] serverId, sessionId in
            harness?.connection(serverId).sessionStore.session(id: sessionId)
        }
        harness.scopedLock.lock(.session(serverId: server.id, sessionId: "parent-1"))

        let link = try #require(URL(string: "oppi://session/parent-1.9?server=\(server.id)"))
        harness.opener.follow(AppOpenRequest(url: link, origin: .external))
        await harness.settle()

        #expect(harness.stackSessionIds.isEmpty, "unknown session opened while server was unreachable and a session lock existed")
        #expect(harness.opener._parkedRequestForTesting != nil, "unreachable link was not parked for retry")
        #expect(harness.connection(server.id).extensionToast?.contains("check this session") == true)
    }

    @Test("an outside link to an unknown session also returns unreachable when only a workspace lock exists")
    func unknownSessionLinkIsUnreachableWhenWorkspaceLockExists() async throws {
        let server = makeServer("srv-ws-offline-lock")
        let harness = await OpenerHarness(servers: [server], authOutcomes: [.cancelled])
        harness.connection(server.id)._getSessionRecordForTesting = { _ in
            throw URLError(.notConnectedToInternet)
        }
        harness.scopedLock.lock(.workspace(serverId: server.id, workspaceId: "w-locked"))

        let link = try #require(URL(string: "oppi://session/unknown-in-ws?server=\(server.id)"))
        harness.opener.follow(AppOpenRequest(url: link, origin: .external))
        await harness.settle()

        #expect(harness.stackSessionIds.isEmpty)
        #expect(harness.opener._parkedRequestForTesting != nil)
        #expect(harness.connection(server.id).extensionToast?.contains("check this session") == true)
    }

    @Test("a link to a grandchild loads its unloaded middle ancestor before checking the parent lock")
    func grandchildLinkLoadsUnloadedMiddleAncestorBeforeLockGate() async throws {
        let server = makeServer("srv-chain-lock")
        let harness = await OpenerHarness(servers: [server], authOutcomes: [.cancelled, .success])
        // Root is locked; middle stopped and is NOT in sessionStore; grandchild IS loaded with parent = middle.
        harness.addSession("root-1", workspaceId: "w1", to: server.id)
        harness.addSession("grandchild-1", parent: "middle-1", workspaceId: "w1", to: server.id)
        let makeRecord: @MainActor (String) -> Session = { id in
            var session = makeTestSession(id: id, workspaceId: "w1", status: .stopped)
            if id == "middle-1" { session.parentSessionId = "root-1" }
            if id == "grandchild-1" { session.parentSessionId = "middle-1" }
            return session
        }
        harness.coordinator._getSessionRecordForTesting = { serverId, id in
            guard serverId == server.id else { throw APIError.server(status: 404, message: "Not found") }
            return makeRecord(id)
        }
        harness.connection(server.id)._getSessionRecordForTesting = { id in makeRecord(id) }
        harness.scopedLock.sessionLookup = { [weak harness] serverId, sessionId in
            harness?.connection(serverId).sessionStore.session(id: sessionId)
        }
        harness.scopedLock.lock(.session(serverId: server.id, sessionId: "root-1"))

        let link = try #require(URL(string: "oppi://session/grandchild-1"))

        // Cancelled auth keeps grandchild closed after loading middle-1 -> root-1.
        harness.opener.follow(AppOpenRequest(url: link, origin: .link, sourceServerID: server.id))
        await harness.settle()
        #expect(harness.authenticator.prompts == 1, "grandchild did not prompt after loading its unloaded middle ancestor")
        #expect(harness.stackSessionIds.isEmpty, "grandchild opened without unlocking its locked root ancestor")

        // Successful auth unlocks root-1 and opens grandchild-1.
        harness.opener.follow(AppOpenRequest(url: link, origin: .link, sourceServerID: server.id))
        await harness.settle()
        #expect(harness.authenticator.prompts == 2)
        #expect(harness.stackSessionIds == ["grandchild-1"])
    }

    @Test("a grandchild link returns unreachable if its unloaded middle ancestor fails to load while a session lock exists")
    func grandchildLinkIsUnreachableWhenAncestorReadFailsAndSessionLockExists() async throws {
        let server = makeServer("srv-ancestor-fail")
        let harness = await OpenerHarness(servers: [server], authOutcomes: [.cancelled])
        harness.addSession("grandchild-fail", parent: "middle-missing", workspaceId: "w1", to: server.id)
        harness.connection(server.id)._getSessionRecordForTesting = { _ in
            throw URLError(.notConnectedToInternet)
        }
        harness.scopedLock.sessionLookup = { [weak harness] serverId, sessionId in
            harness?.connection(serverId).sessionStore.session(id: sessionId)
        }
        harness.scopedLock.lock(.session(serverId: server.id, sessionId: "root-locked"))

        let link = try #require(URL(string: "oppi://session/grandchild-fail"))
        harness.opener.follow(AppOpenRequest(url: link, origin: .link, sourceServerID: server.id))
        await harness.settle()

        #expect(harness.stackSessionIds.isEmpty, "grandchild opened even though its missing ancestor could not be read")
        #expect(harness.opener._parkedRequestForTesting != nil)
    }
}

/// `[[id]]` from outside any chat: every paired server's session with that id
/// matches.
private func ambiguousSessionReference(_ sessionId: String) -> ResourceReference {
    ResourceReference(
        target: sessionId,
        sourceServerID: nil,
        workspaceID: nil,
        sourceSessionID: nil,
        fileCandidatePath: nil
    )
}

enum AppLockUnlockOutcome: String, Sendable, CaseIterable {
    case success
    case cancelled
    case backgrounded
}

// MARK: - Fixture

@MainActor
private final class LinkRecorder {
    var browserURLs: [URL] = []
    var systemURLs: [URL] = []
}

@MainActor
private final class StubAuthenticator {
    private var outcomes: [DeviceOwnerAuthentication.Outcome]
    private(set) var prompts = 0
    /// While true a prompt stays up until `answer(_:)`, so a test can change the app under it.
    var holdsPrompts = false
    private var pending: CheckedContinuation<DeviceOwnerAuthentication.Outcome, Never>?

    init(outcomes: [DeviceOwnerAuthentication.Outcome]) {
        self.outcomes = outcomes
    }

    var isAsking: Bool { pending != nil }

    func authenticate() async -> DeviceOwnerAuthentication.Outcome {
        prompts += 1
        if holdsPrompts {
            return await withCheckedContinuation { pending = $0 }
        }
        return outcomes.isEmpty ? .failed : outcomes.removeFirst()
    }

    func answer(_ outcome: DeviceOwnerAuthentication.Outcome) {
        pending?.resume(returning: outcome)
        pending = nil
    }
}

@MainActor
private final class OpenerHarness {
    /// `?worktreeId=<id>&after=<cursor>` of a listing request, in that order, or
    /// empty; the network routes call it off the main actor.
    nonisolated static func listingKey(_ url: URL?) -> String {
        guard let url, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return "" }
        var key = ""
        for name in ["worktreeId", "after", "path"] {
            guard let value = items.first(where: { $0.name == name })?.value else { continue }
            key += (key.isEmpty ? "?" : "&") + "\(name)=\(value)"
        }
        return key
    }

    let serverStore: ServerStore
    let coordinator: ConnectionCoordinator
    let navigation = SceneNavigation()
    let composerDraftStore: ComposerDraftStore
    let appLock: AppLockService
    let scopedLock: ScopedLockService
    let intentTrigger: IntentSessionOpenTrigger
    let recorder: LinkRecorder
    let opener: AppOpener
    let authenticator: StubAuthenticator
    var unreachableServers: Set<String> = []
    private var connections: [String: ServerConnection] = [:]
    /// Configured connections of the servers paired at init, not yet seeded.
    private var configuredConnections: [String: ServerConnection] = [:]
    private let traceRequests = OSAllocatedUnfairLock(initialState: 0)
    /// The fixture's network: every request fails but these directory
    /// listings (JSON by request path), and the handler ends with the harness.
    private let networkRoutes: TestURLProtocol.RouteScope
    let listings = OSAllocatedUnfairLock(initialState: [String: String]())
    /// Listing keys the server answers as a folder it does not have (a 404), as
    /// a checkout without a git-ignored path does: `<path>?worktreeId=<id>`.
    let missingListings = OSAllocatedUnfairLock(initialState: Set<String>())
    /// Listing keys the server refuses (a 403), and its words.
    let refusedListings = OSAllocatedUnfairLock(initialState: [String: String]())
    /// The query of every path the opener asked the server about.
    let namedPathRequests = OSAllocatedUnfairLock(initialState: [String]())
    /// Every `/contents` request the fixture's network could not answer, by
    /// path and key: a test's failure message says which lookups missed.
    let contentsRequests = OSAllocatedUnfairLock(initialState: [String]())

    /// Timeline prefetches (`…/trace-page` requests) the fixture's network saw.
    var traceReads: Int { traceRequests.withLock { $0 } }

    init(
        servers: [PairedServer],
        unreadableServerIds: [String] = [],
        appLockTimeout: AppLockTimeout = .off,
        authOutcomes: [DeviceOwnerAuthentication.Outcome] = [.success],
        launch: Bool = true,
        loadsServers: Bool = true
    ) async {
        let recorder = LinkRecorder()
        self.recorder = recorder
        let lockDefaults = testDefaults(suite: "AppOpenerTests-lock-\(UUID().uuidString)")
        AppLockSettings.setTimeout(appLockTimeout, in: lockDefaults)
        let authenticator = StubAuthenticator(outcomes: authOutcomes)
        self.authenticator = authenticator
        let appLock = AppLockService(
            defaults: lockDefaults,
            monotonicNow: { 10_000 },
            availability: { .available },
            method: { .faceID },
            authenticator: { _, _ in await authenticator.authenticate() },
            didTurnOn: {}
        )
        self.appLock = appLock
        let scopedDefaults = testDefaults(suite: "AppOpenerTests-scoped-\(UUID().uuidString)")
        scopedLock = ScopedLockService(defaults: scopedDefaults, appLock: appLock, didLock: { _ in })

        // The Keychain may hold servers other suites paired; this fixture's
        // list is read from memory.
        let serverStore = ServerStore(loadServers: {
            .init(records: servers, unreadableIds: unreadableServerIds)
        })
        if loadsServers {
            serverStore.load()
        }
        self.serverStore = serverStore
        let coordinator = ConnectionCoordinator(serverStore: serverStore)
        self.coordinator = coordinator
        composerDraftStore = ComposerDraftStore(
            fileURL: FileManager.default.temporaryDirectory
                .appending(path: "AppOpenerTests-drafts-\(UUID().uuidString).json"),
            saveDelay: .seconds(60)
        )
        intentTrigger = IntentSessionOpenTrigger(
            defaults: testDefaults(suite: "AppOpenerTests-intent-\(UUID().uuidString)"),
            promptFileURL: FileManager.default.temporaryDirectory
                .appending(path: "AppOpenerTests-prompt-\(UUID().uuidString).json")
        )

        let opener = AppOpener(
            coordinator: coordinator,
            navigation: navigation,
            composerDraftStore: composerDraftStore,
            appLock: appLock,
            scopedLock: scopedLock,
            intentSessionOpenTrigger: intentTrigger,
            browserPresent: { url, _, _ in recorder.browserURLs.append(url) },
            systemOpen: { recorder.systemURLs.append($0) }
        )
        self.opener = opener
        let traceRequests = traceRequests
        let listings = listings
        let missingListings = missingListings
        let contentsRequests = contentsRequests
        let refusedListings = refusedListings
        let namedPathRequests = namedPathRequests
        networkRoutes = TestURLProtocol.routeScope { request in
            // A listing is keyed `<path>?worktreeId=<id>&after=<cursor>`, so a
            // worktree and the main checkout answer separately.
            let path = request.url?.path ?? ""
            let key = (path.hasSuffix("/") ? String(path.dropLast()) : path)
                + Self.listingKey(request.url)
            if missingListings.withLock({ $0.contains(key) }) {
                return try mockJSONResponse(
                    status: 404,
                    json: #"{"error":"Directory not found"}"#,
                    for: request
                )
            }
            if path.hasSuffix("/named-path") {
                namedPathRequests.withLock { $0.append(request.url?.query(percentEncoded: false) ?? "") }
            }
            if let reason = refusedListings.withLock({ $0[key] }) {
                return try mockJSONResponse(status: 403, json: #"{"error":"\#(reason)"}"#, for: request)
            }
            if let json = listings.withLock({ $0[key] }) {
                return try mockJSONResponse(json: json, for: request)
            }
            if path.hasSuffix("/trace-page") {
                traceRequests.withLock { $0 += 1 }
            }
            if path.contains("/contents") {
                contentsRequests.withLock { $0.append(key) }
            }
            throw URLError(.notConnectedToInternet)
        }
        // Each paired server's connection is configured now, through the production
        // setup path; seeding still installs it on first use.
        for server in servers {
            guard let stored = serverStore.server(for: server.id) else { continue }
            let connection = ServerConnection()
            await configureTestConnection(connection, credentials: stored.credentials)
            configuredConnections[server.id] = connection
        }
        opener._serverReadyForTesting = { [weak self] serverId in
            guard let self else { return false }
            guard !self.unreachableServers.contains(serverId) else { return false }
            guard self.serverStore.server(for: serverId) != nil else { return false }
            self.installConnection(for: serverId, activate: true)
            return true
        }
        if !servers.isEmpty {
            installConnection(for: servers[0].id, activate: true)
        }
        // A parked request only runs in a foreground app.
        opener.sceneDidBecomeActive()
        if launch {
            opener.launchDidFinish()
        }
    }

    deinit {
        networkRoutes.end()
    }

    func connection(_ serverId: String) -> ServerConnection {
        installConnection(for: serverId)
    }

    func addSession(_ sessionId: String, parent: String? = nil, workspaceId: String, to serverId: String) {
        var session = makeTestSession(id: sessionId, workspaceId: workspaceId, status: .busy)
        session.parentSessionId = parent
        connection(serverId).sessionStore.upsert(session)
    }

    func setAskDialog(sessionId: String, on serverId: String) {
        let connection = connection(serverId)
        connection._getSessionDialogsForTesting = { _ in
            APIClient.SessionDialogsResponse(
                dialogs: [
                    ExtensionUIRequest.DialogSnapshot(
                        id: "ask-\(sessionId)",
                        method: "ask",
                        questions: [
                            AskQuestion(id: "q1", question: "Answer me", options: [], multiSelect: false),
                        ],
                        allowCustom: true
                    ),
                ],
                serverNow: 1
            )
        }
    }

    /// `workspaceId` is locked, and sessions are looked up in the fixture's stores.
    func lockWorkspace(_ workspaceId: String, on serverId: String) {
        scopedLock.sessionLookup = { [weak self] serverId, sessionId in
            self?.connection(serverId).sessionStore.session(id: sessionId)
        }
        scopedLock.lock(.workspace(serverId: serverId, workspaceId: workspaceId))
    }

    var stackSessionIds: [String] {
        navigation.workspaceStackRouteElements.compactMap {
            if case .session(let target) = $0 { return target.sessionId }
            return nil
        }
    }

    /// The file a chat's own read shows last.
    var openedSessionFilePath: String? {
        guard case .linkedFile(let file)? = navigation.workspaceStackRouteElements.last,
              case .sessionFile(let path, _, _) = file.kind else { return nil }
        return path
    }

    /// The workspace file the last opened route shows, when it shows one.
    var openedWorkspaceFilePath: String? {
        guard case .linkedFile(let file)? = navigation.workspaceStackRouteElements.last,
              case .workspaceFile(let path, _) = file.kind else {
            return nil
        }
        return path
    }

    var lastSessionRoute: WorkspaceSessionNavTarget? {
        guard case .session(let target)? = navigation.workspaceStackRouteElements.last else {
            return nil
        }
        return target
    }

    func expectSessionRoute(
        serverId: String,
        sessionId: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let route = lastSessionRoute
        #expect(route?.serverId == serverId, sourceLocation: sourceLocation)
        #expect(route?.sessionId == sessionId, sourceLocation: sourceLocation)
    }

    func settle() async {
        await opener._waitForOpenToSettleForTesting()
        await opener.invitePairingTask?.value
    }

    /// Seeds the fixture connection. Seeding never changes the active server:
    /// only a successful switch (or the first paired server) does.
    @discardableResult
    private func installConnection(
        for serverId: String,
        activate: Bool = false
    ) -> ServerConnection {
        let connection: ServerConnection
        if let existing = connections[serverId] {
            connection = existing
        } else {
            connection = configuredConnections.removeValue(forKey: serverId) ?? ServerConnection()
            connection.setSplitStreamCapabilitiesForTesting(sessionStream: true)
            // The network is down for every fixture, so the timeline prefetch
            // fails without touching the session row a test seeded.
            connection.setAPIClientForTesting(
                makeTestURLProtocolClient(host: "\(serverId).test", scheme: "https")
            )
            // The fixture has no server socket: answer stream connects in memory.
            connection._connectStreamForTesting = { AsyncStream { _ in } }
            // Dialog hydration runs behind the route, so a test that ends first would leave its
            // request to reach the double after the test: answer it here without the network.
            // A test that cares about dialogs installs its own.
            connection._getSessionDialogsForTesting = { _ in throw URLError(.notConnectedToInternet) }
            connections[serverId] = connection
        }
        // Every fixture is reachable to lookups; seeding never changes which
        // one is active.
        let active = coordinator.activeServerId
        coordinator.installPreviewConnection(connection, serverId: serverId)
        if !activate, let active, active != serverId, let activeConnection = connections[active] {
            coordinator.installPreviewConnection(activeConnection, serverId: active)
        }
        return connection
    }
}

/// A workspace folder listing in the server's contents shape: each entry is a
/// name and `file` or `directory`.
private func contentsListing(_ entries: [(name: String, type: String)]) -> String {
    let rows = entries.map { entry in
        let path = entry.type == "directory" ? entry.name + "/" : entry.name
        return #"{"name":"\#(entry.name)","path":"\#(path)","type":"\#(entry.type)","size":0,"modifiedAt":0}"#
    }
    return #"{"path":"","truncated":false,"entries":[\#(rows.joined(separator: ","))]}"#
}

/// The reference a rendered chat's `[[wiki link]]` carries into its tap.
private func wikiLinkReference(_ markdown: String) throws -> ResourceReference {
    let segments = FlatSegment.build(
        from: parseCommonMark(markdown),
        themeID: .dark,
        serverID: "server-a",
        workspaceID: "w1",
        sessionID: "session-source"
    )
    let url = try #require(segments.compactMap { segment -> URL? in
        guard case .text(let attributed) = segment else { return nil }
        return attributed.runs.compactMap(\.link).first
    }.first)
    return try #require(ResourceReferenceURL.parse(url))
}

private func makeServer(_ id: String) -> PairedServer {
    let credentials = ServerCredentials(
        host: "\(id).test",
        port: 7749,
        token: "sk_test",
        name: id,
        scheme: .https,
        serverFingerprint: id
    )
    guard let server = PairedServer(from: credentials, sortOrder: 0) else {
        preconditionFailure("Failed to create PairedServer for test")
    }
    return server
}
