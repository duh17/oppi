import XCTest

/// Launch arguments that pin the chat top bar to Files, Git, Outline, and
/// Context. These journeys open panels from the bar and use its Files button
/// as the sign that a chat is on screen; the default bar shows only Context.
/// The argument domain holds them for that launch only.
enum ChatTopBarTestLayout {
    static let panelButtons = [
        "-dev.chenda.Oppi.chatDisplay.topBarOrder", "(files, git, outline, context, terminal)",
        "-dev.chenda.Oppi.chatDisplay.topBarShown", "(files, git, outline, context)",
    ]
}

struct E2ELifecycleDiagnosticSnapshot: Equatable {
    let sequence: Int
    let phase: String
    let step: String
    let backgroundCompleted: Int
    let activeCompleted: Int
    let backgroundDurationMs: Int
    let activeDurationMs: Int
}

/// Shared base class for E2E tests.
/// Launches the app and pairs with the E2E server once per test process,
/// then each test method reuses the same app instance.
///
/// Pairing invite tokens are single-use. The app performs normal P-256 pairing
/// on first launch and relaunches reuse the persisted DeviceAuthSession for
/// this invite identity instead of injecting a static harness `at_`.
/// Main-actor isolated: `XCUIApplication` and `XCUIElement` are, and every case drives them.
@MainActor
class E2ETestCase: XCTestCase {

    /// Shared app instance — persists across E2E test classes.
    private static var _app: XCUIApplication?

    /// The chat style the shared app was launched with (`e2eChatStyle`). Only
    /// meaningful while `_app` is set.
    private static var launchedChatStyle: String?

    /// Launch configurations that never reached their first surface.
    private static var launchLedger = E2ELaunchFailureLedger()

    /// This test's launch configuration, set while it launches.
    private var launchKey = ""

    var app: XCUIApplication {
        Self._app!
    }

    /// Terminates the shared app and invalidates the process-wide handle.
    /// The next E2E setup relaunches and reuses the persisted DeviceAuthSession.
    func terminateSharedApp() {
        Self._app?.terminate()
        Self._app = nil
    }

    /// Override in focused labs that need the paired workspace list itself,
    /// not the default workspace-detail starting point used by interaction E2Es.
    var e2eLaunchesWorkspaceHomeOnly: Bool {
        false
    }

    /// Override in labs that need the sessions-first inbox without opening a workspace.
    var e2eLaunchesSessionsInboxOnly: Bool {
        false
    }

    /// Override in tests whose behavior starts from the auto-created chat session.
    var e2eStartsInAutoCreatedChat: Bool {
        false
    }

    /// Override in tests that need the workspace detail list without paying for a throwaway chat session.
    var e2eAutoCreatesSessionOnLaunch: Bool {
        true
    }

    /// The chat style every launch pins (`full`, `chat`). Settings saves the
    /// style in the app's defaults, which survive relaunch for the whole E2E
    /// process, so a case that picks Chat would hide the tool rows of every
    /// later case. The argument domain wins over the saved value and
    /// lasts for that launch only, so no case depends on what another left.
    /// A case that drives the Settings picker itself returns nil to launch
    /// against the saved value; the next case that wants a pinned style
    /// relaunches the app.
    var e2eChatStyle: String? {
        "full"
    }

    /// Override for tests that must control launch-only state such as pending app-group handoff data.
    var e2eRequiresFreshLaunch: Bool {
        false
    }

    /// Override when launch environment already placed the app on the route under test.
    var e2eSkipsLaunchNavigation: Bool {
        false
    }

    /// The orientation the test starts in. Override for iPad landscape labs; a
    /// test that rotates mid-test needs no override.
    var e2eOrientation: UIDeviceOrientation {
        .portrait
    }

    /// The workspace the launch opens, and the one `e2eStartsInAutoCreatedChat`
    /// expects the chat to be in. Override in a class that opens its own
    /// workspace. It is the class's own property, not read back from the shared
    /// app, whose launch environment belongs to whichever class launched last.
    var e2eAutoOpenWorkspaceName: String {
        "e2e-workspace"
    }

    /// Override to add launch environment or arguments before the app starts.
    func configureE2ELaunch(_ application: XCUIApplication) {}

    /// Keeps the shared app's auto-open hints in step with the current case.
    private func configureSharedLaunchHints() {
        guard let shared = Self._app else { return }
        if !e2eLaunchesWorkspaceHomeOnly && !e2eLaunchesSessionsInboxOnly {
            shared.launchEnvironment["OPPI_E2E_AUTO_OPEN_WORKSPACE"] = e2eAutoOpenWorkspaceName
            if e2eAutoCreatesSessionOnLaunch {
                shared.launchEnvironment["OPPI_E2E_AUTO_CREATE_SESSION"] = "1"
            } else {
                shared.launchEnvironment.removeValue(forKey: "OPPI_E2E_AUTO_CREATE_SESSION")
            }
        } else {
            shared.launchEnvironment.removeValue(forKey: "OPPI_E2E_AUTO_OPEN_WORKSPACE")
            shared.launchEnvironment.removeValue(forKey: "OPPI_E2E_AUTO_CREATE_SESSION")
        }
    }

    /// Override in labs that need server-side fixtures before the app refreshes.
    func seedE2EFixtures() throws {}

    // MARK: - Lifecycle

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        resetDeviceOrientation()
        try resetServerToBaseline()
        try seedE2EFixtures()
        // The app (and its launch environment) is shared across classes, so a
        // case that relaunches it must not inherit another class's auto-open
        // hints.
        configureSharedLaunchHints()

        if e2eRequiresFreshLaunch || (Self._app != nil && Self.launchedChatStyle != e2eChatStyle) {
            Self._app?.terminate()
            Self._app = nil
        }

        let launchedFresh = Self._app == nil
        if launchedFresh {
            try launchAndPair()
        }
        dismissExtensionSheetIfNeeded(timeout: 0.2)

