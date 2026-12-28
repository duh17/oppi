import Testing
import UIKit
@testable import Oppi

/// What a device shows while its pairing request waits for a yes on another one.
@Suite("Pairing approval waiting screen")
@MainActor
struct PairingApprovalWaitingViewTests {
    private static let expiresAt: Int64 = 4_102_444_800_000
    private static let compareWords = "Say yes on your computer or on your other device only if it shows this code."

    private static func find<T: UIView>(_ type: T.Type, _ identifier: String, in view: UIView) -> T? {
        if let match = view as? T, match.accessibilityIdentifier == identifier { return match }
        for subview in view.subviews {
            if let match = find(type, identifier, in: subview) { return match }
        }
        return nil
    }

    private func label(_ name: String, in view: UIView) throws -> UILabel {
        try #require(Self.find(UILabel.self, "pairing.waiting.\(name)", in: view))
    }

    @Test("A code shows in groups of three, says when to say yes, and is read digit by digit")
    func showsTheCode() throws {
        let view = PairingApprovalWaitingView()
        view.show(PairingWait(host: "studio.example.com", expiresAt: Self.expiresAt, approvalCode: "048213"))

        let code = try label("code", in: view)
        #expect(!code.isHidden)
        #expect(code.text == "048 213")
        #expect(code.accessibilityLabel == "Code 0 4 8 2 1 3")
        #expect(try label("message", in: view).text == Self.compareWords)
    }

    @Test("Each request shows its own code, and one without a code shows none and today's words")
    func showsOnlyThePresentRequest() throws {
        let view = PairingApprovalWaitingView()
        view.show(PairingWait(host: "studio.example.com", expiresAt: Self.expiresAt, approvalCode: "482913"))
        view.show(PairingWait(host: "studio.example.com", expiresAt: Self.expiresAt, approvalCode: "175306"))
        let code = try label("code", in: view)
        #expect(code.text == "175 306")
        #expect(code.accessibilityLabel == "Code 1 7 5 3 0 6")

        view.show(PairingWait(host: "studio.example.com", expiresAt: Self.expiresAt, approvalCode: nil))
        #expect(code.isHidden)
        #expect(code.text == nil)
        #expect(try label("message", in: view).text == "Waiting for approval on your other device")
    }

    @Test("The host asked shows on one line, cut in the middle however long it is")
    func namesTheHost() throws {
        let long = "studio." + String(repeating: "long-label.", count: 12) + "example.com"
        let view = PairingApprovalWaitingView(frame: CGRect(x: 0, y: 0, width: 320, height: 400))
        view.show(PairingWait(host: long, expiresAt: Self.expiresAt, approvalCode: nil))
        view.layoutIfNeeded()

        let host = try label("host", in: view)
        #expect(!host.isHidden)
        #expect(host.text == long)
        #expect(host.lineBreakMode == .byTruncatingMiddle)
        #expect(host.bounds.width <= 320)
        #expect(host.numberOfLines == 1)
    }

    @Test("At the largest text on a small iPhone the code is whole and Cancel can be scrolled to")
    func largestTextOnASmallPhone() throws {
        let cover = PairingWaitCoverViewController(
            wait: PairingWait(host: "studio.example.com", expiresAt: Self.expiresAt, approvalCode: "482913"), onCancel: {}
        )
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 568)
        window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        window.rootViewController = cover
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        window.layoutIfNeeded()

        let scroll = try #require(cover.view.subviews.compactMap { $0 as? UIScrollView }.first)
        let content = CGRect(origin: .zero, size: scroll.contentSize)
        for name in ["message", "code", "countdown"] {
            let shown = try label(name, in: cover.view)
            let needed = shown.sizeThatFits(CGSize(width: shown.bounds.width, height: .greatestFiniteMagnitude))
            #expect(shown.bounds.height >= needed.height - 1, "\(name) is cut")
            #expect(content.contains(shown.convert(shown.bounds, to: scroll)), "\(name) is out of reach")
        }
        let cancel = try #require(Self.find(UIButton.self, "pairing.waiting.cancel", in: cover.view))
        #expect(content.contains(cancel.convert(cancel.bounds, to: scroll)))
        #expect(scroll.contentSize.width <= scroll.bounds.width)
    }
}

