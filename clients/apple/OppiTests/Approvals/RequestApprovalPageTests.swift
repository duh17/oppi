import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// The page of a request that takes a signed yes, and the way to it from a server's card.
@MainActor
@Suite("Request approvals: the page", .serialized)
struct RequestApprovalPageTests {
    @MainActor private final class Later { var run: () -> Void = {} }

    /// The page alone in a window tall enough for all of it, on a server with the listed chat `s1` in the project `w1`.
    @MainActor
    private final class Fixture {
        let deviceKey = InMemoryP256DeviceKey()
        let server: ApprovalServer
        let scope: TestURLProtocol.RouteScope
        let connection: ServerConnection
        let appLock: AppLockService
        let locks: ScopedLockService
        let owner: ApprovalOwner
        let page: RequestApprovalViewController
        let window: UIWindow
        private(set) var declined = 0
        private(set) var prompts = 0

        init(
            _ answers: [DeviceOwnerAuthentication.Outcome] = [.success], unlocks: [DeviceOwnerAuthentication.Outcome] = [], enrolled: Bool = true,
            about: ScopedLockTarget? = nil, prepare: (inout ApprovalServer.State) -> Void = { _ in }, lock: (ScopedLockService) -> Void = { _ in }
        ) async throws {
            let server = ApprovalServer(deviceKey: deviceKey.publicKey)
            self.server = server
            scope = TestURLProtocol.routeScope { try server.answer($0) }
            owner = ApprovalOwner([.success] + answers)
            let name = enrolled ? try await owner.key.released(for: "", creating: true) { $0.publicKey } : nil
            if !enrolled { owner.answers.removeFirst() }
            server.change {
                $0.key = name
                prepare(&$0)
            }
            let deviceKey = deviceKey
            connection = ServerConnection(loadDeviceKey: { deviceKey })
            connection.currentServerId = ApprovalServer.server
            connection.attachedDeviceId = ApprovalServer.device
            connection.setAPIClientForTesting(makeTestURLProtocolClient())
            connection.sessionStore.upsert(makeTestSession(id: "s1", workspaceId: "w1", name: "Garden"))
            let defaults = try #require(UserDefaults(suiteName: "RequestApprovals.\(UUID().uuidString)"))
            var left = unlocks[...]
            let asked = Later()
            appLock = AppLockService(
                defaults: defaults, availability: { .available }, method: { .faceID }, authenticator: { _, _ in
                    asked.run()
                    return left.popFirst() ?? .cancelled
                },
                didTurnOn: {}, isProtectedDataAvailable: { true }
            )
            locks = ScopedLockService(defaults: defaults, appLock: appLock, didLock: { _ in }, isProtectedDataAvailable: { true })
            locks.sessionLookup = { [connection] _, id in connection.sessionStore.session(id: id) }
            lock(locks)
            let decline = Later()
            page = RequestApprovalViewController(
                request: ApprovalServer.request, connection: connection, about: about, locks: locks, appLock: appLock,
                others: [PageButton(title: "Decline", meaning: .careful, identifier: "requestApproval.decline") { decline.run() }], key: owner.key
            )
            window = makeSceneWindow()
            window.frame.size.height = 1800
            window.traitOverrides.appRootEnvironment = makeTestAppRoot()
            let stack = UINavigationController(rootViewController: UIViewController())
            window.rootViewController = stack
            window.makeKeyAndVisible()
            stack.pushViewController(page, animated: false)
            decline.run = { [weak self] in self?.declined += 1 }
            asked.run = { [weak self] in self?.prompts += 1 }
        }

        func end() {
            scope.end()
            hideTestWindow(window)
        }

        func shows(within time: Duration = .seconds(5), _ condition: @escaping @MainActor () -> Bool) async -> Bool {
            await waitForMainActorCondition(timeout: time) { [self] in
                page.setNeedsUpdateProperties()
                page.updatePropertiesIfNeeded()
                window.layoutIfNeeded()
                page.collectionView.layoutIfNeeded()
                return condition()
            }
        }

