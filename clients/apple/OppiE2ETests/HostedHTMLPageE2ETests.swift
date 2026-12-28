import Foundation
import XCTest

/// Paired-server proof that plain three.js pages, written the way the three.js
/// docs and examples write them, run hosted on their own `oppi-view://` origin
/// and offline on the bundled three.js, from every way in: a chat link to a
/// host file outside the workspace, the chat's Files panel, and the link a
/// note's `![[index.html]]` makes. Run through
/// `clients/apple/scripts/e2e.sh --native --only-testing OppiE2ETests/HostedHTMLPageE2ETests`.
///
/// Three pages share one scene: `index.html` (the owner's stage demo with
/// bare `three` imports and no Oppi helper, reading a sibling file),
/// `cdn.html` (unpkg and jsDelivr URLs) and `map.html` (its own standard
/// import map and a module file). Each prints its load status and a probe
/// line counting the orbit drags, pinch zooms and shape taps its own handlers
/// saw. A fourth page steers on raw touch events; a fifth only listens, so a
/// mid-page drag stays on it and an edge swipe goes back.
@MainActor
final class HostedHTMLPageE2ETests: E2ETestCase {
    nonisolated(unsafe) private var workspaceName = ""
    nonisolated(unsafe) private var hostFolder = ""

    override var e2eStartsInAutoCreatedChat: Bool { true }
    override var e2eRequiresFreshLaunch: Bool { true }
    override var e2eAutoOpenWorkspaceName: String { workspaceName }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchEnvironment["OPPI_E2E_AUTO_CREATE_SESSION"] = "1"
        application.launchEnvironment["OPPI_E2E_DIAGNOSTICS"] = "1"
        // Isolate the on-device CDN cache per test launch so online and offline tests are deterministic.
        application.launchEnvironment["OPPI_E2E_CDN_CACHE_DIR"] = "OppiCDNCache-e2e-\(UUID().uuidString.prefix(8))"
        let themeID = name.contains("LightAppearance") ? "light" : "dark"
        application.launchArguments += [
            "-dev.chenda.Oppi.theme.mode", "manual",
            "-dev.chenda.Oppi.theme.id", themeID,
        ]
        if name.contains("OfflineVersionMismatch") {
            application.launchEnvironment["OPPI_E2E_CDN_OFFLINE"] = "1"
        }
    }

    override func seedE2EFixtures() throws {
        let suffix = UUID().uuidString.prefix(8).lowercased()
        workspaceName = "hosted-page-\(suffix)"
        // The chat's workspace holds a copy for the Files panel.
        let workspaceFiles = try writeFixtureFolder("hosted-page-ws-\(suffix)", files: Self.pageFiles)
        _ = try createLabWorkspace(named: workspaceName, hostMount: workspaceFiles.hostMount)
        // A folder no workspace mounts: every page there is a plain host file.
        hostFolder = try writeFixtureFolder("stage-demo-host-\(suffix)", files: Self.pageFiles + [
            ("game.html", Self.gamePage),
            ("drag.html", Self.plainDragPage),
            ("notes.md", Self.note),
            ("d3.html", Self.d3Page),
            ("chartjs.html", Self.chartJSPage),
            ("blocked.html", Self.blockedInternetPage),
            ("long-url.html", Self.longURLBlockedPage),
            ("cube-theme.js", Self.cubeThemeModule),
            ("cube.html", Self.cubePage),
        ]).folder
    }

    // MARK: Tests

    func testAHostFileChatLinkRunsTheStageDemoAndItsTouchesPickAndAnnotate() throws {
        try postLinks([
            "[[\(hostFolder)/index.html|Open the stage demo]]",
            "[[\(hostFolder)/cdn.html|Open the CDN page]]",
            "[[\(hostFolder)/map.html|Open the import map page]]",
            "[[\(hostFolder)/game.html|Open the steering game]]",
            "[[\(hostFolder)/drag.html|Open the plain drag page]]",
        ].joined(separator: "\n\n"))
        openChatLink("Open the stage demo")
        try expectThreeDRender(screenshot: "hosted-page-a-host-link", sibling: true)

        // Orbit drag, a tap on the middle shape and a pinch reach the page's own handlers.
        try expectTouchesReachThePage(screenshot: "hosted-page-a-touch")

        // Pick Element selects a rendered element and opens a targeted Comment.
        tap(app.buttons["fullscreen-code.pick.menu"], named: "Pick menu")
        tapMenuItem("Pick Element")
        let title = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'three.js demo'")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5), "The page title is not on screen: \(app.debugDescription)")
        title.tap()
        tap(app.buttons["fullscreen-code.pick.comment"], named: "picked element's Comment", timeout: 10)
        XCTAssertTrue(
            app.descendants(matching: .any)["review-comment.inline-composer"].waitForExistence(timeout: 10),
            "Comment on a picked element did not open the composer: \(app.debugDescription)"
        )
        try saveLabScreenshot(name: "hosted-page-a-pick-comment")
        tap(app.descendants(matching: .any)["review-comment.inline-dismiss"], named: "composer close")
        XCTAssertTrue(
            app.descendants(matching: .any)["review-comment.inline-composer"].waitUntilGone(timeout: 5),
            "The comment composer did not close"
        )
        // A keyboard stays up after the composer closes, over the Pick menu: leave
        // and reopen the page rather than reach under it.
        goBackToChat()
        openChatLink("Open the stage demo")
        try expectThreeDRender(screenshot: "hosted-page-a-reopened")
        let before = probe()
        dragAcrossCanvas()
        XCTAssertTrue(waitForProbe(timeout: 10) { $0.orbit > before.orbit }, "Reopened after Comment, a drag does not orbit: \(probe())")

        // Annotate draws on a snapshot of the rendered page.
        tap(app.buttons["fullscreen-code.annotate"], named: "Annotate")
        XCTAssertTrue(
            app.buttons["composer.canvas.addToChat"].waitForExistence(timeout: 15),
            "Annotate did not open the markup canvas: \(app.debugDescription)"
        )
        try saveLabScreenshot(name: "hosted-page-a-annotate")
        tap(app.buttons["composer.canvas.cancel"], named: "markup Cancel")
        let discard = app.buttons["Discard"]
        if discard.waitForExistence(timeout: 2) { discard.tap() }

        // Pages written with pinned CDN URLs fetch and cache the requested version natively.
        goBackToChat()
        openChatLink("Open the CDN page")
        try expectThreeDRender(screenshot: "hosted-page-cdn-imports", expectedRevision: "160")
        try expectTouchesReachThePage(screenshot: "hosted-page-cdn-touch", pinch: false)
        goBackToChat()
        openChatLink("Open the import map page")
        try expectThreeDRender(screenshot: "hosted-page-import-map", expectedRevision: "170")
        try expectTouchesReachThePage(screenshot: "hosted-page-import-map-touch", pinch: false)

        // A game that steers on raw touch events gets both drag directions.
        goBackToChat()
        openChatLink("Open the steering game")
        let steer = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'steer '")).firstMatch
        XCTAssertTrue(steer.waitForExistence(timeout: 20), "The game page did not run: \(app.debugDescription)")
        let web = app.webViews.firstMatch
        web.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6))
            .press(forDuration: 0.05, thenDragTo: web.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.6)))
        web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
            .press(forDuration: 0.05, thenDragTo: web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
        XCTAssertTrue(
            waitFor(timeout: 10) {
                let counts = Self.counts(in: steer.exists ? steer.label : "")
                return (counts["x"] ?? 0) > 0 && (counts["y"] ?? 0) > 0
            },
            "The game's own touch handlers did not see both drags: \(steer.label)"
        )
        XCTAssertTrue(web.exists, "A vertical drag on the game dismissed the reader")
        try saveLabScreenshot(name: "hosted-page-game-steer")

        // A page that never cancels touches still gets a mid-page left-to-right drag,
        // and the screen-edge swipe still goes back.
        goBackToChat()
        openChatLink("Open the plain drag page")
        let drag = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'drag '")).firstMatch
        XCTAssertTrue(drag.waitForExistence(timeout: 20), "The drag page did not run: \(app.debugDescription)")
        let page = app.webViews.firstMatch
        page.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6))
            .press(forDuration: 0.05, thenDragTo: page.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.6)))
        XCTAssertTrue(
            waitFor(timeout: 10) {
                let counts = Self.counts(in: drag.exists ? drag.label : "")
                return (counts["ups"] ?? 0) > 0
            },
            "A mid-page left-to-right drag did not reach the page: \(drag.exists ? drag.label : "page gone")"
        )
        XCTAssertEqual(Self.counts(in: drag.label)["cancels"], 0, "Something else took the page's drag: \(drag.label)")
        let timeline = app.descendants(matching: .any)["chat.timeline"]
        XCTAssertFalse(timeline.isHittable, "A mid-page left-to-right drag went back to the chat")
        try saveLabScreenshot(name: "hosted-page-plain-drag")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)))
        XCTAssertTrue(waitFor(timeout: 10) { timeline.isHittable }, "An edge swipe on the page did not go back to the chat")
    }

    func testTheFilesPanelAndANoteEmbedOpenTheStageDemoHosted() throws {
        // A note's `![[index.html]]` runs the page beside it in place; its name opens the page in the reader.
        try postLinks("[[\(hostFolder)/notes.md|Open the stage notes]]")
        openChatLink("Open the stage notes")
        let name = app.buttons["livePage.open"]
        XCTAssertTrue(name.waitForExistence(timeout: 20), "The note's page embed did not render: \(app.debugDescription)")
        XCTAssertEqual(name.label, "index.html")
        try expectThreeDRender(screenshot: "hosted-page-c-note-in-place", sibling: true)
        tap(name, named: "note's page embed")
        XCTAssertTrue(waitForNonExistence(name, timeout: 10), "The embed's name did not open the reader")
        try expectThreeDRender(screenshot: "hosted-page-c-note-embed", sibling: true)
        try expectTouchesReachThePage(screenshot: "hosted-page-c-touch")
        goBackToChat()

        // The chat's Files panel opens the workspace copy.
        tap(app.buttons["chat.toolbar.files"], named: "Files panel")
        let row = app.staticTexts["index.html"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "The page is not listed in Files: \(app.debugDescription)")
        tap(row, named: "index.html row")
        try expectThreeDRender(screenshot: "hosted-page-b-files", sibling: true)
        try expectTouchesReachThePage(screenshot: "hosted-page-b-touch")
    }

    func testCDNCachePagesD3ChartJSAndAllowInternetFlow() throws {
        try postLinks([
            "[[\(hostFolder)/d3.html|Open D3 CDN page]]",
            "[[\(hostFolder)/chartjs.html|Open Chart.js CDN page]]",
            "[[\(hostFolder)/blocked.html|Open blocked page]]",
        ].joined(separator: "\n\n"))

        // 1. Pinned d3@7.9.0 via jsDelivr +esm (with ~44 root-relative sub-modules) renders non-blank canvas.
        openChatLink("Open D3 CDN page")
        let d3Ready = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "d3 rendered, sum=351")).firstMatch
        XCTAssertTrue(d3Ready.waitForExistence(timeout: 45), "D3 page did not render: \(app.debugDescription)")
        XCTAssertTrue(d3Ready.label.contains("canvas lit"), "D3 canvas was blank: \(d3Ready.label)")
        try assertNoLoadErrorNotice()
        try saveLabScreenshot(name: "cdn-page-d3")

        // 2. Classic <script src> Chart.js via cdnjs renders non-blank canvas with no error notice.
        goBackToChat()
        openChatLink("Open Chart.js CDN page")
        let chartReady = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Chart.js 4.4.1 rendered")).firstMatch
        XCTAssertTrue(chartReady.waitForExistence(timeout: 30), "Chart.js page did not render: \(app.debugDescription)")
        XCTAssertTrue(chartReady.label.contains("canvas lit"), "Chart.js canvas was blank: \(chartReady.label)")
        try assertNoLoadErrorNotice()
        try saveLabScreenshot(name: "cdn-page-chartjs")

        // 3. Blocked request shows on-page notice pointing to ··· > Allow Internet (with NO in-page Allow button),
        //    then grants internet via the … menu and reloads with live network access.
        goBackToChat()
        openChatLink("Open blocked page")
        let blockedLead = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Internet is off for this page. To allow it, use ··· > Allow Internet.")).firstMatch
        XCTAssertTrue(blockedLead.waitForExistence(timeout: 20), "Blocked notice lead did not appear: \(app.debugDescription)")
        let blockedLine = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Blocked: https://cdn.jsdelivr.net/npm/three@0.187.0/package.json")).firstMatch
        XCTAssertTrue(blockedLine.waitForExistence(timeout: 10), "Blocked URL notice did not appear: \(app.debugDescription)")
        // Security S2: the in-page notice must never render a page-clickable Allow Internet button.
        let inPageAllow = app.webViews.firstMatch.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Allow Internet'")).firstMatch
        XCTAssertFalse(inPageAllow.exists, "Notice must not include an in-page Allow Internet button")
        let dismissBtn = app.webViews.firstMatch.buttons["Dismiss"].firstMatch
        XCTAssertTrue(dismissBtn.waitForExistence(timeout: 5), "Notice must include a Dismiss button: \(app.debugDescription)")
        try saveLabScreenshot(name: "blocked-notice-dark")

        // Open the … overflow menu and verify Allow Internet sits in its own menu section.
        tapOverflowMenuButton()
        let allowMenuAction = app.buttons["fileViewer.menu.allowInternet"].firstMatch
        XCTAssertTrue(allowMenuAction.waitForExistence(timeout: 10), "Allow Internet menu item did not appear: \(app.debugDescription)")
        hold(for: 0.5)
        try saveLabScreenshot(name: "allow-internet-menu")

        // Tap Allow Internet from the menu -> native alert appears with expected message.
        allowMenuAction.tap()
        let confirmButton = app.buttons["sandbox-web.allow-internet"].firstMatch
        XCTAssertTrue(confirmButton.waitForExistence(timeout: 10), "Native Allow Internet alert did not appear: \(app.debugDescription)")
        let alertMessage = app.staticTexts["The page will reload with internet access. Until you close it, the page can send any data from its folder to any website."].firstMatch
        XCTAssertTrue(alertMessage.exists, "Expected updated Allow Internet alert message: \(app.debugDescription)")
        try saveLabScreenshot(name: "allow-internet-alert")

        // Dismiss via Cancel first and verify the page stays blocked.
        tap(app.buttons["sandbox-web.allow-internet-cancel"].firstMatch, named: "Allow Internet Cancel")
        XCTAssertTrue(confirmButton.waitUntilGone(timeout: 5), "Allow Internet alert did not dismiss")

        // Open … again, confirm Allow Internet, and verify the page reloads with working network access.
        tapOverflowMenuButton()
        XCTAssertTrue(allowMenuAction.waitForExistence(timeout: 10), "Allow Internet menu item did not reappear after Cancel")
        allowMenuAction.tap()
        XCTAssertTrue(confirmButton.waitForExistence(timeout: 10), "Native Allow Internet alert did not reappear")
        tap(confirmButton, named: "Confirm Allow Internet")

        let reloadedOK = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Internet enabled: fetched three@0.187.0")).firstMatch
        XCTAssertTrue(reloadedOK.waitForExistence(timeout: 30), "Page did not succeed after Allow Internet reload: \(app.debugDescription)")
        try assertNoLoadErrorNotice()
        try saveLabScreenshot(name: "allow-internet-reloaded")

        // Verify the … menu now shows the disabled "Internet Allowed" state.
        tapOverflowMenuButton()
        let allowedMenuAction = app.buttons["fileViewer.menu.internetAllowed"].firstMatch
        XCTAssertTrue(allowedMenuAction.waitForExistence(timeout: 10), "Internet Allowed menu state did not appear: \(app.debugDescription)")
        XCTAssertFalse(allowedMenuAction.isEnabled, "Internet Allowed menu item should be disabled")
    }

    func testBlockedNoticeLightAppearanceAndLongURL() throws {
        try postLinks([
            "[[\(hostFolder)/blocked.html|Open light blocked page]]",
            "[[\(hostFolder)/long-url.html|Open long URL page]]",
        ].joined(separator: "\n\n"))

        // 1. Blocked notice in Light Mode + Dismiss removes the box.
        openChatLink("Open light blocked page")
        let blockedLead = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Internet is off for this page. To allow it, use ··· > Allow Internet.")).firstMatch
        XCTAssertTrue(blockedLead.waitForExistence(timeout: 20), "Light blocked notice did not appear: \(app.debugDescription)")
        try saveLabScreenshot(name: "blocked-notice-light")

        let dismissBtn = app.webViews.firstMatch.buttons["Dismiss"].firstMatch
        XCTAssertTrue(dismissBtn.waitForExistence(timeout: 5), "Dismiss button missing in light blocked notice")
        dismissBtn.tap()
        XCTAssertTrue(blockedLead.waitUntilGone(timeout: 5), "Dismiss button did not remove the notice")

        // 2. Long URL notice wraps cleanly inside max-height:30vh.
        goBackToChat()
        openChatLink("Open long URL page")
        let longBlocked = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Blocked: https://api.example.com/v2/workspaces/")).firstMatch
        XCTAssertTrue(longBlocked.waitForExistence(timeout: 20), "Long URL notice did not appear: \(app.debugDescription)")
        try saveLabScreenshot(name: "long-url-notice")
    }

    func testOfflineVersionMismatchFallsBackToBundledThreeWithNotice() throws {
        try postLinks("[[\(hostFolder)/cdn.html|Open offline three r160 page]]")
        openChatLink("Open offline three r160 page")

        // Offline fallback: renders 3D shapes on bundled r187 and displays the neutral info notice.
        let rendering = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Rendering 3 shapes")).firstMatch
        XCTAssertTrue(rendering.waitForExistence(timeout: 30), "Offline fallback page did not render: \(app.debugDescription)")
        XCTAssertTrue(rendering.label.contains("three.js 187 loaded"), "Expected bundled r187 fallback: \(rendering.label)")

        let mismatchNotice = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Offline: using built-in three r187 instead of the r160 this page asked for.")).firstMatch
        XCTAssertTrue(mismatchNotice.waitForExistence(timeout: 15), "Offline mismatch notice did not appear: \(app.debugDescription)")
        try saveLabScreenshot(name: "offline-mismatch-notice")
    }

    func testToolRowHTMLPagesResolveSiblingModulesAndExportCubeToPDF() throws {
        waitForRequiredSplitStreamCapabilities()
        waitForWebSocketConnected()
        let sessionId = waitForFocusedSessionId(timeout: 20)
        try clearE2EHarnessResponses(sessionId: sessionId)

        let cubePath = "\(hostFolder)/cube.html"
        let writeId = "tool-html-write-e2e"
        let readId = "tool-html-read-e2e"

        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "extension_ui_notification",
            "method": "setToolsExpanded",
            "toolsExpanded": false,
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_start"])
        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "tool_start",
            "tool": "write",
            "toolCallId": writeId,
            "args": [
                "path": cubePath,
                "content": Self.cubePage,
            ],
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "tool_end",
            "tool": "write",
            "toolCallId": writeId,
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "tool_start",
            "tool": "read",
            "toolCallId": readId,
            "args": ["path": cubePath],
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "tool_output",
            "toolCallId": readId,
            "output": Self.cubePage,
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "tool_end",
            "tool": "read",
            "toolCallId": readId,
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_end"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_settled"])

        // 1. Write tool row opens full screen with its sibling module and three.js cube.
        openToolRowFullScreen(toolId: writeId)
        try expectToolCubeRender(screenshot: "hosted-page-tool-write-cube")
        goBackToChat()

        // 2. Read tool row opens full screen directly through ToolTimelineRowFullScreenSupport.
        openToolRowFullScreen(toolId: readId)
        try expectToolCubeRender(screenshot: "hosted-page-tool-read-cube")

        // 3. Share exports the hosted three.js cube page to PDF (default format for HTML).
        tapShareOnReaderBar()
        let shareSheet = app.otherElements["ActivityListView"].firstMatch
        XCTAssertTrue(shareSheet.waitForExistence(timeout: 20), "Share did not present the PDF share sheet: \(app.debugDescription)")
        try saveLabScreenshot(name: "hosted-page-tool-cube-share-pdf")
    }

    // MARK: Steps

    private func postLinks(_ message: String) throws {
        waitForRequiredSplitStreamCapabilities()
        waitForWebSocketConnected()
        let sessionId = waitForFocusedSessionId(timeout: 20)
        try clearE2EHarnessResponses(sessionId: sessionId)
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_start"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "text_delta", "delta": message])
        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "message_end", "role": "assistant", "content": message, "persist": true,
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_end"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_settled"])
    }

    /// A menu item once the menu has opened: a tap while it animates in is lost.
    private func tapMenuItem(_ title: String) {
        let item = app.buttons[title]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "\(title) is not in the menu: \(app.debugDescription)")
        // XCTest reports an item of the Pick menu, which opens over its own button, as not hittable.
        hold(for: 1)
        item.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func openChatLink(_ label: String) {
        let link = app.links.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 20), "\(label) link did not appear: \(app.debugDescription)")
        tap(link, named: label)
        // The link's file lookup can be unavailable for a moment right after the
        // chat settles ("Could not resolve … right now"); a person taps again.
        let notice = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'right now'")).firstMatch
        if notice.waitForExistence(timeout: 3) {
            tap(app.buttons["Done"], named: "Notice Done")
            RunLoop.current.run(until: Date().addingTimeInterval(2))
            tap(link, named: label)
        }
    }

    private func goBackToChat() {
        let timeline = app.descendants(matching: .any)["chat.timeline"]
        for _ in 0..<4 where !timeline.isHittable {
            let back = app.navigationBars.buttons.element(boundBy: 0)
            guard back.waitForExistence(timeout: 5) else { break }
            back.tap()
            RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        }
        XCTAssertTrue(timeline.waitForExistence(timeout: 10), "Back did not return to chat")
    }

    private func openToolRowFullScreen(toolId: String) {
        let row = app.descendants(matching: .any)["chat.timeline.row.\(toolId)"]
        XCTAssertTrue(row.waitForExistence(timeout: 15), "Tool row \(toolId) did not appear: \(app.debugDescription)")
        let collapsedHeight = row.frame.height
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.25)).tap()
        _ = waitFor(timeout: 5) { row.frame.height > collapsedHeight + 24 }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.65)).doubleTap()
    }

    private func expectToolCubeRender(screenshot: String) throws {
        let statusElement = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "three.js 187 cube rendering"))
            .firstMatch
        let loaded = statusElement.waitForExistence(timeout: 30)
        // Give the spinning cube a beat to paint visibly before capturing the screenshot.
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        try saveLabScreenshot(name: screenshot)
        XCTAssertTrue(loaded, "Tool-row HTML cube page did not render: \(app.debugDescription)")
        let status = statusElement.label
        XCTAssertTrue(status.contains("Sibling cube-theme.js loaded"), "Sibling ES module did not load: \(status)")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "not available offline")).firstMatch.exists,
            "The tool-row page shows an offline load error"
        )
    }

    private func tapShareOnReaderBar() {
        let barShare = app.buttons["fileViewer.share"].firstMatch
        if barShare.waitForExistence(timeout: 5), barShare.isHittable {
            barShare.tap()
            return
        }
        let more = app.buttons.matching(NSPredicate(format: "identifier == 'readerBar.more' OR label == 'More'")).firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 5), "Neither Share nor More button found on reader bar: \(app.debugDescription)")
        more.tap()
        let shareRow = app.buttons["share.menu.share"].firstMatch
        if shareRow.waitForExistence(timeout: 5) {
            hold(for: 0.5)
            shareRow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        } else {
            tapMenuItem("Share")
        }
    }

    /// The page's own status: three.js imported (the 3D render, not the 2D
    /// fallback), the scene rendering, and the sibling file read.
    private func expectThreeDRender(
        screenshot: String,
        sibling: Bool = false,
        expectedRevision: String = "187"
    ) throws {
        let rendering = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Rendering 3 shapes")).firstMatch
        let loaded = rendering.waitForExistence(timeout: 30)
        try saveLabScreenshot(name: screenshot)
        XCTAssertTrue(loaded, "The page did not reach its 3D render: \(app.debugDescription)")
        let status = rendering.label
        XCTAssertTrue(status.contains("three.js \(expectedRevision) loaded"), "Imports did not resolve to r\(expectedRevision): \(status)")
        if sibling {
            XCTAssertTrue(status.contains("Sibling scene.json: stage-demo"), "The sibling file did not load: \(status)")
        }
        XCTAssertFalse(status.contains("2D fallback"), "The page fell back to 2D: \(status)")
        try assertNoLoadErrorNotice()
    }

    private func tapOverflowMenuButton() {
        let all = app.buttons.matching(NSPredicate(format: "label IN %@", ["More", "Actions"]))
        let more = all.element(boundBy: max(all.count - 1, 0))
        XCTAssertTrue(more.waitForExistence(timeout: 10), "The viewer … menu button is not on screen: \(app.debugDescription)")
        more.tap()
    }

    private func assertNoLoadErrorNotice() throws {
        for needle in ["Not available offline", "Blocked:", "Could not load", "Offline: using built-in", "Download limit reached"] {
            XCTAssertFalse(
                app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", needle)).firstMatch.exists,
                "The page shows an unexpected load notice containing '\(needle)'"
            )
        }
    }

    private func expectTouchesReachThePage(screenshot: String, pinch: Bool = true) throws {
        XCTAssertTrue(app.descendants(matching: .any).matching(Self.probePredicate).firstMatch.waitForExistence(timeout: 10), "No probe line")
        let start = probe()
        dragAcrossCanvas()
        XCTAssertTrue(waitForProbe(timeout: 10) { $0.orbit > start.orbit }, "An orbit drag did not reach OrbitControls: \(probe())")
        canvasCenter().tap()
        XCTAssertTrue(waitForProbe(timeout: 10) { $0.hits > start.hits }, "A tap on the middle shape did not hit it: \(probe())")
        if pinch {
            app.webViews.firstMatch.pinch(withScale: 2.0, velocity: 1)
            XCTAssertTrue(waitForProbe(timeout: 10) { $0.zoom > start.zoom }, "A pinch did not reach OrbitControls: \(probe())")
        }
        XCTAssertTrue(app.webViews.firstMatch.exists, "A touch on the page left the reader")
        try saveLabScreenshot(name: screenshot)
    }

    /// The canvas fills the page's viewport; its centre is where the middle shape stands.
    private func canvasCenter() -> XCUICoordinate {
        let web = app.webViews.firstMatch
        let frame = web.frame
        // The HUD sits 10 pt below the viewport's top; the viewport ends above the home indicator.
        let title = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'three.js demo'")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10), "The page's title is not in the accessibility tree")
        let hudTop = title.frame.minY
        let viewportTop = hudTop - 10
        let y = ((viewportTop + frame.maxY - 34) / 2 - frame.minY) / frame.height
        return web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y))
    }

    private func dragAcrossCanvas() {
        let center = canvasCenter()
        center.withOffset(CGVector(dx: -90, dy: 60))
            .press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 90, dy: 90)))
    }

    private struct Probe { var orbit = 0, zoom = 0, hits = 0, label = "" }

    /// The probe line. WebKit reports a page's text as a static text or a text
    /// view from one query to the next, so the queries match any element type.
    private static let probePredicate = NSPredicate(format: "label CONTAINS 'orbit '")

    private func probe() -> Probe {
        // The web content's accessibility tree drops out for a moment after a
        // gesture; a read then finds nothing and the wait reads again.
        let element = app.descendants(matching: .any).matching(Self.probePredicate).firstMatch
        let label = element.exists ? element.label : ""
        let counts = Self.counts(in: label)
        return Probe(orbit: counts["orbit"] ?? 0, zoom: counts["zoom"] ?? 0, hits: counts["hits"] ?? 0, label: label)
    }

    private func waitForProbe(timeout: TimeInterval, _ condition: (Probe) -> Bool) -> Bool {
        waitFor(timeout: timeout) { condition(self.probe()) }
    }

    private func waitFor(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return condition()
    }

    /// `orbit 2, zoom 1, hits 0` as named counts.
    private static func counts(in label: String) -> [String: Int] {
        var counts: [String: Int] = [:]
        for match in label.matches(of: /(\w+) (\d+)/) {
            counts[String(match.1)] = Int(match.2)
        }
        return counts
    }

    // MARK: Fixtures

    private struct FixtureFolder { let hostMount: String; let folder: String }

    private func writeFixtureFolder(_ directoryName: String, files: [(String, String)]) throws -> FixtureFolder {
        var folder = ""
        var mount = ""
        for (name, text) in files {
            let file = try createLabWorkspaceFileFixture(
                directoryName: directoryName,
                filename: name,
                base64: Data(text.utf8).base64EncodedString()
            )
            folder = (file.filePath as NSString).deletingLastPathComponent
            mount = file.hostMount
        }
        return FixtureFolder(hostMount: mount, folder: folder)
    }

    nonisolated private static var pageFiles: [(String, String)] {
        [
            ("index.html", page(head: "", imports: """
            import * as THREE from "three";
            import { OrbitControls } from "three/addons/controls/OrbitControls.js";
            """, readsSibling: true)),
            ("cdn.html", page(head: "", imports: """
            import * as THREE from "https://unpkg.com/three@0.160.0/build/three.module.js";
            import { OrbitControls } from "https://cdn.jsdelivr.net/npm/three@0.160.0/examples/jsm/controls/OrbitControls.js";
            """, readsSibling: false)),
            ("map.html", page(head: """
            <script type="importmap">
              {
                "imports": {
                  "three": "https://cdn.jsdelivr.net/npm/three@0.170.0/build/three.module.js",
                  "three/addons/": "https://cdn.jsdelivr.net/npm/three@0.170.0/examples/jsm/"
                }
              }
            </script>
            """, imports: """
            import * as THREE from "three";
            import { OrbitControls } from "three/addons/controls/OrbitControls.js";
            """, readsSibling: false)),
            ("scene.json", #"{"name": "stage-demo"}"#),
        ]
    }

    nonisolated private static let note = """
    # Stage notes

    The page beside this note:

    ![[index.html]]
    """

    /// The owner's stage demo as plain three.js, the way the three.js examples
    /// write a scene: a renderer canvas appended to `<body>`, `OrbitControls`
    /// and a raycast on click, plus a status line and a probe line. The middle
    /// shape stands at the origin, the canvas centre, so a tap there hits it.
    nonisolated private static func page(head: String, imports: String, readsSibling: Bool) -> String {
        """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <style>
            :root { color-scheme: light dark; }
            body { margin: 0; background: #1c2230; color: #f2f4f8; font: 15px -apple-system, sans-serif; }
            #hud { position: absolute; top: 0; left: 0; padding: 10px 14px; }
            #status, #probe { font: 12px ui-monospace, monospace; opacity: 0.8; white-space: pre-wrap; }
          </style>
          \(head)
        </head>
        <body>
          <div id="hud">
            <div><b>three.js demo</b></div>
            <div id="status">Page loaded, starting script…</div>
            <div id="probe">orbit 0, zoom 0, hits 0</div>
          </div>
          <script>
            window.__log = (msg) => { document.getElementById("status").textContent += "\\n" + msg; };
            window.addEventListener("error", (e) => window.__log("Error: " + e.message));
          </script>
          <script type="module">
            \(imports)
            const log = window.__log;
            log("three.js " + THREE.REVISION + " loaded.");
            if (\(readsSibling)) {
              const sibling = await (await fetch("./scene.json")).json();
              log("Sibling scene.json: " + sibling.name);
            }

            const renderer = new THREE.WebGLRenderer({ antialias: true });
            renderer.setPixelRatio(devicePixelRatio);
            renderer.setSize(innerWidth, innerHeight);
            document.body.appendChild(renderer.domElement);
            const scene = new THREE.Scene();
            scene.background = new THREE.Color(0x1c2230);
            const camera = new THREE.PerspectiveCamera(50, innerWidth / innerHeight, 0.1, 100);
            camera.position.set(0, 2.5, 7);
            scene.add(new THREE.HemisphereLight(0xffffff, 0x334455, 1.5));
            const sun = new THREE.DirectionalLight(0xffffff, 2);
            sun.position.set(5, 8, 4);
            scene.add(sun);
            const shapes = [
              new THREE.Mesh(new THREE.TorusKnotGeometry(0.8, 0.25, 160, 24), new THREE.MeshStandardMaterial({ color: 0xe07020 })),
              new THREE.Mesh(new THREE.IcosahedronGeometry(0.9, 0), new THREE.MeshStandardMaterial({ color: 0x3fa7ff, flatShading: true })),
              new THREE.Mesh(new THREE.BoxGeometry(1, 1, 1), new THREE.MeshStandardMaterial({ color: 0x6ad28a })),
            ];
            shapes.forEach((m, i) => { m.position.x = (i - 1) * 2.4; scene.add(m); });
            const controls = new OrbitControls(camera, renderer.domElement);
            controls.enableDamping = true;
            addEventListener("resize", () => {
              camera.aspect = innerWidth / innerHeight;
              camera.updateProjectionMatrix();
              renderer.setSize(innerWidth, innerHeight);
            });
            const clock = new THREE.Clock();
            renderer.setAnimationLoop(() => {
              const dt = clock.getDelta();
              shapes[0].rotation.y += dt * 0.8;
              shapes[2].rotation.x += dt * 0.6;
              controls.update();
              renderer.render(scene, camera);
            });

            const probe = { orbit: 0, zoom: 0, hits: 0 };
            const show = () => { document.getElementById("probe").textContent = `orbit ${probe.orbit}, zoom ${probe.zoom}, hits ${probe.hits}`; };
            // A gesture counts once the camera has moved since the last one counted.
            let lastAngle = controls.getAzimuthalAngle(), lastDistance = controls.getDistance();
            controls.addEventListener("change", () => {
              if (Math.abs(controls.getAzimuthalAngle() - lastAngle) > 0.05) { probe.orbit++; lastAngle = controls.getAzimuthalAngle(); }
              if (Math.abs(controls.getDistance() - lastDistance) > 0.2) { probe.zoom++; lastDistance = controls.getDistance(); }
              show();
            });
            const ray = new THREE.Raycaster();
            renderer.domElement.addEventListener("click", (e) => {
              const r = renderer.domElement.getBoundingClientRect();
              ray.setFromCamera(new THREE.Vector2(((e.clientX - r.left) / r.width) * 2 - 1, -((e.clientY - r.top) / r.height) * 2 + 1), camera);
              const hit = ray.intersectObjects(shapes)[0];
              if (hit) { hit.object.material.color.setHSL(Math.random(), 0.7, 0.55); probe.hits++; show(); }
            });
            log("Rendering " + shapes.length + " shapes.");
          </script>
        </body>
        </html>
        """
    }

    /// A game that steers on raw touch events, cancelling the default itself.
    nonisolated private static let gamePage = #"""
    <!doctype html>
    <html>
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <style>html, body { margin: 0; height: 100%; overflow: hidden; background: #102018; color: #eef; font: 14px -apple-system, sans-serif; }</style>
    </head>
    <body>
      <div id="steer">steer 0, x 0, y 0</div>
      <script>
        let moves = 0, x = 0, y = 0, last = null;
        const show = () => { document.getElementById("steer").textContent = `steer ${moves}, x ${x}, y ${y}`; };
        document.addEventListener("touchstart", (e) => { last = e.touches[0]; e.preventDefault(); }, { passive: false });
        document.addEventListener("touchmove", (e) => {
          const t = e.touches[0];
          if (last) {
            if (Math.abs(t.clientX - last.clientX) > 0) x++;
            if (Math.abs(t.clientY - last.clientY) > 0) y++;
          }
          last = t; moves++; e.preventDefault(); show();
        }, { passive: false });
        document.addEventListener("touchend", () => { last = null; });
      </script>
    </body>
    </html>
    """#

    /// A page that only listens: passive pointer listeners count moves, lifts and
    /// cancels (a cancel means a native gesture took the touch).
    nonisolated private static let plainDragPage = #"""
    <!doctype html>
    <html>
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <style>html, body { margin: 0; height: 100%; overflow: hidden; background: #201810; color: #eef; font: 14px -apple-system, sans-serif; }</style>
    </head>
    <body>
      <div id="drag" style="padding-top: 120px">drag 0, ups 0, cancels 0</div>
      <script>
        let moves = 0, ups = 0, cancels = 0;
        const show = () => { document.getElementById("drag").textContent = `drag ${moves}, ups ${ups}, cancels ${cancels}`; };
        addEventListener("pointermove", () => { moves++; show(); }, { passive: true });
        addEventListener("pointerup", () => { ups++; show(); }, { passive: true });
        addEventListener("pointercancel", () => { cancels++; show(); }, { passive: true });
      </script>
    </body>
    </html>
    """#

    /// Pinned d3@7.9.0 via jsDelivr +esm rendering a bar chart onto a canvas.
    nonisolated private static let d3Page = #"""
    <!doctype html>
    <html>
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <style>
        body { margin: 0; background: #141a26; color: #f2f4f8; font: 15px -apple-system, sans-serif; }
        #hud { position: fixed; top: 64px; left: 16px; right: 16px; z-index: 2; }
        #status { font: 12px ui-monospace, monospace; opacity: 0.85; margin-top: 4px; }
        canvas { display: block; width: 100vw; height: 100vh; }
      </style>
    </head>
    <body>
      <div id="hud">
        <div><b>D3.js CDN Cache Demo</b></div>
        <div id="status">Loading d3@7.9.0…</div>
      </div>
      <canvas id="chart"></canvas>
      <script type="module">
        import * as d3 from "https://cdn.jsdelivr.net/npm/d3@7.9.0/+esm";
        const canvas = document.getElementById("chart");
        const w = innerWidth, h = innerHeight;
        canvas.width = w; canvas.height = h;
        const ctx = canvas.getContext("2d");
        ctx.fillStyle = "#141a26";
        ctx.fillRect(0, 0, w, h);
        const data = [18, 42, 31, 65, 54, 79, 62];
        const x = d3.scaleBand().domain(data.map((_, i) => i)).range([32, w - 32]).padding(0.22);
        const y = d3.scaleLinear().domain([0, d3.max(data)]).range([h - 90, 150]);
        const colors = d3.schemeTableau10;
        data.forEach((v, i) => {
          ctx.fillStyle = colors[i % colors.length];
          ctx.fillRect(x(i), y(v), x.bandwidth(), (h - 90) - y(v));
        });
        const img = ctx.getImageData(0, 0, w, h).data;
        let litCount = 0;
        for (let i = 0; i < img.length; i += 256) {
          if (Math.abs(img[i] - 0x14) + Math.abs(img[i + 1] - 0x1a) + Math.abs(img[i + 2] - 0x26) > 30) litCount++;
        }
        const lit = litCount > 50;
        document.getElementById("status").textContent =
          "d3 rendered, sum=" + d3.sum(data) + (lit ? ", canvas lit" : ", canvas blank");
      </script>
    </body>
    </html>
    """#

    /// Classic `<script src>` Chart.js via cdnjs rendering a bar chart onto a canvas.
    nonisolated private static let chartJSPage = #"""
    <!doctype html>
    <html>
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <style>
        body { margin: 0; padding: 80px 16px 24px; background: #141a26; color: #f2f4f8; font: 15px -apple-system, sans-serif; box-sizing: border-box; }
        #status { font: 12px ui-monospace, monospace; opacity: 0.85; margin: 6px 0 18px; }
        #wrap { position: relative; height: 320px; }
      </style>
      <script src="https://cdnjs.cloudflare.com/ajax/libs/Chart.js/4.4.1/chart.umd.min.js"></script>
    </head>
    <body>
      <div><b>Chart.js Classic Script Demo</b></div>
      <div id="status">Loading Chart.js…</div>
      <div id="wrap"><canvas id="c"></canvas></div>
      <script>
        const canvas = document.getElementById("c");
        new Chart(canvas.getContext("2d"), {
          type: "bar",
          data: {
            labels: ["Mon", "Tue", "Wed", "Thu", "Fri"],
            datasets: [{ label: "Cached Hits", data: [12, 28, 19, 34, 41], backgroundColor: ["#3fa7ff", "#6ad28a", "#e07020", "#b87cff", "#ffcf4a"] }]
          },
          options: { animation: false, responsive: true, maintainAspectRatio: false }
        });
        const ctx = canvas.getContext("2d");
        const img = ctx.getImageData(0, 0, canvas.width, canvas.height).data;
        let nonZero = 0;
        for (let i = 3; i < img.length; i += 64) { if (img[i] > 0) nonZero++; }
        document.getElementById("status").textContent =
          "Chart.js " + Chart.version + " rendered" + (nonZero > 50 ? ", canvas lit" : ", canvas blank");
      </script>
    </body>
    </html>
    """#

    /// Page whose direct HTTPS fetch is blocked by CSP until Allow Internet reloads it.
    /// Adapts to light and dark appearance via `color-scheme: light dark`.
    nonisolated private static let blockedInternetPage = #"""
    <!doctype html>
    <html>
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <style>
        :root { color-scheme: light dark; }
        body {
          margin: 0;
          padding: 96px 20px;
          background: light-dark(#f7f8fa, #1c2230);
          color: light-dark(#111827, #f2f4f8);
          font: 16px/1.5 -apple-system, sans-serif;
        }
        #status { font: 13px ui-monospace, monospace; opacity: 0.85; margin-top: 8px; }
      </style>
    </head>
    <body>
      <div><b>External Network Request</b></div>
      <div id="status">Requesting package metadata…</div>
      <script type="module">
        try {
          const resp = await fetch("https://cdn.jsdelivr.net/npm/three@0.187.0/package.json");
          const pkg = await resp.json();
          document.getElementById("status").textContent = "Internet enabled: fetched " + pkg.name + "@" + pkg.version;
        } catch (e) {
          document.getElementById("status").textContent = "External fetch blocked while internet is off";
        }
      </script>
    </body>
    </html>
    """#

    /// Page triggering several very long blocked URLs to verify wrapping and max-height scroll.
    nonisolated private static let longURLBlockedPage = #"""
    <!doctype html>
    <html>
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <style>
        :root { color-scheme: light dark; }
        body {
          margin: 0;
          padding: 96px 20px;
          background: light-dark(#f7f8fa, #1c2230);
          color: light-dark(#111827, #f2f4f8);
          font: 16px/1.5 -apple-system, sans-serif;
        }
        #status { font: 13px ui-monospace, monospace; opacity: 0.85; margin-top: 8px; }
      </style>
    </head>
    <body>
      <div><b>Long URL Notice Test</b></div>
      <div id="status">Requesting long external URLs…</div>
      <script type="module">
        const urls = [
          "https://api.example.com/v2/workspaces/analytics-production-us-west-2/exports/2026-12-18/very-long-unbroken-segment-0123456789abcdef0123456789abcdef0123456789abcdef/summary.json?include=metrics&format=compact",
          "https://cdn-assets.example.org/releases/2026/12/18/bundles/dashboard-telemetry-visualization-runtime-chunk-9f8e7d6c5b4a3210fedcba9876543210.min.js",
          "https://storage.example.net/buckets/reports/quarterly/engineering/mobile-performance-benchmark-dataset-with-extremely-verbose-filename-v42.csv",
        ];
        for (const u of urls) {
          try { await fetch(u); } catch (_) {}
        }
        document.getElementById("status").textContent = "Long URL fetches blocked";
      </script>
    </body>
    </html>
    """#

    nonisolated private static let cubeThemeModule = """
    export const CUBE_COLOR = 0xff5a26;
    export const CUBE_LABEL = "Sibling cube-theme.js loaded";
    """

    nonisolated private static let cubePage = #"""
    <!doctype html>
    <html>
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <style>
        html, body { margin: 0; width: 100%; height: 100%; overflow: hidden; background: #101622; color: #f2f4f8; font: 15px -apple-system, sans-serif; }
        #hud { position: absolute; top: 0; left: 0; padding: 12px 16px; z-index: 2; }
        #status { font: 12px ui-monospace, monospace; opacity: 0.85; white-space: pre-wrap; }
      </style>
    </head>
    <body>
      <div id="hud">
        <div><b>Spinning Cube</b></div>
        <div id="status">Starting…</div>
      </div>
      <script type="module">
        import * as THREE from "three";
        import { CUBE_COLOR, CUBE_LABEL } from "./cube-theme.js";

        const renderer = new THREE.WebGLRenderer({ antialias: true });
        renderer.setPixelRatio(devicePixelRatio);
        renderer.setSize(innerWidth, innerHeight);
        document.body.appendChild(renderer.domElement);

        const scene = new THREE.Scene();
        scene.background = new THREE.Color(0x101622);
        const camera = new THREE.PerspectiveCamera(45, innerWidth / innerHeight, 0.1, 100);
        camera.position.set(0, 1.4, 3.6);
        camera.lookAt(0, 0, 0);

        scene.add(new THREE.AmbientLight(0xffffff, 0.9));
        const sun = new THREE.DirectionalLight(0xffffff, 2.0);
        sun.position.set(3, 5, 4);
        scene.add(sun);

        const cube = new THREE.Mesh(
          new THREE.BoxGeometry(1.6, 1.6, 1.6),
          new THREE.MeshStandardMaterial({ color: CUBE_COLOR })
        );
        cube.rotation.set(0.45, 0.65, 0.1);
        scene.add(cube);

        addEventListener("resize", () => {
          camera.aspect = innerWidth / innerHeight;
          camera.updateProjectionMatrix();
          renderer.setSize(innerWidth, innerHeight);
        });

        renderer.setAnimationLoop(() => {
          cube.rotation.y += 0.015;
          cube.rotation.x += 0.008;
          renderer.render(scene, camera);
        });

        document.getElementById("status").textContent = CUBE_LABEL + "\nthree.js " + THREE.REVISION + " cube rendering";
      </script>
    </body>
    </html>
    """#
}
