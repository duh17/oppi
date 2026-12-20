import UIKit
import XCTest

/// iPhone screenshot lab for the sessions-first inbox.
///
/// Runs through the paired E2E server so the screenshot includes the same
/// pairing, workspace refresh, and session projection path as the app uses
/// outside preview mode.
@MainActor
final class IPhoneSessionsFirstScreenshotE2ETests: E2ETestCase {
    private let anchorWorkspaceName = "e2e-workspace"
    private let stoppedIncognitoSessionName = "Hidden Incognito Session"
    nonisolated(unsafe) private var swipeRegressionSessionId: String?
    nonisolated(unsafe) private var swipeRegressionStoppedSessionId: String?
    nonisolated(unsafe) private var themeSwitchSessionId: String?
    nonisolated(unsafe) private var recentStoppedSessionId: String?
    nonisolated(unsafe) private var activeScheduleId: String?
    nonisolated(unsafe) private var archivedScheduleId: String?
    nonisolated(unsafe) private var nativeEditorAgentId: String?
    nonisolated(unsafe) private var nativeEditorAgentName: String?
    nonisolated(unsafe) private var nativeEditorScheduleId: String?
    nonisolated(unsafe) private var launchAgentId: String?
    nonisolated(unsafe) private var launchAgentName: String?
    nonisolated(unsafe) private var customCronScheduleId: String?

    override var e2eLaunchesSessionsInboxOnly: Bool {
        true
    }

    override var e2eAutoCreatesSessionOnLaunch: Bool {
        false
    }