        /// Everything on the page a person sees, from its top.
        var words: [String] {
            let state = page.contentUnavailableConfiguration as? UIContentUnavailableConfiguration
            return [state?.text, state?.secondaryText].compactMap(\.self) + page.view.descendants(of: UIView.self).filter { !$0.isHiddenInTree }
                .compactMap { view in (view as? UILabel)?.text.map { (view.convert(view.bounds, to: page.view).minY, $0) } }
                .sorted { $0.0 < $1.0 }.map(\.1)
        }
        func says(_ text: String) -> Bool { words.contains { $0.contains(text) } }
        func button(_ id: String) -> UIButton? {
            page.view.descendants(of: UIButton.self).first { $0.accessibilityIdentifier == "requestApproval.\(id)" && !$0.isHiddenInTree }
        }
        /// For a failure's own words.
        var now: String {
            "\(words) shown \(page.shown != nil) showing \(page.isShowing) loading \(page.isLoading) approving \(page.approving != nil) calls \(server[\.calls]) asked \(owner.reasons.count) presented \(String(describing: page.presentedViewController))"
        }
        var isOpen: Bool { page.navigationController?.topViewController === page }
        static let secrets = ["Hay", "Barn", "winter", "bales", "Made by", "Approve", "Decline"]
        var hides: Bool { !Self.secrets.contains(where: says) }
    }

    @Test func allOfItStandsInTheServersOrderAndTheButtonsAfterIt() async throws {
        let fixture = try await Fixture()
        defer { fixture.end() }
        #expect(await fixture.shows { fixture.button("approve") != nil })
        // The list may draw a heading in capitals.
        let words = fixture.words.map { $0.lowercased() }
        let order = [
            "Make: document \u{201C}Hay\u{201D}", "Name", "Where", "Made by", "From the agent", "**For** the winter.", "What it starts with, written by the agent",
            "markdown:\n| # Hay\n| Forty bales.",
        ].map { line in words.firstIndex(of: line.lowercased()) ?? -1 }
        #expect(!order.contains(-1) && order == order.sorted(), "\(words)")
        #expect(fixture.says("\u{201C}Barn\u{201D}, and everything inside it"))
        let approve = try #require(fixture.button("approve"))
        let decline = try #require(fixture.button("decline"))
        #expect(approve.configuration?.title == "Approve with \(DeviceOwnerAuthentication.method().name)")
        let bottom = fixture.page.view.descendants(of: UILabel.self).filter { $0.text?.contains("bales") == true }
            .map { $0.convert($0.bounds, to: fixture.page.view).maxY }.max() ?? .infinity
        #expect([approve, decline].allSatisfy { $0.convert($0.bounds, to: fixture.page.view).minY > bottom })
        // They scroll with the text: nothing to approve floats over it.
        #expect([approve, decline].allSatisfy { $0.isDescendant(of: fixture.page.collectionView) })
    }

    @Test func aYesClosesThePageAndADeclineGoesBackToWhereItCameFrom() async throws {
        let yes = try await Fixture()
        #expect(await yes.shows { yes.button("approve") != nil })
        yes.button("approve")?.sendActions(for: .primaryActionTriggered)
        #expect(await yes.shows { !yes.isOpen })
        #expect(yes.server[\.approved] == 1 && yes.declined == 0)
        yes.end()
        let no = try await Fixture()
        defer { no.end() }
        #expect(await no.shows { no.button("decline") != nil })
        no.button("decline")?.sendActions(for: .primaryActionTriggered)
        #expect(await no.shows { !no.isOpen && no.declined == 1 })
        #expect(no.server[\.approved] == 0 && no.owner.reasons == [""])
    }

