import XCTest

/// Opens every modal the router presents for the app root, workspaces, quick
/// session, Now Playing, and the SSH terminal, on the real
/// presenters with fixture services (`SCREENSHOT_SCREEN=router-modal-sites`
/// and the existing settings, workspace, and terminal previews). Each modal
/// closes through its own control and, for sheets, by swipe-down; a modal
/// that edits something shows the result on its presenter. A screen that lost
/// the app environment crashes on its first required service read, so every
/// step checks the app is still running.
@MainActor
final class RouterModalSitesUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!
    // No launch reuse (`PreviewUITestCase.reusesLaunch`) yet. In a random-order
    // iPhone run, testWorkspaceCreateIconPickerSavesIntoTheForm ran in the process
    // testNowPlayingPlayerOpensFromTheInboxAndGoesBack had used, tapped the icon
    // row, and no picker opened. The pair passed in three reruns; until that leak
    // is found, every test here launches fresh.

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Router modal site tests are simulator-only")
#endif
        continueAfterFailure = false
    }

    // MARK: App root

    /// The dialog blocks swipe-down until it is answered; Cancel answers it.
    func testExtensionDialogIgnoresSwipeAndCancelReachesTheConnection() {
        launchSite("root")
        app.buttons["routerModalSites.dialog"].tap()
        let dialog = app.navigationBars["Pick a Plan"]
        XCTAssertTrue(dialog.waitUntilExists(timeout: 5), "Extension dialog did not open in a navigation bar")
        attachScreenshot("extension-dialog")
        assertRunning()

        dragToBottom(dialog)
        hold()
        XCTAssertTrue(dialog.waitUntilExists(timeout: 2), "Swipe-down must not dismiss an unanswered dialog")

        app.buttons["extension.dialog.cancel"].tap()
        XCTAssertTrue(dialog.waitUntilGone(timeout: 5), "Cancel must close the dialog")
        XCTAssertEqual(label("routerModalSites.lastResponse"), "cancelled")
        assertRunning()
    }

    func testNoticeClosesByDoneAndBySwipe() {
        launchSite("root")
        let notice = app.navigationBars["Notice"]
        for closesBySwipe in [false, true] {
            app.buttons["routerModalSites.notice"].tap()
            XCTAssertTrue(notice.waitUntilExists(timeout: 5), "Notice did not open in a navigation bar")
            if closesBySwipe {
                dragToBottom(notice)
            } else {
                attachScreenshot("notice")
                app.buttons["Done"].firstMatch.tap()
            }
            XCTAssertTrue(notice.waitUntilGone(timeout: 5), "Notice must close")
            XCTAssertTrue(waitFor(self.label("routerModalSites.noticeState") == "Notice cleared"))
            assertRunning()
        }
    }

    /// Full screen covers the root, so Continue closes the screen itself and
    /// the cleared flag lets it open again.
    func testWhatsNewContinueClosesAndReopens() {
        launchSite("root")
        for _ in 0..<2 {
            app.buttons["routerModalSites.whatsNew"].tap()
            let done = app.buttons["whatsNew.done"]
            XCTAssertTrue(done.waitUntilExists(timeout: 5), "What's New did not open")
            done.tap()
            XCTAssertTrue(done.waitUntilGone(timeout: 5), "Continue must close What's New")
            XCTAssertTrue(waitFor(self.label("routerModalSites.whatsNewState") == "What's New cleared"))
            assertRunning()
        }
    }

    func testNowPlayingPlayerOpensFromTheInboxAndGoesBack() {
        launchSite("inbox-now-playing")
        openNowPlayingAndGoBackTwice()
    }

    func testNowPlayingPlayerOpensFromAWorkspaceAndGoesBack() {
        launchSite("workspace-now-playing")
        openNowPlayingAndGoBackTwice()
    }

    // MARK: Quick session

    func testQuickSessionPickerPopoversSelectIntoTheSheet() {
        launchSite("quick-session")
        let workspacePicker = app.buttons["quickSession.workspacePicker"]
        XCTAssertTrue(workspacePicker.waitUntilExists(timeout: 10), "Quick session did not appear")

        workspacePicker.tap()
        let kypu = app.buttons["quickSession.workspace.kypu"]
        XCTAssertTrue(kypu.waitUntilExists(timeout: 5), "Workspace popover did not open")
        attachScreenshot("quick-session-workspace-popover")
        kypu.tap()
        XCTAssertTrue(kypu.waitUntilGone(timeout: 5), "Choosing a workspace must close the popover")
        XCTAssertTrue(waitFor(workspacePicker.label.contains("kypu")), "Workspace pill: \(workspacePicker.label)")

        workspacePicker.tap()
        let oppi = app.buttons["quickSession.workspace.oppi"]
        XCTAssertTrue(oppi.waitUntilExists(timeout: 5), "Workspace popover did not reopen")
        oppi.tap()
        XCTAssertTrue(waitFor(workspacePicker.label.contains("oppi")), "Workspace pill: \(workspacePicker.label)")
        assertRunning()

        let worktreePicker = app.buttons["quickSession.worktreePicker"]
        XCTAssertTrue(worktreePicker.waitUntilExists(timeout: 5), "Two worktrees must show the worktree pill")
        worktreePicker.tap()
        let routerFix = app.buttons["quickSession.worktree.router-fix"]
        XCTAssertTrue(routerFix.waitUntilExists(timeout: 5), "Worktree popover did not open")
        routerFix.tap()
        XCTAssertTrue(routerFix.waitUntilGone(timeout: 5), "Choosing a worktree must close the popover")
        XCTAssertTrue(waitFor(worktreePicker.label.contains("router-fix")), "Worktree pill: \(worktreePicker.label)")
        assertRunning()

        let agentPicker = app.buttons["quickSession.agentPicker"]
        agentPicker.tap()
        let reviewer = app.buttons["quickSession.agent.reviewer"]
        XCTAssertTrue(reviewer.waitUntilExists(timeout: 5), "Agent popover did not open")
        attachScreenshot("quick-session-agent-popover")
        reviewer.tap()
        XCTAssertTrue(reviewer.waitUntilGone(timeout: 5), "Choosing an Agent must close the popover")
        XCTAssertTrue(waitFor(agentPicker.label.contains("Reviewer")), "Agent pill: \(agentPicker.label)")

        // A tap outside closes a popover without choosing.
        agentPicker.tap()
        let pi = app.buttons["quickSession.agent.pi"]
        XCTAssertTrue(pi.waitUntilExists(timeout: 5), "Agent popover did not reopen")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        XCTAssertTrue(pi.waitUntilGone(timeout: 5), "A tap outside must close the popover")
        XCTAssertTrue(agentPicker.label.contains("Reviewer"))
        assertRunning()
    }

    /// Quick Session's thinking list shows the levels in the chat composer's
    /// order whichever way UIKit opens the menu.
    func testQuickSessionThinkingListRunsMaxToLow() {
        launchSite("quick-session")
        let thinking = app.buttons["session.toolbar.thinking"]
        XCTAssertTrue(thinking.waitUntilExists(timeout: 10), "Quick session did not appear")
        let input = app.textViews["chat.input"]
        input.tap()
        thinking.tap()
        assertThinkingOptionsRunMaxToLow()
        attachScreenshot("quick-session-thinking-list")
        XCTAssertFalse(
            app.buttons["session.toolbar.thinking.saveDefault"].exists,
            "Quick Session never offers Save as Default"
        )
        assertRunning()
    }

    /// A failed default save shows its alert while a search is active: the
    /// picker is already presenting the search controller then, and an alert
    /// presented from the picker itself is dropped.
    func testModelPickerDefaultSaveFailureAlertShowsWhileSearching() {
        launchSite("quick-session")
        let model = app.buttons["session.toolbar.model"]
        XCTAssertTrue(model.waitUntilExists(timeout: 10), "Quick session did not appear")
        model.tap()
        XCTAssertTrue(app.navigationBars["Models"].waitUntilExists(timeout: 5), "Model picker did not open")

        let alert = app.alerts["Couldn't Set Default Model"]
        let search = app.searchFields["Search models…"]
        search.tap()
        search.typeText("steady")
        let star = app.buttons["model.picker.star.fixture/fixture-steady"]
        hold()
        XCTAssertTrue(star.waitUntilExists(timeout: 5), "The search must keep the matching model")
        star.tap()
        XCTAssertTrue(alert.waitUntilExists(timeout: 5), "The failed save must show its alert over the active search")
        attachScreenshot("model-picker-default-failure-alert")
        alert.buttons["OK"].tap()
        XCTAssertTrue(alert.waitUntilGone(timeout: 5), "OK must dismiss the alert")
        hold()
        XCTAssertTrue(app.navigationBars["Models"].exists, "The picker stays open after a failed save")
        assertRunning()
    }

    func testQuickSessionModelSheetAndExpandedComposerReachTheSheet() {
        launchSite("quick-session")
        let model = app.buttons["session.toolbar.model"]
        XCTAssertTrue(model.waitUntilExists(timeout: 10), "Quick session did not appear")

        model.tap()
        let models = app.navigationBars["Models"]
        XCTAssertTrue(models.waitUntilExists(timeout: 5), "Model picker did not open")
        let steady = app.buttons.matching(NSPredicate(format: "identifier ENDSWITH %@", "fixture-steady")).firstMatch
        XCTAssertTrue(steady.waitUntilExists(timeout: 5), "Stub models did not load")
        attachScreenshot("quick-session-model-sheet")
        steady.tap()
        XCTAssertTrue(models.waitUntilGone(timeout: 5), "Choosing a model must close the picker")
        XCTAssertTrue(waitFor(self.text(of: model).contains("fixture-steady")), "Model pill: \(text(of: model))")

        model.tap()
        XCTAssertTrue(models.waitUntilExists(timeout: 5), "Model picker did not reopen")
        // A sheet closes with a swipe down; a popover (regular width) has Cancel.
        if app.windows.firstMatch.horizontalSizeClass == .compact {
            dragToBottom(models)
        } else {
            cancelButton.tap()
        }
        XCTAssertTrue(models.waitUntilGone(timeout: 5), "The picker must close")
        assertRunning()

        // Expand shows once the draft fills the inline budget.
        let inline = app.textViews["chat.input"]
        inline.tap()
        inline.typeText("one\ntwo\nthree\nfour\nfive\nsix")
        let expand = app.buttons["chat.expand"]
        XCTAssertTrue(expand.waitUntilExists(timeout: 5), "A long draft must show Expand")
        expand.tap()
        let editor = app.textViews["expanded.composer.editor"]
        XCTAssertTrue(editor.waitUntilExists(timeout: 5), "Expanded composer did not open")
        XCTAssertTrue((editor.value as? String)?.contains("six") == true, "The expanded composer must show the draft")
        attachScreenshot("quick-session-expanded-composer")
        editor.tap()
        editor.typeText(" from expanded")
        app.buttons["expanded.composer.cancel"].tap()
        XCTAssertTrue(editor.waitUntilGone(timeout: 5), "Cancel must close the expanded composer")
        XCTAssertTrue(
            waitFor((inline.value as? String)?.contains("from expanded") == true),
            "The expanded edit must reach the quick session: \(inline.value as? String ?? "nil")"
        )
        assertRunning()
    }

    // MARK: Workspaces

    func testWorkspaceCreateIconPickerSavesIntoTheForm() {
        launch(screen: "settings-sweep", environment: ["SCREENSHOT_SWEEP_PAGE": "workspace-create-configure"])
        pickIconAndSave(row: app.buttons["workspace.create.icon"])
    }

    func testWorkspaceCreateWithOppiOpensTheGuidedComposerAboveTheForm() {
        launch(screen: "settings-sweep", environment: ["SCREENSHOT_SWEEP_PAGE": "workspace-create"])
        let row = app.buttons["workspace.create.createWithOppi"]
        XCTAssertTrue(row.waitUntilExists(timeout: 10), "Create with Oppi row did not appear")
        row.tap()
        XCTAssertTrue(
            app.navigationBars["Create Workspace"].waitUntilExists(timeout: 5),
            "Create with Oppi must open the guided composer titled Create Workspace"
        )
        attachScreenshot("workspace-create-guided-composer")

        // The server has no workspace, and the composer still takes the request.
        let input = app.textViews["chat.input"]
        XCTAssertTrue(input.waitUntilExists(timeout: 10), "The guided composer's input did not appear")
        let send = app.buttons["chat.send"]
        XCTAssertFalse(send.isEnabled, "Send must wait for a request")
        // The sheet shows the field at once, and the composer takes the request while its
        // setup still runs: an inert composer drops the tap, and typing then fails with no
        // keyboard focus. Wait for the bar to stop laying out under the field, tap it, and
        // require the focus the tap asked for.
        XCTAssertTrue(waitForSettledHittable(input), "The guided composer's input must settle before a tap")
        input.tap()
        XCTAssertTrue(
            waitFor((input.value(forKey: "hasKeyboardFocus") as? Bool) == true),
            "The guided composer's input must take keyboard focus from the tap"
        )
        input.typeText("A workspace for my notes")
        XCTAssertTrue(
            waitFor(send.isEnabled),
            "Send must enable once a request is typed, with no workspace on the server"
        )
        attachScreenshot("workspace-create-guided-send-enabled")

        // Cancel closes the guided sheet and leaves the form under it.
        cancelButton.tap()
        XCTAssertTrue(
            app.navigationBars["Create Workspace"].waitUntilGone(timeout: 5),
            "Cancel must close the guided composer"
        )
        hold()
        XCTAssertTrue(app.buttons["workspace.create.manual"].waitUntilExists(timeout: 5), "The create form must stay open")
        assertRunning()
    }

    func testWorkspaceDetailsIconPickerSavesIntoTheDraft() {
        launch(screen: "workspace-settings")
        pickIconAndSave(row: app.buttons["workspace.edit.icon"])
    }

    // MARK: SSH terminal

    func testHerdrSheetClosesByDoneAndBySwipe() {
        launch(screen: "ssh-terminal")
        let herdr = app.buttons["sshTerminal.herdr"]
        XCTAssertTrue(herdr.waitUntilExists(timeout: 10), "Herdr toolbar button did not appear")
        let sheet = app.navigationBars["Herdr"]
        for closesBySwipe in [false, true] {
            herdr.tap()
            XCTAssertTrue(sheet.waitUntilExists(timeout: 5), "Herdr sheet did not open in a navigation bar")
            if closesBySwipe {
                dragToBottom(sheet)
            } else {
                attachScreenshot("herdr-sheet")
                app.buttons["Done"].firstMatch.tap()
            }
            XCTAssertTrue(sheet.waitUntilGone(timeout: 5), "Herdr sheet must close")
            assertRunning()
        }
    }

    /// A Rex terminal moves between its session's panes with a sideways swipe,
    /// and a vertical drag on the same grid still scrolls history (the swipe
    /// must neither swallow the scroll nor scroll along with it). The bar's pane
    /// switcher names the pane on screen and its menu shows another. The layout
    /// minimap is hidden at rest and while history scrolls, and shows only
    /// while the pane changes.
    func testRexTerminalSwipesBetweenPanesAndStillScrollsHistory() {
        launch(screen: "ssh-terminal-rex-panes")
        let switcher = app.buttons["sshTerminal.bar.rexPanes"]
        XCTAssertTrue(switcher.waitUntilExists(timeout: 15), "The pane switcher did not appear in the bar")
        XCTAssertEqual(switcher.label, "Pane")
        XCTAssertEqual(paneValue(switcher), "\u{03C0} - oppi, 1 of 3", "The session opens on its first pane")
        let cells = (0...2).map { app.buttons["sshTerminal.rexMinimap.\($0)"] }
        XCTAssertFalse(cells[0].exists, "The minimap stays hidden when the terminal opens")
        let grid = app.descendants(matching: .any)["sshTerminal.grid"]
        XCTAssertTrue(grid.waitUntilExists(timeout: 5))
        attachScreenshot("rex-panes-first")

        // A vertical drag scrolls history: the grid leaves the live screen and the pane stays.
        let backToLive = app.buttons["sshTerminal.backToLive"]
        XCTAssertFalse(backToLive.exists, "The grid starts on the live screen")
        let top = grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        let bottom = grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        top.press(forDuration: 0.05, thenDragTo: bottom, withVelocity: .default, thenHoldForDuration: 0)
        XCTAssertTrue(backToLive.waitUntilExists(timeout: 5), "A vertical drag must scroll the history")
        XCTAssertEqual(paneValue(switcher), "\u{03C0} - oppi, 1 of 3", "A vertical drag must not change pane")
        XCTAssertFalse(cells[0].exists, "Scrolling history does not show the minimap")
        attachScreenshot("rex-panes-scrolled")
        backToLive.tap()
        XCTAssertTrue(backToLive.waitUntilGone(timeout: 5), "Back to Live must return the grid to the live screen")

        // A sideways swipe moves to the next pane, and back.
        grid.swipeLeft()
        XCTAssertTrue(waitFor(paneValue(switcher) == "tail -f server.log, 2 of 3"), "A swipe left must show the next pane")
        hold()
        XCTAssertTrue(cells[1].waitUntilGone(timeout: 5), "The minimap is not left on screen after the switch settles")
        attachScreenshot("rex-panes-second")
        grid.swipeRight()
        XCTAssertTrue(waitFor(paneValue(switcher) == "\u{03C0} - oppi, 1 of 3"), "A swipe right must show the previous pane")
        hold()
        XCTAssertTrue(cells[0].waitUntilGone(timeout: 5), "The minimap is not left on screen after the swipe back")

        // Touch and hold shows the quick menu of the panes in strip order, and shows the one chosen
        // (a tap opens the Rex panel instead).
        switcher.press(forDuration: 1.0)
        let third = app.buttons["sshTerminal.rexPanes.2"]
        XCTAssertTrue(third.waitUntilExists(timeout: 5), "The switcher's menu did not open")
        XCTAssertTrue(app.buttons["sshTerminal.rexPanes.0"].exists && app.buttons["sshTerminal.rexPanes.1"].exists)
        attachScreenshot("rex-panes-menu")
        third.tap()
        XCTAssertTrue(waitFor(paneValue(switcher) == "\u{2733} Fixing the build, 3 of 3"), "A menu choice must show that pane")
        hold()
        XCTAssertTrue(cells[2].waitUntilGone(timeout: 5), "The minimap is not left on screen after a menu choice")

        // Customize Bar opened from this Rex pane lists the switcher but not
        // Herdr: a terminal in Rex rules Herdr out.
        app.buttons["sshTerminal.more"].tap()
        let customize = app.buttons["sshTerminal.menu.customize"]
        XCTAssertTrue(customize.waitUntilExists(timeout: 5), "The … menu did not open")
        customize.tap()
        let list = app.descendants(matching: .any)["settings.sshTerminal.bar.list"]
        XCTAssertTrue(list.waitUntilExists(timeout: 5), "Customize Bar did not open")
        let anyRow = list.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings.sshTerminal.bar.row.")).firstMatch
        XCTAssertTrue(anyRow.waitUntilExists(timeout: 5), "Customize Bar listed no rows")
        // The list only builds the rows near its visible part, and on iPad the
        // sheet is shorter than the list: walk it from the top to the Rex Panel
        // section, which follows every bar row, checking each step's rows. A
        // row's identifier is on its cell, the cell's content, and its reorder
        // handle, so the queries name cells.
        let switcherRow = list.cells["settings.sshTerminal.bar.row.switcher"]
        let herdrRow = list.cells["settings.sshTerminal.bar.row.herdr"]
        let panelChoice = app.descendants(matching: .any)["settings.sshTerminal.bar.rexPanel.thisPane"]
        var sawSwitcher = false
        var shotSwitcher = false
        scrollUntilHittable(panelChoice, through: list) {
            sawSwitcher = sawSwitcher || switcherRow.exists
            if !shotSwitcher, switcherRow.exists, list.frame.contains(switcherRow.frame) {
                shotSwitcher = true
                attachScreenshot("rex-customize-bar")
            }
            XCTAssertFalse(herdrRow.exists, "A Rex pane's Customize Bar must not list Herdr")
        }
        XCTAssertTrue(sawSwitcher, "A Rex pane's Customize Bar must list the switcher")
        XCTAssertTrue(panelChoice.exists && panelChoice.isHittable, "A Rex pane's Customize Bar must offer the Rex panel's choices")
        attachScreenshot("rex-customize-bar-panel")
        assertRunning()
    }

    /// Swiping left past the last pane opens a new one, shown on arrival; the
    /// switcher counts it and rolls to it. The switcher menu's New Pane item
    /// opens another, and a swipe right at the first pane opens nothing.
    func testRexTerminalSwipePastTheLastPaneOpensANewPane() {
        launch(screen: "ssh-terminal-rex-panes")
        let switcher = app.buttons["sshTerminal.bar.rexPanes"]
        XCTAssertTrue(switcher.waitUntilExists(timeout: 15), "The pane switcher did not appear in the bar")
        XCTAssertEqual(paneValue(switcher), "\u{03C0} - oppi, 1 of 3")
        let grid = app.descendants(matching: .any)["sshTerminal.grid"]
        XCTAssertTrue(grid.waitUntilExists(timeout: 5))

        // The first pane's edge gives way and opens nothing.
        grid.swipeRight()
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(paneValue(switcher), "\u{03C0} - oppi, 1 of 3", "A swipe right at the first pane must not change anything")

        // Walk to the last pane, then swipe past it.
        grid.swipeLeft()
        XCTAssertTrue(waitFor(paneValue(switcher) == "tail -f server.log, 2 of 3"))
        grid.swipeLeft()
        XCTAssertTrue(waitFor(paneValue(switcher) == "\u{2733} Fixing the build, 3 of 3"))
        grid.swipeLeft()
        XCTAssertTrue(waitFor(paneValue(switcher) == "new shell, 4 of 4"), "A swipe past the last pane must open and show a new pane")
        attachScreenshot("rex-panes-new")
        XCTAssertFalse(app.buttons["sshTerminal.openNotice"].exists, "A pane that opened has no error to show")

        // The menu's last item opens another one after the shown pane.
        switcher.press(forDuration: 1.0)
        let newPane = app.buttons["sshTerminal.rexPanes.new"]
        XCTAssertTrue(newPane.waitUntilExists(timeout: 5), "The switcher's menu has no New Pane item")
        XCTAssertEqual(newPane.label, "New Pane")
        attachScreenshot("rex-panes-new-menu")
        newPane.tap()
        XCTAssertTrue(waitFor(paneValue(switcher) == "new shell, 5 of 5"), "The menu's New Pane must open and show a pane")
        assertRunning()
    }

    /// A session on the Rex screen is closed only after a confirmation,
    /// renamed from an alert (the list follows Rex's event), and a new one is
    /// made and opened by the row after the sessions.
    func testTerminalTabClosesRenamesAndCreatesRexSessions() {
        launch(screen: "ssh-terminal-rex-list")
        let prefix = "sshTerminal.rexList.5E5E5E5E-0000-4000-8000-000000000001."
        let dotfiles = app.buttons[prefix + "session:01a18a26-6620-76be-b529-4d9ad2b36c64"]
        XCTAssertTrue(dotfiles.waitUntilExists(timeout: 15), "The Rex section did not list its sessions")

        // Close asks first, and Cancel leaves the session where it is.
        dotfiles.swipeLeft()
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitUntilExists(timeout: 5), "A swipe must offer Close")
        XCTAssertTrue(app.buttons["Rename"].exists, "A swipe must offer Rename")
        attachScreenshot("terminal-tab-rex-swipe")
        close.tap()
        let confirm = app.alerts["Close session \u{201C}dotfiles\u{201D}?"]
        XCTAssertTrue(confirm.waitUntilExists(timeout: 5), "Close must ask first")
        XCTAssertTrue(confirm.staticTexts["Every pane's program ends."].exists)
        attachScreenshot("terminal-tab-rex-close-confirm")
        confirm.buttons["Cancel"].tap()
        XCTAssertTrue(confirm.waitUntilGone(timeout: 5))
        hold()
        XCTAssertTrue(dotfiles.exists, "Cancel must leave the session")

        // Rename: the name goes to Rex and the row follows its event.
        dotfiles.swipeLeft()
        app.buttons["Rename"].tap()
        let field = app.textFields["sshTerminal.rexList.rename.field"]
        XCTAssertTrue(field.waitUntilExists(timeout: 5), "Rename must ask for a name")
        XCTAssertEqual(field.value as? String, "dotfiles")
        attachScreenshot("terminal-tab-rex-rename")
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 12) + "config")
        // The accessibility tree doubles an identified alert button (one inside the other, same identifier).
        let rename = app.alerts["Rename Session"].buttons["sshTerminal.rexList.rename.confirm"].firstMatch
        XCTAssertTrue(waitUntilAboveTheKeyboard(rename), "The rename alert must settle above the keyboard")
        rename.tap()
        XCTAssertTrue(waitFor(dotfiles.label.hasPrefix("config,"), timeout: 10), "The row must take the new name from Rex's event")

        // Closing it, confirmed, removes it.
        dotfiles.swipeLeft()
        app.buttons["Close"].tap()
        let again = app.alerts["Close session \u{201C}config\u{201D}?"]
        XCTAssertTrue(again.waitUntilExists(timeout: 5))
        // The accessibility tree doubles an identified alert button here too (Close is not the preferred one).
        again.buttons["sshTerminal.rexList.close.confirm"].firstMatch.tap()
        XCTAssertTrue(dotfiles.waitUntilGone(timeout: 10), "A closed session must leave the list")
        attachScreenshot("terminal-tab-rex-closed")

        // New Session is the heading's ⋯ while the section still has sessions (an empty
        // one shows the row instead), and it opens the shell it makes.
        let heading = app.buttons[prefix + "menu"]
        XCTAssertTrue(heading.waitUntilExists(timeout: 5), "The heading has no ⋯ menu")
        heading.tap()
        // The ＋ in the bar is titled New Session too, so the item is the element with
        // that label that is not the bar button.
        let newSession = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ AND identifier != %@", "New Session", "rex.newSession")
        ).firstMatch
        XCTAssertTrue(newSession.waitUntilExists(timeout: 5), "The heading must offer New Session")
        newSession.tap()
        XCTAssertTrue(app.buttons["sshTerminal.bar.rexPanes"].waitUntilExists(timeout: 15), "New Session must open the new shell")
        assertRunning()
    }

    func testProgramStatusPopoverOpensAndClosesOnOutsideTap() {
        launch(screen: "ssh-terminal-status-blocked")
        let glyph = app.buttons["sshTerminal.programStatus"]
        XCTAssertTrue(glyph.waitUntilExists(timeout: 10), "Program status glyph did not appear")
        let detail = app.descendants(matching: .any)["sshTerminal.programStatusDetail"]
        for _ in 0..<2 {
            glyph.tap()
            XCTAssertTrue(detail.waitUntilExists(timeout: 5), "Program status popover did not open")
            attachScreenshot("program-status-popover")
            // Let the presentation settle first: a popover swallows taps while
            // it animates in, which is not something an outside tap can fix.
            XCTAssertTrue(waitForPopoverToSettle(detail), "Program status popover never settled")
            // The glyph sits in the bottom bar, so the popover opens upward from
            // the bottom of the screen and reaches where a fixed low point used
            // to be. Tap the grid above where it actually opened.
            let popover = detail.frame
            let point = outsidePoint(above: popover)
            let tap = CGPoint(
                x: app.frame.minX + point.dx * app.frame.width,
                y: app.frame.minY + point.dy * app.frame.height
            )
            XCTAssertFalse(
                popover.contains(tap),
                "The outside tap \(tap) must not land inside the popover \(popover)"
            )
            app.coordinate(withNormalizedOffset: point).tap()
            XCTAssertTrue(
                detail.waitUntilGone(timeout: 5),
                "A tap outside must close the popover (popover \(popover), tapped at \(tap))"
            )
            assertRunning()
        }
    }

    /// The popover stops moving and takes hits: its presentation animation is
    /// over. Kept separate from `waitUntilExists`, which returns as soon as the
    /// element exists, when a tap outside would still be swallowed.
    private func waitForPopoverToSettle(_ popover: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var previous = CGRect.null
        while Date() < deadline {
            let frame = popover.frame
            if popover.isHittable, !frame.isEmpty, frame == previous { return true }
            previous = frame
            Thread.sleep(forTimeInterval: 0.2)
        }
        return false
    }

    /// A normalized point inside the app but above `popover`, so a tap there is
    /// provably outside it and clear of the status bar and the top inset.
    private func outsidePoint(above popover: CGRect) -> CGVector {
        let app = app.frame
        let y = min(app.maxY - 120, max(app.minY + 140, popover.minY - 100))
        let x = app.midX
        return CGVector(dx: (x - app.minX) / app.width, dy: (y - app.minY) / app.height)
    }

    /// The Save Password toggle edits the host list's profile through the
    /// sheet, so its state round-trips through the presenter.
    ///
    /// The sheet focuses its password field once it has appeared, and the
    /// keyboard then lifts the sheet: each step waits until the Save Password
    /// row clears the keyboard, so its tap or drag lands on the sheet rather
    /// than where it was (a drag begun there scrolls the list instead).
    func testPasswordSheetEditsTheProfileAndClosesByCancelAndSwipe() {
        launch(screen: "settings-sweep", environment: ["SCREENSHOT_SWEEP_PAGE": "ssh-hosts"])
        let host = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "sshTerminal.host.row.")).firstMatch
        XCTAssertTrue(host.waitUntilExists(timeout: 10), "SSH host list did not appear")
        let sheet = app.navigationBars["SSH Sign In"]

        host.tap()
        XCTAssertTrue(sheet.waitUntilExists(timeout: 5), "Password sheet did not open in a navigation bar")
        // The sheet focuses its field itself. Read from the field, not the keyboard: a
        // slot that has seen a hardware keyboard keeps the software one minimized.
        let password = app.secureTextFields["sshTerminal.password"]
        XCTAssertTrue(
            waitFor((password.value(forKey: "hasKeyboardFocus") as? Bool) == true),
            "The password sheet must focus its field"
        )
        let savePassword = app.switches["Save Password"]
        XCTAssertTrue(waitUntilAboveTheKeyboard(savePassword), "The password sheet must settle above the keyboard")
        XCTAssertEqual(savePassword.value as? String, "0")
        savePassword.tap()
        XCTAssertTrue(waitFor(savePassword.value as? String == "1"), "The toggle must round-trip through the host list")
        attachScreenshot("ssh-password-sheet")
        cancelButton.tap()
        XCTAssertTrue(sheet.waitUntilGone(timeout: 5), "Cancel must close the password sheet")
        assertRunning()

        host.tap()
        XCTAssertTrue(sheet.waitUntilExists(timeout: 5), "Password sheet did not reopen")
        XCTAssertTrue(
            waitFor((password.value(forKey: "hasKeyboardFocus") as? Bool) == true),
            "The reopened sheet must focus its field"
        )
        XCTAssertTrue(waitUntilAboveTheKeyboard(savePassword), "The reopened sheet must settle above the keyboard")
        dragToBottom(sheet)
        XCTAssertTrue(sheet.waitUntilGone(timeout: 5), "Swipe-down must close the password sheet")
        XCTAssertTrue(host.isEnabled, "The host row must take taps again")
        assertRunning()
    }

    // MARK: - Helpers

    private func openNowPlayingAndGoBackTwice() {
        let open = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Now Playing")).firstMatch
        XCTAssertTrue(open.waitUntilExists(timeout: 10), "Now Playing control did not appear")
        for _ in 0..<2 {
            open.tap()
            let back = app.buttons["fullscreen-audio.back"]
            XCTAssertTrue(back.waitUntilExists(timeout: 5), "Now Playing player did not open")
            attachScreenshot("now-playing")
            assertRunning()
            back.tap()
            XCTAssertTrue(back.waitUntilGone(timeout: 5), "Back must close the player")
            XCTAssertTrue(open.waitUntilExists(timeout: 5), "The presenter must be back")
            assertRunning()
        }
    }

    private func pickIconAndSave(row: XCUIElement) {
        XCTAssertTrue(row.waitUntilExists(timeout: 10), "Icon row did not appear")
        scrollUntilHittable(row)
        let before = row.value as? String
        let picker = app.descendants(matching: .any)["workspace.iconPicker.list"]

        row.tap()
        XCTAssertTrue(picker.waitUntilExists(timeout: 5), "Icon picker did not open")
        cancelButton.tap()
        XCTAssertTrue(picker.waitUntilGone(timeout: 5), "Cancel must close the icon picker")
        assertRunning()

        // Full screen in compact width; swipe-down only where it is a sheet.
        if app.windows.firstMatch.horizontalSizeClass != .compact {
            row.tap()
            XCTAssertTrue(picker.waitUntilExists(timeout: 5), "Icon picker did not reopen")
            dragToBottom(app.navigationBars.firstMatch)
            XCTAssertTrue(picker.waitUntilGone(timeout: 5), "Swipe-down must close the icon picker")
            assertRunning()
        }

        row.tap()
        XCTAssertTrue(picker.waitUntilExists(timeout: 5), "Icon picker did not open a third time")
        let symbol = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "workspace.iconPicker.symbol.")).firstMatch
        scrollUntilHittable(symbol)
        let symbolID = symbol.identifier
        symbol.tap()
        attachScreenshot("icon-picker")
        app.buttons["workspace.iconPicker.save"].tap()
        // Save commits asynchronously before the picker closes.
        XCTAssertTrue(picker.waitUntilGone(timeout: 15), "Save must close the icon picker")
        XCTAssertTrue(
            waitFor(row.value as? String != before),
            "The picked icon (\(symbolID)) must reach the form: \(row.value as? String ?? "nil")"
        )
        assertRunning()
    }

    private func launchSite(_ site: String) {
        launch(screen: "router-modal-sites", environment: ["SCREENSHOT_MODAL_SITE": site])
    }

    /// A preview on fixture services: these sites wait for their own surface,
    /// so the launch does not also wait on the host's `screenshot.ready` marker.
    private func launch(screen: String, environment: [String: String] = [:], arguments: [String] = []) {
        launchPreview(screen: screen, environment: environment, colorScheme: "dark", arguments: arguments, ready: nil)
    }

    private func label(_ identifier: String) -> String {
        let element = app.staticTexts[identifier]
        _ = element.waitUntilExists(timeout: 5)
        return element.label
    }

    /// The pane switcher's value up to "N of M": what follows is its program's
    /// status, which the panes of the preview have or have not.
    private func paneValue(_ element: XCUIElement) -> String? {
        guard let value = element.value as? String,
              let range = value.range(of: #"^.*?, \d+ of \d+"#, options: .regularExpression) else { return element.value as? String }
        return String(value[range])
    }

    private func text(of element: XCUIElement) -> String {
        "\(element.label) \(element.value as? String ?? "")"
    }

    /// Swipes up, a bounded number of times, until `element` is on screen.
    /// Given `list`, drags it up half its height at a time and holds before
    /// lifting, so nothing flings past unbuilt: every row of the list is on
    /// screen at some step, and `visit` runs before the first drag and after
    /// each one to check the rows built then.
    private func scrollUntilHittable(_ element: XCUIElement, through list: XCUIElement? = nil, visit: () -> Void = {}) {
        var swipes = 0
        visit()
        while !(element.exists && element.isHittable), swipes < (list == nil ? 6 : 12) {
            if let list {
                let lower = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
                let upper = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
                lower.press(forDuration: 0.05, thenDragTo: upper, withVelocity: .slow, thenHoldForDuration: 0.3)
            } else {
                app.swipeUp()
            }
            swipes += 1
            visit()
        }
    }

    /// Swipe-down from `element` to the bottom of the screen. `swipeDown()`
    /// stays inside the element's frame, too short to dismiss a sheet.
    private func dragToBottom(_ element: XCUIElement) {
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98))
        start.press(forDuration: 0.1, thenDragTo: bottom, withVelocity: .fast, thenHoldForDuration: 0)
    }

    /// System cancel and close controls. Bar items can sit outside the
    /// navigation bar element: the iPhone Duo moves them to a vertical rail.
    private var cancelButton: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "Close"])).firstMatch
    }
}