    /// The sidebar's workspace catalog refreshes on a throttle, so the 18
    /// workspaces this case seeds only reliably show up in an app launched
    /// after them.
    override var e2eRequiresFreshLaunch: Bool {
        name.contains("testIPhoneWorkspaceSidebarScrolls")
    }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        // Manual, so Appearance lists one Theme row whatever an earlier run left
        // the simulator on.
        application.launchArguments += [
            "-dev.chenda.Oppi.theme.mode", "manual",
            "-dev.chenda.Oppi.theme.id", "light",
        ]
    }

    override func seedE2EFixtures() throws {
        let anchorWorkspaceId = try e2eWorkspaceId(named: anchorWorkspaceName)

        if name.contains("testThemeSwitchRefreshesMountedInboxAndSidebar") {
            themeSwitchSessionId = try createLabSessions(
                count: 1,
                workspaceId: anchorWorkspaceId,
                stopAfterCreate: false
            ).first
            _ = try createLabWorkspace(named: "Theme Switch Workspace")
        } else if name.contains("testSessionRowLeadingSwipeDoesNotNavigate") {
            swipeRegressionSessionId = try createLabSessions(
                count: 1,
                workspaceId: anchorWorkspaceId,
                stopAfterCreate: false
            ).first
            swipeRegressionStoppedSessionId = try createLabSessions(
                count: 1,
                workspaceId: anchorWorkspaceId,
                stopAfterCreate: true
            ).first
        } else if name.contains("testIPhoneAllActiveSessionsInboxScreenshot") {
            try createLabSessions(count: 1, workspaceId: anchorWorkspaceId, stopAfterCreate: false)
            let secondWorkspaceId = try createLabWorkspace(named: "Sidebar Review Queue")
            try createLabSessions(count: 1, workspaceId: secondWorkspaceId, stopAfterCreate: false)
        } else if name.contains("testIPhoneRecentStoppedSessionsInboxScreenshot") {
            recentStoppedSessionId = try createLabSessions(
                count: 1,
                workspaceId: anchorWorkspaceId,
                stopAfterCreate: true
            ).first
            let response = try e2eLabAPIJSON(
                method: "POST",
                path: "/workspaces/\(anchorWorkspaceId)/sessions",
                body: [
                    "name": stoppedIncognitoSessionName,
                    "ephemeral": true,
                ]
            )
            let session = try XCTUnwrap(
                response["session"] as? [String: Any],
                "Incognito session create response missing session"
            )
            let sessionId = try XCTUnwrap(
                session["id"] as? String,
                "Incognito session create response missing id"
            )
            _ = try e2eLabAPIJSON(
                method: "POST",
                path: "/workspaces/\(anchorWorkspaceId)/sessions/\(sessionId)/stop"
            )
        } else if name.contains("testIPhoneAllSessionsSidebarEdgeSwipeScreenshot") {
            _ = try createLabWorkspace(named: "Sidebar Review Queue")
        } else if name.contains("testIPhoneWorkspaceScopedSeparateControlsScreenshot") {
            try createLabSessions(count: 1, workspaceId: anchorWorkspaceId, stopAfterCreate: false)
            try createLabSessions(count: 2, workspaceId: anchorWorkspaceId, stopAfterCreate: true)
        } else if name.contains("testIPhoneHierarchicalBackSwipeNavigation") {
            try createLabSessions(count: 1, workspaceId: anchorWorkspaceId, stopAfterCreate: false)
        } else if name.contains("testIPhoneWorkspaceSidebarScrolls") {
            for index in 1...18 {
                try createLabWorkspace(named: "Scroll Workspace \(index)")
            }
        } else if name.contains("testNativeAgentEditorSavesReplacePromptAndThinking") {
            let agentName = "Native editor reviewer \(UUID().uuidString.prefix(8))"
            nativeEditorAgentName = agentName
            let response = try e2eLabAPIJSON(
                method: "POST",
                path: "/agents",
                body: [
                    "name": agentName,
                    "instructions": [
                        "mode": "append",
                        "text": "Review carefully.",
                    ],
                    "sessionDefaults": ["thinkingLevel": "medium"],
                ]
            )
            let agent = try XCTUnwrap(response["agent"] as? [String: Any])
            nativeEditorAgentId = try XCTUnwrap(agent["id"] as? String)
        } else if name.contains("testAgentDetailStartSessionPreselectsTheAgent") {
            let agentName = "Launch reviewer \(UUID().uuidString.prefix(8))"
            launchAgentName = agentName
            let response = try e2eLabAPIJSON(
                method: "POST",
                path: "/agents",
                body: ["name": agentName, "instructions": ["mode": "append", "text": "Review carefully."]]
            )
            let agent = try XCTUnwrap(response["agent"] as? [String: Any])
            launchAgentId = try XCTUnwrap(agent["id"] as? String)
        } else if name.contains("testNativeScheduleEditorSavesThinkingAndPrompt") {
            nativeEditorScheduleId = try createScheduleFixture(
                name: "Native schedule editor",
                expression: "0 7 * * *",
                workspaceId: anchorWorkspaceId
            )
        } else if name.contains("testNativeCustomScheduleEditorScreenshot") {
            customCronScheduleId = try createScheduleFixture(
                name: "Custom cron editor",
                expression: "0 7 1 * *",
                workspaceId: anchorWorkspaceId
            )
        } else if name.contains("testScheduleScreenCreatesAndRestoresWithSimpleControls") {
            activeScheduleId = try createScheduleFixture(
                name: "Daily telemetry review",
                expression: "0 7 * * *",
                workspaceId: anchorWorkspaceId
            )
            let archivedId = try createScheduleFixture(
                name: "Archived smoke test",
                expression: "30 9 * * 1",
                workspaceId: anchorWorkspaceId
            )
            archivedScheduleId = archivedId
            _ = try e2eLabAPIJSON(method: "POST", path: "/schedules/\(archivedId)/archive")
        }
    }

    func testSessionRowLeadingSwipeDoesNotNavigate() throws {
        let sessionId = try XCTUnwrap(swipeRegressionSessionId, "Swipe regression session was not seeded")
        let stoppedSessionId = try XCTUnwrap(
            swipeRegressionStoppedSessionId,
            "Stopped swipe regression session was not seeded"
        )
        let sessionList = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(sessionList.waitForExistence(timeout: 15), "iPhone sessions inbox did not appear")

        let row = app.buttons["session.nav.\(sessionId)"]
        XCTAssertTrue(revealSessionRow(row, in: sessionList), "Seeded session row did not appear")

        row.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.50))
            .press(
                forDuration: 0.05,
                thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.50))
            )

        XCTAssertTrue(sessionList.exists, "Leading session-row swipe navigated away from All Sessions")
        XCTAssertFalse(app.collectionViews["chat.timeline"].exists, "Leading session-row swipe opened chat")

        // UIKit swipe actions have no accessibility identifier; the open
        // swipe exposes them by their visible titles. The open row's frame
        // follows its content left by the width of its actions (Pin, Stop or
        // Resume, Delete), so a point taken from the row's own frame can land
        // inside the workspace drawer's leading-edge zone and open the drawer
        // instead. Close from a fixed point of the list on the row's line,
        // clear of the edge and of the actions.
        let closeSwipe = { (element: XCUIElement) in
            let listFrame = sessionList.frame
            let start = sessionList.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0))
                .withOffset(CGVector(dx: 0, dy: element.frame.midY - listFrame.minY))
            start.press(
                forDuration: 0.05,
                thenDragTo: start.withOffset(CGVector(dx: listFrame.width * 0.65, dy: 0))
            )
        }
        row.swipeLeft()
        XCTAssertTrue(
            app.buttons["Stop"].waitForExistence(timeout: 5),
            "Trailing session-row swipe did not expose Stop"
        )
        closeSwipe(row)

        let stoppedRow = app.buttons["session.nav.\(stoppedSessionId)"]
        XCTAssertTrue(revealSessionRow(stoppedRow, in: sessionList), "Seeded stopped session row did not appear")
        stoppedRow.swipeLeft()
        XCTAssertTrue(
            app.buttons["Resume"].waitForExistence(timeout: 5),
            "Trailing stopped-session swipe did not expose Resume"
        )
        XCTAssertTrue(
            app.buttons["Delete"].waitForExistence(timeout: 5),
            "Trailing stopped-session swipe did not expose Delete"
        )
        closeSwipe(stoppedRow)
        // A row still swiped open turns the next tap into "close", not "open".
        let swipeActions = [app.buttons["Resume"], app.buttons["Delete"], app.buttons["Stop"]]
        let closeDeadline = Date().addingTimeInterval(5)
        while swipeActions.contains(where: \.exists), Date() < closeDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTAssertFalse(swipeActions.contains(where: \.exists), "A swiped-open row did not close")

        XCTAssertTrue(revealSessionRow(row, in: sessionList), "Seeded session row never scrolled into reach")
        XCTAssertTrue(row.isHittable, "Seeded session row never scrolled into reach")
        tap(row, named: "session row")
        XCTAssertTrue(
            app.collectionViews["chat.timeline"].waitForExistence(timeout: 15),
            "Tapping the session row did not open chat"
        )
    }

    func testIPhoneAllActiveSessionsInboxScreenshot() throws {
        let sessionList = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(sessionList.waitForExistence(timeout: 15), "iPhone sessions inbox did not appear")
        sessionList.swipeDown()

        XCTAssertTrue(
            app.staticTexts[anchorWorkspaceName].waitForExistence(timeout: 20)
                || app.staticTexts["Sidebar Review Queue"].waitForExistence(timeout: 2)
                || app.staticTexts["Screenshot Lab Session 1"].waitForExistence(timeout: 2),
            "Seeded iPhone active session rows did not appear after refresh"
        )
        XCTAssertTrue(
            app.buttons["server.switcher"].waitForExistence(timeout: 10),
            "Server switcher pill did not appear on the right side of the sessions inbox"
        )

        try saveLabScreenshot(name: "iphone-all-active-sessions-inbox-e2e")
    }

    func testServerMenuShowsOneConsolidatedConnectionStatus() throws {
        let sessionList = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(sessionList.waitForExistence(timeout: 15), "iPhone sessions inbox did not appear")
        let serverSwitcher = app.buttons["server.switcher"]
        tap(serverSwitcher, named: "server switcher", timeout: 10)

        // The route reads "local network", "paired HTTPS", or Tailscale by path.
        let consolidatedStatus = app.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH %@", "Connected via ")
        )
        XCTAssertTrue(
            consolidatedStatus.firstMatch.waitForExistence(timeout: 5),
            "Server menu did not show the connected state and active route in one row"
        )
        XCTAssertEqual(consolidatedStatus.count, 1, "Server menu duplicated the consolidated status row")
        XCTAssertFalse(
            app.descendants(matching: .any)["Connected"].exists,
            "Server menu retained the redundant generic Connected row"
        )

        try saveLabScreenshot(name: "iphone-server-menu-consolidated-connection-e2e")
    }

    func testThemeSwitchRefreshesMountedInboxAndSidebar() throws {
        let sessionId = try XCTUnwrap(themeSwitchSessionId, "Theme-switch session was not seeded")
        let sessionRow = app.buttons["session.nav.\(sessionId)"]
        // A relaunch after an earlier failure shows the inbox before it has
        // fetched this case's session.
        let inbox = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(inbox.waitForExistence(timeout: 15), "iPhone sessions inbox did not appear")
        XCTAssertTrue(scrollToElement(sessionRow, in: inbox), "Theme-switch session row did not appear")

        try selectManualTheme("oled")
        openWorkspaceSidebar()

        let workspaceRow = app.buttons["workspace.open.Theme Switch Workspace"]
        XCTAssertTrue(
            revealWorkspace(named: "Theme Switch Workspace") && workspaceRow.exists,
            "Theme-switch workspace row did not appear"
        )
        XCTAssertGreaterThan(
            pixelFraction(in: workspaceRow.screenshot().image, crop: CGRect(x: 0.20, y: 0, width: 0.58, height: 1)) { $0 > 0.35 },
            0.005,
            "Sidebar text retained low-luminance Light theme colors after switching to OLED"
        )
        try saveLabScreenshot(name: "iphone-theme-switch-oled-sidebar-e2e")

        app.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.50)).tap()
        XCTAssertTrue(
            waitForHittable(app.buttons["workspace.sidebar.open"], timeout: 5),
            "Sidebar did not close before switching back to Light"
        )

        try selectManualTheme("light")
        XCTAssertTrue(scrollToElement(sessionRow, in: inbox), "Session row did not return after theme switch")
        XCTAssertGreaterThan(
            pixelFraction(in: sessionRow.screenshot().image, crop: CGRect(x: 0.03, y: 0, width: 0.70, height: 0.42)) { $0 < 0.35 },
            0.005,
            "Session text retained high-luminance OLED colors after switching to Light"
        )
        try saveLabScreenshot(name: "iphone-theme-switch-light-inbox-e2e")
    }

    func testIPhoneRecentStoppedSessionsInboxScreenshot() throws {
        let sessionList = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(sessionList.waitForExistence(timeout: 15), "iPhone sessions inbox did not appear")

        let stoppedHeader = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "workspace.sessionList.stopped-day-")
        ).firstMatch
        XCTAssertTrue(scrollToElement(stoppedHeader, in: sessionList), "Recent stopped section did not appear")

        // The Lab sessions share one title, so find this test's stopped session by id.
        let stoppedSessionId = try XCTUnwrap(recentStoppedSessionId, "Stopped session was not seeded")
        let stoppedRowTitle = app.buttons["session.nav.\(stoppedSessionId)"]
        XCTAssertTrue(scrollToElement(stoppedRowTitle, in: sessionList), "Today's stopped session was not expanded")
        XCTAssertFalse(
            app.staticTexts[stoppedIncognitoSessionName].exists,
            "Stopped incognito session should disappear from All Sessions"
        )
        XCTAssertTrue(
            waitForStableFrame(of: stoppedRowTitle, timeout: 2),
            "Stopped session row did not settle before screenshot capture"
        )
        try saveLabScreenshot(name: "iphone-recent-stopped-sessions-inbox-e2e")

        XCTAssertTrue(revealSessionRow(stoppedHeader, in: sessionList), "Recent stopped section scrolled out of reach")
        tap(stoppedHeader, named: "recent stopped section")
        let rowCollapsed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: stoppedRowTitle
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [rowCollapsed], timeout: 5),
            .completed,
            "Recent stopped section did not collapse"
        )

        // The collapse lives in the inbox screen, which the shared app keeps for
        // later tests, so expand the section again.
        XCTAssertTrue(revealSessionRow(stoppedHeader, in: sessionList), "Recent stopped section scrolled out of reach")
        tap(stoppedHeader, named: "recent stopped section")
        XCTAssertTrue(
            scrollToElement(stoppedRowTitle, in: sessionList),
            "Recent stopped section did not expand again"
        )
    }

    func testIPhoneAllSessionsSidebarEdgeSwipeScreenshot() throws {
        let sessionList = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(sessionList.waitForExistence(timeout: 15), "iPhone sessions inbox did not appear")
        sessionList.swipeDown()

        app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.50))
            .press(
                forDuration: 0.05,
                thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.50))
            )
        let createWorkspaceButton = app.buttons["workspace.create.sidebar.open"]
        if !waitForHittable(createWorkspaceButton, timeout: 2) {
            tap(app.buttons["workspace.sidebar.open"], named: "workspace sidebar button")
        }
        XCTAssertTrue(waitForHittable(createWorkspaceButton, timeout: 10), "Sidebar did not open")
        XCTAssertTrue(app.images["workspace.sidebar.appIcon"].exists, "Sidebar should identify the app-level navigation surface")
        XCTAssertTrue(app.staticTexts["Workspaces"].exists, "Sidebar should label the workspace collection")
        XCTAssertTrue(
            waitForHittable(app.buttons["workspace.agents.open"], timeout: 5),
            "Agents destination missing from the sidebar"
        )
        XCTAssertTrue(
            waitForHittable(app.buttons["workspace.schedules.open"], timeout: 5),
            "Schedules destination missing from the sidebar"
        )
        XCTAssertTrue(
            waitForHittable(app.buttons["workspace.create.sidebar.open"], timeout: 5),
            "New Workspace must remain reachable in the sidebar footer"
        )
        XCTAssertTrue(
            waitForHittable(app.buttons["workspace.settings.open"], timeout: 5),
            "App Settings must be pinned below New Workspace"
        )

        try saveLabScreenshot(name: "iphone-sidebar-agents-schedules-e2e")

        tap(app.buttons["workspace.sidebar.disclosure"], named: "Workspaces disclosure")
        // The collapse lands through an animated snapshot apply after the tap.
        XCTAssertTrue(
            app.buttons["workspace.open.\(anchorWorkspaceName)"].waitForNonExistence(timeout: 5),
            "Collapsed Workspaces section must hide workspace rows"
        )
        XCTAssertTrue(
            waitForHittable(createWorkspaceButton, timeout: 5),
            "New Workspace must remain reachable while Workspaces is collapsed"
        )
        XCTAssertTrue(
            waitForHittable(app.buttons["workspace.settings.open"], timeout: 5),
            "App Settings must remain reachable while Workspaces is collapsed"
        )
        try saveLabScreenshot(name: "iphone-sidebar-workspaces-collapsed-e2e")
        tap(app.buttons["workspace.sidebar.disclosure"], named: "Workspaces disclosure")
        XCTAssertTrue(
            app.buttons["workspace.open.\(anchorWorkspaceName)"].waitForExistence(timeout: 5),
            "Workspaces disclosure did not expand again"
        )

        app.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.50))
            .press(
                forDuration: 0.05,
                thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.50))
            )
        XCTAssertTrue(
            waitForNotHittable(createWorkspaceButton, timeout: 5),
            "Left swipe did not dismiss the workspace sidebar"
        )
    }

    func testAgentGuidedComposerStartsAWorkspaceSessionWithTheRequest() throws {
        let workspaceId = try e2eWorkspaceId()
        openWorkspaceSidebar()
        tap(app.buttons["workspace.agents.open"], named: "Agents sidebar destination")
        XCTAssertTrue(app.navigationBars["Agents"].waitForExistence(timeout: 10))

        XCTAssertFalse(app.buttons["agents.create.open"].exists, "Manual Agent creation button must be absent")
        XCTAssertTrue(app.buttons["guided.agents.create.workspacePicker"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["session.toolbar.model"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["session.toolbar.thinking"].waitForExistence(timeout: 10))
        if app.buttons["chat.voiceInput"].exists {
            XCTAssertTrue(app.buttons["chat.voiceInput"].isHittable, "Agent composer dictation was not usable")
        }

        let composer = app.textViews["chat.input"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10), "Agent guided composer did not appear")
        composer.tap()
        composer.typeText("Create a release reviewer")
        tap(app.buttons["chat.send"], named: "Agent guided prompt send")
        allowAISharingIfAsked()

        XCTAssertTrue(
            app.navigationBars["Agent: Create a release reviewer"].waitForExistence(timeout: 15),
            "The session did not open in the chat"
        )
        XCTAssertTrue(
            app.textViews["chat.input"].waitForExistence(timeout: 15),
            "The chat composer did not appear for the session"
        )
        // An ordinary session in the server's host workspace, so the chat has its files.
        XCTAssertTrue(app.buttons["chat.toolbar.files"].exists, "A workspace session's Files control is missing")
        let session = try e2eSession(sessionId: waitForFocusedSessionId(timeout: 20))
        XCTAssertEqual(session["workspaceId"] as? String, workspaceId)
        let firstMessage = try XCTUnwrap(session["firstMessage"] as? String, "The session has no first message")
        XCTAssertTrue(firstMessage.contains("`oppi agent`"), "The prompt does not name the oppi CLI: \(firstMessage)")
        // The row shows the whole message: the prompt, then the typed request.
        XCTAssertTrue(
            timelineText(containing: "Create a release reviewer").waitForExistence(timeout: 15),
            "The typed request did not reach the session"
        )
        try saveLabScreenshot(name: "iphone-agent-composer-session-e2e")
    }

    func testNativeAgentEditorSavesReplacePromptAndThinking() throws {
        let agentId = try XCTUnwrap(nativeEditorAgentId, "Native editor Agent was not seeded")
        let agentName = try XCTUnwrap(nativeEditorAgentName, "Native editor Agent name was not seeded")
        openWorkspaceSidebar()
        tap(app.buttons["workspace.agents.open"], named: "Agents sidebar destination")
        tap(app.buttons["agents.row.\(agentId)"], named: "native editor Agent", timeout: 10)
        tap(app.buttons["agents.detail.edit"], named: "native Agent Edit", timeout: 10)

        XCTAssertTrue(app.navigationBars["Edit Agent"].waitForExistence(timeout: 10))
        let promptMode = app.buttons["agent.nativeEdit.promptMode"]
        XCTAssertTrue(promptMode.waitForExistence(timeout: 5), "Append/Replace menu did not appear")
        tap(promptMode, named: "Prompt mode menu")
        tap(app.buttons["Replace"].firstMatch, named: "Replace prompt mode")
        XCTAssertEqual(promptMode.value as? String, "Replace")
        XCTAssertTrue(app.buttons["agent.nativeEdit.model"].exists, "Model picker did not appear")
        XCTAssertTrue(app.buttons["agent.nativeEdit.thinking"].exists, "Thinking picker did not appear")
        // Thinking and the prompt sit above the Tools section: set them before the editor
        // scrolls down to Tools and carries them off screen.
        tap(app.buttons["agent.nativeEdit.thinking"], named: "Agent thinking picker")
        tap(app.buttons["Max"], named: "Max Agent thinking")
        replaceText(in: app.textViews["agent.nativeEdit.prompt"], with: "Use only native instructions.")
        try saveLabScreenshot(name: "iphone-native-agent-editor-e2e")

        // The Tools section: a capability switch, off on a bare Agent, turned on, so the
        // editor's Save proves the capabilities it holds reach the server.
        let askMe = app.switches["agent.nativeEdit.askMe"]
        for _ in 0..<3 where !askMe.exists {
            app.swipeUp()
        }
        XCTAssertTrue(askMe.waitForExistence(timeout: 5), "The editor has no Tools section")
        XCTAssertEqual(askMe.value as? String, "0", "A bare Agent starts with Ask me off")
        tap(askMe, named: "Ask me switch")
        XCTAssertEqual(askMe.value as? String, "1", "Ask me turned on")
        try saveLabScreenshot(name: "iphone-native-agent-tools-e2e")
        tap(app.buttons["agent.nativeEdit.save"], named: "Save native Agent edit")
        XCTAssertTrue(app.navigationBars[agentName].waitForExistence(timeout: 10))

        let response = try e2eLabAPIJSON(method: "GET", path: "/agents/\(agentId)")
        let storedAgent = try XCTUnwrap(response["agent"] as? [String: Any])
        let definition = try XCTUnwrap(storedAgent["definition"] as? [String: Any])
        let instructions = try XCTUnwrap(definition["instructions"] as? [String: Any])
        let defaults = try XCTUnwrap(definition["sessionDefaults"] as? [String: Any])
        XCTAssertEqual(instructions["mode"] as? String, "replace")
        XCTAssertEqual(instructions["text"] as? String, "Use only native instructions.")
        XCTAssertEqual(defaults["thinkingLevel"] as? String, "max")
        let capabilities = try XCTUnwrap(definition["capabilities"] as? [String: Any])
        XCTAssertEqual(capabilities["ask"] as? Bool, true)
        XCTAssertEqual(capabilities["notify"] as? Bool, false)
        XCTAssertEqual(capabilities["subagent"] as? Bool, false)
        XCTAssertNil(capabilities["tools"], "Pi defaults is the default: no tool set is stored")
        XCTAssertEqual(capabilities["plugins"] as? [String], [], "The editor states the plugins it names")
        XCTAssertEqual((capabilities["mcp"] as? [String: Any])?.count, 0, "and the MCP servers")

        // The saved definition and its chosen tools make the detail taller than the
        // screen, so Start Session sits below the fold until the list scrolls.
        let startSession = app.buttons["agents.detail.launch"]
        for _ in 0..<3 where !startSession.exists {
            app.swipeUp()
        }
        tap(startSession, named: "Agent Start Session row", timeout: 10)
        let selectedAgent = app.buttons["quickSession.agentPicker"]
        XCTAssertTrue(selectedAgent.waitForExistence(timeout: 10), "Quick Session did not open")
        XCTAssertTrue(
            selectedAgent.label.contains(agentName),
            "Quick Session did not preselect the Agent"
        )
        let composer = app.textViews["chat.input"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        replaceText(in: composer, with: "Start from the saved Agent")
        try saveLabScreenshot(name: "iphone-agent-preselected-quick-session-e2e")
        tap(app.buttons["chat.send"], named: "Agent Quick Session send")
        allowAISharingIfAsked()
        XCTAssertTrue(
            app.collectionViews["chat.timeline"].waitForExistence(timeout: 20),
            "Agent Quick Session did not open the ordinary timeline"
        )
        let sessionId = waitForFocusedSessionId(timeout: 20)
        let launchedSession = try e2eSession(sessionId: sessionId)
        let launch = try XCTUnwrap(launchedSession["launch"] as? [String: Any])
        XCTAssertEqual(launch["agentId"] as? String, agentId)
        XCTAssertEqual(launchedSession["firstMessage"] as? String, "Start from the saved Agent")
        XCTAssertGreaterThanOrEqual(launchedSession["messageCount"] as? Int ?? 0, 1)
    }

    /// Start Session on an Agent's detail opens Quick Session with that Agent,
    /// after its editor saved and closed. The SwiftUI Quick Session opened on
    /// Pi instead.
    func testAgentDetailStartSessionPreselectsTheAgent() throws {
        let agentId = try XCTUnwrap(launchAgentId, "Launch Agent was not seeded")
        let agentName = try XCTUnwrap(launchAgentName, "Launch Agent name was not seeded")
        openWorkspaceSidebar()
        tap(app.buttons["workspace.agents.open"], named: "Agents sidebar destination")
        tap(app.buttons["agents.row.\(agentId)"], named: "launch Agent", timeout: 10)
        tap(app.buttons["agents.detail.edit"], named: "native Agent Edit", timeout: 10)
        XCTAssertTrue(app.navigationBars["Edit Agent"].waitForExistence(timeout: 10))
        tap(app.buttons["agent.nativeEdit.save"], named: "Save native Agent edit")
        XCTAssertTrue(app.navigationBars[agentName].waitForExistence(timeout: 10), "The editor did not close")

        // The detail's Tools section puts Start Session below the fold until the list scrolls.
        let startSession = app.buttons["agents.detail.launch"]
        for _ in 0..<3 where !startSession.exists {
            app.swipeUp()
        }
        tap(startSession, named: "Agent Start Session row", timeout: 10)
        let selectedAgent = app.buttons["quickSession.agentPicker"]
        XCTAssertTrue(selectedAgent.waitForExistence(timeout: 10), "Quick Session did not open")
        XCTAssertTrue(
            waitForLabel(of: selectedAgent, containing: agentName, timeout: 10),
            "Quick Session did not preselect the Agent: \(selectedAgent.label)"
        )
        try saveLabScreenshot(name: "iphone-agent-detail-start-session-e2e")
    }

    private func waitForLabel(of element: XCUIElement, containing text: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.label.contains(text) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return element.label.contains(text)
    }

    func testNativeScheduleEditorSavesThinkingAndPrompt() throws {
        let scheduleId = try XCTUnwrap(nativeEditorScheduleId, "Native editor schedule was not seeded")
        openSchedulesList()
        tap(app.buttons["schedules.row.\(scheduleId)"], named: "native editor schedule", timeout: 10)
        tap(app.buttons["schedule.detail.nativeEdit"], named: "native Schedule Edit", timeout: 10)

        XCTAssertTrue(app.navigationBars["Edit Schedule"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["schedule.nativeEdit.cadence"].exists)
        XCTAssertTrue(app.buttons["schedule.nativeEdit.timeZone"].exists)
        replaceText(in: app.textViews["schedule.nativeEdit.prompt"], with: "Run the edited native briefing.")
        app.swipeUp()
        XCTAssertTrue(app.buttons["schedule.nativeEdit.model"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["schedule.nativeEdit.thinking"].waitForExistence(timeout: 5))
        tap(app.buttons["schedule.nativeEdit.thinking"], named: "Schedule thinking picker")
        tap(app.buttons["High"], named: "High Schedule thinking")
        try saveLabScreenshot(name: "iphone-native-schedule-editor-e2e")
        tap(app.buttons["schedule.nativeEdit.save"], named: "Save native Schedule edit")
        XCTAssertTrue(app.navigationBars["Native schedule editor"].waitForExistence(timeout: 10))

        let response = try e2eLabAPIJSON(method: "GET", path: "/schedules/\(scheduleId)")
        let storedSchedule = try XCTUnwrap(response["schedule"] as? [String: Any])
        let action = try XCTUnwrap(storedSchedule["action"] as? [String: Any])
        XCTAssertEqual(action["prompt"] as? String, "Run the edited native briefing.")
        XCTAssertEqual(action["thinkingLevel"] as? String, "high")
    }

    func testNativeCustomScheduleEditorScreenshot() throws {
        let scheduleId = try XCTUnwrap(customCronScheduleId, "Custom cron schedule was not seeded")
        openSchedulesList()
        tap(app.buttons["schedules.row.\(scheduleId)"], named: "custom cron schedule", timeout: 10)
        tap(app.buttons["schedule.detail.nativeEdit"], named: "native Schedule Edit", timeout: 10)

        XCTAssertTrue(app.navigationBars["Edit Schedule"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.textFields["schedule.nativeEdit.cronExpression"].waitForExistence(timeout: 5))
        XCTAssertTrue(
            app.buttons["schedule.nativeEdit.timeZone"].isEnabled,
            "Custom schedule time zone remained disabled"
        )
        try saveLabScreenshot(name: "iphone-native-schedule-custom-cron-editor-e2e")
    }

    func testScheduleScreenCreatesAndRestoresWithSimpleControls() throws {
        let activeId = try XCTUnwrap(activeScheduleId, "Active schedule was not seeded")
        let archivedId = try XCTUnwrap(archivedScheduleId, "Archived schedule was not seeded")
        openSchedulesList()
        XCTAssertTrue(app.navigationBars["Schedules"].waitForExistence(timeout: 10))
        XCTAssertTrue(
            app.buttons["schedules.row.\(activeId)"].waitForExistence(timeout: 10),
            "Active schedule card did not appear"
        )
        XCTAssertFalse(
            app.buttons["schedules.row.\(archivedId)"].exists,
            "Archived schedule should be hidden by default"
        )
        XCTAssertTrue(app.buttons["guided.schedules.create.workspacePicker"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["session.toolbar.model"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["session.toolbar.thinking"].waitForExistence(timeout: 10))
        if app.buttons["chat.voiceInput"].exists {
            XCTAssertTrue(app.buttons["chat.voiceInput"].isHittable, "Schedule composer dictation was not usable")
        }

        tap(app.buttons["schedules.row.\(activeId)"], named: "active schedule detail")
        let whenLabel = app.staticTexts["schedule.detail.when"]
        XCTAssertTrue(whenLabel.waitForExistence(timeout: 10), "Human when label missing on schedule detail")
        let whenText = whenLabel.label.lowercased()
        XCTAssertFalse(whenText.contains("cron"), "Detail still surfaces cron syntax: \(whenLabel.label)")
        XCTAssertFalse(whenText.contains("* * *"), "Detail still surfaces cron fields: \(whenLabel.label)")
        XCTAssertTrue(
            app.switches["schedule.detail.enabled"].waitForExistence(timeout: 5),
            "Enabled toggle missing on schedule detail"
        )
        // iOS 27 shows the system overflow ("More"), which cannot carry an identifier.
        let scheduleActions = app.buttons["schedule.detail.actions"].waitForExistence(timeout: 5)
            ? app.buttons["schedule.detail.actions"]
            : app.buttons["More"]
        XCTAssertTrue(
            scheduleActions.waitForExistence(timeout: 5),
            "Schedule actions menu missing on schedule detail"
        )
        if !app.buttons["schedule.detail.actions"].exists {
            XCTAssertEqual(
                app.buttons.matching(NSPredicate(format: "label == %@", "More")).count, 1,
                "Expected exactly one system overflow button on schedule detail"
            )
        }
        try saveLabScreenshot(name: "iphone-schedule-detail-human-when-e2e")

        tap(scheduleActions, named: "schedule actions menu")
        // Revising a schedule is the compact Oppi bar now, not a menu item.
        XCTAssertTrue(app.textViews["chat.input"].waitForExistence(timeout: 10), "Schedule detail did not show the Oppi bar")
        XCTAssertFalse(app.buttons["chat.send"].isEnabled, "Send must wait for a request")
        XCTAssertFalse(app.buttons["schedule.edit.save"].exists, "Schedule revision must not expose the manual form")
        XCTAssertTrue(app.buttons["schedule.detail.archive"].exists || app.buttons["Archive"].exists, "Archive missing from the schedule actions menu")
        XCTAssertFalse(app.buttons["Edit with Session"].exists, "The actions menu must not offer Edit with Session")
        tap(scheduleActions, named: "close schedule actions menu")
        tap(app.navigationBars["Daily telemetry review"].buttons.firstMatch, named: "schedule detail back button")

        tap(app.buttons["schedules.filter"], named: "schedule status filter")
        tap(app.buttons["Archived"], named: "Archived schedules")
        let archivedRow = app.buttons["schedules.row.\(archivedId)"]
        XCTAssertTrue(archivedRow.waitForExistence(timeout: 10), "Archived schedule was not recoverable")
        archivedRow.swipeLeft()
        tap(app.buttons["Restore"], named: "Restore archived schedule")
        XCTAssertTrue(
            app.buttons["schedules.row.\(archivedId)"].waitForExistence(timeout: 10),
            "Restored schedule did not return to Active"
        )

        try saveLabScreenshot(name: "iphone-simple-schedules-e2e")

        let expectedWorkspaceId = try e2eWorkspaceId()
        tap(app.buttons["session.toolbar.model"], named: "schedule model picker")
        let modelSearch = app.searchFields["Search models…"]
        if !modelSearch.exists { app.swipeDown() }
        tap(modelSearch, named: "search schedule models")
        modelSearch.typeText("DeepSeek V4.1")
        let selectedModel = "opencode-go/deepseek-v4.1-flash"
        let modelRow = app.buttons["model.picker.row.\(selectedModel)"]
        XCTAssertTrue(modelRow.waitForExistence(timeout: 20), "Schedule model picker had no DeepSeek model")
        // The row shows the server catalog's display name, which the live catalog may revise.
        let catalog = try XCTUnwrap(e2eLabAPIJSON(method: "GET", path: "/models")["models"] as? [[String: Any]])
        let catalogName = try XCTUnwrap(
            catalog.first { $0["id"] as? String == selectedModel }?["name"] as? String,
            "Server catalog has no \(selectedModel)"
        )
        XCTAssertEqual(modelRow.label, catalogName)
        XCTAssertFalse(
            selectedModel.hasSuffix(modelRow.label),
            "Model picker row shows the model id, not its display name: \(modelRow.label)"
        )
        tap(modelRow, named: "schedule model")
        tap(app.buttons["session.toolbar.thinking"], named: "schedule thinking picker")
        tap(app.buttons["session.toolbar.thinking.option.high"], named: "High schedule thinking")

        let composer = app.textViews["chat.input"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10), "Schedule prompt composer did not appear")
        composer.tap()
        composer.typeText("Brief me on coaching trends every Monday morning")
        tap(app.buttons["chat.send"], named: "schedule prompt send")
        allowAISharingIfAsked()

        XCTAssertTrue(
            app.navigationBars["Schedule: Brief me on coaching trends every Monday morning"].waitForExistence(timeout: 15),
            "Schedule prompt did not open its session"
        )
        XCTAssertTrue(app.textViews["chat.input"].waitForExistence(timeout: 15))
        let sessionId = waitForFocusedSessionId(timeout: 20)
        let session = try e2eSession(sessionId: sessionId)
        // The selected workspace is a host workspace, so the session runs there too.
        XCTAssertEqual(session["workspaceId"] as? String, expectedWorkspaceId)
        XCTAssertEqual(session["thinkingLevel"] as? String, "high")
        let actualModel = try XCTUnwrap(session["model"] as? String)
        XCTAssertTrue(actualModel == selectedModel || selectedModel.hasSuffix("/\(actualModel)"))
        XCTAssertTrue(
            timelineText(containing: expectedWorkspaceId).waitForExistence(timeout: 15),
            "Tailored prompt did not include the workspace context"
        )
    }

    /// All Sessions sized its Message capsule from the full width, which landscape
    /// safe-area insets leave no room for beside the folder button.
    func testLandscapeAllSessionsBottomBarKeepsMessageLauncherVisible() throws {
        XCTAssertTrue(
            app.collectionViews["workspace.sessionList"].waitForExistence(timeout: 15),
            "All Sessions inbox did not appear"
        )
        XCTAssertTrue(app.staticTexts["All Sessions"].exists, "The root is not All Sessions")
        assertLandscapeBottomBarKeepsMessageLauncher(screen: "All Sessions")
    }

    func testIPhoneSidebarAgentsAndSchedulesNavigate() throws {
        openWorkspaceSidebar()
        tap(app.buttons["workspace.agents.open"], named: "Agents sidebar destination")
        XCTAssertTrue(
            app.navigationBars["Agents"].waitForExistence(timeout: 10),
            "Agents management did not open from the compact sidebar"
        )

        tap(app.navigationBars["Agents"].buttons.firstMatch, named: "Agents back button")
        XCTAssertTrue(
            app.collectionViews["workspace.sessionList"].waitForExistence(timeout: 10),
            "Sessions inbox did not return after leaving Agents"
        )

        openWorkspaceSidebar()
        tap(app.buttons["workspace.schedules.open"], named: "Schedules sidebar destination")
        XCTAssertTrue(
            app.navigationBars["Schedules"].waitForExistence(timeout: 10),
            "Schedules management did not open from the compact sidebar"
        )
    }

    func testIPhoneWorkspaceScopedSeparateControlsScreenshot() throws {
        openAnchorWorkspace()

        let sessionList = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(sessionList.waitForExistence(timeout: 15), "Workspace-scoped sessions inbox did not appear")
        XCTAssertTrue(app.buttons["All Sessions"].waitForExistence(timeout: 10), "Native All Sessions back button missing")
        XCTAssertTrue(app.buttons["workspace.files.open"].waitForExistence(timeout: 10), "Workspace files button missing")
        XCTAssertTrue(app.buttons["workspace.quickSession.start"].waitForExistence(timeout: 10), "Quick Session compose capsule missing")

        try saveLabScreenshot(name: "iphone-workspace-scoped-separated-controls-e2e")

        // The edge-pop gesture only works once the push has settled.
        XCTAssertTrue(
            waitForStableFrame(of: app.buttons["All Sessions"], timeout: 5),
            "All Sessions back button never settled after opening the workspace"
        )
        swipeBackFromLeadingEdge()
        // A pop that stalls part way keeps the workspace's back button in the tree
        // while the root's title is already there, so wait for the pop to finish.
        XCTAssertTrue(
            app.buttons["All Sessions"].waitForNonExistence(timeout: 5),
            "Edge swipe did not finish popping to All Sessions"
        )
        XCTAssertTrue(app.staticTexts["All Sessions"].waitForExistence(timeout: 5), "Edge swipe did not return to All Sessions")
    }

    func testLeavingWorkspaceSettingsReturnsToScopedSessions() throws {
        openAnchorWorkspace()
        XCTAssertTrue(
            app.buttons["workspace.edit.open"].waitForExistence(timeout: 10),
            "Workspace-scoped session list did not appear before opening settings"
        )

        tap(app.buttons["workspace.edit.open"], named: "workspace edit button")
        XCTAssertTrue(
            app.descendants(matching: .any)["workspace.edit.list"].waitForExistence(timeout: 10),
            "Workspace Settings did not appear"
        )
        XCTAssertTrue(
            app.buttons["workspace.edit.details"].waitForExistence(timeout: 5),
            "Workspace Settings summary row did not appear"
        )

        XCTAssertTrue(
            waitForStableFrame(of: app.buttons["workspace.edit.details"], timeout: 5),
            "Workspace Settings never settled after opening"
        )
        swipeBackFromLeadingEdge()
        XCTAssertTrue(
            app.buttons["workspace.edit.open"].waitForExistence(timeout: 15),
            "Leaving Workspace Settings did not return to the workspace-scoped session list"
        )
        XCTAssertTrue(
            app.buttons["workspace.quickSession.start"].waitForExistence(timeout: 5),
            "Workspace-scoped list lost its Quick Session compose capsule"
        )
        XCTAssertTrue(
            app.buttons["All Sessions"].waitForExistence(timeout: 5),
            "Workspace-scoped session list lost its All Sessions back destination"
        )
    }

    func testIPhoneHierarchicalBackSwipeNavigation() throws {
        openAnchorWorkspace()

        let sessionList = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(sessionList.waitForExistence(timeout: 15), "Workspace-scoped sessions inbox did not appear")

        let sessionButton = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "session.nav.")
        ).firstMatch
        XCTAssertTrue(sessionButton.waitForExistence(timeout: 15), "Workspace session row did not appear")
        tap(sessionButton, named: "workspace session row")
        XCTAssertTrue(app.collectionViews["chat.timeline"].waitForExistence(timeout: 15), "Chat timeline did not appear")

        swipeBackFromLeadingEdge()
        XCTAssertTrue(app.buttons["All Sessions"].waitForExistence(timeout: 10), "Chat swipe did not return to workspace sessions")

        // The edge-pop gesture only works once the pop has settled.
        XCTAssertTrue(
            waitForStableFrame(of: app.buttons["All Sessions"], timeout: 5),
            "All Sessions back button never settled after the chat popped"
        )
        swipeBackFromLeadingEdge()
        XCTAssertTrue(app.staticTexts["All Sessions"].waitForExistence(timeout: 10), "Workspace swipe did not return to All Sessions")
    }

    func testIPhoneWorkspaceDeepLinkPresentsPrefilledCreate() throws {
        let url = try XCTUnwrap(
            URL(string: "oppi://workspace?path=/tmp&name=Deep%20Link%20Workspace")
        )
        app.open(url)

        let nameField = app.textFields["workspace.create.name"]
        let pathField = app.textFields["workspace.create.hostMount"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 20), "Workspace deep link did not open the create form")
        XCTAssertTrue(pathField.waitForExistence(timeout: 5), "Workspace deep link path field did not appear")
        XCTAssertEqual(nameField.value as? String, "Deep Link Workspace")
        XCTAssertEqual(pathField.value as? String, "/tmp")

        let iconButton = app.buttons["workspace.create.icon"]
        for _ in 0..<5 where !iconButton.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(iconButton.waitForExistence(timeout: 5), "Workspace create icon control did not appear")
        tap(iconButton, named: "workspace create icon", timeout: 5)
        XCTAssertTrue(
            app.collectionViews["workspace.iconPicker.list"].waitForExistence(timeout: 5),
            "Workspace create did not use the shared icon picker"
        )
        try saveLabScreenshot(name: "iphone-workspace-create-icon-picker-e2e")
        tap(app.buttons["workspace.iconPicker.cancel"], named: "workspace icon picker Cancel", timeout: 5)
        XCTAssertEqual(iconButton.value as? String, "Default workspace icon")
    }

    func testIPhoneWorkspaceSidebarScrolls() throws {
        let sessionList = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(sessionList.waitForExistence(timeout: 15), "iPhone sessions inbox did not appear")
        sessionList.swipeDown()
        tap(app.buttons["workspace.sidebar.open"], named: "workspace sidebar button")

        XCTAssertTrue(
            waitForHittable(app.buttons["workspace.create.sidebar.open"], timeout: 10),
            "Workspace sidebar did not appear"
        )

        let lastWorkspace = app.buttons["workspace.open.Scroll Workspace 9"]
        for _ in 0..<6 where !lastWorkspace.isHittable {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.40, dy: 0.82))
                .press(
                    forDuration: 0.05,
                    thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.40, dy: 0.22))
                )
        }
        XCTAssertTrue(lastWorkspace.isHittable, "Workspace sidebar did not scroll to the final workspace")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.50)).tap()
        XCTAssertTrue(
            waitForHittable(app.buttons["workspace.sidebar.open"], timeout: 5),
            "Tapping the session card did not dismiss the workspace sidebar"
        )
    }

    nonisolated private func createScheduleFixture(name: String, expression: String, workspaceId: String) throws -> String {
        let response = try e2eLabAPIJSON(
            method: "POST",
            path: "/schedules",
            body: [
                "name": name,
                "trigger": [
                    "type": "cron",
                    "expression": expression,
                    "timeZone": "America/Los_Angeles",
                ],
                "action": [
                    "type": "new_session",
                    "workspaceId": workspaceId,
                    "prompt": name,
                ],
            ]
        )
        let schedule = try XCTUnwrap(response["schedule"] as? [String: Any])
        return try XCTUnwrap(schedule["id"] as? String)
    }

    private func replaceText(in element: XCUIElement, with text: String) {
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.80)).tap()
        if !(element.value as? String ?? "").isEmpty {
            // Type one delete per character on the software keyboard. A Cmd-A
            // select-all is a hardware key event: the simulator then records a
            // hardware keyboard and keeps the software keyboard minimized in every
            // later run on that slot. The tap aims past the end of the text, but
            // it can land mid-text, and a Quick Session composer restores a saved
            // draft that the simulator keeps between runs, so deleting backward
            // from the caret can leave text behind: tap the end again and delete
            // what is left.
            let focused = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "hasKeyboardFocus == true"),
                object: element
            )
            XCTAssertEqual(XCTWaiter().wait(for: [focused], timeout: 5), .completed, "The field did not take keyboard focus")
            for attempt in 1...2 {
                if attempt > 1 {
                    element.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.80)).tap()
                }
                let remaining = element.value as? String ?? ""
                element.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: remaining.count))
                // An empty text view reports no value, or an empty one.
                let emptied = XCTNSPredicateExpectation(
                    predicate: NSPredicate { object, _ in
                        ((object as? XCUIElement)?.value as? String ?? "").isEmpty
                    },
                    object: element
                )
                if XCTWaiter().wait(for: [emptied], timeout: 3) == .completed { break }
                XCTAssertLessThan(attempt, 2, "Typed deletes did not clear the field: \(element.value as? String ?? "")")
            }
        }
        element.typeText(text)
        XCTAssertEqual(element.value as? String, text)
    }

    /// `themeID` is the theme's raw value (`oled`, `light`), which names its gallery card.
    private func selectManualTheme(_ themeID: String) throws {
        // App Settings is at the foot of the workspace sidebar. Its theme
        // gallery is two levels down: Appearance, then the Theme row.
        openWorkspaceSidebar()
        tap(app.buttons["App Settings"], named: "app settings", timeout: 5)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10), "Settings did not open")
        tap(app.buttons["settings.row.appearance"], named: "Appearance settings row", timeout: 5)
        XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 10), "Appearance did not open")

        tap(app.buttons["settings.appearance.theme"], named: "manual theme row", timeout: 5)
        XCTAssertTrue(app.navigationBars["Theme"].waitForExistence(timeout: 10), "Theme gallery did not open")
        let card = app.buttons["settings.appearance.theme.\(themeID)"]
        tap(card, named: "\(themeID) theme card", timeout: 5)
        // The card is the chosen one, and the gallery stays open.
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isSelected == true"), object: card)
        XCTAssertEqual(
            XCTWaiter.wait(for: [selected], timeout: 5), .completed,
            "\(themeID) theme card was not marked selected"
        )
        // The app re-themes behind the open gallery.
        try saveLabScreenshot(name: "iphone-theme-gallery-\(themeID)-e2e")
        tap(app.navigationBars["Theme"].buttons.firstMatch, named: "theme gallery back button", timeout: 5)

        tap(app.navigationBars["Appearance"].buttons.firstMatch, named: "appearance back button", timeout: 5)
        tap(app.navigationBars["Settings"].buttons.firstMatch, named: "settings back button", timeout: 5)
        XCTAssertTrue(
            app.collectionViews["workspace.sessionList"].waitForExistence(timeout: 10),
            "Sessions inbox did not return after selecting \(themeID)"
        )
        if app.buttons["workspace.create.sidebar.open"].isHittable {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.50)).tap()
        }
        XCTAssertTrue(
            waitForHittable(app.buttons["workspace.sidebar.open"], timeout: 5),
            "Sidebar did not close after selecting \(themeID)"
        )
    }

    /// A timeline text view whose text contains `text`.
    private func timelineText(containing text: String) -> XCUIElement {
        app.textViews.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func openWorkspaceSidebar() {
        tap(app.buttons["workspace.sidebar.open"], named: "workspace sidebar button", timeout: 5)
        XCTAssertTrue(
            waitForHittable(app.buttons["workspace.create.sidebar.open"], timeout: 10),
            "Workspace sidebar did not open"
        )
    }

    private func pixelFraction(
        in image: UIImage,
        crop normalizedCrop: CGRect,
        matches: (CGFloat) -> Bool
    ) -> Double {
        guard let source = image.cgImage else { return 0 }
        let crop = CGRect(
            x: CGFloat(source.width) * normalizedCrop.minX,
            y: CGFloat(source.height) * normalizedCrop.minY,
            width: CGFloat(source.width) * normalizedCrop.width,
            height: CGFloat(source.height) * normalizedCrop.height
        ).integral
        guard let cropped = source.cropping(to: crop), cropped.width > 0, cropped.height > 0 else { return 0 }

        let bytesPerRow = cropped.width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * cropped.height)
        guard let context = CGContext(
            data: &pixels,
            width: cropped.width,
            height: cropped.height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return 0 }
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))

        var matchingPixels = 0
        let pixelCount = cropped.width * cropped.height
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let red = CGFloat(pixels[offset]) / 255
            let green = CGFloat(pixels[offset + 1]) / 255
            let blue = CGFloat(pixels[offset + 2]) / 255
            let luminance = 0.2126 * red + 0.7152 * green + 0.0722 * blue
            if matches(luminance) {
                matchingPixels += 1
            }
        }
        return pixelCount > 0 ? Double(matchingPixels) / Double(pixelCount) : 0
    }

    /// Schedules opens on the Calendar; schedule rows live in the List view.
    private func openSchedulesList() {
        openWorkspaceSidebar()
        tap(app.buttons["workspace.schedules.open"], named: "Schedules sidebar destination")
        let list = app.segmentedControls["schedules.mode"].buttons["List"]
        XCTAssertTrue(waitForHittable(list, timeout: 10), "The List | Calendar switch can take a tap")
        list.tap()
    }

    private func waitForHittable(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        waitForHittableState(true, of: element, timeout: timeout)
    }

    private func waitForNotHittable(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        waitForHittableState(false, of: element, timeout: timeout)
    }

    private func waitForHittableState(
        _ isHittable: Bool,
        of element: XCUIElement,
        timeout: TimeInterval
    ) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isHittable == %@", NSNumber(value: isHittable)),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private func waitForStableFrame(of element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var previousFrame: CGRect?
        var stableSampleCount = 0

        while Date() < deadline {
            if element.exists {
                let frame = element.frame
                if !frame.isEmpty {
                    if frame == previousFrame {
                        stableSampleCount += 1
                        if stableSampleCount >= 2 {
                            return true
                        }
                    } else {
                        previousFrame = frame
                        stableSampleCount = 0
                    }
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }

        return false
    }

    private func openAnchorWorkspace() {
        let sessionList = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(sessionList.waitForExistence(timeout: 5), "Sessions inbox missing before workspace selection")
        sessionList.swipeDown()
        tap(app.buttons["workspace.sidebar.open"], named: "workspace sidebar button")
        let openWorkspaceButton = app.buttons["workspace.open.\(anchorWorkspaceName)"]
        XCTAssertTrue(openWorkspaceButton.waitForExistence(timeout: 10), "Anchor workspace did not appear in sidebar")
        tap(openWorkspaceButton, named: "anchor workspace button")
    }
}