    @Test func theFirstYesSaysWhatTheKeyIsAndCancelMakesNone() async throws {
        let fixture = try await Fixture(enrolled: false)
        defer { fixture.end() }
        #expect(await fixture.shows { fixture.button("approve") != nil })
        for accept in [false, true] {
            fixture.button("approve")?.sendActions(for: .primaryActionTriggered)
            #expect(await fixture.shows { fixture.page.presentedViewController is UIAlertController })
            let alert = try #require(fixture.page.presentedViewController as? UIAlertController)
            #expect(alert.message?.contains("If alerts are set up for this server, it tells your paired devices.") == true)
            #expect(alert.message?.contains("can\u{2019}t stop a program that already runs as you") == true)
            if accept { try await tapAlertAction("requestApproval.turnOn", on: alert) } else {
                alert.dismiss(animated: false)
                #expect(await fixture.shows { fixture.page.presentedViewController == nil })
                #expect(try fixture.owner.reasons.isEmpty && fixture.owner.key.thumbprint() == nil)
            }
        }
        #expect(await fixture.shows { !fixture.isOpen }, "\(fixture.now)")
        #expect(fixture.server[\.approved] == 1 && fixture.owner.reasons.count == 1)
    }

    enum Held: CaseIterable { case blocked, saysMore, expired, otherKey }

    @Test(arguments: Held.allCases) func whatCantBeApprovedHereSaysWhyAndCanBeDeclined(held: Held) async throws {
        let fixture = try await Fixture(prepare: { state in
            switch held {
            case .blocked: state.more = #","blocked":"It is too long to show whole here.""#
            case .saysMore: state.more = #","cost":"9 dollars""#
            case .expired: state.expiresAt = Date().timeIntervalSince1970 * 1000 - 1000
            case .otherKey: state.key = InMemoryP256DeviceKey().publicKey
            }
        })
        defer { fixture.end() }
        #expect(await fixture.shows { fixture.button("decline") != nil })
        #expect(fixture.button("approve") == nil)
        let why = switch held {
        case .blocked: "It is too long to show whole here."
        case .saysMore: "says more than this version of Oppi can show"
        case .expired: "This request expired."
        case .otherKey: "another approval key for this device"
        }
        #expect(fixture.says(why), "\(fixture.words)")
    }

    @Test func itExpiresWhileItIsOpen() async throws {
        let fixture = try await Fixture(prepare: { $0.expiresAt = (Date().timeIntervalSince1970 + 6) * 1000 })
        defer { fixture.end() }
        #expect(await fixture.shows { fixture.button("approve") != nil })
        #expect(await fixture.shows(within: .seconds(15)) { fixture.button("approve") == nil && fixture.says("This request expired.") })
    }

    @Test func oneThatChangedSaysSoAndIsApprovedOnlyAsItIsNow() async throws {
        let fixture = try await Fixture([.success])
        defer { fixture.end() }
        #expect(await fixture.shows { fixture.button("approve") != nil })
        fixture.server.change { ($0.print, $0.headline) = ("print-2", "Make: document \u{201C}Straw\u{201D}") }
        fixture.button("approve")?.sendActions(for: .primaryActionTriggered)
        #expect(await fixture.shows { fixture.says("This request changed. Read it again.") && fixture.says("Straw") })
        #expect(fixture.server[\.approved] == 0 && fixture.isOpen)
        #expect(await fixture.shows { fixture.button("approve")?.isEnabled == true })
        fixture.button("approve")?.sendActions(for: .primaryActionTriggered)
        #expect(await fixture.shows { !fixture.isOpen })
        #expect(fixture.server[\.approved] == 1)
    }