/// A pairing link opened from outside while the app's own pairing sheets are
/// open: the wait and its outcome are in front of them.
@Suite("Pairing by a link over the pairing sheets", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct InvitePairingOverSheetsTests {
    private let wait = PairingWait(host: "studio.example.com", expiresAt: 4_102_444_800_000, approvalCode: "482913")

    @Test("The code and Cancel are in front, once, over what is open and what opens meanwhile; Cancel ends this pairing alone")
    func waitIsInFront() async throws {
        let shown = try await showManualEntry()
        let window = shown.window
        let opener = shown.app.root.opener
        defer { hide(window) }
        let attempt = opener.invitePairingGate.beginIncoming()
        opener.invitePairingGate.markStarted(attempt)
        let pairing = Task { @MainActor in _ = try? await Task.sleep(for: .seconds(60)) }
        opener.invitePairingTask = pairing

        opener.invitePairingWait = wait
        for identifier in ["pairing.waiting.message", "pairing.waiting.code", "pairing.waiting.cancel"] {
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                found(identifier, over: window).count == 1 && isInFront(identifier, over: window)
            }, "\(identifier) is not in front, or not once")
        }
        #expect((found("pairing.waiting.code", over: window).first as? UILabel)?.text == "482 913")

        let later = UIViewController()
        Router.present(later, presentation: .fullScreen.inNavigation(), from: shown.root, theme: shown.app.root.themeStore)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            later.view.window != nil && later.navigationController?.isBeingPresented == false
        })
        #expect(isInFront("pairing.waiting.code", over: window), "a modal presented meanwhile hides the code")
        // The next answer of the server arrives while the root's view is out of the window.
        opener.invitePairingWait = PairingWait(host: "studio.example.com", expiresAt: wait.expiresAt, approvalCode: "175306")
        #expect((found("pairing.waiting.code", over: window).first as? UILabel)?.text == "175 306")

        let cancel = try #require(found("pairing.waiting.cancel", over: window).first as? UIButton)
        cancel.sendActions(for: .primaryActionTriggered)
        #expect(pairing.isCancelled)
        #expect(!opener.invitePairingGate.shouldRun(attempt))
        #expect(!opener.invitePairingGate.inFlight)
        #expect(opener.invitePairingWait == nil)
        #expect(found("pairing.waiting.code", over: window).isEmpty)
        #expect(later.view.window != nil, "Cancel closed what was open behind")
    }

    /// The only paired device of a server pairs with it once more: no other can say yes.
    /// Everybody else's request, on that server too, must not lie over the wait.
    @Test("The sheet for the request this device waits for is over the wait; any other stays behind, and is there after it", arguments: [
        "sha256:own", "sha256:other",
    ])
    func onlyTheAwaitedRequestIsOverTheWait(strangerAsks: String) async throws {
        let app = OppiApp()
        let opener = app.root.opener
        let approvals = PairingApprovalController.shared
        let window = makeSceneWindow()
        window.rootViewController = AppRootViewController(app: app)
        window.makeKeyAndVisible()
        let connections = ["sha256:own": ServerConnection(), "sha256:other": ServerConnection()]
        for (id, connection) in connections { app.root.coordinator.installPreviewConnection(connection, serverId: id) }
        // The shared controller remembers what was closed, so each case asks by ids of its own.
        let (ownId, strangerId) = ("pa_own-\(strangerAsks)", "pa_stranger-\(strangerAsks)")
        let own = try #require(connections["sha256:own"])
        let strangers = try #require(connections[strangerAsks])
        let attempt = opener.invitePairingGate.beginIncoming()
        opener.invitePairingGate.markStarted(attempt)
        defer {
            strangers.pairingApprovals.remove(id: strangerId)
            own.pairingApprovals.remove(id: ownId)
            opener.cancelInvitePairing()
            hide(window)
        }
        /// Whether the one sheet asks about `id`. Another test's root may have taken the shared controller meanwhile.
        func asks(_ id: String, inFront: Bool) -> Bool {
            approvals.startSyncing(coordinator: app.root.coordinator)
            return approvals.presented?.approval.id == id
                && found("pairing.approval.approve", over: window).count == 1
                && isInFront("pairing.approval.approve", over: window) == inFront
        }

        opener.invitePairingWait = PairingWait(
            host: wait.host, expiresAt: wait.expiresAt, approvalCode: wait.approvalCode,
            approvalId: ownId, serverId: "sha256:own", keyThumbprint: "own"
        )
        strangers.handleAppEvent(.pairingApprovalRequested(
            emittedAt: 1, approval: request(strangerId, key: "stranger", requestedAt: 1)
        ))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { asks(strangerId, inFront: false) })
        #expect(isInFront("pairing.waiting.code", over: window), "a stranger's request lies over the wait")

        own.handleAppEvent(.pairingApprovalRequested(
            emittedAt: 2, approval: request(ownId, key: "own", requestedAt: 2)
        ))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { asks(ownId, inFront: true) },
                "the only device that can say yes can't reach the sheet")

        // The server's next answer moves the time that is left, not the sheet.
        let button = try #require(found("pairing.approval.approve", over: window).first)
        opener.invitePairingWait?.expiresAt -= 1_000
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            asks(ownId, inFront: true) && found("pairing.approval.approve", over: window).first === button
        }, "the sheet went with the page under it")

        // Swiped away, and back by a tap on the alert, which does not wait for the pairing to end.
        // UIKit closes it, as for a finger: the request is put aside only once the sheet is gone.
        let sheet = try #require(found("pairing.approval.approve", over: window).first?.nearestViewController?.navigationController)
        sheet.presentingViewController?.dismiss(animated: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            approvals.presented?.approval.id != ownId && sheet.presentingViewController == nil
        })
        #expect(isInFront("pairing.waiting.code", over: window))
        for (_, connection) in connections {
            let pending = connection.pairingApprovals.pending
            connection._listPairingApprovalsForTesting = { pending }
        }
        opener.launchDidFinish()
        opener.follow(.pairing(serverId: "sha256:own", approvalId: ownId, action: .open))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { asks(ownId, inFront: true) },
                "the alert does not lead to the sheet")

        // Answered, and the wait over: the stranger's request was not snoozed.
        own.handleAppEvent(.pairingApprovalSettled(emittedAt: 3, approvalId: ownId, outcome: .approved))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { asks(strangerId, inFront: false) })
        #expect(isInFront("pairing.waiting.code", over: window))
        opener.invitePairingWait = nil
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { asks(strangerId, inFront: true) })
    }

    @Test("What a pairing came to shows in front of the pairing sheets once the wait is over")
    func outcomeIsInFront() async throws {
        let shown = try await showManualEntry()
        let window = shown.window
        let opener = shown.app.root.opener
        defer { hide(window) }

        opener.invitePairingWait = wait
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { isInFront("pairing.waiting.code", over: window) })
        // As a denied pairing ends: the words, then the wait, in one turn.
        opener.toast("Denied")
        opener.invitePairingWait = nil

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            found("extension.notice.text", over: window).count == 1 && isInFront("extension.notice.text", over: window)
        }, "the failure is not in front of the pairing sheets")
        #expect(found("pairing.waiting.code", over: window).isEmpty)
        #expect(shown.entry.view.window != nil, "the pairing sheet stays for another try")
    }

    @Test(
        "A pairing that succeeded closes Add Server and what stands on it, not the sheet under them, and nothing while a page holds itself open",
        arguments: [false, true]
    )
    func successClosesThePairingPages(holdsItselfOpen: Bool) async throws {
        let under = UIViewController()
        let shown = try await showManualEntry(over: under)
        defer { hide(shown.window) }
        // As a computer set-up does while it installs.
        shown.entry.navigationController?.isModalInPresentation = holdsItselfOpen
        shown.app.root.navigation.window = shown.window
        // The app under test must not remember this server.
        shown.app.root.navigation.app.onServerChosen = { _ in }

        await shown.app.root.opener.showPaired(InviteEnrollment(serverId: "sha256:paired", name: "Studio", selected: true))

        let front = Router.topPresenter(from: shown.root)
        #expect(front === (holdsItselfOpen ? shown.entry : under).navigationController)
        #expect(under.view.window != nil)
    }

    @Test("A wait that began before the window's root was built shows once the root appears")
    func waitFromBeforeTheRoot() async throws {
        let app = OppiApp()
        app.root.opener.invitePairingWait = wait
        let window = makeSceneWindow()
        window.rootViewController = AppRootViewController(app: app)
        window.makeKeyAndVisible()
        defer {
            app.root.opener.invitePairingWait = nil
            hide(window)
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            found("pairing.waiting.code", over: window).count == 1 && isInFront("pairing.waiting.code", over: window)
        }, "the wait never shows")
    }

    @Test("Unlocking the app gives the keys back to the wait, and the end of the wait to the app")
    func theWaitHasTheKeysAfterAppLock() async throws {
        let app = OppiApp()
        let window = makeSceneWindow()
        window.rootViewController = AppRootViewController(app: app)
        window.makeKeyAndVisible()
        defer { hide(window) }
        app.root.opener.invitePairingWait = wait
        let waiting = try #require(found("pairing.waiting.code", over: window).first?.window)
        #expect(waiting.isKeyWindow)

        let suite = "InvitePairingOverSheetsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        AppLockSettings.setTimeout(.immediately, in: defaults)
        let appLock = AppLockService(
            defaults: defaults,
            availability: { .available },
            method: { .faceID },
            authenticator: { _, _ in .success },
            didTurnOn: {},
            isProtectedDataAvailable: { true }
        )
        let covers = AppLockCoverController(
            service: appLock,
            scopedLocks: ScopedLockService(defaults: defaults, appLock: appLock, didLock: { _ in }, isProtectedDataAvailable: { true })
        )
        covers.start()
        let scene = try #require(window.windowScene)
        // The scene connecting is when the cover installs.
        NotificationCenter.default.post(name: UIScene.willConnectNotification, object: scene)
        let cover = try #require(scene.windows.first { !$0.isHidden && $0.rootViewController is AppLockCoverViewController })
        defer { cover.isHidden = true }
        #expect(cover.isKeyWindow)

        #expect(await appLock.unlock())
        #expect(cover.isHidden)
        #expect(waiting.isKeyWindow, "a hardware keyboard reaches the screens behind the wait")

        app.root.opener.invitePairingWait = nil
        #expect(window.isKeyWindow)
    }

    // MARK: Fixtures

    private func request(_ id: String, key: String, requestedAt: Int64) -> PendingPairingApproval {
        PendingPairingApproval(
            id: id, deviceName: "iPhone", method: "invite", source: "100.64.0.7",
            requestedAt: requestedAt, expiresAt: 4_102_444_800_000, keyThumbprint: key
        )
    }

    /// The switch removes the field that has the keyboard, and the sheet lays out for the keyboard in the
    /// middle of that.
    @Test("Manual entry changes its method while a rejected entry has the keyboard", arguments: [
        (from: 1, field: "onboarding.manual.link", problem: "onboarding.manual.invalidLink", next: "onboarding.manual.code"),
        (from: 0, field: "onboarding.manual.code", problem: "onboarding.manual.codeProblem", next: "onboarding.manual.link"),
    ])
    func changesMethodWhileTyping(_ way: (from: Int, field: String, problem: String, next: String)) async throws {
        let shown = try await showManualEntry()
        let window = shown.window
        defer { hide(window) }
        func choose(_ segment: Int) throws {
            let method = try #require(found("onboarding.manual.method", over: window).first as? UISegmentedControl)
            method.selectedSegmentIndex = segment
            method.sendActions(for: .valueChanged)
        }
        try choose(way.from)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { !found(way.field, over: window).isEmpty })
        let field = try #require(found(way.field, over: window).first as? UITextField)
        #expect(field.becomeFirstResponder())
        field.insertText("oppi://connect?v=3&invite=" + String(repeating: "not-an-invite", count: 40))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { !found(way.problem, over: window).isEmpty })

        // What the sheet does as the keyboard leaves, also where a test's simulator shows none.
        var laidOut = 0
        field.addAction(UIAction { [weak entry = shown.entry] _ in
            laidOut += 1
            entry?.setNeedsUpdateProperties()
            entry?.updatePropertiesIfNeeded()
            entry?.view.layoutIfNeeded()
        }, for: .editingDidEnd)
        try choose(1 - way.from)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            !found(way.next, over: window).isEmpty && found(way.field, over: window).isEmpty
        })
        #expect(laidOut == 1)
        #expect(found(way.problem, over: window).isEmpty)
    }

    private struct Shown {
        let app: OppiApp
        let root: AppRootViewController
        let window: UIWindow
        let entry: ManualEntryViewController
    }

    /// Add Server with Enter manually over it, as a person who pairs again has them open,
    /// both over a sheet that shows `under` (Settings) when given.
    private func showManualEntry(over under: UIViewController? = nil) async throws -> Shown {
        let app = OppiApp()
        let window = makeSceneWindow()
        let root = AppRootViewController(app: app)
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.view.layoutIfNeeded()

        if let under {
            Router.present(under, presentation: .sheet.inNavigation(), from: root, theme: app.root.themeStore)
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                under.view.window != nil && under.navigationController?.isBeingPresented == false
            })
        }
        let onboarding = OnboardingViewController(root: app.root, mode: .addServer, canScan: false)
        Router.present(onboarding, presentation: .sheet, from: root, theme: app.root.themeStore)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            onboarding.view.window != nil && !onboarding.isBeingPresented
        })
        let entry = ManualEntryViewController(deviceModel: "iPhone") { _, _ in }
        Router.present(entry, presentation: .sheet.inNavigation(), from: onboarding, theme: app.root.themeStore)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            entry.view.window != nil && entry.navigationController?.isBeingPresented == false
        })
        return Shown(app: app, root: root, window: window, entry: entry)
    }

    private func hide(_ window: UIWindow) {
        window.rootViewController?.dismiss(animated: false)
        window.isHidden = true
        window.rootViewController = nil
    }

    /// `window` and the app's windows above it, the front one first.
    private func windows(over window: UIWindow) -> [UIWindow] {
        (window.windowScene?.windows ?? [])
            .filter { !$0.isHidden && ($0 === window || $0.windowLevel > window.windowLevel) }
            .sorted { $0.windowLevel > $1.windowLevel }
    }

    private func found(_ identifier: String, over window: UIWindow) -> [UIView] {
        func matches(in view: UIView) -> [UIView] {
            guard !view.isHidden else { return [] }
            return (view.accessibilityIdentifier == identifier ? [view] : []) + view.subviews.flatMap(matches)
        }
        return windows(over: window).flatMap(matches)
    }

    /// Whether a touch on the view's middle lands on its screen, not on one in front of it.
    private func isInFront(_ identifier: String, over window: UIWindow) -> Bool {
        guard let view = found(identifier, over: window).first, let own = view.window,
              let screen = view.nearestViewController?.view else { return false }
        own.layoutIfNeeded()
        let point = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: own)
        for front in windows(over: window) {
            guard let hit = front.hitTest(front.convert(point, from: own), with: nil) else { continue }
            return hit.isDescendant(of: screen)
        }
        return false
    }
}
