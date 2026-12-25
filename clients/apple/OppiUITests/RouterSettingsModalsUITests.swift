import XCTest

/// Opens every settings, server, agent, schedule, pairing, and onboarding
/// modal that the UIKit router presents, on the real screens over the settings
/// sweep fixture server (`SCREENSHOT_SCREEN=settings-sweep`). Each modal closes
/// through its own control (the screen's `finish()` or its presenter's
/// binding) and, for sheets, by swipe-down, then opens again: a binding left
/// set by a swipe would keep it from reopening. Edits that reach the fixture
/// server show in `settingsSweep.lastWrite`. A modal content that lost the app
/// environment crashes on its first service read, so every step checks the
/// app is still running.
@MainActor
final class RouterSettingsModalsUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!
    static var reusesLaunch: Bool { true }

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Router modal tests are simulator-only")
#endif
        continueAfterFailure = false
        // The simulator keeps the orientation an earlier test left. In iPhone
        // landscape (compact height) a sheet presents full screen, which has no
        // swipe-down to close, so every sheet claim here is a portrait claim.
        XCUIDevice.shared.orientation = .portrait
    }

    // MARK: Agents

    func testPiPromptViewerAndOppiBar() {
        launch(page: "agents-pi")

        let prompt = app.buttons["agents.pi.systemPrompt"]
        XCTAssertTrue(prompt.waitUntilExists(timeout: 10), "Pi detail did not load")
        // Pi's prompt reader is one screen whether or not SYSTEM.md exists: the
        // page opens it as a sheet, and the sheet's own dismiss control closes it.
        assertReviewSheet { prompt.tap() }

        // SYSTEM.md does not exist here, and the reader still offers the pencil.
        // Its editor starts from Pi's default prompt — the text the reader shows —
        // so leaving it alone writes nothing.
        prompt.tap()
        let pencil = app.buttons["workspace-file-editor.edit"]
        XCTAssertTrue(pencil.waitUntilExists(timeout: 5), "A missing SYSTEM.md must still be editable")
        attachScreenshot("pi-prompt-reader-pencil")
        tapBarButton(pencil)
        let editor = app.textViews["workspace-file-editor.text"]
        XCTAssertTrue(editor.waitUntilExists(timeout: 5), "The pencil must open the editor")
        XCTAssertEqual(
            (editor.value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            "You are a coding agent.",
            "The editor opens on Pi's default prompt, not on nothing"
        )
        attachScreenshot("pi-prompt-editor-default")
        assertRunning()
        tapBarButton(app.buttons["workspace-file-editor.done"])
        XCTAssertTrue(pencil.waitUntilExists(timeout: 10), "Done must return to the reader")
        XCTAssertFalse(
            lastWrite.contains("PUT /files/current"),
            "An untouched default writes nothing: \(lastWrite)"
        )

        // The first real edit is the person's to save: Auto-Save is off by default,
        // so Done asks, and Discard Changes writes nothing. The fixture records the
        // write's method and path (a text body is not summarised), so that is what
        // this can see; the create's `If-None-Match: *` is the unit test's claim.
        tapBarButton(pencil)
        XCTAssertTrue(editor.waitUntilExists(timeout: 5))
        editor.tap()
        editor.typeText(" Ship it.")
        tapBarButton(app.buttons["workspace-file-editor.done"])
        XCTAssertTrue(
            app.sheets["Create SYSTEM.md?"].waitUntilExists(timeout: 5),
            "Done must ask before creating a file Pi reads for every new session"
        )
        XCTAssertTrue(
            app.staticTexts.matching(
                NSPredicate(format: "label BEGINSWITH %@", "Pi uses this file for every new session on")
            ).firstMatch.exists,
            "the confirmation must say what else reads SYSTEM.md"
        )
        attachScreenshot("pi-prompt-done-confirmation")
        tapAlertAction("workspaceFileEditor.discard")
        XCTAssertTrue(pencil.waitUntilExists(timeout: 10), "Discard Changes must return to the reader")
        XCTAssertFalse(
            lastWrite.contains("PUT /files/current"),
            "Discard Changes writes nothing: \(lastWrite)"
        )
        // The discarded edits are gone, not merely unsent: the editor opens on
        // Pi's default prompt again, with none of what was typed.
        tapBarButton(pencil)
        XCTAssertTrue(editor.waitUntilExists(timeout: 5))
        let reopened = (editor.value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(reopened, "You are a coding agent.", "Discard Changes must drop the edits")
        XCTAssertFalse(reopened?.contains("Ship it.") == true, "Discard Changes kept the typed text")
        tapBarButton(app.buttons["workspace-file-editor.done"])
        XCTAssertTrue(pencil.waitUntilExists(timeout: 10), "Done must return to the reader")

        // Save writes it, and the reader comes back without a second question.
        tapBarButton(pencil)
        XCTAssertTrue(editor.waitUntilExists(timeout: 5))
        editor.tap()
        editor.typeText(" Ship it.")
        tapBarButton(app.buttons["workspace-file-editor.done"])
        tapAlertAction("workspaceFileEditor.save")
        XCTAssertTrue(
            waitFor(lastWrite.contains("PUT /files/current"), timeout: 15),
            "Save must create the file: \(lastWrite)"
        )
        XCTAssertTrue(pencil.waitUntilExists(timeout: 10), "Save must return to the reader")
        app.buttons["fullScreen.code.close"].tap()

        assertCompactOppiBar(page: "agents-pi")
    }

    /// Tools is a pushed screen of its own: a toggle there must show its new
    /// state and save at once, and Back returns to Pi.
    /// Server Settings → Prompt Texts: each text as sessions get it, its reader, and Reset.
    func testPromptTextsReaderAndReset() {
        launchSettingsSweep(page: "prompt-texts")
        let guide = app.buttons["server.promptTexts.output-guide"]
        XCTAssertTrue(guide.waitUntilExists(timeout: 10), "Prompt Texts did not load")
        XCTAssertTrue(app.buttons["server.promptTexts.cli-hint"].exists, "Every text is listed")
        attachScreenshot("prompt-texts")
        guide.tap()
        let pencil = app.buttons["workspace-file-editor.edit"]
        XCTAssertTrue(pencil.waitUntilExists(timeout: 10), "The guide opens in a reader that edits it")
        attachScreenshot("prompt-texts-reader")
        assertRunning()
        dragToBottom(app.navigationBars.firstMatch)
        let reset = app.buttons["server.promptTexts.output-guide.reset"]
        XCTAssertTrue(reset.waitUntilExists(timeout: 10), "A changed text offers Reset")
        reset.tap()
        XCTAssertTrue(reset.waitUntilGone(timeout: 10), "Reset brings Oppi's default back")
        assertRunning()
    }

    func testPiToolsPushSavesAndGoesBack() {
        launch(page: "agents-pi")
        let toolsRow = app.buttons["agents.pi.tools"]
        XCTAssertTrue(toolsRow.waitUntilExists(timeout: 10), "Pi detail did not load")
        toolsRow.tap()
        XCTAssertTrue(app.navigationBars["Pi Tools"].waitUntilExists(timeout: 5), "Pi did not push Tools")
        // The fixture's Pi tools are `+codemode`.
        let codemode = app.switches["agent.nativeEdit.optionalTool.codemode"]
        XCTAssertTrue(codemode.waitUntilExists(timeout: 5))
        XCTAssertEqual(codemode.value as? String, "1", "Tools must open with Pi's loaded selection")
        codemode.tap()
        XCTAssertTrue(waitFor(codemode.value as? String == "0", timeout: 10), "The pushed page must show its own change")
        XCTAssertTrue(
            waitFor(lastWrite.contains("PUT /server/resources/pi/default-tools"), timeout: 10),
            "The change must save at once: \(lastWrite)"
        )
        assertRunning()

        app.buttons["BackButton"].firstMatch.tap()
        XCTAssertTrue(toolsRow.waitUntilExists(timeout: 5), "Back must return to Pi")
        assertRunning()
    }

    func testPiFilePromptOpensReviewSheet() {
        launch(page: "agents-pi-file")
        let prompt = app.buttons["agents.pi.systemPrompt"]
        XCTAssertTrue(prompt.waitUntilExists(timeout: 10), "Pi detail did not load")
        assertReviewSheet { prompt.tap() }

        // A SYSTEM.md that exists is a document: the reader has the pencil, and
        // its … menu holds Edit with Session.
        prompt.tap()
        let more = app.barOverflowButton
        XCTAssertTrue(more.waitUntilExists(timeout: 5), "The prompt reader offered no edit entry")
        let pencil = app.buttons["workspace-file-editor.edit"]
        XCTAssertTrue(pencil.waitUntilExists(timeout: 10), "An existing SYSTEM.md must be editable")
        attachScreenshot("pi-prompt-reader-entry")
        tapBarButton(pencil)
        let text = app.textViews["workspace-file-editor.text"]
        XCTAssertTrue(text.waitUntilExists(timeout: 10), "The pencil did not open the editor")
        attachScreenshot("pi-prompt-editor")
        assertRunning()
        tapBarButton(app.buttons["workspace-file-editor.done"])
        XCTAssertTrue(pencil.waitUntilExists(timeout: 10), "Done must return to the reader")
        tapBarButton(more)
        let edit = app.buttons["controlFile.editInSession"]
        XCTAssertTrue(edit.waitUntilExists(timeout: 5), "The overflow did not offer Edit with Session")
        attachScreenshot("pi-prompt-session-menu")
    }

    func testAgentDetailModals() {
        launch(page: "agents")
        let row = app.buttons["agents.row.agent-design"]
        XCTAssertTrue(row.waitUntilExists(timeout: 10), "Agents list did not load")
        row.tap()
        let iconRow = app.buttons["agents.detail.icon"]
        XCTAssertTrue(iconRow.waitUntilExists(timeout: 10), "Agent detail did not load")
        assertRunning()

        // Icon picker: full screen in compact width, its bar where the
        // detail's bar is; a sheet below that otherwise. Its own Cancel,
        // swipe-down where it is a sheet, then a saved choice.
        let compactWidth = app.windows.firstMatch.horizontalSizeClass == .compact
        let detailBarTop = app.navigationBars.firstMatch.frame.minY
        let pickerList = app.descendants(matching: .any)["agent.iconPicker.list"]
        let pickerBar = app.navigationBars["Agent Icon"]
        iconRow.tap()
        XCTAssertTrue(pickerList.waitUntilExists(timeout: 5), "Icon picker did not open")
        XCTAssertTrue(pickerBar.waitUntilExists(timeout: 5), "Icon picker has no navigation bar")
        attachScreenshot("agent-icon-picker")
        if compactWidth {
            XCTAssertEqual(pickerBar.frame.minY, detailBarTop, accuracy: 1, "In compact width the picker covers the window")
        } else {
            XCTAssertGreaterThan(pickerBar.frame.minY, detailBarTop + 10, "In regular width the picker is a sheet")
        }
        tapBarButton(app.buttons["agent.iconPicker.cancel"])
        XCTAssertTrue(pickerList.waitUntilGone(timeout: 10), "Cancel must close the icon picker")
        if !compactWidth {
            iconRow.tap()
            XCTAssertTrue(pickerList.waitUntilExists(timeout: 5), "Icon picker did not reopen")
            dragToBottom(app.navigationBars["Agent Icon"])
            XCTAssertTrue(pickerList.waitUntilGone(timeout: 10), "Swipe-down must close the icon picker")
        }
        XCTAssertTrue(iconRow.waitUntilExists(timeout: 5))
        iconRow.tap()
        XCTAssertTrue(pickerList.waitUntilExists(timeout: 5), "Icon picker did not reopen")
        let symbol = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "agent.iconPicker.symbol.")).firstMatch
        var swipes = 0
        while !(symbol.exists && symbol.isHittable), swipes < 8 {
            pickerList.swipeUp()
            swipes += 1
        }
        let symbolName = symbol.identifier.replacingOccurrences(of: "agent.iconPicker.symbol.", with: "")
        symbol.tap()
        tapBarButton(app.buttons["agent.iconPicker.save"])
        XCTAssertTrue(pickerList.waitUntilGone(timeout: 10), "Save must close the icon picker")
        XCTAssertTrue(
            waitFor(lastWrite.contains("PATCH /agents/agent-design") && lastWrite.contains(symbolName), timeout: 10),
            "The picked icon must reach the server: \(lastWrite)"
        )
        // The fixture server answers with a fox emoji; the detail under the
        // full-screen picker on iPhone must show it afterwards.
        XCTAssertTrue(
            waitFor((iconRow.value as? String) == "Emoji 🦊", timeout: 10),
            "The saved agent must reach the detail: \(String(describing: iconRow.value))"
        )
        assertRunning()

        assertReviewSheet { self.app.buttons["agents.detail.definition"].tap() }

        assertGuidedSheet(
            opener: { self.tapScrolledIntoView(self.app.buttons["agents.detail.schedule"]) },
            title: "Create Schedule"
        )

        assertCompactOppiBar(page: "agents-detail")
    }

    /// The keyboard of the Agents list's guided composer must not outlive the
    /// screen: open an Agent and its full-screen editor while the composer
    /// has the keyboard, close both, and the composer is above the keyboard
    /// or the keyboard is down. It once stayed up over a list whose composer
    /// had gone, with nothing left to dismiss it.
    func testGuidedComposerKeyboardAfterAgentDetailAndEditor() {
        launch(page: "agents")
        let input = app.textViews["chat.input"]
        XCTAssertTrue(input.waitUntilExists(timeout: 10), "Agents composer did not appear")
        input.tap()
        input.typeText("Draft")
        XCTAssertTrue(app.keyboards.firstMatch.waitUntilExists(timeout: 5), "The composer did not raise the keyboard")

        let row = app.buttons["agents.row.agent-design"]
        row.tap()
        let edit = app.buttons["agents.detail.edit"]
        XCTAssertTrue(edit.waitUntilExists(timeout: 10), "Agent detail did not load")
        tapBarButton(edit)
        XCTAssertTrue(app.navigationBars["Edit Agent"].waitUntilExists(timeout: 10), "The editor did not open")
        tapBarButton(cancelButton)
        XCTAssertTrue(app.navigationBars["Edit Agent"].waitUntilGone(timeout: 10), "Cancel must close the editor")
        app.buttons["BackButton"].firstMatch.tap()
        XCTAssertTrue(row.waitUntilExists(timeout: 5), "Back must return to Agents")

        XCTAssertTrue(input.waitUntilExists(timeout: 5), "The composer must be back")
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(
            waitFor(!keyboard.exists || input.frame.maxY <= keyboard.frame.minY + 1, timeout: 10),
            "The composer must sit above the keyboard or the keyboard be down: input \(input.frame), keyboard \(keyboard.exists ? keyboard.frame : .zero)"
        )
        // A keyboard left up must belong to the composer, so it can dismiss it.
        if keyboard.exists {
            XCTAssertEqual(
                input.value(forKey: "hasKeyboardFocus") as? Bool, true,
                "A keyboard that is up must belong to the composer"
            )
        }
        attachScreenshot("agents-composer-after-detail")
        assertRunning()
    }

    /// The first Send to a server whose model provider this device has not allowed asks
    /// first, and the keyboard stays down while it does: the field's keyboard once came
    /// back over the sheet, hid Allow, and took the taps meant for it. Allow sends.
    func testGuidedComposerFirstSendAsksConsentAboveTheKeyboard() {
        launch(page: "agents")
        let input = app.textViews["chat.input"]
        XCTAssertTrue(input.waitUntilExists(timeout: 10), "Agents composer did not appear")
        input.tap()
        // The fixture's catalog names no default, so the send names its provider by a model.
        app.buttons["session.toolbar.model"].tap()
        let models = app.navigationBars["Models"]
        XCTAssertTrue(models.waitUntilExists(timeout: 5), "Model picker did not open")
        app.buttons["model.picker.row.anthropic/claude-sonnet-5-5"].tap()
        XCTAssertTrue(models.waitUntilGone(timeout: 10), "Choosing a model must close the picker")
        input.tap()
        input.typeText("Create a release reviewer")
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitUntilExists(timeout: 5), "The composer did not raise the keyboard")
        app.buttons["chat.send"].tap()

        let allow = app.buttons["aiConsent.allow"]
        XCTAssertTrue(allow.waitUntilExists(timeout: 10), "The first Send did not ask to share with the provider")
        // The keyboard came back a moment after the sheet settled.
        hold(for: 2)
        let screen = app.windows.firstMatch.frame
        let keyboardOnScreen = keyboard.exists && keyboard.frame.height >= 1 && keyboard.frame.minY < screen.maxY
        attachScreenshot("agents-composer-consent")
        XCTAssertFalse(
            keyboardOnScreen,
            "The keyboard must stay down under the consent sheet: keyboard \(keyboard.frame), Allow \(allow.frame)"
        )
        XCTAssertTrue(allow.isHittable, "Allow must take a tap")
        XCTAssertEqual(input.value(forKey: "hasKeyboardFocus") as? Bool, false, "The composer kept the keyboard")

        allow.tap()
        XCTAssertTrue(allow.waitUntilGone(timeout: 10), "Allow must close the sheet")
        XCTAssertTrue(
            waitFor(lastWrite.contains("Create a release reviewer"), timeout: 10),
            "Allow must send the request: \(lastWrite)"
        )
        assertRunning()
    }

    /// The guided composer's model pill opens the shared UIKit model picker
    /// over the Agents list; Cancel closes it, and so does swipe-down on a sheet or
    /// a tap outside on a popover.
    func testGuidedComposerModelPicker() {
        launch(page: "agents")
        let input = app.textViews["chat.input"]
        XCTAssertTrue(input.waitUntilExists(timeout: 10), "Agents composer did not appear")
        input.tap()
        let pill = app.buttons["session.toolbar.model"]
        XCTAssertTrue(pill.waitUntilExists(timeout: 5), "A focused guided composer shows the model pill")
        let models = app.navigationBars["Models"]

        pill.tap()
        XCTAssertTrue(models.waitUntilExists(timeout: 5), "Model picker did not open")
        attachScreenshot("guided-composer-model-picker")
        assertRunning()
        tapBarButton(cancelButton)
        XCTAssertTrue(models.waitUntilGone(timeout: 10), "Cancel must close the model picker")

        pill.tap()
        XCTAssertTrue(models.waitUntilExists(timeout: 5), "Model picker did not reopen")
        // Compact width presents a sheet, which swipes down; regular width a popover,
        // which closes with a tap outside it.
        let usesSheet = app.windows.firstMatch.horizontalSizeClass == .compact
        if usesSheet { dragToBottom(models) } else { app.tapOutsidePopover(models) }
        XCTAssertTrue(
            models.waitUntilGone(timeout: 10),
            usesSheet ? "Swipe-down must close the model picker" : "A tap outside must close the model picker popover"
        )
        assertRunning()
    }

    // MARK: Schedules

    /// A pointer's secondary click (a long press here) offers the swipe's
    /// Pause, and choosing it runs the same mutation.
    func testScheduleRowContextMenuPauses() {
        launch(page: "schedules")
        showScheduleList()
        let row = app.buttons["schedules.row.schedule-nightly"]
        XCTAssertTrue(row.waitUntilExists(timeout: 10), "Schedules list did not load")
        // The row's spoken label names a state only when it is not active.
        let spokenParts = row.label.components(separatedBy: ", ")
        XCTAssertTrue(
            spokenParts.allSatisfy { $0 != "Paused" && $0 != "Archived" },
            "The fixture's nightly schedule starts active: \(row.label)"
        )
        row.press(forDuration: 1.0)
        let pause = app.descendants(matching: .any).matching(identifier: "Pause").firstMatch
        XCTAssertTrue(pause.waitUntilExists(timeout: 5), "The row's context menu has no Pause: \(app.debugDescription)")
        // The row's swipe offers one action for its state, and so does the menu.
        for other in ["Resume", "Restore"] {
            XCTAssertFalse(app.descendants(matching: .any).matching(identifier: other).firstMatch.exists, "An active schedule's menu must not offer \(other)")
        }
        attachScreenshot("schedule-row-context-menu")
        pause.tap()
        XCTAssertTrue(pause.waitUntilGone(timeout: 5), "Choosing Pause must close the menu")
        // The list shows Active schedules, so a paused one leaves it.
        XCTAssertTrue(row.waitUntilGone(timeout: 10), "The schedule did not pause")
    }

    func testScheduleDetailModals() {
        launch(page: "schedules")
        showScheduleList()
        let row = app.buttons["schedules.row.schedule-nightly"]
        XCTAssertTrue(row.waitUntilExists(timeout: 10), "Schedules list did not load")
        row.tap()
        let prompt = app.buttons["schedule.detail.prompt"]
        XCTAssertTrue(prompt.waitUntilExists(timeout: 10), "Schedule detail did not load")
        assertRunning()

        assertReviewSheet { self.tapScrolledIntoView(prompt) }

        // A schedule's prompt carries the same pencil as an Agent's: the reader
        // edits the schedule's own prompt in place (its save and conflict are
        // the transport and owner tests').
        tapScrolledIntoView(prompt)
        let pencil = app.buttons["workspace-file-editor.edit"]
        XCTAssertTrue(pencil.waitUntilExists(timeout: 10), "The schedule prompt reader has no pencil")
        XCTAssertTrue(app.barOverflowButton.exists, "The prompt reader keeps Edit with Session in its … menu")
        tapBarButton(app.buttons["fullScreen.code.close"])
        XCTAssertTrue(pencil.waitUntilGone(timeout: 10), "Its dismiss control must close the review sheet")

        assertCompactOppiBar(page: "schedule-detail")
    }

    /// The editor's one Tools section: each row opens its own page, an MCP server's own
    /// page narrows its tools, and Save writes the capabilities the fixture Agent had.
    /// Its screenshots are the review's for the capability pages.
    /// A choice row's value opens with its state ("Selected, 7 of 12 tools").
    private func isSelected(_ element: XCUIElement) -> Bool {
        (element.value as? String)?.hasPrefix("Selected") == true
    }

    func testAgentCapabilitiesEditor() {
        launch(page: "agents")
        let row = app.buttons["agents.row.agent-nanny"]
        XCTAssertTrue(row.waitUntilExists(timeout: 10), "Agents list did not load")
        row.tap()
        let edit = app.buttons["agents.detail.edit"]
        XCTAssertTrue(edit.waitUntilExists(timeout: 10), "Agent detail did not load")
        let toolsHeader = app.staticTexts["Tools"]
        scrollIntoView(toolsHeader)
        XCTAssertTrue(
            toolsHeader.waitUntilExists(timeout: 10),
            "The detail page shows the Agent's capabilities read-only"
        )
        attachScreenshot("agent-detail-capabilities")
        assertRunning()
        tapBarButton(edit)
        XCTAssertTrue(app.navigationBars["Edit Agent"].waitUntilExists(timeout: 10), "The editor did not open")

        let piTools = app.buttons["agent.nativeEdit.tools"]
        scrollIntoView(piTools)
        XCTAssertTrue(piTools.waitUntilExists(timeout: 10), "The editor has no Tools section")
        XCTAssertEqual(piTools.value as? String, "read, bash", "the fixture Agent names its Pi tools")
        // The same page Pi's own Tools row opens: the mode, then the tools an Agent may name.
        tapScrolledIntoView(piTools)
        let mode = app.buttons["agent.nativeEdit.toolMode"]
        XCTAssertTrue(mode.waitUntilExists(timeout: 10), "The Pi Tools page did not open")
        XCTAssertEqual(mode.value as? String, "Choose tools", "the fixture Agent names its own tools")
        // Its own set: read and bash chosen, edit and write not, so it cannot change files.
        let read = app.buttons["agent.nativeEdit.tool.read"]
        scrollIntoView(read)
        XCTAssertTrue(read.waitUntilExists(timeout: 10), "Pi's built-in tools are offered")
        XCTAssertEqual(read.value as? String, "Selected")
        let editTool = app.buttons["agent.nativeEdit.tool.edit"]
        scrollIntoView(editTool)
        XCTAssertEqual(editTool.value as? String, "Not selected", "the fixture Agent cannot edit files")
        let codemode = app.switches["agent.nativeEdit.optionalTool.codemode"]
        scrollIntoView(codemode)
        XCTAssertTrue(codemode.waitUntilExists(timeout: 10), "codemode is offered to an Agent")
        XCTAssertEqual(codemode.value as? String, "0", "the fixture Agent does not name codemode")
        attachScreenshot("agent-pi-tools")
        // Turning codemode on adds it to the Agent's tools without wiping plugins or MCP.
        codemode.tap()
        XCTAssertTrue(
            waitFor(codemode.value as? String == "1", timeout: 5),
            "codemode switch must turn on"
        )
        app.buttons.matching(identifier: "BackButton").firstMatch.tap()
        XCTAssertTrue(piTools.waitUntilExists(timeout: 10), "The editor did not come back")
        XCTAssertEqual(
            piTools.value as? String,
            "read, bash, codemode",
            "turning codemode on updates the editor's Pi Tools summary"
        )

        let pluginsRow = app.buttons["agent.nativeEdit.plugins"]
        scrollIntoView(pluginsRow)
        XCTAssertEqual(pluginsRow.value as? String, "1 selected")
        let mcpRow = app.buttons["agent.nativeEdit.mcpServers"]
        scrollIntoView(mcpRow)
        XCTAssertEqual(mcpRow.value as? String, "2 selected")
        let skillsRow = app.buttons["agent.nativeEdit.skills"]
        scrollIntoView(skillsRow)
        XCTAssertEqual(skillsRow.value as? String, "2 selected")
        attachScreenshot("agent-editor-tools")

        // Plugins: a list the Agent names from, with no "All" (a bare Agent reaches none).
        tapScrolledIntoView(app.buttons["agent.nativeEdit.plugins"])
        let notebook = app.buttons["agent.nativeEdit.plugin.notebook"]
        XCTAssertTrue(notebook.waitUntilExists(timeout: 10), "Plugins did not open")
        XCTAssertFalse(app.switches["agent.nativeEdit.pluginAll"].exists, "Plugins has no All switch")
        XCTAssertTrue(isSelected(notebook), "the Agent names notebook")
        // A built-in feature turned off server-wide is an Agent's to name too.
        XCTAssertTrue(app.buttons["agent.nativeEdit.plugin.oppi-sql-explorer"].exists, "A built-in feature is offered")
        let webtools = app.buttons["agent.nativeEdit.plugin.webtools"]
        scrollIntoView(webtools)
        XCTAssertFalse(isSelected(webtools))
        attachScreenshot("agent-editor-plugins")
        app.buttons.matching(identifier: "BackButton").firstMatch.tap()

        // MCP servers: two of the four the fixture server has, and the disclosure on a
        // server opens its own tools page.
        tapScrolledIntoView(app.buttons["agent.nativeEdit.mcpServers"])
        let gmail = app.buttons["agent.nativeEdit.mcp.gmail"]
        XCTAssertTrue(gmail.waitUntilExists(timeout: 10), "MCP servers did not open")
        XCTAssertTrue(isSelected(gmail))
        attachScreenshot("agent-editor-mcp")
        let disclosure = app.buttons["agent.nativeEdit.mcp.gmail.disclosure"]
        XCTAssertTrue(disclosure.waitUntilExists(timeout: 5), "A server's tools are one control away")
        disclosure.tap()
        let toolAll = app.switches["agent.nativeEdit.mcpToolAll"]
        XCTAssertTrue(toolAll.waitUntilExists(timeout: 10), "The server's tools did not open")
        XCTAssertEqual(toolAll.value as? String, "0", "the fixture Agent chose seven of its twelve tools")
        let readEmail = app.buttons["agent.nativeEdit.mcpTool.read_email"]
        scrollIntoView(readEmail)
        XCTAssertTrue(isSelected(readEmail))
        let sendEmail = app.buttons["agent.nativeEdit.mcpTool.send_email"]
        scrollIntoView(sendEmail)
        XCTAssertFalse(isSelected(sendEmail))
        attachScreenshot("agent-editor-mcp-tools")
        app.buttons.matching(identifier: "BackButton").firstMatch.tap()
        XCTAssertTrue(gmail.waitUntilExists(timeout: 10))
        let strava = app.buttons["agent.nativeEdit.mcp.strava"]
        scrollIntoView(strava)
        XCTAssertFalse(isSelected(strava), "a server the Agent does not name is off")
        app.buttons.matching(identifier: "BackButton").firstMatch.tap()

        // Skills: by name.
        tapScrolledIntoView(app.buttons["agent.nativeEdit.skills"])
        XCTAssertTrue(app.buttons["agent.nativeEdit.skill.household"].waitUntilExists(timeout: 10), "Skills did not open")
        attachScreenshot("agent-editor-skills")
        app.buttons.matching(identifier: "BackButton").firstMatch.tap()

        // A save writes the definition this form holds, including codemode and both lists.
        let save = app.buttons["agent.nativeEdit.save"]
        tapBarButton(save)
        XCTAssertTrue(app.navigationBars["Edit Agent"].waitUntilGone(timeout: 10), "Save closes the editor")
        XCTAssertTrue(
            waitFor(lastWrite.contains("PATCH /agents/agent-nanny"), timeout: 10),
            "Save must reach the server: \(lastWrite)"
        )
        XCTAssertTrue(
            lastWrite.contains("codemode"),
            "Save must persist codemode in capabilities.tools: \(lastWrite)"
        )
        // Reopen Edit Agent: codemode stays on and both plugin and MCP selections survived.
        tapBarButton(edit)
        XCTAssertTrue(app.navigationBars["Edit Agent"].waitUntilExists(timeout: 10), "The editor did not reopen")
        let reopenedTools = app.buttons["agent.nativeEdit.tools"]
        scrollIntoView(reopenedTools)
        XCTAssertTrue(reopenedTools.waitUntilExists(timeout: 10))
        XCTAssertEqual(reopenedTools.value as? String, "read, bash, codemode")
        let reopenedPlugins = app.buttons["agent.nativeEdit.plugins"]
        scrollIntoView(reopenedPlugins)
        XCTAssertEqual(reopenedPlugins.value as? String, "1 selected")
        let reopenedMcp = app.buttons["agent.nativeEdit.mcpServers"]
        scrollIntoView(reopenedMcp)
        XCTAssertEqual(reopenedMcp.value as? String, "2 selected")
        tapScrolledIntoView(reopenedTools)
        let reopenedCodemode = app.switches["agent.nativeEdit.optionalTool.codemode"]
        scrollIntoView(reopenedCodemode)
        XCTAssertTrue(reopenedCodemode.waitUntilExists(timeout: 10))
        XCTAssertEqual(reopenedCodemode.value as? String, "1", "codemode must remain on after reopen")
        app.buttons.matching(identifier: "BackButton").firstMatch.tap()
        tapBarButton(cancelButton)
        XCTAssertTrue(app.navigationBars["Edit Agent"].waitUntilGone(timeout: 10))
        assertRunning()
    }

    /// An Agent's prompt opens in our editor from the reader's pencil; typing
    /// writes nothing with Auto-Save off, Done asks, and Save writes through the
    /// Agent with the mode the record already had and returns to the definition
    /// reader showing the new text. The … menu keeps Edit with Session.
    func testAgentPromptReaderEditsInPlace() {
        launch(page: "agents")
        let row = app.buttons["agents.row.agent-design"]
        XCTAssertTrue(row.waitUntilExists(timeout: 10), "Agents list did not load")
        row.tap()
        let definition = app.buttons["agents.detail.definition"]
        XCTAssertTrue(definition.waitUntilExists(timeout: 10), "Agent detail did not load")
        tapScrolledIntoView(definition)

        let pencil = app.buttons["workspace-file-editor.edit"]
        XCTAssertTrue(pencil.waitUntilExists(timeout: 10), "The prompt reader has no pencil")
        let more = app.barOverflowButton
        XCTAssertTrue(more.exists, "The prompt reader keeps Edit with Session in its … menu")
        attachScreenshot("agent-prompt-reader")
        assertRunning()

        tapBarButton(pencil)
        let text = app.textViews["workspace-file-editor.text"]
        XCTAssertTrue(text.waitUntilExists(timeout: 10), "The pencil did not open the editor")
        XCTAssertFalse(
            app.segmentedControls["agentPromptEditor.mode"].exists, // ax-id-guard: absent-on-purpose
            "The prompt editor edits text only; the Agent's own form holds the mode"
        )
        attachScreenshot("agent-prompt-editor")
        assertRunning()

        text.tap()
        text.typeText(" Ship it.")
        // Auto-Save is off by default: typing writes nothing, so the edit reaches
        // the Agent through Done's confirmation, not on its own.
        XCTAssertFalse(
            lastWrite.contains("PATCH /agents/agent-design"),
            "Typing must not write with Auto-Save off: \(lastWrite)"
        )
        tapBarButton(app.buttons["workspace-file-editor.done"])
        XCTAssertTrue(
            app.sheets["Save System Prompt?"].waitUntilExists(timeout: 5),
            "Done must ask before writing the Agent's prompt"
        )
        tapAlertAction("workspaceFileEditor.save")
        XCTAssertTrue(
            waitFor(
                lastWrite.contains("PATCH /agents/agent-design") && lastWrite.contains("Ship it"),
                timeout: 15
            ),
            "Save must write through the Agent: \(lastWrite)"
        )
        XCTAssertTrue(
            lastWrite.contains("\"mode\":\"append\""),
            "The save keeps the Agent's own mode: \(lastWrite)"
        )

        XCTAssertTrue(pencil.waitUntilExists(timeout: 10), "Save must return to the reader")
        // The reader shows the whole definition again, not the prompt alone.
        let definitionField = app.descendants(matching: .any)
            .matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "Pi Session Defaults", "Pi Session Defaults"))
            .firstMatch
        XCTAssertTrue(definitionField.waitUntilExists(timeout: 10), "The reader must still show the Agent's definition")
        let saved = app.descendants(matching: .any)
            .matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "Ship it.", "Ship it."))
            .firstMatch
        XCTAssertTrue(saved.waitUntilExists(timeout: 10), "The reader must show the saved prompt")
        assertRunning()
    }

    // MARK: SSH hosts

    func testSSHHostFormPushesAndGoesBack() {
        launch(page: "ssh-hosts")
        let add = app.buttons["sshTerminal.host.add"].firstMatch
        XCTAssertTrue(add.waitUntilExists(timeout: 10), "SSH host list did not appear")
        tapBarButton(add)
        let hostField = app.textFields["sshTerminal.host"]
        XCTAssertTrue(hostField.waitUntilExists(timeout: 5), "Add Host did not push the host form")
        assertRunning()
        app.buttons["BackButton"].firstMatch.tap()
        XCTAssertTrue(hostField.waitUntilGone(timeout: 10), "Back must pop the host form")
        XCTAssertTrue(add.waitUntilExists(timeout: 5), "Back must return to the host list")
        assertRunning()
    }

    // MARK: Themes and skills

    func testThemeRevisionSheet() {
        launch(page: "theme-import")
        let row = app.buttons["themes.row.paper"]
        XCTAssertTrue(row.waitUntilExists(timeout: 10), "Themes did not load")
        assertGuidedSheet(
            opener: {
                row.press(forDuration: 1.0)
                let edit = self.app.buttons["themes.row.paper.edit"]
                XCTAssertTrue(edit.waitUntilExists(timeout: 5), "Theme context menu did not open")
                edit.tap()
            },
            title: "Revise Paper"
        )
    }

    /// A server without Skill file editing: no pencil, and the … menu holds
    /// Edit with Session.
    func testSkillFileGuidedRevisionSheet() {
        launch(page: "skill-file-review")
        let more = app.barOverflowButton
        XCTAssertTrue(more.waitUntilExists(timeout: 10), "Skill file viewer did not load")
        XCTAssertFalse(app.buttons["workspace-file-editor.edit"].exists, "No editor means no pencil")
        assertGuidedSheet(
            opener: {
                self.tapBarButton(more)
                let edit = self.app.buttons["controlFile.editInSession"]
                XCTAssertTrue(edit.waitUntilExists(timeout: 5), "The overflow did not offer Edit with Session")
                self.attachScreenshot("skill-file-session-menu")
                edit.tap()
            },
            title: "Revise release"
        )
    }

    /// An extension that is a user-owned file: its page carries the compact
    /// Oppi bar for that extension.
    func testExtensionDetailShowsTheOppiBar() {
        launch(page: "extension-detail")
        assertCompactOppiBar(page: "extension-detail")
    }

    /// A server that edits Skill files: the pencil opens the editor on the same
    /// file, and its … menu holds Edit with Session. Typing saves through
    /// the Skill, and Done returns to the reader with both controls.
    func testSkillFileEditEntryEditsInPlaceOrWithSession() {
        launch(page: "skill-file-edit")
        let pencil = app.buttons["workspace-file-editor.edit"]
        XCTAssertTrue(pencil.waitUntilExists(timeout: 10), "Skill file edit entry did not load")
        let more = app.barOverflowButton
        XCTAssertTrue(more.exists, "The edit entry must offer Edit with Session in the … menu")
        attachScreenshot("skill-file-edit-entry")

        pencil.tap()
        let text = app.textViews["workspace-file-editor.text"]
        XCTAssertTrue(text.waitUntilExists(timeout: 10), "The pencil did not open the editor")
        text.tap()
        text.typeText("Ship it.")
        // Auto-Save is off by default, so typing writes nothing: the edit is the
        // person's to save, and Done asks first. The one write this makes is the
        // PUT, after Save.
        XCTAssertFalse(
            lastWrite.contains("PUT /files/current"),
            "Typing must not write with Auto-Save off: \(lastWrite)"
        )
        tapBarButton(app.buttons["workspace-file-editor.done"])
        XCTAssertTrue(
            app.sheets["Save SKILL.md?"].waitUntilExists(timeout: 5),
            "Done must ask before writing the Skill's own file"
        )
        attachScreenshot("skill-file-done-confirmation")
        tapAlertAction("workspaceFileEditor.save")
        XCTAssertTrue(
            waitFor(lastWrite.contains("PUT /files/current"), timeout: 15),
            "Save must write the edit through the Skill: \(lastWrite)"
        )
        XCTAssertTrue(pencil.waitUntilExists(timeout: 10), "Save did not return to the reader")
        assertRunning()

        assertGuidedSheet(
            opener: {
                self.tapBarButton(more)
                let edit = self.app.buttons["controlFile.editInSession"]
                XCTAssertTrue(edit.waitUntilExists(timeout: 5), "The overflow did not offer Edit with Session")
                edit.tap()
            },
            title: "Revise release"
        )
    }

    // MARK: Launch reuse

    // What a reused launch hands the next test (`ReusedHarnessLaunch`): the
    // state of a fresh process. Both tests run the same journey, so whichever
    // runs second, in any order, proves the one before left nothing behind:
    // the fixture server's write record, a presented sheet, or the keyboard.

    func testReusedLaunchStartsCleanFirst() {
        assertStartsCleanThenLeavesStateBehind()
    }

    func testReusedLaunchStartsCleanSecond() {
        assertStartsCleanThenLeavesStateBehind()
    }

    /// How many of the pair have run in this test process.
    private static var cleanStartRuns = 0

    private func assertStartsCleanThenLeavesStateBehind() {
        launch(page: "agents")
        defer { Self.cleanStartRuns += 1 }
        // The second of the pair must start from a reset of the first one's
        // process, or its clean start proves nothing. A fresh launch here means
        // reuse ended: the kill switch is off, or a test in between failed.
        if Self.cleanStartRuns > 0, ReusedHarnessLaunch.isEnabled(optedIn: Self.reusesLaunch) {
            let marker = app.descendants(matching: .any)[ReusedHarnessLaunch.markerID]
            XCTAssertGreaterThan(
                Int(marker.value as? String ?? "") ?? 0, 0,
                "The second of the pair must reuse the first one's launch"
            )
        }
        let row = app.buttons["agents.row.agent-design"]
        XCTAssertTrue(row.waitUntilExists(timeout: 10), "Agents list did not load")
        let editor = app.navigationBars["Edit Agent"]
        let sheet = app.navigationBars["Create Schedule"]
        XCTAssertEqual(lastWrite, "none", "A test must start with no write recorded")
        XCTAssertFalse(sheet.exists, "A test must start with no sheet presented")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "A test must start with the keyboard down")

        row.tap()
        let edit = app.buttons["agents.detail.edit"]
        XCTAssertTrue(edit.waitUntilExists(timeout: 10), "Agent detail did not load")
        tapBarButton(edit)
        XCTAssertTrue(editor.waitUntilExists(timeout: 10), "Edit Agent did not open")
        let name = app.textViews["agent.nativeEdit.name"]
        name.tap()
        name.typeText(" leftover")
        tapBarButton(app.buttons["agent.nativeEdit.save"])
        XCTAssertTrue(editor.waitUntilGone(timeout: 10), "Save must close the editor")
        XCTAssertTrue(waitFor(lastWrite.contains("leftover"), timeout: 10), "The save did not reach the host: \(lastWrite)")

        // Leave a sheet up with the keyboard in it.
        tapScrolledIntoView(app.buttons["agents.detail.schedule"])
        XCTAssertTrue(sheet.waitUntilExists(timeout: 10), "Create Schedule did not open")
        // The sheet's composer: the list's own sits under the sheet.
        let input = app.textViews.matching(identifier: "chat.input").allElementsBoundByIndex.last { $0.isHittable }
        XCTAssertNotNil(input, "Create Schedule has no composer")
        input?.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitUntilExists(timeout: 5), "The keyboard did not come up")
        assertRunning()
    }

    // MARK: Pairing and onboarding

    func testPairingApprovalSwipesAwayAndDenies() {
        launch(page: "pairing-approval")
        let prompt = app.navigationBars["Approve New Device?"]
        XCTAssertTrue(prompt.waitUntilExists(timeout: 10), "The pending approval did not present")
        XCTAssertEqual(app.staticTexts["pairing.approval.deviceName"].label, "Alex's iPad")
        attachScreenshot("pairing-approval")
        dragToBottom(prompt)
        XCTAssertTrue(prompt.waitUntilGone(timeout: 10), "Swipe-down must close the approval")
        assertRunning()

        launch(page: "pairing-approval")
        XCTAssertTrue(prompt.waitUntilExists(timeout: 10), "The pending approval did not present")
        // The controller blocks a denied approval and clears the prompt;
        // the binding change dismisses it. (The deny request itself waits for
        // a ready server transport, which the fixture connection lacks.)
        app.buttons["pairing.approval.deny"].tap()
        XCTAssertTrue(prompt.waitUntilGone(timeout: 10), "Deny must close the approval")
        assertRunning()
    }

    func testOnboardingManualEntrySheet() {
        launch(page: "onboarding-add-server")
        let moreWays = app.buttons["onboarding.moreWays"]
        XCTAssertTrue(moreWays.waitUntilExists(timeout: 10), "Onboarding did not load")
        moreWays.tap()
        let manual = app.buttons["onboarding.manual"]
        XCTAssertTrue(manual.waitUntilExists(timeout: 5), "More Ways to Connect does not offer manual entry")
        let entry = app.navigationBars["Connect Manually"]

        manual.tap()
        XCTAssertTrue(entry.waitUntilExists(timeout: 5), "Manual entry did not open in a navigation bar")
        tapBarButton(cancelButton)
        XCTAssertTrue(entry.waitUntilGone(timeout: 10), "Cancel must close manual entry")
        manual.tap()
        XCTAssertTrue(entry.waitUntilExists(timeout: 5), "Manual entry did not reopen")
        dragToBottom(entry)
        XCTAssertTrue(entry.waitUntilGone(timeout: 10), "Swipe-down must close manual entry")
        assertRunning()

        // An unsigned link names no server identity, so it cannot pair: the
        // field flags it and Connect stays off, so nothing is sent.
        manual.tap()
        XCTAssertTrue(entry.waitUntilExists(timeout: 5), "Manual entry did not reopen after the swipe")
        let connect = app.buttons["onboarding.manual.connect"]
        XCTAssertFalse(connect.isEnabled, "Connect needs an address and code, or a pairing link")

        // One method at a time, Code first.
        let method = app.segmentedControls["onboarding.manual.method"]
        XCTAssertTrue(method.waitUntilExists(timeout: 5), "Manual entry offers Code and Link")
        let link = app.textFields["onboarding.manual.link"]
        XCTAssertFalse(link.exists, "Code is the default and shows no link field")

        // An address and code pair over HTTPS only: http is flagged and Connect stays off.
        let address = app.textFields["onboarding.manual.address"]
        let code = app.textFields["onboarding.manual.code"]
        let insecure = "http://review.example.test"
        address.tap()
        address.typeText(insecure)
        let codeProblem = app.descendants(matching: .any)["onboarding.manual.codeProblem"]
        XCTAssertTrue(codeProblem.waitUntilExists(timeout: 5), "An http address must be flagged")
        address.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: insecure.count))
        address.typeText("https://review.example.test")
        XCTAssertTrue(codeProblem.waitUntilGone(timeout: 5), "An https address clears the notice")
        XCTAssertFalse(connect.isEnabled, "Connect needs a code too")
        code.tap()
        code.typeText("abcd-efgh-jkmn")
        XCTAssertTrue(connect.isEnabled, "A complete address and code enable Connect")

        method.buttons["Link"].tap()
        XCTAssertTrue(link.waitUntilExists(timeout: 5), "Link shows the link field")
        XCTAssertFalse(address.exists, "Link hides the address and code")
        XCTAssertFalse(connect.isEnabled, "Connect acts on the shown method: the link is empty")
        link.tap()
        link.typeText(
            "oppi://connect?v=3&payload=%7B%22v%22:3,%22host%22:%22127.0.0.1%22,%22port%22:1,"
                + "%22token%22:%22%22,%22pairingToken%22:%22pt_none%22,%22name%22:%22Unsigned%22%7D"
        )
        XCTAssertTrue(
            app.descendants(matching: .any)["onboarding.manual.invalidLink"].waitUntilExists(timeout: 5),
            "An unsigned link must be flagged in the field"
        )
        XCTAssertFalse(connect.isEnabled, "An unsigned link must not enable Connect")
        XCTAssertTrue(entry.exists, "Manual entry stays open on an unsigned link")

        method.buttons["Code"].tap()
        XCTAssertTrue(code.waitUntilExists(timeout: 5), "Code shows the address and code again")
        XCTAssertEqual(code.value as? String, "abcd-efgh-jkmn", "The code keeps its text")
        XCTAssertTrue(connect.isEnabled, "The kept address and code enable Connect again")
        XCTAssertFalse(app.descendants(matching: .any)["onboarding.failure"].exists, "Nothing was sent, so nothing failed")
        assertRunning()
    }

    /// Onboarding's Set Up a Computer, under I Have an Oppi Server, opens Tailscale as a sheet in a navigation
    /// controller: its Set Up a Mac or Linux Computer row pushes the Set Up a
    /// Computer screen inside the sheet, and Cancel closes it.
    func testOnboardingTailscaleSheetPushesSetUpAComputer() {
        launch(page: "onboarding-tailscale")
        let oppiServer = app.buttons["onboarding.oppiServer"]
        XCTAssertTrue(oppiServer.waitUntilExists(timeout: 10), "Onboarding did not load")
        oppiServer.tap()
        let connect = app.buttons["onboarding.tailscale"]
        XCTAssertTrue(connect.waitUntilExists(timeout: 5), "I Have an Oppi Server does not offer Set Up a Computer")
        connect.tap()
        let tailscale = app.navigationBars["Tailscale"]
        XCTAssertTrue(tailscale.waitUntilExists(timeout: 5), "Tailscale did not open in a navigation bar")
        assertRunning()

        let setUp = app.buttons["tailnet.checkMachine"]
        for _ in 0..<6 where !setUp.isHittable { app.swipeUp() }
        setUp.tap()
        XCTAssertTrue(app.navigationBars["Set Up a Computer"].waitUntilExists(timeout: 5), "Set Up a Computer was not pushed")
        attachScreenshot("onboarding-set-up-a-computer")
        assertRunning()
        app.buttons["BackButton"].firstMatch.tap()
        XCTAssertTrue(tailscale.waitUntilExists(timeout: 5), "Back must return to Tailscale")

        tapBarButton(cancelButton)
        XCTAssertTrue(tailscale.waitUntilGone(timeout: 10), "Cancel must close the Tailscale sheet")
        XCTAssertTrue(connect.waitUntilExists(timeout: 5))
        assertRunning()
    }

    // MARK: Shared checks

    /// A detail page's compact Oppi bar: one line at rest with no pills, the
    /// pills open with the keyboard, and typing enables Send. Sending is
    /// proved by the model and launch unit tests.
    private func assertCompactOppiBar(page: String) {
        let input = app.textViews["chat.input"]
        XCTAssertTrue(input.waitUntilExists(timeout: 10), "\(page) did not show the Oppi bar")
        let send = app.buttons["chat.send"]
        XCTAssertTrue(send.waitUntilExists(timeout: 5), "\(page) did not show Send")
        let model = app.buttons["session.toolbar.model"]
        XCTAssertFalse(send.isEnabled, "Send must wait for a request")
        XCTAssertFalse(model.exists, "The compact bar shows no pills at rest")
        attachScreenshot("\(page)-oppi-bar-rest")
        input.tap()
        XCTAssertTrue(model.waitUntilExists(timeout: 5), "Focus must open the pills")
        input.typeText("Make it shorter")
        XCTAssertTrue(waitFor(send.isEnabled, timeout: 10), "Typing must enable Send")
        attachScreenshot("\(page)-oppi-bar-expanded")
        assertRunning()
    }

    /// A guided control-session sheet: Cancel (`finish()` at the root of the
    /// router's navigation controller), then swipe-down, then it opens again.
    private func assertGuidedSheet(opener: () -> Void, title: String) {
        let sheet = app.navigationBars[title]
        opener()
        XCTAssertTrue(sheet.waitUntilExists(timeout: 5), "\(title) did not open in a navigation bar")
        attachScreenshot(title)
        assertRunning()
        tapBarButton(cancelButton)
        XCTAssertTrue(sheet.waitUntilGone(timeout: 10), "Cancel must close \(title)")
        opener()
        XCTAssertTrue(sheet.waitUntilExists(timeout: 5), "\(title) did not reopen")
        dragToBottom(sheet)
        XCTAssertTrue(sheet.waitUntilGone(timeout: 10), "Swipe-down must close \(title)")
        opener()
        XCTAssertTrue(sheet.waitUntilExists(timeout: 5), "\(title) did not reopen after the swipe")
        tapBarButton(cancelButton)
        XCTAssertTrue(sheet.waitUntilGone(timeout: 10))
        assertRunning()
    }

    /// A reviewable Markdown sheet: its dismiss control, then swipe-down.
    private func assertReviewSheet(opener: () -> Void) {
        let dismiss = app.buttons["fullScreen.code.close"]
        opener()
        XCTAssertTrue(dismiss.waitUntilExists(timeout: 5), "The review sheet did not open")
        // The leave control keeps one id in every mode; a sheet's reads Done, a pushed viewer's reads Back.
        XCTAssertEqual(dismiss.label, "Done", "The review must open as a sheet, not a pushed viewer")
        attachScreenshot("review-sheet")
        assertRunning()
        dismiss.tap()
        XCTAssertTrue(dismiss.waitUntilGone(timeout: 10), "Its dismiss control must close the review sheet")
        opener()
        XCTAssertTrue(dismiss.waitUntilExists(timeout: 5), "The review sheet did not reopen")
        dragToBottom(dismiss)
        XCTAssertTrue(dismiss.waitUntilGone(timeout: 10), "Swipe-down must close the review sheet")
        opener()
        XCTAssertTrue(dismiss.waitUntilExists(timeout: 5), "The review sheet did not reopen after the swipe")
        dismiss.tap()
        XCTAssertTrue(dismiss.waitUntilGone(timeout: 10))
        assertRunning()
    }

    /// Bar items in a router sheet report no hit point ({-1, -1}) to XCTest,
    /// so tap the center of their frame.
    private func tapBarButton(_ element: XCUIElement) {
        XCTAssertTrue(element.waitUntilExists(timeout: 5), "\(element) is missing")
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    /// One action of the confirmation Done opens, by the identifier the app set
    /// on it. UIKit's alert action carries that identifier on two elements — the
    /// action's button and the element inside it — so a plain subscript is
    /// ambiguous and the query takes the first. An alert action is hittable, so
    /// this taps it directly rather than through `tapBarButton`.
    private func tapAlertAction(_ identifier: String) {
        let action = app.buttons.matching(identifier: identifier).firstMatch
        XCTAssertTrue(action.waitUntilExists(timeout: 5), "The confirmation has no \(identifier)")
        action.tap()
    }

    private func launch(page: String, writeDelay: Int = 0) {
        launchSettingsSweep(page: page, showsWrites: true, writeDelay: writeDelay)
    }

    /// Schedules opens on the Calendar (`SchedulesViewController.chosenMode`),
    /// and the sweep's fixture answers no calendar request, so the schedule rows
    /// these tests drive sit one segment away, in the List view.
    private func showScheduleList() {
        let list = app.segmentedControls["schedules.mode"].buttons["List"]
        XCTAssertTrue(list.waitUntilExists(timeout: 10), "The Schedules view switch did not appear")
        XCTAssertTrue(waitFor(list.isHittable, timeout: 10), "The List | Calendar switch can take a tap")
        list.tap()
        XCTAssertTrue(waitFor(list.isSelected, timeout: 5), "The switch must show the List")
    }

    /// Swipe-down from `element` to the bottom of the screen. `swipeDown()`
    /// stays inside the element's frame, too short to dismiss a sheet.
    private func dragToBottom(_ element: XCUIElement) {
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98))
        start.press(forDuration: 0.1, thenDragTo: bottom, withVelocity: .fast, thenHoldForDuration: 0)
    }

    /// Brings a row below the fold on screen without tapping it.
    private func scrollIntoView(_ element: XCUIElement, swipes: Int = 5) {
        var count = 0
        while !(element.exists && element.isHittable), count < swipes {
            app.swipeUp()
            count += 1
        }
    }

    /// The Duo's shorter outer display can start a row below the fold.
    private func tapScrolledIntoView(_ element: XCUIElement) {
        var swipes = 0
        while !(element.exists && element.isHittable), swipes < 6 {
            app.swipeUp()
            swipes += 1
        }
        element.tap()
    }

    /// Waits default to 10 s in `waitFor`: a loaded pool simulator can take
    /// several seconds to finish a sheet's dismissal animation.

    /// `Button(role: .cancel)` draws the system cancel control. Bar items can
    /// sit outside the navigation bar element: the iPhone Duo moves them to a
    /// vertical rail.
    /// The front-most one: presented controllers come last in the tree. Add
    /// Server onboarding's own Cancel stays under its sheets, so it is left out.
    private var cancelButton: XCUIElement {
        let matches = app.buttons.matching(NSPredicate(
            format: "label IN %@ AND identifier != %@",
            ["Cancel", "Close"],
            "onboarding.cancel"
        ))
        return matches.element(boundBy: max(matches.count - 1, 0))
    }
}