        if e2eSkipsLaunchNavigation {
            return
        } else if e2eLaunchesWorkspaceHomeOnly {
            try ensureAtWorkspaceHome()
        } else if e2eLaunchesSessionsInboxOnly {
            try ensureAtSessionsInbox()
        } else if e2eStartsInAutoCreatedChat {
            try ensureAtChatSession()
        } else {
            // Navigate back to workspace detail if a previous test left the app elsewhere.
            try ensureAtWorkspaceDetail()
        }
    }

    /// Every case starts from the same server: no session, and no workspace but the anchor
    /// `e2e-workspace`. What earlier cases left (a session holding a pending ask or a scripted turn
    /// that never ended, a lab workspace, whatever a case that died mid-way did not clean up)
    /// would otherwise fill the lists and push the rows this case seeds below the fold.
    ///
    /// The running app drops a deleted session from its lists within a moment, but it keeps an
    /// open chat on a deleted session, and it never drops a deleted workspace from its catalog
    /// or from the detail screen it is in. So the app terminates first, and the case relaunches
    /// it, when the reset deletes a workspace, when a chat is open, or when the case starts in the
    /// auto-created chat (which the reset deletes). Deleting only sessions under a list needs no
    /// relaunch. It runs before the case seeds and before any launch: the launch's auto-open needs
    /// only the anchor, and its auto-created session is made after.
    private func resetServerToBaseline() throws {
        let started = Date()
        let surplus = try e2eLabSurplus()
        if !surplus.undeletable.isEmpty {
            print("E2E-RESET skipping rows an earlier reset could not delete, or found orphaned: \(surplus.undeletable.joined(separator: ", "))")
        }
        guard !surplus.isEmpty else { return }

        var relaunches = false
        if let shared = Self._app, shared.state != .notRunning,
           e2eRequiresFreshLaunch || !surplus.workspaceIds.isEmpty || e2eStartsInAutoCreatedChat
            || chatSessionSurfaceExists(in: shared)
        {
            terminateSharedApp()
            relaunches = true
        }
        try removeE2ELabSurplus(surplus)
        print(String(
            format: "E2E-RESET sessions=%d workspaces=%d relaunch=%@ seconds=%.2f",
            surplus.sessions.count, surplus.workspaceIds.count, relaunches ? "yes" : "no",
            Date().timeIntervalSince(started)
        ))
    }

    /// Every test starts in `e2eOrientation`. The simulator keeps whatever
    /// orientation an earlier test, or an earlier run on the same pool device,
    /// left, and the shared app follows it, so one test that rotated would put
    /// the next into another layout (iPhone landscape swaps the Message capsule
    /// for a rail item, and its sheets present full screen).
    private func resetDeviceOrientation() {
        XCUIDevice.shared.orientation = e2eOrientation
        // A case that ended with `app.terminate()` leaves the shared app pointing at a
        // process that is gone: its frame cannot be read, and the launch that follows
        // reads the orientation it launched into.
        guard let application = Self._app, application.state != .notRunning else { return }
        let wantsLandscape = e2eOrientation.isLandscape
        let deadline = Date().addingTimeInterval(5)
        while (application.frame.width > application.frame.height) != wantsLandscape, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        if (application.frame.width > application.frame.height) != wantsLandscape {
            XCTFail("App did not rotate to \(e2eOrientation.isLandscape ? "landscape" : "portrait"). Frame: \(application.frame)")
        }
    }

    override func tearDownWithError() throws {
        // The next case resets orientation itself; this is for the UI suites
        // that share the pool device and never do.
        XCUIDevice.shared.orientation = .portrait
        // A failed test can leave a sheet, toast, or half-finished route that
        // the next setUp cannot navigate away from, so every later test in the
        // process would fail on that leftover instead of its own claim. The
        // next setUp relaunches and reuses the persisted pairing.
        if (testRun?.totalFailureCount ?? 0) > 0 {
            terminateSharedApp()
        }
        try super.tearDownWithError()
    }

    // MARK: - Launch & Pairing (once per class)

    /// Launches the app, pairs with the E2E server, and navigates to the e2e-workspace.
    private func launchAndPair() throws {
        let invite: (url: String, source: String)
        do {
            invite = try E2ELabServerContext.readInviteURLWithSource()
        } catch {
            throw XCTSkip("No invite URL found in PI_E2E_INVITE_URL or at /tmp/oppi-e2e-invite.txt — run the Oppi E2E server harness to set up pairing")
        }
        let inviteURL = invite.url

        // The E2E target shares one reset token per process: the first launch
        // starts from clean app state, and relaunches keep the pairing and
        // drafts. Real transitions are off so taps do not race animation; a case
        // that proves a transition handoff turns them back on in
        // `configureE2ELaunch`.
        let application = OppiTestLaunch.makeApp(resetToken: OppiTestLaunch.processToken, animations: false)
        // A stale preference from an earlier run must not decide which browser
        // a link opens; the web-link case asserts the in-app one.
        application.launchArguments += [
            "-dev.chenda.Oppi.browser.linkOpeningMode",
            "inApp",
        ] + ChatTopBarTestLayout.panelButtons
        if let style = e2eChatStyle {
            application.launchArguments += ["-dev.chenda.Oppi.chatDisplay.style", style]
        }
        application.launchEnvironment["PI_E2E_INVITE_URL"] = inviteURL
        // Beat a leftover runner/SIMCTL invite. Offline two-server tests already
        // documented that the UI runner does not inherit the host env.
        application.launchEnvironment["OPPI_E2E_LAUNCH_INVITE"] = inviteURL
        if !e2eLaunchesWorkspaceHomeOnly && !e2eLaunchesSessionsInboxOnly {
            application.launchEnvironment["OPPI_E2E_AUTO_OPEN_WORKSPACE"] = e2eAutoOpenWorkspaceName
            if e2eAutoCreatesSessionOnLaunch {
                application.launchEnvironment["OPPI_E2E_AUTO_CREATE_SESSION"] = "1"
            }
        } else {
            // The app is shared across classes, so a launch hint from an earlier
            // class would otherwise auto-open a workspace on this class's
            // relaunches too.
            application.launchEnvironment.removeValue(forKey: "OPPI_E2E_AUTO_OPEN_WORKSPACE")
            application.launchEnvironment.removeValue(forKey: "OPPI_E2E_AUTO_CREATE_SESSION")
        }
        configureE2ELaunch(application)
        launchKey = E2ELaunchFailureLedger.key(
            className: String(describing: type(of: self)),
            flags: [
                "workspaceHomeOnly": e2eLaunchesWorkspaceHomeOnly,
                "sessionsInboxOnly": e2eLaunchesSessionsInboxOnly,
                "autoCreatesSession": e2eAutoCreatesSessionOnLaunch,
                "startsInChat": e2eStartsInAutoCreatedChat,
                "skipsNavigation": e2eSkipsLaunchNavigation,
            ],
            arguments: application.launchArguments,
            environment: application.launchEnvironment
        )
        if let reason = Self.launchLedger.failure(for: launchKey) {
            throw E2ELaunchFailure(
                message: "Not relaunched: this launch configuration already failed its first launch in this run. First failure: \(reason)"
            )
        }
        defer { Self.launchLedger.recordSuccess(for: launchKey) }
        application.launch()
        Self._app = application
        Self.launchedChatStyle = e2eChatStyle

        // Dismiss springboard alerts (notification permissions, etc.)
        // 0.5s is enough to detect — no need to block 2s when no alert is present.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if springboard.alerts.firstMatch.waitForExistence(timeout: 0.5) {
            tap(springboard.alerts.firstMatch.buttons.element(boundBy: 1), named: "SpringBoard alert default button")
        }

        dismissInitialExtensionSheet(in: application)
        if e2eLaunchesWorkspaceHomeOnly {
            revealSplitSidebarIfNeeded(in: application)
        }

        // Poll observable app surfaces instead of paying a fixed launch delay.
        // Fifteen seconds is a failure ceiling; successful launches return as soon
        // as the first paired surface appears.
        let paired = waitForPairedAppSurface(in: application, timeout: 15)
        if e2eLaunchesWorkspaceHomeOnly {
            try requireLaunchStep(
                waitForWorkspaceList(in: application, timeout: 5),
                "Workspace list did not appear after pairing"
            )
            return
        }
        if e2eLaunchesSessionsInboxOnly {
            try requireLaunchStep(
                waitForSessionsInbox(in: application, timeout: 5),
                "Sessions inbox did not appear after pairing"
            )
            return
        }
        try requireLaunchStep(
            paired,
            pairingFailureToast(in: application).map { "Workspace surface did not appear after pairing. \($0)" }
                ?? "Workspace surface did not appear after pairing"
        )
        if e2eSkipsLaunchNavigation {
            return
        }

        if e2eStartsInAutoCreatedChat {
            // The debug launch fixture can lose its first-simulator-boot race.
            // setUp follows this with ensureAtChatSession(), which opens an
            // existing row or creates one through the lab API.
            _ = waitForChatSessionSurface(in: application, timeout: 10)
            return
        }

        // OPPI_E2E_AUTO_OPEN_WORKSPACE makes the app open the workspace itself a
        // moment after the inbox paints, and can push its auto-created chat
        // right after. Wait for that instead of racing it with manual
        // navigation: for a moment during the push neither surface is
        // queryable, and a single check there sent launch down the
        // workspace-list path while the chat was arriving.
        let autoOpenDeadline = Date().addingTimeInterval(10)
        while Date() < autoOpenDeadline {
            if workspaceDetailSurfaceExists(in: application) || chatSessionSurfaceExists(in: application) {
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        if workspaceDetailSurfaceExists(in: application) || chatSessionSurfaceExists(in: application) {
            return
        }

        // Find and open the e2e-workspace. The row body expands previews; the
        // trailing open affordance navigates to workspace detail.
        revealSplitSidebarIfNeeded(in: application)
        let openWorkspaceButton = application.buttons["workspace.open.e2e-workspace"]
        if !waitForElementToExist(openWorkspaceButton, timeout: 10) {
            // Pull to refresh as fallback — then poll again instead of sleeping.
            let workspaceList = workspaceListElement(in: application)
            guard workspaceList.exists else {
                XCTFail("Workspace 'e2e-workspace' open button did not appear and no scrollable workspace list exists to refresh (auto-open did not land within 10s)")
                return
            }
            workspaceList.swipeDown()
        }
        try requireLaunchStep(
            waitForElementToExist(openWorkspaceButton, timeout: 10),
            "Workspace 'e2e-workspace' open button did not appear in list"
        )
        // The workspace row has an expanding row-body button next to the open
        // affordance. Tap the trailing edge of the open control so XCTest does
        // not synthesize the event into the neighboring disclosure button.
        openWorkspaceButton.coordinate(withNormalizedOffset: CGVector(dx: 0.90, dy: 0.50)).tap()

        // Verify we arrived at workspace detail, or an E2E auto-created session opened directly.
        let detailDeadline = Date().addingTimeInterval(10)
        var openedWorkspaceSurface = workspaceDetailSurfaceExists(in: application) || chatSessionSurfaceExists(in: application)
        while !openedWorkspaceSurface && Date() < detailDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            openedWorkspaceSurface = workspaceDetailSurfaceExists(in: application) || chatSessionSurfaceExists(in: application)
        }
        try requireLaunchStep(
            openedWorkspaceSurface,
            "Workspace detail or auto-created chat did not load after tapping e2e-workspace"
        )
    }

    /// A launch check that fails means the app never reached the surface this
    /// launch configuration starts from. The first reason is kept and the same
    /// configuration fails before launching again (`E2ELaunchFailureLedger`),
    /// instead of waiting out the same ceiling once per test.
    private func requireLaunchStep(_ passed: Bool, _ message: String) throws {
        guard !passed else { return }
        Self.launchLedger.recordFailure(message, for: launchKey)
        terminateSharedApp()
        throw E2ELaunchFailure(message: message)
    }

    private func dismissInitialExtensionSheet(in application: XCUIApplication) {
        dismissExtensionSurfaceIfNeeded(in: application, timeout: 0.5)
    }

    func revealSplitSidebarIfNeeded(in application: XCUIApplication) {
        guard !waitForWorkspaceList(in: application, timeout: 0.5) else { return }

        let appSidebarButton = application.buttons["workspace.sidebar.open"]
        if waitForElementToExist(appSidebarButton, timeout: 0.5) {
            tap(appSidebarButton, named: "workspace sidebar button", timeout: 0.5)
            _ = waitForWorkspaceList(in: application, timeout: 2)
            return
        }

        let splitToggle = application.buttons["workspace.split.sidebarToggle"]
        if waitForElementToExist(splitToggle, timeout: 0.5),
           splitToggle.label.localizedCaseInsensitiveContains("show") {
            tap(splitToggle, named: "split sidebar toggle", timeout: 0.5)
            _ = waitForWorkspaceList(in: application, timeout: 2)
            return
        }

        let showSidebarButton = application.buttons["Show Sidebar"]
        guard waitForElementToExist(showSidebarButton, timeout: 0.5) else { return }
        tap(showSidebarButton, named: "show sidebar button", timeout: 0.5)
        _ = waitForWorkspaceList(in: application, timeout: 2)
    }

    private func pairingFailureToast(in application: XCUIApplication) -> String? {
        let toast = application.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Invite link failed:")
        ).firstMatch
        guard toast.exists else { return nil }
        return toast.label
    }

    private func waitForPairedAppSurface(
        in application: XCUIApplication,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let message = pairingFailureToast(in: application) {
                XCTFail(message)
                return false
            }
            if workspaceListSurfaceExists(in: application)
                || sessionsInboxSurfaceExists(in: application)
                || workspaceDetailSurfaceExists(in: application)
                || chatSessionSurfaceExists(in: application) {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return false
    }

    private func sessionsInboxSurfaceExists(in application: XCUIApplication) -> Bool {
        // A workspace's own session list also has the Message launcher; only
        // its Edit control tells the two apart.
        application.buttons["workspace.quickSession.start"].exists
            && application.collectionViews["workspace.sessionList"].exists
            && !application.buttons["workspace.edit.open"].exists
    }

    private func waitForSessionsInbox(
        in application: XCUIApplication,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if sessionsInboxSurfaceExists(in: application) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return sessionsInboxSurfaceExists(in: application)
    }

    private func workspaceListSurfaceExists(in application: XCUIApplication) -> Bool {
        application.collectionViews["workspace.sidebar.scroll"].exists
    }

    func waitForWorkspaceList(
        in application: XCUIApplication,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if workspaceListSurfaceExists(in: application) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return workspaceListSurfaceExists(in: application)
    }

    private func workspaceListElement(in application: XCUIApplication) -> XCUIElement {
        application.collectionViews["workspace.sidebar.scroll"]
    }

    // MARK: - State Recovery

    /// Ensures the app is at the workspace home screen before each test.
    /// Handles recovery from chat sessions, workspace detail, or modal sheets.
    func ensureAtWorkspaceHome() throws {
        if waitForWorkspaceList(in: app, timeout: 0.5) {
            return
        }

        dismissExtensionSheetIfNeeded(timeout: 0.5)
        revealSplitSidebarIfNeeded(in: app)
        if waitForWorkspaceList(in: app, timeout: 2) {
            return
        }

        for _ in 0..<3 {
            guard let backButton = navigationBackButton() else { break }
            tap(backButton, named: "navigation back button", timeout: 0.5)
            revealSplitSidebarIfNeeded(in: app)
            if waitForWorkspaceList(in: app, timeout: 1) { return }
        }

        XCTAssertTrue(waitForWorkspaceList(in: app, timeout: 5), "Workspace home list not reachable")
    }

    /// Ensures the app is at the global sessions inbox before each test.
    func ensureAtSessionsInbox() throws {
        dismissWorkspaceDrawerIfNeeded()
        if waitForSessionsInbox(in: app, timeout: 0.5) { return }

        dismissExtensionSheetIfNeeded(timeout: 0.5)
        for _ in 0..<3 {
            // The split sidebar's All Sessions row; the drawer's opens only at All Sessions.
            let showAllSessions = app.buttons["workspace.allSessions.open"]
            if showAllSessions.exists, showAllSessions.isHittable {
                tap(showAllSessions, named: "All Sessions sidebar row", timeout: 0.5)
            } else if let backButton = navigationBackButton() {
                tap(backButton, named: "navigation back button", timeout: 0.5)
            } else {
                break
            }
            dismissWorkspaceDrawerIfNeeded()
            if waitForSessionsInbox(in: app, timeout: 1) { return }
        }

        Self._app = nil
        try launchAndPair()
        XCTAssertTrue(
            waitForSessionsInbox(in: app, timeout: 5),
            "Sessions inbox not reachable after relaunch"
        )
    }

    private func dismissWorkspaceDrawerIfNeeded() {
        let sidebarContent = app.buttons["workspace.create.sidebar.open"]
        guard sidebarContent.isHittable else { return }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.50)).tap()
        _ = XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "isHittable == false"),
                object: sidebarContent
            )],
            timeout: 1
        )
    }

    /// Ensures the app is inside a chat session of `e2eAutoOpenWorkspaceName` before each test.
    ///
    /// Another class's chat (its own workspace and host mount) must not
    /// satisfy this: relative paths and the Files panel resolve against the
    /// chat's workspace. Neither may a chat that an earlier case left under a
    /// sheet (the chat Files panel), where taps would land on the sheet. Both
    /// mean a relaunch, which opens the e2e workspace's auto-created chat.
    private func ensureAtChatSession() throws {
        dismissExtensionSheetIfNeeded(timeout: 1)

        if waitForChatSessionSurface(in: app, timeout: 3) {
            if try openChatIsInE2EWorkspace(), openChatIsUncovered() {
                return
            }
            Self._app?.terminate()
            Self._app = nil
            try launchAndPair()
            XCTAssertTrue(
                waitForChatSessionSurface(in: app, timeout: 30),
                "Chat session not reachable after leaving another workspace's chat"
            )
            return
        }

        if waitForWorkspaceDetailSurface(in: app, timeout: 3) {
            enterLatestSession()
            return
        }

        Self._app = nil
        try launchAndPair()
        XCTAssertTrue(
            waitForChatSessionSurface(in: app, timeout: 30),
            "Chat session not reachable after relaunch"
        )
    }

    /// Whether the focused chat's session belongs to `e2eAutoOpenWorkspaceName`.
    private func openChatIsInE2EWorkspace() throws -> Bool {
        let focused = app.staticTexts["e2e.ws.focusedSession"]
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !focused.exists || focused.label == "none" || focused.label.isEmpty {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        guard focused.exists, focused.label != "none" else { return false }
        let session = try e2eSession(sessionId: focused.label)
        let workspaceId = try e2eWorkspaceId(named: e2eAutoOpenWorkspaceName)
        return session["workspaceId"] as? String == workspaceId
    }

    /// Whether the chat takes touches: a sheet over it leaves its toolbar,
    /// which the sheet covers, unhittable.
    private func openChatIsUncovered() -> Bool {
        let files = app.buttons["chat.toolbar.files"]
        return files.exists ? files.isHittable : app.textViews["chat.input"].isHittable
    }

    private func workspaceDetailSurfaceExists(in application: XCUIApplication) -> Bool {
        application.buttons["workspace.edit.open"].exists
            && application.collectionViews["workspace.sessionList"].exists
    }

    private func waitForWorkspaceDetailSurface(in application: XCUIApplication, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if workspaceDetailSurfaceExists(in: application) {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return workspaceDetailSurfaceExists(in: application)
    }

    private func chatSessionSurfaceExists(in application: XCUIApplication) -> Bool {
        application.buttons["chat.toolbar.files"].exists
            || application.textViews["chat.input"].exists
            || application.descendants(matching: .any)["chat.input"].exists
    }

    private func waitForChatSessionSurface(in application: XCUIApplication, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if chatSessionSurfaceExists(in: application) {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return chatSessionSurfaceExists(in: application)
    }

    /// Ensures the app is at the detail screen of `e2eAutoOpenWorkspaceName` before each test.
    /// Handles recovery from chat sessions, workspace list, or unknown states.
    ///
    /// Another class's workspace detail (its own name, its own sessions) must not
    /// satisfy this: a session created for this case lives in the expected
    /// workspace, so its row never shows in the other workspace's list. That
    /// means a relaunch, which opens the expected workspace.
    private func ensureAtWorkspaceDetail() throws {
        dismissExtensionSheetIfNeeded(timeout: 0.2)

        if workspaceDetailSurfaceExists(in: app) {
            try settleOnExpectedWorkspaceDetail()
            return
        }

        // Most scenario handoffs leave the app in chat. Do this before any
        // long workspace-detail wait so back navigation does not burn seconds.
        if let backButton = navigationBackButton(), backButton.exists {
            tap(backButton, named: "navigation back button", timeout: 1)
            if waitForWorkspaceDetailSurface(in: app, timeout: 6) {
                try settleOnExpectedWorkspaceDetail()
                return
            }
        }

        if waitForWorkspaceDetailSurface(in: app, timeout: 1) {
            try settleOnExpectedWorkspaceDetail()
            return
        }

        // Might be at the workspace list — open the expected workspace.
        if waitForWorkspaceList(in: app, timeout: 1) {
            let openWorkspaceButton = app.buttons["workspace.open.\(e2eAutoOpenWorkspaceName)"]
            scrollToElement(openWorkspaceButton, in: workspaceListElement(in: app), timeout: 15)
            if openWorkspaceButton.exists {
                tap(openWorkspaceButton, named: "\(e2eAutoOpenWorkspaceName) open button", timeout: 1)
                if waitForWorkspaceDetailSurface(in: app, timeout: 8) {
                    try settleOnExpectedWorkspaceDetail()
                    return
                }
            }
        }

        // Unknown state — force relaunch
        Self._app = nil
        try launchAndPair()
    }

    /// Finishes `ensureAtWorkspaceDetail` on a workspace detail screen: clears a leftover
    /// search, or relaunches when the screen belongs to another workspace.
    private func settleOnExpectedWorkspaceDetail() throws {
        if app.navigationBars[e2eAutoOpenWorkspaceName].waitForExistence(timeout: 3) {
            clearSessionSearchIfNeeded()
            return
        }
        terminateSharedApp()
        try launchAndPair()
    }

    func dismissExtensionSheetIfNeeded(timeout: TimeInterval = 1) {
        dismissExtensionSurfaceIfNeeded(in: app, timeout: timeout)
    }

    private func clearSessionSearchIfNeeded() {
        let searchField = app.searchFields["Search sessions"]
        guard searchField.exists else { return }
        let rawValue = (searchField.value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rawValue.isEmpty && rawValue != "Search sessions" else { return }

        if searchField.isHittable {
            searchField.tap()
        } else {
            searchField.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        let clearButton = searchField.buttons["Clear text"]
        if clearButton.exists {
            clearButton.tap()
        } else {
            searchField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: min(rawValue.count, 120)))
        }
        dismissKeyboardIfPresent()
    }

    private func dismissKeyboardIfPresent() {
        let keyboard = app.keyboards.firstMatch
        guard keyboard.exists else { return }
        let searchButton = keyboard.buttons["Search"]
        if searchButton.exists {
            searchButton.tap()
            return
        }
        let returnButton = keyboard.buttons["Return"]
        if returnButton.exists {
            returnButton.tap()
            return
        }
        app.typeText("\n")
    }

    private func dismissExtensionSurfaceIfNeeded(in application: XCUIApplication, timeout: TimeInterval) {
        // Only the real extension-dialog cancel control. Generic Done/Cancel also
        // match ExtensionNoticeViewController (navigation title "Notice"), including the
        // E2E pairing-failure toast.
        let button = application.buttons["extension.dialog.cancel"]
        let deadline = Date().addingTimeInterval(timeout)

        repeat {
            if button.exists {
                if button.isHittable {
                    button.tap()
                } else {
                    button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                }
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
    }

    func tap(_ element: XCUIElement, named name: String, timeout: TimeInterval = 10) {
        if !element.exists {
            XCTAssertTrue(waitForElementToExist(element, timeout: timeout), "\(name) did not appear")
        }
        XCTAssertTrue(element.exists, "\(name) did not appear")
        XCTAssertTrue(element.isEnabled, "\(name) is disabled")

        if element.isHittable {
            element.tap()
        } else {
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
    }

    /// The file reader's Edit entry, on screen and ready to tap. A wide bar shows
    /// the pencil (`workspace-file-editor.edit`); a compact bar keeps Find and
    /// Outline and folds Share, Copy and Edit into the system overflow
    /// (`TopOverflowBarButtonItem`). Its menu items carry no identifier, so Edit
    /// is found by its title. A user opens the overflow first, so this does too:
    /// `viaOverflow` says the menu is open, nil when neither shows within `timeout`.
    private func readerEditEntry(timeout: TimeInterval) -> (edit: XCUIElement, viaOverflow: Bool)? {
        let pencil = app.buttons["workspace-file-editor.edit"]
        let overflow = app.buttons.matching(identifier: "TopOverflowBarButtonItem").firstMatch
        let menuEdit = app.buttons["Edit"]
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if pencil.exists { return (pencil, false) }
            if overflow.exists {
                overflow.tap()
                if menuEdit.waitForExistence(timeout: 2) { return (menuEdit, true) }
                // The overflow can open before the file's Edit joins it: close
                // the menu and look again.
                closeOverflowMenu()
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return nil
    }

    func openReaderEditEntry(timeout: TimeInterval) -> XCUIElement? {
        readerEditEntry(timeout: timeout)?.edit
    }

    /// Whether the reader offers Edit, leaving the overflow menu closed.
    func readerOffersEdit(timeout: TimeInterval) -> Bool {
        guard let entry = readerEditEntry(timeout: timeout) else { return false }
        if entry.viaOverflow { closeOverflowMenu() }
        return true
    }

    /// Dismisses the overflow menu with a tap on the status bar's strip. The
    /// open menu covers the overflow button, so it cannot be tapped again, and
    /// nothing is tapped when no menu is open (Share only exists inside it).
    private func closeOverflowMenu() {
        let share = app.buttons["Share"]
        guard share.exists else { return }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.01)).tap()
        _ = share.waitForNonExistence(timeout: 3)
    }

    /// Scrolls the workspace list to the named workspace's open button. The list builds only the
    /// rows near the viewport, so a workspace below the fold does not exist for XCUITest.
    func revealWorkspace(named workspaceName: String, timeout: TimeInterval = 20) -> Bool {
        guard waitForWorkspaceList(in: app, timeout: min(5, timeout)) else { return false }
        let openButton = app.buttons["workspace.open.\(workspaceName)"]
        if scrollToElement(openButton, in: workspaceListElement(in: app), timeout: timeout) { return true }
        return app.staticTexts[workspaceName].exists || openButton.exists
    }

    /// Scrolls `list` until `element` lies inside it. It looks where the list already is first,
    /// then scrolls up to the top and then down, so the search does not depend on where an earlier
    /// screen of the case left the list. A collection view builds only the rows near the viewport,
    /// so a row beyond the fold does not exist for XCUITest. Look rows up by their id with this,
    /// not by their title and not with a swipe loop of the case's own.
    ///
    /// Every move is a drag without momentum, so no row flies past unseen, and nothing pulls to
    /// refresh before the element is looked for. The scroll up stops at the first drag that moves
    /// nothing; that one drag can bounce at the top, which is all the refresh the search ever
    /// causes. Returns false once the list ends, or the timeout runs out, without the element.
    @discardableResult
    func scrollToElement(_ element: XCUIElement, in list: XCUIElement, timeout: TimeInterval = 90) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        func elementFrame() -> CGRect? {
            guard element.exists, let frame = snapshotFrame(of: element), !frame.isEmpty else { return nil }
            return frame
        }
        func isInList() -> Bool {
            guard let frame = elementFrame() else { return false }
            return list.frame.contains(frame)
        }
        // The first and last built cell tell whether a drag moved the list.
        func edgeSignature() -> String {
            let cells = list.cells
            let count = cells.count
            guard count > 0 else { return "" }
            return [0, count - 1].map { index in
                snapshotFrame(of: cells.element(boundBy: index)).map { "\(Int($0.minY))" } ?? "-"
            }.joined(separator: "/") + "#\(count)"
        }

        if isInList() { return true }
        guard waitForElementToExist(list, timeout: 5) else { return false }

        let step = list.frame.height * 0.4
        var signature = edgeSignature()
        for _ in 0..<60 where Date() < deadline {
            dragListContent(list, by: step)
            if isInList() { return true }
            let next = edgeSignature()
            if next == signature { break }
            signature = next
        }

        var unmoved = 0
        while Date() < deadline {
            if isInList() { return true }
            var distance = -step
            if let frame = elementFrame() {
                // Built, but beyond the list's edge: bring it to the middle. A drag of at most
                // half the list stays inside it.
                let listFrame = list.frame
                distance = max(-listFrame.height / 2, min(listFrame.height / 2, listFrame.midY - frame.midY))
            }
            dragListContent(list, by: distance)
            let next = edgeSignature()
            unmoved = next == signature ? unmoved + 1 : 0
            if unmoved >= 2 { break }
            signature = next
        }
        return isInList()
    }

    /// An element's frame from one snapshot, nil when it has gone: a recycled cell must not
    /// fail the case between the existence check and the read.
    private func snapshotFrame(of element: XCUIElement) -> CGRect? {
        MainActor.assumeIsolated { try? element.snapshot().frame }
    }

    /// Drags the list's content by `distance` points (positive moves it down) without momentum,
    /// the drag centered on `centerY` (the list's middle by default).
    private func dragListContent(_ list: XCUIElement, by distance: CGFloat, centeredAt centerY: CGFloat? = nil) {
        let frame = list.frame
        let middle = centerY ?? frame.midY
        func point(atY y: CGFloat) -> XCUICoordinate {
            list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
                .withOffset(CGVector(dx: 0, dy: y - frame.minY))
        }
        point(atY: middle - distance / 2).press(
            forDuration: 0.05,
            thenDragTo: point(atY: middle + distance / 2),
            withVelocity: .slow,
            thenHoldForDuration: 0.3
        )
    }

    /// Scrolls to a session row by its id and places it where a tap lands on it. Use for rows a
    /// case taps or swipes; `scrollToElement` alone leaves a row at the list's edge, where the
    /// bottom bar can take the touch.
    @discardableResult
    func revealSessionRow(_ row: XCUIElement, in list: XCUIElement, timeout: TimeInterval = 90) -> Bool {
        guard scrollToElement(row, in: list, timeout: timeout) else { return false }
        scrollSessionRowIntoView(row, in: list)
        return row.exists
    }

    // MARK: - Session Helpers

    /// Creates a new session by tapping the + button and waits for the app to open it.
    func createSession() {
        if chatSessionSurfaceExists(in: app) {
            return
        }
        if !workspaceDetailSurfaceExists(in: app), waitForChatSessionSurface(in: app, timeout: 1) {
            return
        }
        // A class that launches on the workspace list (`e2eLaunchesWorkspaceHomeOnly`) has no
        // session list to create a row in: open the workspace first, as a person would.
        if !workspaceDetailSurfaceExists(in: app) {
            do {
                try ensureAtWorkspaceDetail()
            } catch {
                XCTFail("Could not open the E2E workspace to create a session: \(error)")
                return
            }
        }

        do {
            let workspaceId = try e2eWorkspaceId()
            let ids = try createLabSessions(count: 1, workspaceId: workspaceId, stopAfterCreate: false)
            let sessionId = try XCTUnwrap(ids.first, "Lab session create returned no id")
            enterSession(id: sessionId)
        } catch {
            XCTFail("Could not create a session after compose stopped creating immediately: \(error)")
        }
    }

    /// Taps the most recent session (first row after the section header) and waits for chat input.
    func enterLatestSession() {
        enterSession(at: 1)
    }

    /// Taps the session at the given cell index and waits for chat input.
    /// Index 0 is the section header; index 1 is the most recent session.
    func enterSession(at index: Int) {
        let sessionList = app.collectionViews["workspace.sessionList"]
        let sessionCell = sessionList.cells.element(boundBy: index)
        XCTAssertTrue(
            waitForElementToExist(sessionCell, timeout: 10),
            "Session cell at index \(index) did not appear"
        )
        tap(sessionCell, named: "session cell at index \(index)")

        let chatInput = app.textViews["chat.input"]
        XCTAssertTrue(
            waitForElementToExist(chatInput, timeout: 30),
            "Chat input did not appear after entering session at index \(index)"
        )
    }

    /// Taps a specific session row by stable session id and waits for chat input.
    func enterSession(id sessionId: String) {
        let sessionList = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(
            waitForElementToExist(sessionList, timeout: 10),
            "Session list did not appear before entering session \(sessionId)"
        )

        let rowIdentifier = "session.nav.\(sessionId)"
        let row = app.descendants(matching: .any)[rowIdentifier]
        // The list may be scrolled anywhere: an earlier screen of this case left it down.
        scrollToElement(row, in: sessionList)
        XCTAssertTrue(
            waitForElementToExist(row, timeout: 10),
            "Session row \(sessionId) did not appear"
        )

        dismissKeyboardIfPresent()
        var placement = "not attempted"
        for attempt in 0..<2 {
            let placed = scrollSessionRowIntoView(row, in: sessionList)
            let band = sessionRowTapBand(in: sessionList)
            placement = "placed=\(placed) row=\(row.frame) tapBand=\(band.lowerBound)...\(band.upperBound)"
            tap(row, named: "session row \(sessionId)")
            if waitForChatSessionSurface(in: app, timeout: attempt == 0 ? 8 : 30) {
                return
            }
            guard app.collectionViews["workspace.sessionList"].exists else { break }
        }

        XCTAssertTrue(
            waitForChatSessionSurface(in: app, timeout: 5),
            "Chat input did not appear after entering session \(sessionId) (\(placement))"
        )
    }

    /// The vertical span of the session list that takes row taps: below the
    /// navigation bar and above the floating bottom bar (Message, Now Playing,
    /// Files). The list scrolls under both, and XCUITest still reports a row
    /// under the bottom bar as hittable, so `isHittable` cannot tell a row that
    /// takes the tap from one the bar covers: the tap would open Files or the
    /// Quick Session composer instead of the session.
    ///
    /// The toolbar element itself spans the whole screen. Its bounds are the
    /// bar's content: the first element of it that sits in the lower half of the
    /// list and is smaller than the list is the bar's top edge.
    private func sessionRowTapBand(in list: XCUIElement) -> ClosedRange<CGFloat> {
        let listFrame = list.frame
        var top = listFrame.minY
        var bottom = listFrame.maxY
        let navigationBar = app.navigationBars.firstMatch
        if navigationBar.exists {
            top = max(top, navigationBar.frame.maxY)
        }
        // One snapshot per toolbar: the bar's elements come and go while it
        // settles after a screen change, and re-resolving each of them by index
        // fails the read ("No matches found for Element at index N") when one
        // has gone since the list was taken.
        for index in 0..<app.toolbars.count {
            guard let snapshot = try? app.toolbars.element(boundBy: index).snapshot() else { continue }
            var parts: [any XCUIElementSnapshot] = [snapshot]
            var next = 0
            while next < parts.count {
                parts.append(contentsOf: parts[next].children)
                next += 1
            }
            for frame in parts.map(\.frame) {
                if frame.height > 0, frame.height < listFrame.height / 2,
                   frame.minY > listFrame.midY, frame.intersects(listFrame)
                {
                    bottom = min(bottom, frame.minY)
                }
            }
        }
        return top...max(top, bottom)
    }

    /// Brings a session row into the part of the list that takes taps.
    ///
    /// A collection view prepares cells just outside its viewport: they exist in
    /// the accessibility tree while `isHittable` stays false, and `tap()` then
    /// falls back to a coordinate tap that lands beside the list and opens
    /// nothing. A row beside the bottom bar is the reverse trap: hittable, but
    /// the bar's touch area reaches above its drawn edge and takes the tap, so a
    /// row must sit above the bar by at least its own height. This places the
    /// row by its frame against the tap band, and drags the list without
    /// momentum by the distance that is missing.
    /// Returns false when the row could not be placed (the list cannot scroll further).
    @discardableResult
    private func scrollSessionRowIntoView(_ row: XCUIElement, in list: XCUIElement) -> Bool {
        var lastMinY: CGFloat?
        for _ in 0..<12 {
            guard row.exists else { return false }
            let band = sessionRowTapBand(in: list)
            let frame = row.frame
            if let lastMinY, abs(frame.minY - lastMinY) < 1 { return false }

            // Allowed range for the row's top edge; the middle of it is the goal. A band
            // too short for that (compact height) centers the row in the band instead.
            let lowest = band.lowerBound
            let highest = band.upperBound - 2 * frame.height
            let goal = highest >= lowest
                ? (lowest + highest) / 2
                : (band.lowerBound + band.upperBound - frame.height) / 2
            let inRange = highest >= lowest
                ? (lowest...highest).contains(frame.minY)
                : abs(frame.minY - goal) < 1
            if inRange {
                if row.isHittable { return true }
                // Inside the band yet not hittable: the list is still settling.
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
                continue
            }

            // The content follows the finger. One drag stays inside the band.
            let bandHeight = band.upperBound - band.lowerBound
            let drag = max(-bandHeight * 0.6, min(bandHeight * 0.6, goal - frame.minY))
            lastMinY = frame.minY
            dragListContent(list, by: drag, centeredAt: (band.lowerBound + band.upperBound) / 2)
        }
        return false
    }

    /// Creates a new session and enters it.
    func createAndEnterSession() {
        createSession()
    }

    /// Opens a known session through Oppi's `oppi://session/<id>` deep link.
    /// Use this when the test needs deterministic session re-entry, not row navigation coverage.
    func openSessionDeepLink(id sessionId: String, timeout: TimeInterval = 20) {
        let encodedSessionId = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        guard let url = URL(string: "oppi://session/\(encodedSessionId)") else {
            XCTFail("Invalid session deep link for \(sessionId)")
            return
        }

        // XCUIApplication.open can relaunch the app in UI tests. Do not let the
        // launch-only workspace fixtures race and replace the deep-linked route.
        app.launchEnvironment.removeValue(forKey: "OPPI_E2E_AUTO_OPEN_WORKSPACE")
        app.launchEnvironment.removeValue(forKey: "OPPI_E2E_AUTO_CREATE_SESSION")
        app.open(url)
        XCTAssertTrue(
            waitForChatSessionSurface(in: app, timeout: timeout),
            "Chat input did not appear after opening session deep link \(sessionId)"
        )
        XCTAssertEqual(waitForFocusedSessionId(sessionId, timeout: timeout), sessionId)
    }

    /// Leading-edge pan that the chat and embedded readers treat as Back.
    ///
    /// `XCUIElement.swipeRight()` starts inward of the 20pt edge claim, so it
    /// never pops those destinations.
    ///
    /// The drag runs near the top of the content, just under the bar (y = 0.15),
    /// not through the screen middle: a content control under the finger there
    /// (a stopped-sessions header, a Settings summary row) can win the touch
    /// over the edge pop.
    ///
    /// The drag ends well past half the width. The synthesized drag slows
    /// before it lets go, and a release near halfway leaves UIKit to decide from
    /// that slowing velocity: with animations on, the same swipe ending at 47%
    /// popped some runs and cancelled others.
    func swipeBackFromLeadingEdge() {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.15))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.15))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    /// Rotates to landscape and checks the Message launcher is a hittable item of
    /// the bottom bar, beside Files, not folded into the bar's overflow menu. The
    /// vertical position tells it from the side rail's item with the same id.
    func assertLandscapeBottomBarKeepsMessageLauncher(screen: String) {
        XCUIDevice.shared.orientation = .landscapeLeft
        let deadline = Date().addingTimeInterval(8)
        while app.frame.width <= app.frame.height, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertGreaterThan(app.frame.width, app.frame.height, "App did not rotate to landscape")

        let launcher = app.buttons["workspace.quickSession.start"]
        XCTAssertTrue(
            launcher.waitForExistence(timeout: 10) && launcher.isHittable,
            "Landscape \(screen) must keep the Message launcher in the bottom bar. Overflow present: \(app.buttons["BottomOverflowBarButtonItem"].exists)"
        )
        XCTAssertGreaterThan(
            launcher.frame.minY,
            app.frame.midY,
            "Landscape \(screen) Message launcher is not in the bottom bar. Frame: \(launcher.frame)"
        )
        XCTAssertTrue(app.buttons["workspace.files.open"].isHittable, "Landscape \(screen) bottom bar lost the Files button")
    }

    /// Navigates back from a chat session to the workspace detail screen.
    func navigateBackToWorkspace() {
        dismissExtensionSheetIfNeeded(timeout: 1)
        // A push still in flight shows the list underneath and drops a Back tap.
        XCTAssertTrue(
            waitForNavigationIdle(),
            "Navigation transition did not finish before Back: \(navigationTransitionState())"
        )

        let sessionList = app.collectionViews["workspace.sessionList"]
        if waitForElementToExist(sessionList, timeout: 1) {
            return
        }

        if let backButton = navigationBackButton(), backButton.isHittable {
            tap(backButton, named: "navigation back button")
        }

        XCTAssertTrue(
            waitForElementToExist(sessionList, timeout: 10),
            "Session list did not reappear after navigating back"
        )
    }

    /// Waits until no push, pop, or presentation is in flight anywhere in the
    /// app (`e2e.nav.transition`, read live). A pushed screen's Back exists
    /// from the push's first frame and is hittable throughout it, but UIKit
    /// drops a pop asked for before the push ends: the tap lands and nothing
    /// navigates.
    func waitForNavigationIdle(timeout: TimeInterval = 10) -> Bool {
        waitUntil(timeout: timeout) { navigationTransitionState() == "idle" }
    }

    private func navigationTransitionState() -> String {
        let fact = app.staticTexts["e2e.nav.transition"]
        return fact.exists ? fact.label : "missing"
    }

    /// Waits until a chat is the settled front screen: its own timeline is
    /// there (Quick Session's composer shares `chat.input`, not the
    /// timeline), exactly one Back takes touches (a chat-to-chat push shows
    /// the outgoing and incoming Back together) at the same frame on two
    /// reads a poll apart (the bar fills in after the chat's first frame, as
    /// in `waitForSettledHittable`), and no navigation transition is in
    /// flight (`waitForNavigationIdle`).
    func waitForChatSettled(timeout: TimeInterval = 15) -> Bool {
        let timeline = app.collectionViews["chat.timeline"]
        let backs = app.buttons.matching(identifier: "chat.toolbar.back")
        var previousFrame: CGRect?
        return waitUntil(timeout: timeout) {
            let back = backs.firstMatch
            let frame = timeline.exists && backs.count == 1 && back.isHittable ? back.frame : nil
            defer { previousFrame = frame }
            guard let frame, !frame.isEmpty, frame == previousFrame else { return false }
            return navigationTransitionState() == "idle"
        }
    }

    /// Taps the chat's Back once the chat has settled (`waitForChatSettled`).
    func tapChatBack(timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) {
        let backs = app.buttons.matching(identifier: "chat.toolbar.back")
        XCTAssertTrue(
            waitForChatSettled(timeout: timeout),
            "Chat did not settle before Back: timeline=\(app.collectionViews["chat.timeline"].exists) "
                + "backs=\(backs.count) transition=\(navigationTransitionState())",
            file: file,
            line: line
        )
        tap(backs.firstMatch, named: "chat back button", timeout: 1)
    }

    private func navigationBackButton() -> XCUIElement? {
        let candidates = [
            app.buttons["chat.toolbar.back"],
            app.navigationBars.buttons["BackButton"],
            app.navigationBars.buttons["Back"],
        ]
        if let match = candidates.first(where: { $0.exists }) {
            return match
        }
        let standardBack = app.navigationBars.buttons.matching(NSPredicate(format: "label == %@", "Back")).firstMatch
        return standardBack.exists ? standardBack : nil
    }

    // MARK: - Messaging

    func localEchoPrompt(_ marker: String) -> String {
        "Reply with exactly this token and nothing else: \(marker). No markdown. No explanation."
    }

    func waitForTimelineTextContaining(_ text: String, timeout: TimeInterval = 15) -> Bool {
        let predicate = NSPredicate(
            format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@",
            text,
            text
        )
        let match = app.descendants(matching: .any).matching(predicate).firstMatch
        if waitForElementToExist(match, timeout: timeout) {
            return true
        }

        let jumpToBottom = app.buttons["chat.jumpToBottom"]
        if jumpToBottom.exists && jumpToBottom.isHittable {
            tap(jumpToBottom, named: "jump to bottom button")
            if waitForElementToExist(match, timeout: 3) {
                return true
            }
        }
        return false
    }

    /// Waits until `condition`, read from the screen or the server, holds.
    /// A drop animates into place over run-loop turns, so a claim read once
    /// right after the drag can see the rows still on their way.
    func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return condition()
    }

    /// Drags a row by its Edit-mode reorder control, the handle at its trailing
    /// edge, down onto `target`'s lower half: a reorder drop above a row's middle
    /// leaves the dragged row where it was. Held and slow, the way a finger moves
    /// one; the drop lands on the target's handle column, which stays inside the
    /// list.
    func dragByReorderControl(_ row: XCUIElement, below target: XCUIElement) {
        let offset = CGVector(dx: -22, dy: 0)
        let start = row.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(offset)
        let end = target.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.85)).withOffset(offset)
        start.press(forDuration: 0.6, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.6)
    }

    func waitForElementToExist(
        _ element: XCUIElement,
        timeout: TimeInterval,
        pollInterval: TimeInterval = 0.1
    ) -> Bool {
        if element.exists {
            return true
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(pollInterval))
            if element.exists {
                return true
            }
        }
        return element.exists
    }

    func waitForNonExistence(
        _ element: XCUIElement,
        timeout: TimeInterval,
        pollInterval: TimeInterval = 0.1
    ) -> Bool {
        if !element.exists {
            return true
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(pollInterval))
            if !element.exists {
                return true
            }
        }
        return !element.exists
    }

    // MARK: - E2E Diagnostics

    func e2eDiagnosticMatches(
        _ identifier: String,
        timeout: TimeInterval = 15,
        matching predicate: (String) -> Bool
    ) -> Bool {
        let element = app.staticTexts[identifier]
        guard waitForElementToExist(element, timeout: min(timeout, 5)) else { return false }

        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if predicate(element.label) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return predicate(element.label)
    }

    @discardableResult
    func waitForE2EDiagnostic(
        _ identifier: String,
        timeout: TimeInterval = 15,
        file: StaticString = #filePath,
        line: UInt = #line,
        matching predicate: (String) -> Bool
    ) -> String {
        let element = app.staticTexts[identifier]
        if !element.exists {
            XCTAssertTrue(
                waitForElementToExist(element, timeout: 10),
                "E2E diagnostic \(identifier) did not appear",
                file: file,
                line: line
            )
        }
        XCTAssertTrue(
            element.exists,
            "E2E diagnostic \(identifier) did not appear",
            file: file,
            line: line
        )

        let deadline = Date().addingTimeInterval(timeout)
        var latest = element.label
        while Date() < deadline {
            latest = element.label
            if predicate(latest) {
                return latest
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }

        XCTFail(
            "Diagnostic \(identifier) never matched. Last value: \(latest)",
            file: file,
            line: line
        )
        return latest
    }

    @discardableResult
    func waitForWebSocketConnected(timeout: TimeInterval = 20) -> String {
        waitForE2EDiagnostic("e2e.ws.status", timeout: timeout) { $0 == "connected" }
    }

    @discardableResult
    func waitForTransportPath(_ expected: String, timeout: TimeInterval = 20) -> String {
        waitForE2EDiagnostic("e2e.transport.path", timeout: timeout) { $0 == expected }
    }

    func waitForWebSocketConnectionID(
        greaterThan previous: UInt64 = 0,
        timeout: TimeInterval = 20
    ) -> UInt64 {
        let value = waitForE2EDiagnostic("e2e.ws.connectionID", timeout: timeout) { value in
            guard let connectionID = UInt64(value) else { return false }
            return connectionID > previous
        }
        guard let connectionID = UInt64(value) else {
            XCTFail("Malformed WebSocket connection ID diagnostic: \(value)")
            return previous
        }
        return connectionID
    }

    func e2eLifecycleSnapshot(timeout: TimeInterval = 10) -> E2ELifecycleDiagnosticSnapshot {
        let value = waitForE2EDiagnostic("e2e.lifecycle", timeout: timeout) {
            Self.e2eLifecycleSnapshot(from: $0) != nil
        }
        guard let snapshot = Self.e2eLifecycleSnapshot(from: value) else {
            XCTFail("E2E lifecycle diagnostic was malformed: \(value)")
            return E2ELifecycleDiagnosticSnapshot(
                sequence: 0,
                phase: "unknown",
                step: "unknown",
                backgroundCompleted: 0,
                activeCompleted: 0,
                backgroundDurationMs: 0,
                activeDurationMs: 0
            )
        }
        return snapshot
    }

    /// Executes one real scene cycle and proves precisely one completed
    /// background handler followed by one completed active handler.
    func backgroundAndActivate(
        after previous: E2ELifecycleDiagnosticSnapshot,
        scenario: String,
        cycle: Int,
        foregroundDeadline: TimeInterval = 10,
        duringBackground: () throws -> Void = {}
    ) rethrows -> E2ELifecycleDiagnosticSnapshot {
        XCUIDevice.shared.press(.home)
        let backgroundDeadline = Date().addingTimeInterval(5)
        while app.state == .runningForeground && Date() < backgroundDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        guard app.state != .runningForeground else {
            recordLifecycleCycleFailure(scenario: scenario, cycle: cycle, message: "App did not leave foreground")
            return previous
        }
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        do {
            try duringBackground()
        } catch {
            recordLifecycleCycleFailure(
                scenario: scenario,
                cycle: cycle,
                message: "Background harness action failed: \(error.localizedDescription)"
            )
            throw error
        }

        app.activate()
        guard app.state == .runningForeground else {
            recordLifecycleCycleFailure(scenario: scenario, cycle: cycle, message: "App did not survive foreground activation")
            return previous
        }

        let expectedBackgroundCompleted = previous.backgroundCompleted + 1
        let expectedActiveCompleted = previous.activeCompleted + 1
        let diagnostic = app.staticTexts["e2e.lifecycle"]
        guard waitForElementToExist(diagnostic, timeout: 5) else {
            recordLifecycleCycleFailure(scenario: scenario, cycle: cycle, message: "Lifecycle diagnostic did not return")
            return previous
        }

        let deadline = Date().addingTimeInterval(foregroundDeadline)
        var latest = diagnostic.label
        var snapshot = Self.e2eLifecycleSnapshot(from: latest)
        while Date() < deadline {
            latest = diagnostic.label
            snapshot = Self.e2eLifecycleSnapshot(from: latest)
            if let snapshot,
               snapshot.phase == "active",
               snapshot.step == "end",
               snapshot.backgroundCompleted == expectedBackgroundCompleted,
               snapshot.activeCompleted == expectedActiveCompleted {
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }

        guard let snapshot,
              snapshot.phase == "active",
              snapshot.step == "end",
              snapshot.backgroundCompleted == expectedBackgroundCompleted,
              snapshot.activeCompleted == expectedActiveCompleted else {
            recordLifecycleCycleFailure(
                scenario: scenario,
                cycle: cycle,
                message: "Expected bgCompleted=\(expectedBackgroundCompleted), activeCompleted=\(expectedActiveCompleted); last=\(latest)"
            )
            return previous
        }
        guard snapshot.backgroundDurationMs <= Self.maximumLifecycleHandlerDurationMs else {
            recordLifecycleCycleFailure(
                scenario: scenario,
                cycle: cycle,
                message: "App-owned synchronous background handler exceeded \(Self.maximumLifecycleHandlerDurationMs)ms: \(snapshot.backgroundDurationMs)ms"
            )
            return snapshot
        }
        guard snapshot.activeDurationMs <= Self.maximumLifecycleHandlerDurationMs else {
            recordLifecycleCycleFailure(
                scenario: scenario,
                cycle: cycle,
                message: "App-owned synchronous active handler exceeded \(Self.maximumLifecycleHandlerDurationMs)ms: \(snapshot.activeDurationMs)ms"
            )
            return snapshot
        }
        return snapshot
    }

    func recordLifecycleCycleFailure(scenario: String, cycle: Int, message: String) {
        XCTContext.runActivity(named: "\(scenario) lifecycle cycle \(cycle) failure") { activity in
            let screenshot = XCTAttachment(uprightScreenshot: app.screenshot())
            screenshot.name = "\(scenario)-cycle-\(cycle)"
            screenshot.lifetime = .keepAlways
            activity.add(screenshot)

            let hierarchy = XCTAttachment(string: app.debugDescription)
            hierarchy.name = "\(scenario)-cycle-\(cycle)-ui-hierarchy"
            hierarchy.lifetime = .keepAlways
            activity.add(hierarchy)
            XCTFail(message)
        }
    }

    func waitForAppToLeaveForeground(timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while app.state == .runningForeground && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertNotEqual(app.state, .runningForeground, "App did not leave foreground after Home button")
    }

    @discardableResult
    func waitForRequiredSplitStreamCapabilities(timeout: TimeInterval = 20) -> String {
        waitForE2EDiagnostic("e2e.stream.requiredCapabilities", timeout: timeout) { $0 == "ready" }
    }

    @discardableResult
    func waitForSessionStreamEndpoint(_ expected: String = "split_session", timeout: TimeInterval = 20) -> String {
        waitForE2EDiagnostic("e2e.stream.sessionEndpoint", timeout: timeout) { $0 == expected }
    }

    @discardableResult
    func waitForNoDesiredSubscription(sessionId: String, timeout: TimeInterval = 20) -> String {
        waitForE2EDiagnostic("e2e.ws.desiredSubscriptions", timeout: timeout) { value in
            !hasAnySubscription(value, sessionId: sessionId)
        }
    }

    @discardableResult
    func waitForNoAckedSubscription(sessionId: String, timeout: TimeInterval = 20) -> String {
        waitForE2EDiagnostic("e2e.ws.ackedSubscriptions", timeout: timeout) { value in
            !hasAnySubscription(value, sessionId: sessionId)
        }
    }

    @discardableResult
    func waitForFocusedSessionId(
        _ expected: String? = nil,
        excluding excluded: String? = nil,
        timeout: TimeInterval = 15
    ) -> String {
        waitForE2EDiagnostic("e2e.ws.focusedSession", timeout: timeout) { value in
            value != "none"
                && !value.isEmpty
                && (expected.map { value == $0 } ?? true)
                && (excluded.map { value != $0 } ?? true)
        }
    }

    @discardableResult
    func waitForDesiredSubscription(
        sessionId: String,
        level: String,
        timeout: TimeInterval = 20
    ) -> String {
        waitForE2EDiagnostic("e2e.ws.desiredSubscriptions", timeout: timeout) { value in
            hasSubscription(value, sessionId: sessionId, level: level)
        }
    }

    @discardableResult
    func waitForAckedSubscription(
        sessionId: String,
        level: String,
        timeout: TimeInterval = 20
    ) -> String {
        waitForE2EDiagnostic("e2e.ws.ackedSubscriptions", timeout: timeout) { value in
            hasSubscription(value, sessionId: sessionId, level: level)
        }
    }

    private static let maximumLifecycleHandlerDurationMs = 3_000

    private static func e2eLifecycleSnapshot(from value: String) -> E2ELifecycleDiagnosticSnapshot? {
        guard let sequence = e2eLifecycleField("seq", in: value).flatMap(Int.init),
              let phase = e2eLifecycleField("phase", in: value),
              let step = e2eLifecycleField("step", in: value),
              let backgroundCompleted = e2eLifecycleField("bgCompleted", in: value).flatMap(Int.init),
              let activeCompleted = e2eLifecycleField("activeCompleted", in: value).flatMap(Int.init),
              let backgroundDurationMs = e2eLifecycleField("bgMs", in: value).flatMap(Int.init),
              let activeDurationMs = e2eLifecycleField("activeMs", in: value).flatMap(Int.init) else {
            return nil
        }
        return E2ELifecycleDiagnosticSnapshot(
            sequence: sequence,
            phase: phase,
            step: step,
            backgroundCompleted: backgroundCompleted,
            activeCompleted: activeCompleted,
            backgroundDurationMs: backgroundDurationMs,
            activeDurationMs: activeDurationMs
        )
    }

    private static func e2eLifecycleField(_ name: String, in value: String) -> String? {
        value
            .split(separator: " ")
            .first { $0.hasPrefix("\(name)=") }
            .map { String($0.dropFirst(name.count + 1)) }
    }

    private func hasSubscription(_ value: String, sessionId: String, level: String) -> Bool {
        value
            .split(separator: ",")
            .contains { $0 == "\(sessionId):\(level)" }
    }

    private func hasAnySubscription(_ value: String, sessionId: String) -> Bool {
        value
            .split(separator: ",")
            .contains { $0.hasPrefix("\(sessionId):") }
    }

    /// Types a message, sends it, and waits for the full round-trip to complete
    /// (stop button appears then disappears, chat input reappears). Fails when the turn ended
    /// in an error, with the server's text.
    func sendMessageAndWaitForResponse(_ message: String, timeout: TimeInterval = 300) {
        sendMessage(message)

        // Wait for streaming to start then finish
        let stopButton = app.buttons["chat.stop"]
        if waitForElementToExist(stopButton, timeout: 30) {
            let predicate = NSPredicate(format: "exists == false")
            let exp = XCTNSPredicateExpectation(predicate: predicate, object: stopButton)
            XCTAssertEqual(
                XCTWaiter.wait(for: [exp], timeout: timeout), .completed,
                "Agent did not finish responding within \(Int(timeout))s"
            )
        }

        XCTAssertTrue(
            waitForElementToExist(app.textViews["chat.input"], timeout: 15),
            "Chat input did not reappear after response"
        )
        assertLastTurnSucceeded(sessionId: waitForFocusedSessionId())
    }

    /// The server's catch-up events hold each answer in order, and a failed one as its error then
    /// its own `message_end`. A retry that succeeds adds an answer with no error before it.
    private func assertLastTurnSucceeded(sessionId: String) {
        do {
            let response = try e2eLabAPIJSON(method: "GET", path: "/sessions/\(sessionId)/events")
            let events = try XCTUnwrap(response["events"] as? [[String: Any]], "Session events are missing")
            XCTAssertEqual(response["catchUpComplete"] as? Bool, true, "The server no longer holds this session's turns")
            let answer = events.lastIndex { $0["type"] as? String == "message_end" && $0["role"] as? String == "assistant" }
            let last = try XCTUnwrap(answer, "The turn ended with no answer")
            if last > 0, events[last - 1]["type"] as? String == "error" {
                XCTFail("The turn ended in an error: \(events[last - 1]["error"] as? String ?? "no error text")")
            }
        } catch {
            XCTFail("Could not read how the turn ended: \(error)")
        }
    }

    /// The composer's text view, focused and ready for `typeText`.
    ///
    /// The tap that opens a chat can arrive while its composer is still
    /// settling: the text view exists and reads as hittable, but the touch is
    /// dropped and nothing becomes first responder, so typing then fails with
    /// "Neither element nor any descendant has keyboard focus". Tap again until
    /// the focus predicate holds; the second tap lands on the same coordinates.
    @discardableResult
    func focusChatInput(timeout: TimeInterval = 5) -> XCUIElement {
        let chatInput = app.textViews["chat.input"]
        XCTAssertTrue(
            waitForElementToExist(chatInput, timeout: 15),
            "Chat input not available before typing"
        )
        let focusPredicate = NSPredicate(format: "hasKeyboardFocus == true")
        let deadline = Date().addingTimeInterval(timeout)
        var attempts = 0
        while !focusPredicate.evaluate(with: chatInput), Date() < deadline {
            attempts += 1
            if attempts == 1 {
                chatInput.tap()
            } else {
                chatInput.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
            }
            let settle = Date().addingTimeInterval(0.5)
            while !focusPredicate.evaluate(with: chatInput), Date() < settle {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            }
        }
        XCTAssertTrue(focusPredicate.evaluate(with: chatInput), "Chat input did not gain keyboard focus")
        return chatInput
    }

    /// Backspaces a text view empty. The simulator has no hardware keyboard, so Cmd-A selects
    /// nothing and the keyboard has no forward delete; a backspace only deletes before the caret.
    /// Every round therefore taps `endTapOffset` first, a point in the empty space after the last
    /// line (which puts the caret at the end of the text), then deletes what the view reports and
    /// waits, bounded, for the value to settle: it updates a beat after the keys land. Pass a
    /// point above the keyboard for a view that extends under it.
    func emptyTextView(
        _ element: XCUIElement,
        named name: String,
        endTapOffset: CGVector = CGVector(dx: 0.9, dy: 0.95)
    ) {
        for _ in 0..<3 {
            let text = element.value as? String ?? ""
            if text.isEmpty { break }
            element.coordinate(withNormalizedOffset: endTapOffset).tap()
            element.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: text.count))
            let settled = Date().addingTimeInterval(2)
            while !(element.value as? String ?? "").isEmpty, Date() < settled {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            }
        }
        XCTAssertEqual(element.value as? String, "", "\(name) was not emptied")
    }

    /// Types a message and taps send without waiting for the turn.
    func sendMessage(_ message: String) {
        dismissExtensionSheetIfNeeded(timeout: 1)
        focusChatInput().typeText(message)

        let sendButton = app.buttons["chat.send"]
        tap(sendButton, named: "send button", timeout: 3)
        allowAISharingIfAsked()
    }

    /// A fresh launch has allowed no model provider, so the first send on it shows the AI
    /// sharing consent sheet and sends only after Allow. Later sends go straight out.
    func allowAISharingIfAsked(timeout: TimeInterval = 2) {
        let allow = app.buttons["aiConsent.allow"]
        guard allow.waitForExistence(timeout: timeout) else { return }
        allow.tap()
    }
}
