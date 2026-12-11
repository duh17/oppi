import XCTest

/// The SSH terminal's bottom bar, customized from Settings and used in the
/// terminal (`SCREENSHOT_SCREEN=ssh-terminal`: the real terminal over an
/// in-memory host, which echoes every byte it receives into the readout
/// `sshTerminal.preview.sent`). Bottom Bar is one list; a custom key made there
/// is a button on the bar, and a tap on it writes its bytes to the host.
///
/// With `OPPI_BAR_SHOTS` set (pass `TEST_RUNNER_OPPI_BAR_SHOTS=<dir>` to
/// xcodebuild), each screenshot is also written there as a PNG.
@MainActor
final class SSHTerminalBottomBarUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!
    static var reusesLaunch: Bool { true }

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("SSH terminal bar tests are simulator-only")
#endif
        continueAfterFailure = false
        // The simulator keeps the orientation an earlier suite left. On an iPad left in
        // landscape the app-wide swipes below do not scroll the Customize and Rex sheets:
        // three of these tests failed every nightly iPad run that followed such a suite.
        XCUIDevice.shared.orientation = .portrait
    }

    private func launch(screen: String) {
        launchPreview(screen: screen, colorScheme: "dark", ready: nil)
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
    }

    /// A row's menu item: a long press draws it as a button, a swipe's menu as a
    /// menu item, and the two report differently.
    private func menuItem(_ title: String, timeout: TimeInterval = 5) -> XCUIElement {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            for candidate in [app.buttons[title], app.menuItems[title]] where candidate.exists { return candidate }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return app.buttons[title]
    }

    private func attachScreenshot(_ name: String) {
        let shot = app.screenshot()
        let attachment = XCTAttachment(uprightScreenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let directory = ProcessInfo.processInfo.environment["OPPI_BAR_SHOTS"] {
            try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            try? shot.uprightPNG.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
        }
    }

    private func waitFor(_ condition: @autoclosure () -> Bool, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return condition()
    }

    /// Swipes up, a bounded number of times, until `found` says the row is loaded:
    /// a list only has the cells near its visible part.
    private func scroll(until found: () -> Bool) {
        var swipes = 0
        while !found(), swipes < 6 {
            app.swipeUp()
            swipes += 1
        }
    }

    private func reveal(_ element: XCUIElement) {
        scroll { element.exists && element.isHittable }
    }

    /// Scrolls the Customize sheet back up until `element` shows. Only while it
    /// is not there: a swipe down on a list already at its top closes the sheet.
    private func scrollBack(to element: XCUIElement) {
        var swipes = 0
        while !(element.exists && element.isHittable), swipes < 6 {
            app.swipeDown()
            swipes += 1
        }
    }

    /// Done closes Customize, a sheet over the terminal.
    private func closeBottomBarSettings() {
        let done = app.buttons["barCustomize.done"]
        XCTAssertTrue(done.waitUntilExists(timeout: 5), "Customize has no Done")
        done.tap()
        XCTAssertTrue(element("settings.sshTerminal.bar.list").waitUntilGone(timeout: 5), "Done did not close Customize")
    }

    private var customButtons: XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "sshTerminal.bar.custom."))
    }

    private func openBottomBarSettings() {
        let more = app.buttons["sshTerminal.more"]
        XCTAssertTrue(more.waitUntilExists(timeout: 10), "The terminal's … button did not appear")
        more.tap()
        let customize = app.buttons["sshTerminal.menu.customize"]
        XCTAssertTrue(customize.waitUntilExists(timeout: 5), "The … menu did not open")
        customize.tap()
        XCTAssertTrue(element("settings.sshTerminal.bar.list").waitUntilExists(timeout: 5), "Bottom Bar did not open")
    }

    /// Adds ⌃D named EOF for every program, from the list's Add Custom Key….
    private func addEOFKey() {
        let add = app.buttons["settings.sshTerminal.bar.addKey"]
        reveal(add)
        XCTAssertTrue(add.exists, "Add Custom Key… is not in the list")
        add.tap()
        let name = app.textFields["settings.sshTerminal.bar.key.name"]
        XCTAssertTrue(name.waitUntilExists(timeout: 5), "The add screen did not open")
        let save = app.buttons["settings.sshTerminal.bar.key.save"]
        XCTAssertFalse(save.isEnabled, "Save waits for a key the terminal can send")
        name.tap()
        name.typeText("EOF")
        let control = app.buttons["settings.sshTerminal.bar.key.control"]
        control.tap()
        let key = app.textFields["settings.sshTerminal.bar.key.key"]
        key.tap()
        key.typeText("d")
        let preview = element("settings.sshTerminal.bar.key.preview")
        XCTAssertTrue(
            waitFor(preview.label.contains("\u{2303}D")),
            "The preview must show the combination: \(preview.label)"
        )
        XCTAssertTrue(save.isEnabled, "A valid combination enables Save")
        attachScreenshot("add-key")
        save.tap()
    }

    /// Dictate over a scripted recogniser (`ssh-terminal-dictation`, a shell
    /// that asked for bracketed paste): nothing reaches the host while the take
    /// listens, the bubble grows with live words, Stop shows the final text and
    /// Insert / Send / Copy actions, and Insert pastes once bracketed with no
    /// Return and collapses the bubble.
    ///
    /// With `OPPI_DICTATION_SHOTS` set (pass `TEST_RUNNER_OPPI_DICTATION_SHOTS=<dir>`),
    /// a frame every half second of the take is written there as a PNG.
    func testDictateGrowsBubbleThenPastesOnceOnInsert() {
        launch(screen: "ssh-terminal-dictation")
        let dictate = element("sshTerminal.bar.dictate")
        XCTAssertTrue(dictate.waitUntilExists(timeout: 10))
        let sent = app.staticTexts["sshTerminal.preview.sent"]
        XCTAssertTrue(sent.waitUntilExists(timeout: 5))
        let shots = ProcessInfo.processInfo.environment["OPPI_DICTATION_SHOTS"]
        var frame = 0
        func shoot() {
            guard let shots else { return }
            try? FileManager.default.createDirectory(atPath: shots, withIntermediateDirectories: true)
            let path = URL(fileURLWithPath: shots).appendingPathComponent(String(format: "frame-%03d.png", frame))
            try? app.screenshot().uprightPNG.write(to: path)
            frame += 1
        }
        shoot()
        dictate.tap()

        let tail = element("sshTerminal.dictationTail")
        XCTAssertTrue(tail.waitUntilExists(timeout: 5), "the dictation bubble appears at take start")
        let bubbleText = element("sshTerminal.dictation.text")
        XCTAssertTrue(bubbleText.waitUntilExists(timeout: 5), "the bubble text element appears")
        let deadline = Date().addingTimeInterval(14)
        while Date() < deadline, !(bubbleText.exists && bubbleText.label.hasSuffix("adding retries")) {
            shoot()
            XCTAssertEqual(sent.label, "none", "nothing reaches the PTY while dictating: \(sent.label)")
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        XCTAssertTrue(bubbleText.label.hasSuffix("adding retries"), "the whole live take stays in the bubble: \(bubbleText.label)")
        XCTAssertEqual(sent.label, "none", "still nothing sent to PTY before Stop")
        attachScreenshot("dictation-listening")

        dictate.tap()
        let insert = app.buttons["sshTerminal.dictation.insert"]
        let send = app.buttons["sshTerminal.dictation.send"]
        let copy = app.buttons["sshTerminal.dictation.copy"]
        XCTAssertTrue(insert.waitUntilExists(timeout: 5), "Insert appears after Stop")
        XCTAssertTrue(send.exists, "Send appears after Stop")
        XCTAssertTrue(copy.exists, "Copy appears after Stop")
        XCTAssertTrue(waitFor(dictate.label == "Dictate"))
        XCTAssertEqual(sent.label, "none", "Stop alone sends nothing to the PTY")
        shoot()
        attachScreenshot("dictation-stopped")

        insert.tap()
        XCTAssertTrue(tail.waitUntilGone(timeout: 5), "bubble collapses after Insert")
        let bracketedStart = "1B 5B 32 30 30 7E"
        let bracketedEnd = "1B 5B 32 30 31 7E"
        XCTAssertTrue(waitFor(sent.label.hasPrefix(bracketedStart) && sent.label.hasSuffix(bracketedEnd)),
                      "Insert sends one bracketed paste: \(sent.label)")
        let bytes = sent.label.split(separator: " ")
        XCTAssertFalse(bytes.contains("7F") || bytes.contains("08") || bytes.contains("0D") || bytes.contains("0A"),
                       "no backspace and no Return: \(sent.label)")
        assertRunning()
    }

    func testACustomKeyMadeInBottomBarSettingsIsOnTheBarAndSendsItsKey() {
        launch(screen: "ssh-terminal")
        XCTAssertTrue(app.buttons["sshTerminal.more"].waitUntilExists(timeout: 10))
        attachScreenshot("bar-few-buttons")
        openBottomBarSettings()

        // One ordered list: no Middle and Right sections, one row per button,
        // Program Shortcuts among them.
        XCTAssertFalse(app.staticTexts["Middle"].exists)
        XCTAssertFalse(app.staticTexts["Right"].exists)
        for id in ["keyboard", "dictate", "attach", "escape", "programShortcuts", "paste", "browseFiles", "herdr"] {
            let row = element("settings.sshTerminal.bar.row.\(id)")
            scroll { row.exists }
            XCTAssertTrue(row.exists, "The list has no \(id) row")
        }
        // Back to the top for the screenshot.
        scrollBack(to: element("settings.sshTerminal.bar.row.keyboard"))
        attachScreenshot("settings-list")

        addEOFKey()
        let row = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings.sshTerminal.bar.row.key."))
        scroll { row.count == 1 }
        XCTAssertTrue(waitFor(row.count == 1), "The new key must be a row in the list")
        XCTAssertTrue(row.element(boundBy: 0).label.contains("EOF"))
        XCTAssertTrue(row.element(boundBy: 0).label.contains("\u{2303}D"))
        attachScreenshot("settings-list-with-key")

        // Back in the terminal the key is on the bar, drawn as its short name.
        closeBottomBarSettings()
        XCTAssertTrue(waitFor(customButtons.count == 1), "The custom key must be on the bar")
        let eof = customButtons.element(boundBy: 0)
        XCTAssertEqual(eof.label, "EOF", "VoiceOver says the name")
        let sent = app.staticTexts["sshTerminal.preview.sent"]
        XCTAssertTrue(sent.waitUntilExists(timeout: 5))
        XCTAssertEqual(sent.label, "none", "Nothing has been sent yet")
        attachScreenshot("bar-with-custom-key")

        eof.tap()
        XCTAssertTrue(waitFor(sent.label == "04"), "Tapping EOF must send ^D (0x04): \(sent.label)")
        eof.tap()
        XCTAssertTrue(waitFor(sent.label == "04 04"), "Each tap sends once: \(sent.label)")
        assertRunning()
    }

    /// Turning on more of the list fills the pill from its centre, and what no
    /// longer fits goes to the … menu.
    func testManyButtonsFitTheWidthAndTheRestMoveIntoTheMenu() {
        launch(screen: "ssh-terminal")
        openBottomBarSettings()
        addEOFKey()
        // The list is scrolled to its end after adding; the switches are above.
        scrollBack(to: app.switches["settings.sshTerminal.bar.escape"])
        for id in ["escape", "interrupt", "tab", "up", "down", "enter", "programShortcuts", "paste"] {
            let toggle = app.switches["settings.sshTerminal.bar.\(id)"]
            reveal(toggle)
            XCTAssertTrue(toggle.exists, "No switch for \(id)")
            if (toggle.value as? String) != "1" { toggle.tap() }
        }
        // A bar that differs from the default offers Reset to Default.
        let reset = app.buttons["settings.sshTerminal.bar.reset"]
        reveal(reset)
        XCTAssertTrue(reset.exists, "A customized bar offers Reset to Default")
        attachScreenshot("customize-sheet")
        closeBottomBarSettings()
        let more = app.buttons["sshTerminal.more"]
        XCTAssertTrue(more.waitUntilExists(timeout: 5))
        XCTAssertTrue(app.buttons["sshTerminal.bar.keyboard"].waitUntilExists(timeout: 5))
        attachScreenshot("bar-many-buttons")

        // Everything drawn sits between Back and the right edge, and the pill is not wider than that room.
        let back = app.buttons["sshTerminal.back"].frame
        XCTAssertGreaterThan(app.buttons["sshTerminal.bar.keyboard"].frame.minX, back.maxX, "The pill must not cover Back")
        XCTAssertLessThanOrEqual(more.frame.maxX, app.frame.maxX)
        more.tap()
        XCTAssertTrue(app.buttons["sshTerminal.menu.customize"].waitUntilExists(timeout: 5))
        attachScreenshot("more-menu-overflow")
        assertRunning()
    }

    /// A Rex pane keeps its one Rex control in a pill of its own at the bottom
    /// right; the bar's pill sits between Back and it.
    func testRexPaneSwitcherHasItsOwnPillAtTheTrailingCorner() {
        launch(screen: "ssh-terminal-rex-panes")
        let switcher = app.buttons["sshTerminal.bar.rexPanes"]
        XCTAssertTrue(switcher.waitUntilExists(timeout: 15), "The pane switcher did not appear")
        let more = app.buttons["sshTerminal.more"]
        XCTAssertTrue(more.exists)
        XCTAssertGreaterThan(switcher.frame.minX, more.frame.maxX, "The switcher is past the bar's pill")
        XCTAssertGreaterThan(switcher.frame.minX, app.frame.width * 0.75, "The switcher sits at the trailing corner")
        XCTAssertGreaterThan(more.frame.minX, app.buttons["sshTerminal.back"].frame.maxX, "The pill clears Back")
        attachScreenshot("bar-rex-panes")

        // The icon says what the pane's program is doing: blocked (the second
        // pane), then resting (the third). The panel names this pane's status.
        let grid = element("sshTerminal.grid")
        grid.swipeLeft()
        XCTAssertTrue(waitFor((switcher.value as? String)?.hasPrefix("tail -f server.log, 2 of 3, Needs approval") == true), "The blocked pane speaks its status: \(switcher.value as? String ?? "nil")")
        attachScreenshot("rex-pill-blocked")
        switcher.tap()
        XCTAssertTrue(element("sshTerminal.rexPanel.thisPane").waitUntilExists(timeout: 5))
        XCTAssertFalse(app.cells.staticTexts["No program status reported."].exists, "This pane lists the blocked program's status")
        attachScreenshot("rex-panel-blocked")
        app.buttons["Done"].firstMatch.tap()
        grid.swipeLeft()
        XCTAssertTrue(waitFor((switcher.value as? String)?.hasPrefix("\u{2733} Fixing the build, 3 of 3") == true))
        attachScreenshot("rex-pill-idle")
        assertRunning()
    }

    /// A Rex pane's one Rex control: a tap opens the panel (this pane's status,
    /// the session's panes, the other sessions); a pane picked there is shown,
    /// and another session's pane is opened. The preview has no host to dial,
    /// so `sshTerminal.preview.opened` reads which pane the panel asked for.
    func testRexPanelSwitchesPaneAndOpensAnotherSession() {
        launch(screen: "ssh-terminal-rex-panes")
        let switcher = app.buttons["sshTerminal.bar.rexPanes"]
        XCTAssertTrue(switcher.waitUntilExists(timeout: 15), "The pane switcher did not appear")
        XCTAssertFalse(app.buttons["sshTerminal.programStatus"].exists, "A Rex pane has no separate status symbol")
        let pane = "\u{03C0} - oppi, 1 of 3"
        XCTAssertTrue(
            waitFor((switcher.value as? String).map { $0.hasPrefix(pane + ", ") } == true),
            "The icon speaks the program's status after the pane: \(switcher.value as? String ?? "nil")"
        )
        attachScreenshot("rex-pill-working")

        switcher.tap()
        XCTAssertTrue(element("sshTerminal.rexPanel.thisPane").waitUntilExists(timeout: 5), "A tap must open the Rex panel")
        XCTAssertTrue(element("sshTerminal.rexPanel.panes").exists)
        attachScreenshot("rex-panel")

        // A pane of this session is shown from the panel, and the panel closes.
        let logs = element("sshTerminal.rexPanel.pane.block:preview-logs")
        XCTAssertTrue(logs.waitUntilExists(timeout: 5))
        logs.tap()
        XCTAssertTrue(
            waitFor((switcher.value as? String)?.hasPrefix("tail -f server.log, 2 of 3") == true),
            "The panel must show the pane it was asked for: \(switcher.value as? String ?? "nil")"
        )
        XCTAssertFalse(element("sshTerminal.rexPanel.panes").exists, "Picking a pane closes the panel")

        // The host's sessions arrive after the panel opens: this terminal's,
        // and the two the host keeps beside it. The sheet opens half height, so
        // they are below its fold; the swipe only ever goes up, which leaves
        // the sheet up rather than dragging it away.
        switcher.tap()
        XCTAssertTrue(element("sshTerminal.rexPanel.thisPane").waitUntilExists(timeout: 5))
        let others = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "sshTerminal.rexPanel.session."))
        scroll { others.count == 3 }
        XCTAssertTrue(waitFor(others.count == 3, timeout: 10), "The panel must list the host's sessions, this one included")
        XCTAssertTrue(element("sshTerminal.rexPanel.otherSessions").exists)
        attachScreenshot("rex-panel-sessions")
        let dotfiles = others.containing(NSPredicate(format: "label CONTAINS %@", "dotfiles")).element(boundBy: 0)
        XCTAssertTrue(dotfiles.exists, "The dotfiles session is not in the panel")
        dotfiles.tap()
        let opened = app.staticTexts["sshTerminal.preview.opened"]
        XCTAssertTrue(waitFor(opened.label == "block:01a18a7e-911a-721b-a50b-14dfc0cc62cc"), "Opening a session opens the pane Rex types into there: \(opened.label)")
        assertRunning()
    }

    /// The Rex panel's rows act on Rex: a pane row names its program, folder,
    /// and place; a long press offers what a row can do; swiping one closes it,
    /// asking first only where a program would stop; another session is renamed
    /// from its own row, and the panel's rows follow Rex.
    func testRexPanelRowsCloseSplitRenameAndSwitch() {
        launch(screen: "ssh-terminal-rex-panes")
        let switcher = app.buttons["sshTerminal.bar.rexPanes"]
        XCTAssertTrue(switcher.waitUntilExists(timeout: 15), "The pane switcher did not appear")
        switcher.tap()
        XCTAssertTrue(element("sshTerminal.rexPanel.panes").waitUntilExists(timeout: 5), "A tap must open the Rex panel")

        // The rows tell themselves apart: place, program, and folder, with the
        // pane on screen checked.
        let pi = element("sshTerminal.rexPanel.pane.block:preview-pi")
        XCTAssertTrue(pi.waitUntilExists(timeout: 5), "The panel does not list the pane on screen")
        XCTAssertTrue(pi.label.hasPrefix("\u{03C0} - oppi"), "The row says the pane's own name: \(pi.label)")
        XCTAssertTrue(pi.label.contains("Pane 1 of 3"), "The row says its place in the strip: \(pi.label)")
        XCTAssertTrue(pi.label.contains("~/workspace/oppi"), "The row says where the pane works: \(pi.label)")
        XCTAssertTrue((pi.value as? String)?.contains("Current") == true, "The pane on screen is checked: \(String(describing: pi.value))")
        attachScreenshot("rex-panel-rows")

        // A long press offers what the row can do.
        pi.press(forDuration: 1.0)
        let interrupt = menuItem("Interrupt")
        XCTAssertTrue(interrupt.waitUntilExists(timeout: 5), "A long press must offer the row's actions")
        XCTAssertTrue(menuItem("New Pane to the Right").exists)
        XCTAssertTrue(menuItem("New Pane Below").exists)
        XCTAssertTrue(menuItem("Close Other Panes").exists)
        XCTAssertTrue(menuItem("Close Pane").exists)
        attachScreenshot("rex-panel-menu")
        // A pane split beside the one on screen becomes the pane shown, and the
        // panel closes for it.
        menuItem("New Pane to the Right").tap()
        let created = element("sshTerminal.rexPanel.pane.block:created-1")
        XCTAssertTrue(
            waitFor((switcher.value as? String)?.hasPrefix("new shell") == true, timeout: 10),
            "The split's pane is shown: \(switcher.value ?? "nil")"
        )

        // A pane the panel's own Rex read has not described yet asks first,
        // since what runs there is not known: a split's pane is the terminal's
        // until Rex reports it.
        switcher.tap()
        XCTAssertTrue(element("sshTerminal.rexPanel.panes").waitUntilExists(timeout: 5))
        XCTAssertTrue(created.waitUntilExists(timeout: 5), "The panel does not list the pane the split made")
        created.swipeLeft()
        let close = app.buttons["Close Pane"]
        XCTAssertTrue(close.waitUntilExists(timeout: 5), "A swipe must offer Close Pane")
        attachScreenshot("rex-panel-swipe")
        close.tap()
        let unread = app.alerts.firstMatch
        XCTAssertTrue(unread.waitUntilExists(timeout: 5), "A pane Rex has not described must ask first")
        XCTAssertTrue(unread.staticTexts["What runs here has not been read yet. Closing the pane ends it."].exists,
                      "The question says why")
        attachScreenshot("rex-panel-unread-confirm")
        unread.buttons["Close Pane"].firstMatch.tap()
        XCTAssertTrue(waitFor(!created.exists, timeout: 10), "The closed pane leaves the panel from Rex's own report")

        // A pane running a program asks first, and names it.
        pi.swipeLeft()
        XCTAssertTrue(app.buttons["Close Pane"].waitUntilExists(timeout: 5))
        app.buttons["Close Pane"].tap()
        let confirm = app.alerts["Close Pane \u{201C}\u{03C0} - oppi\u{201D}?"]
        XCTAssertTrue(confirm.waitUntilExists(timeout: 5), "Close Pane must ask first when a program would stop")
        XCTAssertTrue(confirm.staticTexts["pi is running in ~/workspace/oppi. Closing the pane ends it."].exists, "The question names what stops")
        attachScreenshot("rex-panel-close-confirm")
        confirm.buttons["Cancel"].tap()
        XCTAssertTrue(confirm.waitUntilGone(timeout: 5))
        XCTAssertTrue(pi.exists, "Cancel leaves the pane")

        // Another session is renamed from its own row, and the row follows Rex.
        let sessions = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "sshTerminal.rexPanel.session."))
        scroll { sessions.count == 3 }
        XCTAssertTrue(waitFor(sessions.count == 3, timeout: 10), "The panel does not list the host's sessions")
        let dotfiles = sessions.containing(NSPredicate(format: "label CONTAINS %@", "dotfiles")).element(boundBy: 0)
        XCTAssertTrue(dotfiles.exists, "The dotfiles session is not in the panel")
        // By its own id from here: the row is asked for by name below, and the
        // name is the thing that changes.
        let dotfilesID = dotfiles.identifier
        func row() -> XCUIElement { app.cells[dotfilesID] }
        func rename(to name: String) {
            row().swipeLeft()
            XCTAssertTrue(app.buttons["Rename"].waitUntilExists(timeout: 5), "A session's swipe offers Rename")
            menuItem("Rename").tap()
            let field = app.textFields["sshTerminal.rexPanel.renameSession.field"]
            XCTAssertTrue(field.waitUntilExists(timeout: 5), "Rename must ask for a name")
            field.tap()
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: name.count + 4) + name)
            let confirm = app.alerts["Rename Session"].buttons["sshTerminal.rexPanel.renameSession.confirm"].firstMatch
            XCTAssertTrue(waitUntilAboveTheKeyboard(confirm), "The rename alert must settle above the keyboard")
            confirm.tap()
        }
        rename(to: "config")
        XCTAssertTrue(waitFor(row().label.hasPrefix("config")), "The row must take the new name from Rex: \(row().label)")
        attachScreenshot("rex-panel-renamed")

        // The session gets its own name back: this launch is shared with the
        // tests that follow, and they look for dotfiles.
        rename(to: "dotfiles")
        XCTAssertTrue(waitFor(row().label.hasPrefix("dotfiles")), "The session must get its name back: \(row().label)")

        // A tap on this terminal's own session row opens its opening pane, and
        // the row is where the scroll above has already arrived.
        let mine = element("sshTerminal.rexPanel.session.session:preview")
        XCTAssertTrue(mine.waitUntilExists(timeout: 5), "The panel does not list this terminal's own session")
        XCTAssertTrue((mine.value as? String)?.contains("Current") == true, "This session's row is the one checked: \(String(describing: mine.value))")
        mine.tap()
        XCTAssertTrue(
            waitFor((switcher.value as? String)?.hasPrefix("\u{03C0} - oppi, 1 of 3") == true),
            "The panel must show the pane the session opens on: \(switcher.value ?? "nil")"
        )
        XCTAssertFalse(element("sshTerminal.rexPanel.panes").exists, "Picking a row closes the panel")
        assertRunning()
    }

    /// Bottom Bar settings, opened from a Rex pane, choose the panel's sections;
    /// a section turned off is gone from the panel.
    func testRexPanelSectionsFollowBottomBarSettings() {
        launch(screen: "ssh-terminal-rex-panes")
        openBottomBarSettings()
        let others = app.switches["settings.sshTerminal.bar.rexPanel.otherSessions"]
        reveal(others)
        XCTAssertTrue(others.exists, "No Rex panel choices in Bottom Bar")
        attachScreenshot("rex-settings")
        others.tap()
        closeBottomBarSettings()
        let switcher = app.buttons["sshTerminal.bar.rexPanes"]
        XCTAssertTrue(switcher.waitUntilExists(timeout: 10))
        switcher.tap()
        XCTAssertTrue(element("sshTerminal.rexPanel.panes").waitUntilExists(timeout: 5))
        scroll { element("sshTerminal.rexPanel.newPane").exists }
        XCTAssertFalse(element("sshTerminal.rexPanel.otherSessions").exists, "Other Sessions was turned off")
        assertRunning()
    }

    /// With the terminal keyboard up, the bar rides the keyboard bar under the
    /// same identifiers: Attach and … are in reach, Customize Bar… opens from
    /// there and the keyboard comes back after it, a custom key made there sends
    /// from the keyboard bar, and after ⌄ the same ids are on the pill.
    func testWithTheKeyboardUpTheKeyboardBarCarriesTheBar() {
        launch(screen: "ssh-terminal")
        let typeInTerminal = app.buttons["sshTerminal.bar.keyboard"]
        XCTAssertTrue(typeInTerminal.waitUntilExists(timeout: 10))
        typeInTerminal.tap()
        let hide = app.buttons["sshTerminal.hideKeyboard"]
        XCTAssertTrue(hide.waitUntilExists(timeout: 5), "The terminal keyboard did not come up")
        let escape = app.buttons["sshTerminal.escape"]
        let attach = app.buttons["sshTerminal.bar.attach"]
        let more = app.buttons["sshTerminal.more"]
        XCTAssertTrue(attach.waitUntilExists(timeout: 5), "Attach must ride the keyboard bar")
        XCTAssertTrue(attach.isHittable)
        XCTAssertGreaterThan(attach.frame.minY, escape.frame.maxY, "Attach sits in the keyboard bar's second row")
        XCTAssertTrue(more.isHittable)
        XCTAssertLessThan(more.frame.midY, hide.frame.midY, "… sits above ⌄")
        XCTAssertEqual(more.frame.midX, hide.frame.midX, accuracy: 2, "… shares ⌄'s dock")
        XCTAssertFalse(app.buttons["sshTerminal.bar.keyboard"].exists, "Type in Terminal is not repeated on the keyboard")
        let back = app.buttons["sshTerminal.back"]
        if app.windows.firstMatch.horizontalSizeClass == .regular {
            XCTAssertTrue(back.isHittable, "Back has a dock on regular width")
            XCTAssertGreaterThan(back.frame.minY, escape.frame.minY - 50, "Back is in the keyboard bar")
        } else {
            XCTAssertFalse(back.exists, "Compact width has no Back on the keyboard bar")
        }
        attachScreenshot("keyboard-bar")

        // Customize Bar… from the keyboard bar's …; the keyboard comes back after it.
        openBottomBarSettings()
        addEOFKey()
        closeBottomBarSettings()
        XCTAssertTrue(hide.waitUntilExists(timeout: 5), "The keyboard must come back after Customize")
        // iPad mini has room for it; an iPhone's two slots go to Dictate and
        // Attach, so it is in the keyboard bar's … menu, two taps away.
        let sent = app.staticTexts["sshTerminal.preview.sent"]
        if app.windows.firstMatch.horizontalSizeClass == .regular {
            XCTAssertTrue(waitFor(self.customButtons.count == 1), "The new key must be on the keyboard bar")
            let eof = customButtons.element(boundBy: 0)
            XCTAssertGreaterThan(eof.frame.minY, escape.frame.maxY)
            eof.tap()
        } else {
            XCTAssertEqual(customButtons.count, 0, "No room for the key on a phone's keyboard bar")
            more.tap()
            let item = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "sshTerminal.menu.custom.")).firstMatch
            XCTAssertTrue(item.waitUntilExists(timeout: 5), "The key is in the keyboard bar's … menu")
            item.tap()
        }
        XCTAssertTrue(waitFor(sent.label.hasSuffix("04")), "EOF on the keyboard bar must send ^D: \(sent.label)")
        XCTAssertTrue(hide.exists, "Sending a key keeps the keyboard up")
        attachScreenshot("keyboard-bar-with-key")

        // Keyboard down: the same ids answer on the pill.
        hide.tap()
        XCTAssertTrue(hide.waitUntilGone(timeout: 5))
        XCTAssertFalse(escape.exists, "The keyboard bar went with the keyboard")
        XCTAssertTrue(waitFor(attach.isHittable), "Attach is on the pill again")
        XCTAssertTrue(app.buttons["sshTerminal.bar.keyboard"].waitUntilExists(timeout: 5))
        XCTAssertTrue(more.isHittable)
        XCTAssertTrue(back.isHittable)
        assertRunning()
    }

    /// A comment bubble's dictation suppresses the bubble's keyboard, not the
    /// terminal bar's place: the bar stays at the bottom edge where the
    /// keyboard-down terminal leaves it, and iPadOS's input accessory bar (its
    /// Dictate control with it) does not stay behind the bubble. With the
    /// comment staged, the bar's Paste is its icon and its VoiceOver name, with
    /// no title to wrap under the icon.
    func testTheCommentBubbleLeavesTheBarInPlaceAndPasteIsTheIconAlone() {
        launch(screen: "ssh-terminal-dictation")
        let more = app.buttons["sshTerminal.more"]
        XCTAssertTrue(more.waitUntilExists(timeout: 10), "The terminal's bar did not appear")
        let restingBar = more.frame
        attachScreenshot("comment-bar-before")

        // A held word offers Comment, and Comment opens the bubble. The
        // preview draws its shell after the bar is up, so let the first rows
        // land before holding one.
        let grid = element("sshTerminal.grid")
        XCTAssertTrue(grid.waitUntilExists(timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        grid.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.012)).press(forDuration: 1.2)
        let comment = heldMenuItem("Comment")
        XCTAssertNotNil(comment, "A held word offered no Comment")
        comment?.tap()
        let composer = element("review-comment.inline-composer")
        XCTAssertTrue(composer.waitUntilExists(timeout: 5), "Comment did not open the bubble")
        let field = app.textViews["review-comment.inline-input"]
        XCTAssertTrue(field.waitUntilExists(timeout: 5), "The bubble has no comment field")

        // The bubble's mic suppresses the keyboard while the take listens. The
        // terminal's bar must keep the place it had with the keyboard down, and
        // the system's input accessory bar (its Dictate control with it) must
        // not stay at the bottom of the screen behind the bubble.
        let voice = app.buttons["review-comment.inline-voice"]
        XCTAssertTrue(voice.waitUntilExists(timeout: 5), "The bubble has no mic")
        voice.tap()
        XCTAssertTrue(waitFor(voice.label == "Stop recording"), "Dictation did not start: \(voice.label)")
        XCTAssertTrue(waitFor(app.keyboards.count == 0, timeout: 3), "The keyboard must be down while it listens")
        XCTAssertTrue(waitFor((field.value as? String)?.isEmpty == false), "No word reached the field: \(String(describing: field.value))")
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))

        let dictatedBar = more.exists ? more.frame : .null
        let micControls = app.buttons.matching(
            NSPredicate(format: "identifier IN %@", ["sshTerminal.bar.dictate", "review-comment.inline-voice", "dictation"])
        )
        let micCount = micControls.count
        attachScreenshot("comment-bar-open")

        // Stop the take, then stage the comment from the bubble.
        voice.tap()
        XCTAssertTrue(waitFor(voice.label != "Stop recording"), "The take did not stop")
        let save = app.buttons["review-comment.inline-save"]
        XCTAssertTrue(waitFor(save.isEnabled), "The take left no comment to save")
        save.tap()
        XCTAssertTrue(composer.waitUntilGone(timeout: 10), "Saving did not close the bubble")
        let paste = app.buttons["sshTerminal.comments.send"]
        XCTAssertTrue(paste.waitUntilExists(timeout: 5), "The bar has no Paste for the staged comment")
        let pasteTitle = paste.title
        let pasteTexts = paste.staticTexts.count
        let pasteLabel = paste.label
        attachScreenshot("comment-bar-paste")

        XCTAssertFalse(dictatedBar.isNull, "The bar left the screen while the bubble dictated")
        guard !dictatedBar.isNull else { return }
        XCTAssertEqual(
            dictatedBar.minY, restingBar.minY, accuracy: 1,
            "The comment bubble's keyboard accessory moved the bar from \(restingBar) to \(dictatedBar)"
        )
        XCTAssertEqual(micCount, 2, "The screen has a mic control of its own")
        XCTAssertEqual(pasteTitle, "", "The Paste pill draws a title")
        XCTAssertEqual(pasteTexts, 0, "The Paste pill draws text under its icon")
        XCTAssertEqual(pasteLabel, "Paste Comments", "VoiceOver still names what Paste does")
        assertRunning()
    }

    /// Dictate Comment from a held word's menu while the terminal keyboard is up:
    /// the bubble dictates with no keyboard on screen, so no key tap can reach
    /// the live shell while the take listens.
    func testDictateCommentTakesTheKeyboardFromTheTerminal() {
        launch(screen: "ssh-terminal-dictation")
        let typeInTerminal = app.buttons["sshTerminal.bar.keyboard"]
        XCTAssertTrue(typeInTerminal.waitUntilExists(timeout: 10))
        typeInTerminal.tap()
        let hide = app.buttons["sshTerminal.hideKeyboard"]
        XCTAssertTrue(hide.waitUntilExists(timeout: 5), "The terminal keyboard did not come up")

        let grid = element("sshTerminal.grid")
        XCTAssertTrue(grid.waitUntilExists(timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        grid.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.012)).press(forDuration: 1.2)
        let dictate = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ OR label == %@", "review-comment.dictate", "Dictate Comment")
        ).firstMatch
        XCTAssertTrue(dictate.waitUntilExists(timeout: 5), "A held word offered no Dictate Comment")
        dictate.tap()
        let composer = element("review-comment.inline-composer")
        XCTAssertTrue(composer.waitUntilExists(timeout: 5), "Dictate Comment did not open the bubble")
        let voice = app.buttons["review-comment.inline-voice"]
        XCTAssertTrue(waitFor(voice.label == "Stop recording"), "Dictation did not start: \(voice.label)")
        attachScreenshot("dictate-comment-from-keyboard")

        XCTAssertTrue(hide.waitUntilGone(timeout: 3), "The terminal kept its keyboard bar while the bubble dictates")
        XCTAssertTrue(waitFor(app.keyboards.count == 0, timeout: 3), "A keyboard stayed up while the bubble dictates")

        voice.tap()
        XCTAssertTrue(waitFor(voice.label != "Stop recording"), "The take did not stop")
        app.buttons["review-comment.inline-dismiss"].tap()
        assertRunning()
    }

    /// A hold menu's item: the edit menu reports it as a button, a menu item,
    /// or a static text depending on the surface.
    private func heldMenuItem(_ title: String, timeout: TimeInterval = 5) -> XCUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            for item in [app.buttons[title], app.menuItems[title], app.staticTexts[title]] where item.exists {
                return item
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return nil
    }

    private func assertRunning(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(app.state, .runningForeground, "The app must still be running", file: file, line: line)
    }
}
