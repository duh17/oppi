import XCTest

/// With tabs on a panel has no bar of its own: Files has one row, a file none, the chat's Back goes one step at a
/// time, and the page's buttons are in a …. On the running app, with `ChatTabsSwitch` on for these launches only.
@MainActor
final class ChatTabsOneRowUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Chat tabs UI tests are simulator-only")
#endif
        continueAfterFailure = false
    }

    private func launchFiles(_ orientation: UIDeviceOrientation, scheme: String = "dark", text: String? = nil) {
        XCUIDevice.shared.orientation = orientation
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        app = OppiTestLaunch.makeApp(chatTabs: "everywhere")
        app.launchArguments += ["--screenshot-preview"]
        app.launchEnvironment["SCREENSHOT_SCREEN"] = "panes"
        app.launchEnvironment["SCREENSHOT_COLOR_SCHEME"] = scheme
        app.launchEnvironment["CHAT_ROUTES_EDIT"] = "1"
        if let text { app.launchArguments += ["-UIPreferredContentSizeCategoryName", text] }
        app.launch()
        let add = app.buttons["chat.toolbar.add"]
        XCTAssertTrue(add.waitUntilExists(timeout: 15))
        add.tap()
        let files = app.buttons["chat.toolbar.add.files"]
        XCTAssertTrue(files.waitUntilExists(timeout: 5))
        files.tap()
        XCTAssertTrue(tab.waitUntilExists(timeout: 5))
    }

    private var tab: XCUIElement { app.buttons["chat.tabs.tab.files"] }
    private var back: XCUIElement { app.buttons["chat.toolbar.back"] }

    private func open(_ row: String) {
        let cell = app.descendants(matching: .any)[row].firstMatch
        XCTAssertTrue(cell.waitUntilExists(timeout: 8), "\(row) is listed")
        cell.tap()
    }

    private func swipeBack() {
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.002, dy: 0.6))
            .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.6)))
    }

    private func piece(_ depth: Int) -> XCUIElement { app.buttons["fileBrowser.path.\(depth)"] }

    func testFilesRowPathSearchAndBackOnIPhone() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The compact path runs on iPhone")
        launchFiles(.portrait)
        let search = app.descendants(matching: .any)["fileBrowser.search"].firstMatch
        XCTAssertTrue(waitFor(search.isHittable), "The project's folder has the search field")
        XCTAssertTrue(app.buttons["fileBrowser.viewOptions"].isHittable, "and View Options")
        XCTAssertFalse(app.buttons["fileBrowser.inlineBack"].exists, "no bar over the row")
        XCTAssertEqual(back.label, "Close Files")
        XCTAssertLessThan(search.frame.minY - tab.frame.maxY, 24, "The row stands right under the tabs: \(search.frame), \(tab.frame)")
        snap("files-root")

        open("fileBrowser.row.Sources/")
        XCTAssertTrue(piece(1).waitUntilExists(timeout: 5), "A folder has its path")
        XCTAssertTrue(waitFor(tab.label == "Sources"), "The tab carries the folder's name: \(tab.label)")
        XCTAssertTrue(waitFor(back.label == "Back to Files"))
        open("fileBrowser.row.Sources/Views/")
        XCTAssertTrue(piece(2).waitUntilExists(timeout: 5))
        XCTAssertEqual(piece(1).label, "Path, Sources")
        XCTAssertGreaterThanOrEqual(piece(1).frame.height, 44)
        XCTAssertGreaterThanOrEqual(piece(1).frame.width, 44)
        snap("files-path")

        // A piece goes there, Back comes back from there, one step at a time.
        piece(1).tap()
        XCTAssertTrue(waitFor(tab.label == "Sources"))
        XCTAssertTrue(waitFor(back.label == "Back to Views"))
        back.tap()
        XCTAssertTrue(waitFor(tab.label == "Views"), "Back returns to where the tap was made")
        swipeBack()
        XCTAssertTrue(waitFor(tab.label == "Sources"), "The edge swipe is the same step")

        // Search takes the row, Cancel gives it back.
        app.buttons["fileBrowser.search.begin"].tap()
        XCTAssertTrue(waitFor(search.isHittable))
        search.typeText("Route")
        XCTAssertTrue(app.buttons["fileBrowser.row.Route.md"].waitUntilExists(timeout: 5), "It searches everywhere, as before")
        snap("files-search")
        app.buttons["fileBrowser.search.cancel"].tap()
        XCTAssertTrue(waitFor(piece(1).isHittable), "Cancel brings the path back")

        // The way ahead is the page's one button.
        let forward = app.buttons["chat.toolbar.more"]
        XCTAssertTrue(waitFor(forward.label == "Forward"), "Forward takes the …'s place: \(forward.label)")
        snap("files-forward")
        forward.tap()
        XCTAssertTrue(waitFor(tab.label == "Views"))
        assertRunning()
    }

    func testAFileHasNoRowAndItsButtonsAreInTheMenu() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The compact path runs on iPhone")
        launchFiles(.portrait)
        open("fileBrowser.row.Sources/")
        XCTAssertTrue(piece(1).waitUntilExists(timeout: 5))
        open("fileBrowser.row.Sources/App.swift")
        XCTAssertTrue(waitFor(tab.label == "App.swift"), "The tab carries the file's name: \(tab.label)")
        XCTAssertTrue(waitFor(!app.buttons["fullScreen.code.close"].exists), "no reader bar")
        XCTAssertTrue(waitFor(!app.buttons["fullscreen-code.copy"].exists))
        XCTAssertEqual(back.label, "Back to Sources")
        snap("file")
        app.buttons["chat.toolbar.more"].tap()
        let share = app.buttons["Share"].firstMatch
        XCTAssertTrue(share.waitUntilExists(timeout: 5), "The file's buttons are in the …")
        let copy = app.buttons["Copy"].firstMatch, find = app.buttons["Find"].firstMatch
        XCTAssertTrue(copy.exists && find.exists)
        XCTAssertEqual(copy.frame.midY, share.frame.midY, accuracy: 2, "as one row of pictures")
        XCTAssertTrue(app.buttons["Edit Buttons\u{2026}"].exists && !app.buttons["chat.toolbar.add.files"].exists)
        snap("file-menu")
        share.tap()
        XCTAssertTrue(app.otherElements["ActivityListView"].waitUntilExists(timeout: 10), "Share runs from the menu")
        snap("file-share")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap()

        // One step at a time: the file, the folder, the project's folder, the tab, the chat.
        XCTAssertTrue(waitFor(back.isHittable, timeout: 5))
        swipeBack()
        XCTAssertTrue(waitFor(tab.label == "Sources"), "The edge swipe leaves the file: \(tab.label)")
        back.tap()
        XCTAssertTrue(waitFor(tab.label == "Files"))
        XCTAssertTrue(waitFor(back.label == "Close Files"))
        back.tap()
        XCTAssertTrue(waitFor(!tab.exists), "then the tab closes")
        XCTAssertTrue(waitFor(back.label == "Back"))
        back.tap()
        XCTAssertTrue(app.descendants(matching: .any)["panes.sessionList"].waitUntilExists(timeout: 5), "then the chat is left")
        assertRunning()
    }

    func testEditingAFileHasOneBar() throws {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        for (name, scheme, text) in [
            ("dark", "dark", nil), ("light", "light", nil),
            ("largest", "light", "UICTContentSizeCategoryAccessibilityXXXL"),
        ] as [(String, String, String?)] {
            launchFiles(isPad ? .landscapeLeft : .portrait, scheme: scheme, text: text)
            open("fileBrowser.row.Sources/")
            open("fileBrowser.row.Sources/App.swift")
            XCTAssertTrue(waitFor(tab.label == "App.swift"))
            let more = app.buttons[isPad ? "chat.tabs.page" : "chat.toolbar.more"]
            let add = app.buttons[isPad ? "chat.tabs.add" : "chat.toolbar.add"]
            XCTAssertTrue(waitFor(more.isEnabled && more.isHittable))
            more.tap()
            let edit = app.buttons["workspace-file-editor.edit"].firstMatch
            XCTAssertTrue(edit.waitUntilExists(timeout: 5))
            edit.tap()
            let done = app.buttons["workspace-file-editor.done"]
            XCTAssertTrue(done.waitUntilExists(timeout: 8))
            XCTAssertTrue(waitFor(!add.isHittable && !app.buttons["chat.tabs.close"].exists), "no + and no ×")
            XCTAssertEqual(done.frame.midY, tab.frame.midY, accuracy: 3, "Done is in the tabs' row")
            XCTAssertGreaterThan(done.frame.midX, more.frame.midX)
            XCTAssertFalse(app.navigationBars["App.swift"].exists, "no second bar")
            snap("edit-\(isPad ? "ipad" : "iphone")-\(name)")
            // The largest text's menu leaves no room beside it to close it.
            if text == nil {
                more.tap()
                XCTAssertTrue(app.buttons["Preview"].firstMatch.waitUntilExists(timeout: 5))
                XCTAssertTrue(app.buttons["Editor Options"].firstMatch.exists)
                snap("edit-\(isPad ? "ipad" : "iphone")-\(name)-menu")
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.45)).tap()
                XCTAssertTrue(waitFor(done.isHittable))
            }
            done.tap()
            XCTAssertTrue(waitFor(add.isHittable && !done.exists), "the tabs are back")
            assertRunning()
            app.terminate()
        }
    }

    /// A plugin's form, Share Session's review and Quick Comments being edited: one row, with the button that ends it.
    func testAPageThatWaitsForAnAnswerHasOneBar() throws {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        XCUIDevice.shared.orientation = isPad ? .landscapeLeft : .portrait
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        for (name, open, title, done) in [
            ("form", "context,form", "Plant a bed", "Plant"), ("share", "share", "Share", "Share"),
            ("quick", "context,quick", "Quick Comments", "Done"),
        ] {
            app = OppiTestLaunch.makeApp(chatTabs: "everywhere")
            app.launchArguments += ["--screenshot-preview"]
            app.launchEnvironment["SCREENSHOT_SCREEN"] = "panes"
            app.launchEnvironment["SCREENSHOT_COLOR_SCHEME"] = "dark"
            app.launchEnvironment["CHAT_ROUTES_OPEN"] = open
            app.launch()
            let shown = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'chat.tabs.tab.' AND label == %@", title)).firstMatch
            XCTAssertTrue(shown.waitUntilExists(timeout: 15), "\(title) is the tab's name")
            let end = app.buttons.matching(
                NSPredicate(format: "label == %@ AND NOT identifier BEGINSWITH 'chat.tabs.tab.'", done)
            ).firstMatch
            XCTAssertTrue(end.waitUntilExists(timeout: 5))
            snap("waits-\(isPad ? "ipad" : "iphone")-\(name)")
            XCTAssertEqual(end.frame.midY, shown.frame.midY, accuracy: 3, "\(done) is in the tabs' row")
            XCTAssertFalse(app.navigationBars[title].exists, "no second bar")
            let add = app.buttons[isPad ? "chat.tabs.add" : "chat.toolbar.add"]
            XCTAssertTrue(waitFor(!add.exists || !add.isHittable), "no + meanwhile")
            app.terminate()
        }
    }

    /// Discard leaves nothing behind that the next look brings back.
    func testDiscardedWordsAreGoneWhenTheFileIsOpenedAgain() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The compact path runs on iPhone")
        launchFiles(.portrait)
        open("fileBrowser.row.Sources/")
        open("fileBrowser.row.Sources/App.swift")
        XCTAssertTrue(waitFor(tab.label == "App.swift"))
        let more = app.buttons["chat.toolbar.more"], text = app.textViews["workspace-file-editor.text"]
        XCTAssertTrue(waitFor(more.isEnabled && more.isHittable))
        more.tap()
        app.buttons["workspace-file-editor.edit"].firstMatch.tap()
        XCTAssertTrue(text.waitUntilExists(timeout: 8))
        text.tap()
        text.typeText("half a thought")
        back.tap()
        let discard = app.alerts.buttons["Discard"].firstMatch
        XCTAssertTrue(discard.waitUntilExists(timeout: 5))
        snap("discard-ask")
        discard.tap()
        XCTAssertTrue(waitFor(tab.label == "Sources"))
        open("fileBrowser.row.Sources/App.swift")
        XCTAssertTrue(waitFor(tab.label == "App.swift"))
        XCTAssertTrue(waitFor(more.isEnabled))
        XCTAssertFalse(app.descendants(matching: .any)["workspaceFileEditor.unsavedNote"].waitForExistence(timeout: 2))
        XCTAssertFalse(text.exists, "nor is it being edited")
        snap("discard-reopen")
    }

    func testColumnStepsBackAndListsButtonsInItsHeader() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "The column is the iPad's")
        launchFiles(.landscapeLeft)
        let columnBack = app.buttons["chat.tabs.back"], more = app.buttons["chat.tabs.page"]
        XCTAssertFalse(columnBack.exists, "Nothing to go back to")
        XCTAssertFalse(more.isEnabled, "and no buttons")
        snap("ipad-files-root")
        open("fileBrowser.row.Sources/")
        XCTAssertTrue(waitFor(tab.label == "Sources"))
        XCTAssertTrue(waitFor(columnBack.isHittable))
        snap("ipad-files-path")
        open("fileBrowser.row.Sources/App.swift")
        XCTAssertTrue(waitFor(tab.label == "App.swift"))
        XCTAssertTrue(waitFor(more.isEnabled && more.isHittable), "A file's buttons are behind the header's …")
        XCTAssertFalse(app.buttons["fullScreen.code.close"].exists)
        more.tap()
        XCTAssertTrue(app.buttons["Share"].firstMatch.waitUntilExists(timeout: 5))
        snap("ipad-file-menu")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.2)).tap()
        XCTAssertTrue(waitFor(columnBack.isHittable))
        columnBack.tap()
        XCTAssertTrue(waitFor(tab.label == "Sources"))
        columnBack.tap()
        XCTAssertTrue(waitFor(tab.label == "Files"))
        XCTAssertTrue(waitFor(!columnBack.exists))
        assertRunning()
    }

    private func snap(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(uprightScreenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let directory = ProcessInfo.processInfo.environment["OPPI_TABS_SHOTS"] ?? "/tmp/one-row/shots"
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try? shot.uprightPNG.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"), options: .atomic)
    }
}