    @Test func oneSettledElsewhereSaysSoInPlaceOfIt() async throws {
        let fixture = try await Fixture()
        defer { fixture.end() }
        #expect(await fixture.shows { fixture.button("approve") != nil })
        let gone = (400, #"{"error":"This is already answered."}"#)
        fixture.server.change {
            for call in ["GET /requests/req-1/approval", "POST /requests/req-1/approval/challenge"] { $0.instead[call] = gone }
        }
        fixture.button("approve")?.sendActions(for: .primaryActionTriggered)
        #expect(await fixture.shows { fixture.says("This is already answered.") && fixture.button("approve") == nil }, "\(fixture.now)")
        #expect(!fixture.says("Hay") && fixture.owner.reasons == [""])
    }

    @Test func aLostAnswerLeavesNoApproveUntilTheServerSaidHowItStands() async throws {
        let read = "GET /requests/req-1/approval"
        let fixture = try await Fixture()
        defer { fixture.end() }
        #expect(await fixture.shows { fixture.button("approve") != nil })
        fixture.server.change { $0.lost = ["POST /requests/req-1/approval", read] }
        fixture.button("approve")?.sendActions(for: .primaryActionTriggered)
        #expect(await fixture.shows { fixture.says("It may have been approved.") && fixture.button("check")?.isEnabled == true })
        #expect(fixture.button("approve") == nil && fixture.server[\.approved] == 1)
        let reads = fixture.server[\.calls].count
        fixture.button("check")?.sendActions(for: .primaryActionTriggered)
        #expect(await fixture.shows { fixture.server[\.calls].count > reads && fixture.button("check")?.isEnabled == true })
        #expect(fixture.says("It may have been approved.") && fixture.button("approve") == nil, "Still nobody knows")
        // It still waits: said, and it can be approved.
        fixture.server.change { $0.lost = [] }
        fixture.button("check")?.sendActions(for: .primaryActionTriggered)
        #expect(await fixture.shows { fixture.button("approve") != nil && fixture.says("nothing was approved so far") })
    }

    @Test func aYesNobodyKnowsOfStaysSaidWhenTheRequestExpires() async throws {
        let fixture = try await Fixture(prepare: { $0.expiresAt = (Date().timeIntervalSince1970 + 6) * 1000 })
        defer { fixture.end() }
        #expect(await fixture.shows { fixture.button("approve") != nil })
        fixture.server.change { $0.lost = ["POST /requests/req-1/approval", "GET /requests/req-1/approval"] }
        fixture.button("approve")?.sendActions(for: .primaryActionTriggered)
        #expect(await fixture.shows { fixture.says("It may have been approved.") })
        let end = fixture.server[\.expiresAt] / 1000 + 1
        #expect(await fixture.shows(within: .seconds(15)) { Date().timeIntervalSince1970 > end })
        #expect(fixture.says("It may have been approved.") && !fixture.says("This request expired.") && fixture.button("approve") == nil)
    }

    // MARK: Locks

    enum Lock: CaseIterable {
        case chat, project, server, theRowsProject, projectOfAnUnlistedChat, projectOfAnotherChat, projectOfNoChat, serverOfNoChat, projectAroundIt

        var scope: ScopedLockScope {
            switch self {
            case .chat: .session(serverId: ApprovalServer.server, sessionId: "s1")
            case .project, .projectOfAnUnlistedChat, .projectOfAnotherChat, .projectOfNoChat: .workspace(serverId: ApprovalServer.server, workspaceId: "w1")
            case .projectAroundIt: .workspace(serverId: ApprovalServer.server, workspaceId: "outer")
            case .server, .serverOfNoChat: .server(serverId: ApprovalServer.server)
            case .theRowsProject: .workspace(serverId: ApprovalServer.server, workspaceId: "w2")
            }
        }
        /// What the row said: the wrong project, another chat, or nothing.
        var about: ScopedLockTarget? {
            switch self {
            case .theRowsProject: .workspace(serverId: ApprovalServer.server, workspaceId: "w2")
            case .projectOfAnotherChat: .session(serverId: ApprovalServer.server, workspaceId: "w3", sessionId: "s3", isIncognito: false)
            default: nil
            }
        }
        /// The chat the request names; this device lists `s1` alone.
        var session: String? {
            switch self {
            case .projectOfAnUnlistedChat, .projectOfAnotherChat: "s9"
            case .projectOfNoChat, .serverOfNoChat: nil
            default: "s1"
            }
        }
    }

    @Test(arguments: Lock.allCases) func behindALockNothingOfItShowsUntilTheUnlock(lock: Lock) async throws {
        let fixture = try await Fixture(unlocks: [.cancelled, .success], about: lock.about, prepare: { $0.session = lock.session }, lock: {
            // The chat's project lies in another one.
            if lock == .projectAroundIt { $0.rememberProjects(serverId: ApprovalServer.server, parents: ["w1": "outer", "outer": ""]) }
            $0.lock(lock.scope)
        })
        defer { fixture.end() }
        let unlock = { fixture.page.view.descendants(of: UIButton.self).first { $0.accessibilityIdentifier == "scopedLock.unlock" } }
        #expect(await fixture.shows { unlock() != nil })
        #expect(fixture.hides && fixture.page.shown == nil && fixture.page.title == "Request")
        // The cover stays, and nothing is read again and again behind it.
        let reads = fixture.server[\.calls].count
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) {
            fixture.page.updatePropertiesIfNeeded()
            return unlock() != nil && fixture.page.shown == nil && fixture.server[\.calls].count == reads
        })
        unlock()?.sendActions(for: .primaryActionTriggered)
        #expect(await fixture.shows { fixture.prompts == 1 && !fixture.locks.isAuthenticating })
        #expect(fixture.hides, "The person cancelled")
        unlock()?.sendActions(for: .primaryActionTriggered)
        #expect(await fixture.shows { fixture.says("Forty bales") && fixture.button("approve") != nil }, "\(fixture.now) locked \(fixture.locks.isAuthenticating)")
        fixture.appLock.appDidEnterBackground()
        #expect(await fixture.shows { fixture.hides && fixture.page.shown == nil })
    }

    @Test func oneUnlockOpensTheRowsLockAndTheRequestsOwn() async throws {
        let row = ScopedLockTarget.session(serverId: ApprovalServer.server, workspaceId: "w3", sessionId: "s3", isIncognito: false)
        let fixture = try await Fixture(unlocks: [.success, .success], about: row, prepare: { $0.session = "s9" })
        defer { fixture.end() }
        #expect(await fixture.shows { fixture.button("approve") != nil })
        for project in ["w3", "w1"] { fixture.locks.lock(.workspace(serverId: ApprovalServer.server, workspaceId: project)) }
        let unlock = { fixture.page.view.descendants(of: UIButton.self).first { $0.accessibilityIdentifier == "scopedLock.unlock" } }
        #expect(await fixture.shows { unlock() != nil && fixture.hides })
        unlock()?.sendActions(for: .primaryActionTriggered)
        #expect(await fixture.shows { fixture.button("approve") != nil }, "\(fixture.now)")
        #expect(fixture.prompts == 1)
    }

    @Test func whatTheRowPlacedAsksForNoSecondUnlock() async throws {
        let row = ScopedLockTarget.session(serverId: ApprovalServer.server, workspaceId: "w2", sessionId: "s9", isIncognito: false)
        let fixture = try await Fixture(about: row, prepare: { $0.session = "s9" }, lock: { $0.lock(.workspace(serverId: ApprovalServer.server, workspaceId: "w1")) })
        defer { fixture.end() }
        #expect(await fixture.shows { fixture.button("approve") != nil })
    }

    @Test func aLockThatFallsWhileTheFaceIsAskedStopsTheYes() async throws {
        let fixture = try await Fixture()
        defer { fixture.end() }
        #expect(await fixture.shows { fixture.button("approve") != nil })
        fixture.owner.meanwhile = { fixture.locks.lock(.workspace(serverId: ApprovalServer.server, workspaceId: "w1")) }
        fixture.button("approve")?.sendActions(for: .primaryActionTriggered)
        #expect(await fixture.shows { fixture.owner.reasons.count == 2 && fixture.hides && fixture.page.approving == nil })
        #expect(fixture.server[\.approved] == 0 && !fixture.server[\.calls].contains("POST /requests/req-1/approval"))
    }

    @Test func behindAppLockNothingIsApproved() async throws {
        let fixture = try await Fixture()
        defer { fixture.end() }
        #expect(await fixture.shows { fixture.button("approve") != nil })
        fixture.appLock.setTimeout(.immediately)
        defer { fixture.appLock.setTimeout(.off) }
        fixture.owner.meanwhile = { fixture.appLock.appDidEnterBackground() }
        fixture.button("approve")?.sendActions(for: .primaryActionTriggered)
        #expect(await fixture.shows { fixture.owner.reasons.count == 2 && fixture.page.approving == nil })
        fixture.button("approve")?.sendActions(for: .primaryActionTriggered)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { fixture.owner.reasons.count == 2 })
        #expect(fixture.server[\.approved] == 0 && !fixture.server[\.calls].contains("POST /requests/req-1/approval"))
        // The key's own question is App Lock's too: none stands over the cover.
        #expect(await fixture.appLock.confirmOwner(reason: "", context: .init()) == .cancelled)
    }

    // MARK: From the card

    /// What VoiceOver says of the card after its headline.
    private func spoken(_ screen: PluginScreenCardsTests.Screen) -> String? {
        screen.page.collectionView.visibleCells.compactMap { ($0 as? SidebarListCell)?.element }
            .first { $0.accessibilityIdentifier?.hasSuffix(".hay.hay.words") == true }?.accessibilityValue
    }

    private func inbox(takesApprovals: Bool) async throws -> (PluginScreenCardsTests.Screen, ServerConnection) {
        let serverId = "sha256:approvals-\(UUID().uuidString)"
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "approvals.test"))
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.serverCapabilities = makeTestServerInfo().capabilities
        if takesApprovals { connection.serverCapabilities?.requestApprovals = .init(version: 1) }
        let screen = try PluginScreenCardsTests.Screen(undoTime: .seconds(60), root: root)
        screen.page.scopedLocks = try makeTestLocks()
        try await screen.draw(try PluginScreenCardsTests.page("cardApproval"))
        return (screen, connection)
    }

    @Test func aCardOpensTheRequestItNamesAndDeclinesWithUndoWhereItStands() async throws {
        let scope = TestURLProtocol.routeScope { request in
            guard request.url?.path == "/requests/req-hay/approval" else { return try mockJSONResponse(status: 404, json: "{}", for: request) }
            var state = ApprovalServer.State()
            state.answersFor = "req-hay"
            return try mockJSONResponse(json: #"{\#(ApprovalServer.card(state)),"approvalKey":null}"#, for: request)
        }
        defer { scope.end() }
        let (screen, _) = try await inbox(takesApprovals: true)
        defer { hideTestWindow(screen.window) }
        #expect(await screen.shows { screen.button("hay", "hay.elsewhere") != nil })
        #expect(!screen.page.view.descendants(of: UILabel.self).contains { $0.text == "Answer it on your computer." && !$0.isHiddenInTree })
        #expect(try !#require(spoken(screen)).contains("Answer it"))
        try screen.tap("hay", "hay.elsewhere")
        let stack = try #require(screen.page.navigationController)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { stack.topViewController is RequestApprovalViewController })
        let page = try #require(stack.topViewController as? RequestApprovalViewController)
        let decline = { page.view.descendants(of: UIButton.self).first { $0.accessibilityIdentifier == "requestApproval.decline" } }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.updatePropertiesIfNeeded()
            screen.window.layoutIfNeeded()
            return decline() != nil
        })
        decline()?.sendActions(for: .primaryActionTriggered)
        #expect(await screen.shows { stack.topViewController === screen.page && screen.page.held.count == 1 && screen.page.watchId != nil })
        #expect(screen.acts.isEmpty, "Undo stands on the card first")
        // The page is watched anew, and the server answers with it.
        #expect(await screen.shows { screen.socket.sent.contains { $0.contains(#""watch":"\#(screen.page.watchId ?? "-")""#) } })
        try screen.sendValue(try PluginScreenCardsTests.page("cardApproval"))
        screen.page.sendHeldAnswers()
        #expect(await screen.shows { screen.actedRows == ["hay.words"] && screen.acts.last?["action"] as? String == "decline" })
    }

    /// A chat has no Undo for it, so it asks first.
    @Test func aDeclineFromTheChatAsksFirst() async throws {
        let sent = OSAllocatedUnfairLock(initialState: [String]())
        let scope = TestURLProtocol.routeScope { request in
            let body = String(decoding: request.sentBody, as: UTF8.self)
            if request.httpMethod == "POST" { sent.withLock { $0.append(body) } }
            guard request.url?.path == "/requests/\(ApprovalServer.request)/approval" else { return try mockJSONResponse(json: "{}", for: request) }
            return try mockJSONResponse(json: #"{\#(ApprovalServer.card(.init())),"approvalKey":null}"#, for: request)
        }
        defer { scope.end() }
        let root = try await makeTestAppRoot(readyServerId: ApprovalServer.server, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.windowConnection)
        connection.sessionStore.upsert(makeTestSession(id: "s1", workspaceId: "w1"))
        let chat = ChatViewController(sessionId: "s1", connection: connection, navigation: root.navigation, historyPort: FakeChatSessionHistory())
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = root
        let stack = UINavigationController(rootViewController: chat)
        window.rootViewController = stack
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        let declines = { sent.withLock { $0.filter { $0.contains(ApprovalServer.request) } } }
        for confirms in [false, true] {
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stack.topViewController === chat && stack.transitionCoordinator == nil })
            chat.runCardAction(itemID: "1", action: .init(id: ApprovalServer.request, title: "Review Request", kind: TraceEventPresentation.Action.reviewRequest), from: chat.view)
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stack.topViewController is RequestApprovalViewController })
            let page = try #require(stack.topViewController as? RequestApprovalViewController)
            let decline = { page.view.descendants(of: UIButton.self).first { $0.accessibilityIdentifier == "requestApproval.decline" } }
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                page.updatePropertiesIfNeeded()
                window.layoutIfNeeded()
                return decline() != nil
            })
            decline()?.sendActions(for: .primaryActionTriggered)
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) { Router.topPresenter(from: chat) is UIAlertController })
            #expect(declines().isEmpty)
            let alert = try #require(Router.topPresenter(from: chat) as? UIAlertController)
            #expect(alert.title == "Decline this request?")
            if confirms { try await tapAlertAction("requestApproval.decline.confirm", on: alert) } else { alert.dismiss(animated: false) }
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { declines().count == 1 })
    }

    @Test func aDeclineOfACardThatWentSaysSo() async throws {
        let scope = TestURLProtocol.routeScope { request in
            guard request.url?.path == "/requests/req-hay/approval" else { return try mockJSONResponse(status: 404, json: "{}", for: request) }
            var state = ApprovalServer.State()
            state.answersFor = "req-hay"
            return try mockJSONResponse(json: #"{\#(ApprovalServer.card(state)),"approvalKey":null}"#, for: request)
        }
        defer { scope.end() }
        let (screen, _) = try await inbox(takesApprovals: true)
        defer { hideTestWindow(screen.window) }
        #expect(await screen.shows { screen.button("hay", "hay.elsewhere") != nil })
        try screen.tap("hay", "hay.elsewhere")
        let stack = try #require(screen.page.navigationController)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { stack.topViewController is RequestApprovalViewController })
        let page = try #require(stack.topViewController as? RequestApprovalViewController)
        let decline = { page.view.descendants(of: UIButton.self).first { $0.accessibilityIdentifier == "requestApproval.decline" } }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.updatePropertiesIfNeeded()
            screen.window.layoutIfNeeded()
            return decline() != nil
        })
        // Another page of the server's came meanwhile.
        screen.page.show(try JSONDecoder().decode(PluginScreenPage.self, from: JSONEncoder().encode(try PluginScreenCardsTests.page("cards"))))
        decline()?.sendActions(for: .primaryActionTriggered)
        #expect(await screen.shows { screen.alert?.message?.contains("It changed or was answered meanwhile.") == true })
        #expect(screen.page.held.isEmpty && screen.acts.isEmpty)
        screen.window.rootViewController?.dismiss(animated: false)
    }

    @Test func aServerThatTakesNoneLeavesTheCardAsItWas() async throws {
        let (screen, _) = try await inbox(takesApprovals: false)
        defer { hideTestWindow(screen.window) }
        #expect(await screen.shows { screen.page.view.descendants(of: UILabel.self).contains { $0.text == "Answer it on your computer." && !$0.isHiddenInTree } })
        #expect(screen.button("hay", "hay.elsewhere") == nil)
        #expect(spoken(screen)?.contains("Answer it on your computer.") == true)
    }
}
