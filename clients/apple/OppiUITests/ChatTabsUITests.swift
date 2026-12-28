import XCTest

/// The chat's tabs, "+" and Back on the running app (`ChatTabsSwitch` set to
/// `everywhere` for these launches only): on an iPhone a tab covers the chat
/// and lives in its title; on an iPad it opens in the column's header and
/// moves into the title when the device turns upright.
@MainActor
final class ChatTabsUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Chat tabs UI tests are simulator-only")
#endif
        continueAfterFailure = false
    }

    private func launchTabs(colorScheme: String = "dark", environment: [String: String] = [:]) {
        let application = OppiTestLaunch.makeApp(chatTabs: "everywhere")
        application.launchArguments += ["--screenshot-preview"]
        application.launchEnvironment["SCREENSHOT_SCREEN"] = "panes"
        application.launchEnvironment["SCREENSHOT_COLOR_SCHEME"] = colorScheme
        application.launchEnvironment.merge(environment) { $1 }
        application.launch()
        app = application
        XCTAssertEqual(app.wait(for: .runningForeground, timeout: 10), true, "The app did not come to the foreground")
    }

    private func choose(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        let item = app.buttons[identifier]
        XCTAssertTrue(item.waitUntilExists(timeout: 5), "The menu must offer \(identifier)", file: file, line: line)
        item.tap()
    }

    /// Keeps the shot in the result bundle and writes it where the review reads it.
    private func snap(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(uprightScreenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let directory = ProcessInfo.processInfo.environment["OPPI_TABS_SHOTS"] ?? "/tmp/tabs-shots2"
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try? shot.uprightPNG.write(
            to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"),
            options: .atomic
        )
    }

    private func fileTabs() -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "chat.tabs.tab.file."))
    }

    func testTabsOnIPhoneOpenShowAndClose() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The compact path runs on iPhone")
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        launchTabs(colorScheme: "dark")

        let add = app.buttons["chat.toolbar.add"]
        XCTAssertTrue(add.waitUntilExists(timeout: 15), "The chat bar must offer + with tabs on")
        XCTAssertEqual(add.label, "Add a view")
        let chatTab = app.buttons["chat.title"]
        XCTAssertTrue(chatTab.exists && !app.buttons["chat.toolbar.context"].exists, "The chat is a tab, its ring around its icon")
        chatTab.tap()
        XCTAssertFalse(app.buttons["Rename"].waitUntilExists(timeout: 1), "The chat's tab opens no menu")
        let more = app.buttons["chat.toolbar.more"]
        more.tap()
        XCTAssertTrue(app.buttons["Rename"].waitUntilExists(timeout: 5), "… acts on the chat")
        XCTAssertFalse(app.buttons["chat.toolbar.menu.files"].exists, "and opens no views")
        snap("iphone-dark-chat-menu")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.6)).tap()
        XCTAssertTrue(waitFor(add.isHittable))
        add.tap()
        choose("chat.toolbar.add.files")
        let filesTab = app.buttons["chat.tabs.tab.files"]
        XCTAssertTrue(filesTab.waitUntilExists(timeout: 5), "Files opens as a tab in the title bar")
        XCTAssertTrue(waitFor(filesTab.isSelected), "The Files tab is selected")
        XCTAssertTrue(waitFor(filesTab.isHittable), "The tabs bar is on screen, not covered by a sheet")
        let back = app.buttons["chat.toolbar.back"]
        XCTAssertTrue(back.exists && back.isHittable, "The chat bar stays above the panel; no sheet is up")
        XCTAssertTrue(chatTab.exists, "The chat's tab is in the tabs bar")
        XCTAssertFalse(more.isEnabled, "Files has its buttons in its own row")
        XCTAssertFalse(app.buttons["fileBrowser.close"].exists, "A tab's Files root has no close of its own")
        XCTAssertTrue(app.buttons["chat.tabs.close"].waitUntilExists(timeout: 5), "One tab closes by x")
        XCTAssertGreaterThanOrEqual(
            add.frame.midX - app.buttons["chat.tabs.close"].frame.midX, 44, "× and + are targets of their own"
        )
        snap("iphone-dark-one-tab-close")

        back.tap()
        XCTAssertTrue(filesTab.waitUntilGone(timeout: 5), "Back closes the only tab")
        XCTAssertTrue(app.buttons["chat.title"].waitUntilExists(timeout: 5), "The chat title is back")

        // Two tabs open, the file shown, then the chat shown.
        add.tap()
        choose("chat.toolbar.add.files")
        XCTAssertTrue(app.buttons["chat.tabs.tab.files"].waitUntilExists(timeout: 5))
        add.tap()
        choose("chat.toolbar.add.context")
        XCTAssertTrue(app.buttons["chat.tabs.tab.context"].waitUntilExists(timeout: 8), "Session Info opens as a second tab")
        let tabsFiles = app.buttons["chat.tabs.tab.files"]
        XCTAssertTrue(waitFor(tabsFiles.isHittable))
        tabsFiles.tap()
        XCTAssertTrue(waitFor(tabsFiles.isSelected), "A tap on the other tab shows it")
        XCTAssertFalse(app.buttons["chat.context.close"].exists, "A tab's Context root has no close of its own")

        XCTAssertTrue(chatTab.waitUntilExists(timeout: 5))
        chatTab.tap()
        XCTAssertTrue(waitFor(!tabsFiles.isSelected), "A tap on the chat tab shows the chat")
        XCTAssertTrue(app.collectionViews["chat.timeline"].exists, "The chat is shown")
        snap("iphone-dark-two-tabs-chat")

        add.tap()
        XCTAssertTrue(app.buttons["chat.toolbar.add.files"].waitUntilExists(timeout: 5), "+ opens its menu")
        snap("iphone-dark-plus-menu")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)).tap()

        // Back closes the covering tab, then leaves the chat.
        XCTAssertTrue(waitFor(tabsFiles.isHittable))
        tabsFiles.tap()
        XCTAssertTrue(waitFor(tabsFiles.isSelected))
        app.buttons["chat.toolbar.back"].tap()
        XCTAssertTrue(waitFor(!tabsFiles.exists), "Back closes the shown tab")
        app.buttons["chat.toolbar.back"].tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["panes.sessionList"].waitUntilExists(timeout: 5),
            "Back again leaves the chat"
        )
        assertRunning()
    }

    func testAFileOpensAsANamedTabWithoutADoubledClose() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The compact path runs on iPhone")
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        launchTabs(colorScheme: "dark")

        let open = app.buttons["tabs.openFile"]
        XCTAssertTrue(open.waitUntilExists(timeout: 15), "The file control must be up")
        open.tap()
        let tab = fileTabs().firstMatch
        XCTAssertTrue(tab.waitUntilExists(timeout: 10), "A real file opens as its own tab")
        XCTAssertTrue(waitFor(tab.isSelected))
        XCTAssertEqual(tab.label, "App.swift", "The file tab is named by its file")
        XCTAssertTrue(waitFor(app.staticTexts["App.swift"].exists || app.textViews.firstMatch.exists), "The file is shown")
        XCTAssertFalse(app.buttons["fullScreen.code.close"].exists, "The file reader's root has no second close and no title")
        snap("iphone-dark-file-tab")
        assertRunning()
    }

    func testAToolCallsTabHasItsRowsName() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The compact path runs on iPhone")
        for scheme in ["dark", "light"] {
            launchTabs(colorScheme: scheme, environment: ["CHAT_ROUTES_TOOLS": "1"])
            let add = app.buttons["chat.toolbar.add"]
            XCTAssertTrue(add.waitUntilExists(timeout: 15))
            for (row, name) in [("chat-routes-script", "Code mode"), ("chat-routes-command", "Bash")] {
                let call = app.descendants(matching: .any)["chat.timeline.row.\(row)"].firstMatch
                XCTAssertTrue(waitFor(call.isHittable, timeout: 8), "\(row) is in the chat")
                call.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).press(forDuration: 1.2)
                let open = app.buttons["Open Full Screen"].firstMatch
                XCTAssertTrue(open.waitUntilExists(timeout: 5), "\(row) opens in full")
                open.tap()
                let tab = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'chat.tabs.tab.' AND label == %@", name)).firstMatch
                XCTAssertTrue(tab.waitUntilExists(timeout: 5), "The tab says \(name)")
                tab.press(forDuration: 1)
                choose("Keep Open")
                snap("tools-\(scheme)-\(name)")
                app.buttons["chat.title"].tap()
            }
            add.tap()
            choose("chat.toolbar.add.files")
            for path in ["Sources/", "Sources/App.swift"] {
                let row = app.descendants(matching: .any)["fileBrowser.row.\(path)"].firstMatch
                XCTAssertTrue(row.waitUntilExists(timeout: 8))
                row.tap()
            }
            XCTAssertTrue(app.buttons["App.swift"].firstMatch.waitUntilExists(timeout: 5))
            snap("tools-\(scheme)-file")
            assertRunning()
            app.terminate()
        }
    }

    func testSixTabsAreCountedOnPlusAndListedInIt() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The compact path runs on iPhone")
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        launchTabs(colorScheme: "dark")

        let add = app.buttons["chat.toolbar.add"]
        XCTAssertTrue(add.waitUntilExists(timeout: 15))
        for (item, key) in [("chat.toolbar.add.files", "files"), ("chat.toolbar.add.context", "context")] {
            add.tap()
            choose(item)
            XCTAssertTrue(app.buttons["chat.tabs.tab.\(key)"].waitUntilExists(timeout: 8), "\(item) opens as a tab")
        }
        let open = app.buttons["tabs.openFile"]
        XCTAssertTrue(open.waitUntilExists(timeout: 5))
        open.tap()
        XCTAssertTrue(fileTabs().firstMatch.waitUntilExists(timeout: 10))
        let openRead = app.buttons["tabs.openRead"]
        XCTAssertTrue(openRead.waitUntilExists(timeout: 5))
        for _ in 0..<3 {
            openRead.tap()
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }
        XCTAssertTrue(waitFor((add.value as? String)?.contains("more open") == true, timeout: 8), "+ counts what has no room")
        snap("iphone-dark-six-tabs")
        add.tap()
        let files = app.buttons["chat.toolbar.add.files"]
        XCTAssertTrue(files.waitUntilExists(timeout: 5))
        XCTAssertTrue(app.buttons["App.swift"].exists, "An open file without room is in +")
        snap("iphone-dark-six-tabs-menu")
        files.tap()
        XCTAssertTrue(waitFor(app.buttons["chat.tabs.tab.files"].isSelected), "An open view is shown again")
        assertRunning()
    }

    /// A thumb seldom lands on the very edge: beside it the swipe goes back as well, and never opens the row under it.
    func testASwipeFromTheLeftGoesUpAFolderAndThenClosesTheTab() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The compact path runs on iPhone")
        launchTabs()
        let add = app.buttons["chat.toolbar.add"]
        XCTAssertTrue(add.waitUntilExists(timeout: 15))
        for panel in ["files", "git", "context", "outline"] {
            for x in [CGFloat(1), 16] {
                add.tap()
                choose("chat.toolbar.add.\(panel)")
                let tab = app.buttons["chat.tabs.tab.\(panel)"]
                XCTAssertTrue(tab.waitUntilExists(timeout: 5))
                swipeRight(from: x)
                XCTAssertTrue(tab.waitUntilGone(timeout: 5), "\(panel) closes by a swipe from \(x)")
            }
        }
        add.tap()
        choose("chat.toolbar.add.files")
        let folder = app.descendants(matching: .any)["fileBrowser.row.Sources/"].firstMatch
        for x in [CGFloat(1), 16] {
            XCTAssertTrue(folder.waitUntilExists(timeout: 5))
            folder.tap()
            XCTAssertTrue(folder.waitUntilGone(timeout: 5))
            swipeRight(from: x)
            XCTAssertTrue(folder.waitUntilExists(timeout: 5), "A swipe from \(x) goes up a folder")
        }
        // A file opened over the list is a page of the stack. It goes back from its middle as well, but not by a drag
        // that XCUITest makes: that one goes back in Settings neither.
        let file = app.descendants(matching: .any)["fileBrowser.row.Alpha.txt"].firstMatch
        for x in [CGFloat(1), 16] {
            XCTAssertTrue(file.waitUntilExists(timeout: 5))
            file.tap()
            XCTAssertTrue(file.waitUntilGone(timeout: 5))
            swipeRight(from: x)
            XCTAssertTrue(file.waitUntilExists(timeout: 5), "A swipe from \(x) goes back to the list")
        }
        XCTAssertTrue(app.buttons["chat.tabs.tab.files"].exists, "and the tab stays")
    }

    /// Over a web page, one that takes every touch for itself, and a file scrolled sideways.
    func testTheFirstSwipeFromTheLeftClosesAWebPageAndAWideFile() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The compact path runs on iPhone")
        for open in ["page:guide", "page:keeps-touches", "file"] {
            for x in [CGFloat(1), 16] { closeByTheFirstSwipe(open, from: x) }
        }
    }

    private func closeByTheFirstSwipe(_ open: String, from x: CGFloat) {
        launchTabs(environment: ["CHAT_ROUTES_OPEN": open, "CHAT_ROUTES_PAGES": "1", "CHAT_ROUTES_LONG_FILE": "1"])
        let tab = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'chat.tabs.tab.'")).firstMatch
        XCTAssertTrue(tab.waitUntilExists(timeout: 15))
        let isFile = open == "file"
        let content = isFile ? app.textViews.firstMatch : app.webViews.firstMatch
        XCTAssertTrue(content.waitUntilExists(timeout: 15), "\(open) shows")
        swipeRight(from: 60)
        XCTAssertTrue(tab.exists, "Further in the stroke is the page's")
        if isFile { app.windows.firstMatch.swipeLeft() }
        snap("swipe-\(open.replacingOccurrences(of: ":", with: "-"))-\(Int(x))")
        swipeRight(from: x)
        XCTAssertTrue(tab.waitUntilGone(timeout: 5), "\(open) closes by the first swipe from \(x)")
        assertRunning()
        app.terminate()
    }

    /// A diff, as wide as its lines: in Changes and in a commit, on both devices, also scrolled sideways.
    func testASwipeFromTheLeftGoesOneBackFromADiff() throws {
        XCUIDevice.shared.orientation = .portrait
        launchTabs(environment: ["CHAT_ROUTES_LONG_FILE": "1"])
        let add = app.buttons["chat.toolbar.add"]
        XCTAssertTrue(add.waitUntilExists(timeout: 15))
        add.tap()
        choose("chat.toolbar.add.git")
        let tab = app.buttons["chat.tabs.tab.git"]
        XCTAssertTrue(tab.waitUntilExists(timeout: 5))
        let file = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "App.swift", "+2")).firstMatch
        leaveDiffs(of: file, in: "Changes")
        let commit = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Route commit")).firstMatch
        XCTAssertTrue(commit.waitUntilExists(timeout: 5))
        commit.tap()
        leaveDiffs(of: app.buttons["commit-detail.file"].firstMatch, in: "a commit")
        XCTAssertTrue(tab.exists, "and the tab stays")
        assertRunning()
    }

    private func leaveDiffs(of file: XCUIElement, in place: String) {
        let diff = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "uikit")).firstMatch
        for (x, scrolls) in [(1, false), (16, false), (1, true), (16, true)] as [(CGFloat, Bool)] {
            XCTAssertTrue(file.waitUntilExists(timeout: 8), "\(place) lists its file")
            file.tap()
            XCTAssertTrue(diff.waitUntilExists(timeout: 8), "\(place) shows the diff")
            if scrolls { app.windows.firstMatch.swipeLeft() }
            swipeRight(from: x)
            XCTAssertTrue(file.waitUntilExists(timeout: 5), "In \(place) a swipe from \(x) goes one back, scrolled: \(scrolls)")
        }
    }

    func testADragOverTheFilesListOpensNothing() throws {
        launchTabs()
        let add = app.buttons["chat.toolbar.add"]
        XCTAssertTrue(add.waitUntilExists(timeout: 15))
        add.tap()
        choose("chat.toolbar.add.files")
        let row = app.descendants(matching: .any)["fileBrowser.row.Sources/"].firstMatch
        XCTAssertTrue(row.waitUntilExists(timeout: 8))
        for (from, to) in [(24, 190), (60, 190), (190, 60)] as [(CGFloat, CGFloat)] {
            RunLoop.current.run(until: Date().addingTimeInterval(0.8))
            let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
            start.withOffset(CGVector(dx: from, dy: 0)).press(
                forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: to, dy: 0)), withVelocity: .fast, thenHoldForDuration: 0
            )
            XCTAssertFalse(row.waitForNonExistence(timeout: 1.5), "A drag from \(from) opens no row")
        }
        row.tap()
        XCTAssertTrue(row.waitUntilGone(timeout: 5), "A tap still does")
    }

    private func swipeRight(from x: CGFloat) {
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        let window = app.windows.firstMatch
        let origin = window.coordinate(withNormalizedOffset: .zero)
        // Over half the page: one that follows the finger goes back when it is let go nearer the other side.
        let length = max(190, window.frame.width * 0.6)
        origin.withOffset(CGVector(dx: x, dy: 300)).press(
            forDuration: 0.02, thenDragTo: origin.withOffset(CGVector(dx: x + length, dy: 300)),
            withVelocity: .fast, thenHoldForDuration: 0
        )
    }

    func testTwoTabsInLightAppearance() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The compact path runs on iPhone")
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        launchTabs(colorScheme: "light")

        let add = app.buttons["chat.toolbar.add"]
        XCTAssertTrue(add.waitUntilExists(timeout: 15))
        add.tap()
        choose("chat.toolbar.add.files")
        XCTAssertTrue(app.buttons["chat.tabs.tab.files"].waitUntilExists(timeout: 5))
        add.tap()
        choose("chat.toolbar.add.context")
        let context = app.buttons["chat.tabs.tab.context"]
        XCTAssertTrue(context.waitUntilExists(timeout: 8))
        app.buttons["chat.title"].tap()
        XCTAssertTrue(waitFor(!context.isSelected))
        snap("iphone-light-two-tabs")
        assertRunning()
    }

    func testTabsOnIPadColumnThenTitle() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "The wide path runs on iPad")
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        launchTabs(colorScheme: "dark")
        app.requireNonCompactWindowOnPad()

        let add = app.buttons["chat.toolbar.add"]
        XCTAssertTrue(add.waitUntilExists(timeout: 15), "The chat bar must offer + with tabs on")
        add.tap()
        choose("chat.toolbar.add.files")
        let filesTab = app.buttons["chat.tabs.tab.files"]
        XCTAssertTrue(filesTab.waitUntilExists(timeout: 5), "Files opens as a tab")
        let columnAdd = app.buttons["chat.tabs.add"]
        XCTAssertTrue(columnAdd.waitUntilExists(timeout: 5), "+ ends the column's tabs")
        XCTAssertTrue(waitFor(!add.isHittable), "and is there alone")
        XCTAssertTrue(waitFor(filesTab.isSelected))
        let bars = app.descendants(matching: .any).matching(identifier: "chat.tabs")
        let tabs = bars.containing(.button, identifier: "chat.tabs.add").firstMatch
        XCTAssertTrue(tabs.waitUntilExists(timeout: 5), "The column carries its tabs")
        XCTAssertFalse(app.buttons["fileBrowser.close"].exists, "A tab's Files root has no close of its own")
        columnAdd.tap()
        choose("chat.toolbar.add.context")
        let contextTab = app.buttons["chat.tabs.tab.context"]
        XCTAssertTrue(contextTab.waitUntilExists(timeout: 8), "Session Info opens as a second tab")
        XCTAssertTrue(waitFor(filesTab.exists), "Both tabs sit in the column header")
        let landscape = app.windows.firstMatch.frame
        XCTAssertTrue(
            waitFor(tabs.frame.midX > landscape.midX),
            "Sideways the tabs sit over the column: \(tabs.frame) in \(landscape)"
        )
        XCTAssertTrue(tabs.frame.maxY < landscape.midY, "The column's tabs sit at its top: \(tabs.frame)")
        snap("ipad-sideways-column-two-tabs")

        XCUIDevice.shared.orientation = .portrait
        let title = bars.containing(.button, identifier: "chat.tabs.tab.files").firstMatch
        let moved = waitFor({
            let frame = app.windows.firstMatch.frame
            return add.isHittable && title.exists && abs(title.frame.midX - frame.midX) < frame.width * 0.2 && title.frame.maxY < 260
        }(), timeout: 10)
        XCTAssertTrue(moved, "Turning upright puts the tabs in the chat's title: \(title.frame)")
        snap("ipad-upright")
        assertRunning()
    }
}
