import XCTest

/// Wiring proof for inline Ask delayed auto-advance. Uses the lane-local
/// `ask-card-intent-regression` preview, not ScreenshotPreviewUITests.
///
/// Delay is the production `AskInlineAutoAdvanceController` with a parked wait.
/// Tests register pending, tap the real competing control, then release.
@MainActor
final class AskCardIntentUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Ask intent regression tests are simulator-only")
#endif
        continueAfterFailure = false
    }

    func testSelectionThenImmediateIgnoreDoesNotSkip() {
        launchIntentPreview()
        tapOption("alpha")
        waitForDelayPending()

        let ignore = inCardIgnore
        hold()
        XCTAssertTrue(ignore.waitUntilExists(timeout: 2), "In-card Skip should stay available after a selection")
        ignore.tap()

        XCTAssertTrue(questionTwo.waitUntilExists(timeout: 2), "In-card Skip should move to question two immediately")
        releaseDelay()
        XCTAssertFalse(
            questionThree.waitForExistence(timeout: 1),
            "Releasing a cancelled delay must not skip past Skip to question three"
        )
        saveScreenshot(name: "ask-intent-ignore")
    }

    func testSelectionThenCurrentPageDotDoesNotSkip() {
        launchIntentPreview()
        tapOption("alpha")
        waitForDelayPending()

        let currentDot = pageDot(1)
        XCTAssertTrue(currentDot.waitUntilExists(timeout: 2), "Current page dot Question 1 of 3 should be tappable")
        currentDot.tap()

        hold()
        XCTAssertTrue(questionOne.waitUntilExists(timeout: 2), "Tapping the current page dot should keep question one")
        releaseDelay()
        XCTAssertFalse(
            questionTwo.waitForExistence(timeout: 1),
            "Releasing a cancelled delay must not advance after the current page dot"
        )
        saveScreenshot(name: "ask-intent-page-dot")
    }

    func testSelectionThenExpandDoesNotSkip() {
        launchIntentPreview()
        tapOption("alpha")
        waitForDelayPending()

        let expand = app.descendants(matching: .any)["ask.expand"]
        XCTAssertTrue(expand.waitUntilExists(timeout: 2), "Expand ask request should be visible")
        expand.tap()

        let sheet = app.descendants(matching: .any)["ask.approval.scroll"]
        XCTAssertTrue(sheet.waitUntilExists(timeout: 3), "Expand ask request must open the expanded ask sheet")
        releaseDelay()
        XCTAssertFalse(
            questionTwo.waitForExistence(timeout: 1),
            "Releasing a cancelled delay must not change the expanded question"
        )
        saveScreenshot(name: "ask-intent-expand")
    }

    /// Composer X (`chat.askIgnore`) is the busy empty-ask control. Selecting an
    /// option sets a draft answer, `canSend` becomes true, and production replaces
    /// X with Send. Option-then-X is not a reachable race. This tests the reachable
    /// X path: decline-all before any answer, which still marks submitted.
    func testComposerXIgnoresRequestBeforeSelection() {
        launchIntentPreview()
        XCTAssertTrue(delayIdle.waitUntilExists(timeout: 2), "No delay should be pending before a selection")

        let composerIgnore = app.buttons["Decline request"]
        XCTAssertTrue(
            composerIgnore.waitUntilExists(timeout: 2),
            "Composer X (Decline request) is reachable only before a selectable answer makes Send the primary action"
        )
        composerIgnore.tap()

        XCTAssertTrue(
            app.staticTexts["Ignored all"].waitUntilExists(timeout: 2),
            "Composer X should ignore the whole request"
        )
        hold()
        XCTAssertTrue(questionOne.waitUntilExists(timeout: 2), "Composer X must not wait for store removal")
        XCTAssertFalse(composerIgnore.isEnabled, "Duplicate composer Ignore should be disabled while submit is in flight")
        saveScreenshot(name: "ask-intent-composer-x")
    }

    func testSameIdContentUpdateClampsPage() {
        launchIntentPreview()
        let lastDot = pageDot(3)
        XCTAssertTrue(lastDot.waitUntilExists(timeout: 2), "Last page dot should be tappable")
        lastDot.tap()
        XCTAssertTrue(questionThree.waitUntilExists(timeout: 2), "Page 3 should be reachable before replacement")

        let replace = app.buttons["Replace same-id content"]
        XCTAssertTrue(replace.waitUntilExists(timeout: 2), "Same-id replacement control should be visible")
        replace.tap()

        XCTAssertTrue(
            replacementQuestion.waitUntilExists(timeout: 2),
            "Same-id shorter content must clamp onto the replacement question"
        )
        XCTAssertFalse(questionThree.waitForExistence(timeout: 1), "Clamped page must not keep the old last question")
        saveScreenshot(name: "ask-intent-same-id")
    }

    func testTallAskCardScrollsInsideCappedSlot() {
        launchPreview(screen: "ask-card-tall-scroll", readyTimeout: 8)
        let scroll = app.scrollViews["chat.ask.scroll"]
        XCTAssertTrue(scroll.waitUntilExists(timeout: 5), "Ask slot scroll view missing")
        let last = app.descendants(matching: .any)["ask.option.omega"]
        XCTAssertTrue(last.waitUntilExists(timeout: 5), "Last Ask option missing from the tall card")
        XCTAssertFalse(
            app.keyboards.firstMatch.exists,
            "Tall Ask preview must start unfocused so the keyboard-down slot can be measured"
        )
        saveScreenshot(name: "ask-tall-keyboard-down")
        XCTAssertGreaterThanOrEqual(scroll.frame.minY, app.frame.minY + 20, "The card must stay under the screen's top")
        XCTAssertGreaterThan(scroll.frame.height, app.frame.height / 2, "A long question takes the room there is")
        let openHeight = scroll.frame.height

        let input = app.textViews["chat.input"]
        XCTAssertTrue(input.waitUntilExists(timeout: 5), "Composer input missing")
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitUntilExists(timeout: 5), "Keyboard did not appear")
        saveScreenshot(name: "ask-tall-keyboard-up")
        XCTAssertLessThan(scroll.frame.height, openHeight - 100, "The card gives the keyboard its room")
        XCTAssertGreaterThanOrEqual(scroll.frame.minY, app.frame.minY + 20, "The card must stay under the screen's top")
        XCTAssertLessThanOrEqual(input.frame.maxY, app.keyboards.firstMatch.frame.minY + 1, "The field stays above the keyboard")

        scroll.swipeUp()
        scroll.swipeUp()
        XCTAssertTrue(
            last.isHittable || last.frame.maxY <= scroll.frame.maxY + 8,
            "Last Ask option must be reachable by scrolling. last=\(last.frame) slot=\(scroll.frame)"
        )
        saveScreenshot(name: "ask-tall-keyboard-up-scrolled")
    }

    func testIgnoreHitTargetOutsideGlyph() {
        launchIntentPreview()
        let ignore = inCardIgnore
        XCTAssertTrue(ignore.waitUntilExists(timeout: 2), "In-card Skip should be visible")
        XCTAssertGreaterThanOrEqual(
            ignore.frame.height,
            44,
            "Skip hit frame height must be at least 44pt, not the caption glyph"
        )
        XCTAssertGreaterThanOrEqual(
            ignore.frame.width,
            44,
            "Skip hit frame width must be at least 44pt"
        )

        let outsideGlyph = ignore.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.88))
        outsideGlyph.tap()
        XCTAssertTrue(
            questionTwo.waitUntilExists(timeout: 2),
            "A tap in the padding around Skip must still skip"
        )
        saveScreenshot(name: "ask-intent-ignore-hit")
    }

    /// Fold the pending Ask to its bar, read the transcript, open it again:
    /// the transcript takes the freed room, the selections survive, and the
    /// header, the chevron, and the bar are all real controls.
    func testCollapseFreesTranscriptAndKeepsSelections() {
        launchPreview(screen: "ask-card-collapse", readyTimeout: 8)
        let transcript = app.descendants(matching: .any)["ask.collapse.transcript"]
        let collapse = app.buttons["ask.collapse"]
        let bar = app.buttons["ask.collapsedBar"]
        let optionA = app.descendants(matching: .any)["ask.option.a"]
        let optionC = app.descendants(matching: .any)["ask.option.c"]
        XCTAssertTrue(optionA.waitUntilExists(timeout: 5), "The multi-select card should open expanded")
        optionA.tap()
        optionC.tap()
        XCTAssertTrue(collapse.exists, "The open card offers the collapse chevron")
        XCTAssertEqual(collapse.value as? String, "Expanded")
        XCTAssertGreaterThanOrEqual(collapse.frame.width, 44)
        XCTAssertGreaterThanOrEqual(collapse.frame.height, 44)
        let openTranscriptHeight = transcript.frame.height
        saveScreenshot(name: "ask-collapse-1-expanded")

        collapse.tap()
        XCTAssertTrue(bar.waitUntilExists(timeout: 3), "Collapsing shows the one-line bar")
        XCTAssertEqual(bar.value as? String, "Collapsed")
        XCTAssertGreaterThanOrEqual(bar.frame.height, 44)
        XCTAssertTrue(bar.label.contains("Which should we pursue?"), "The bar carries the question: \(bar.label)")
        XCTAssertFalse(optionA.waitForExistence(timeout: 1) && optionA.isHittable, "Options hide while collapsed")
        XCTAssertGreaterThan(
            transcript.frame.height,
            openTranscriptHeight + 100,
            "The transcript should gain the room the card gave back"
        )
        XCTAssertTrue(app.textViews["chat.input"].exists, "The composer stays under the bar")
        saveScreenshot(name: "ask-collapse-2-collapsed")
        transcript.swipeUp()
        saveScreenshot(name: "ask-collapse-2b-transcript-scrolled")

        bar.tap()
        XCTAssertTrue(collapse.waitUntilExists(timeout: 3), "Tapping the bar opens the card again")
        XCTAssertEqual(optionA.value as? String, "Selected, multi-select")
        XCTAssertEqual(optionC.value as? String, "Selected, multi-select")
        XCTAssertEqual(app.descendants(matching: .any)["ask.option.d"].value as? String, "Not selected, multi-select")
        XCTAssertTrue(app.buttons["ask.decline"].waitUntilExists(timeout: 2), "Decline is reachable after expanding")
        saveScreenshot(name: "ask-collapse-3-reexpanded")

        let header = app.staticTexts["Question: Which should we pursue?"]
        XCTAssertTrue(header.waitUntilExists(timeout: 2), "The question header should be on screen")
        header.tap()
        XCTAssertTrue(bar.waitUntilExists(timeout: 3), "Tapping the header collapses the card too")
        saveScreenshot(name: "ask-collapse-4-header-tap")
    }

    /// A single-choice question with more context than the screen holds, whose options
    /// have detail pages: a tap on the option's title answers with it at once,
    /// with no detail page and no full-screen sheet in between.
    func testOptionTapChoosesItWhenContextIsLongAndOptionHasDetails() {
        launchPreview(screen: "ask-card-option-detail", readyTimeout: 8)
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let cards = app.descendants(matching: .any)["ask.option.cards"]
        XCTAssertTrue(cards.waitUntilExists(timeout: 5), "The option row should be on the card")
        saveScreenshot(name: "ask-option-detail-1-before-\(device)")

        scrollTo(cards)
        cards.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()

        XCTAssertTrue(
            app.staticTexts["Submitted cards"].waitUntilExists(timeout: 3),
            "One tap on the option must answer with it"
        )
        XCTAssertFalse(app.buttons["ask.detail.choose"].exists, "The tap must not open the option's detail page")
        XCTAssertFalse(app.descendants(matching: .any)["ask.approval.scroll"].exists, "The tap must not open the full sheet")
        XCTAssertEqual(cards.value as? String, "Selected")
        saveScreenshot(name: "ask-option-detail-2-chosen-\(device)")
    }

    /// "View details ›" on a row opens that option's page and answers nothing.
    func testViewDetailsOpensTheOptionPageWithoutAnswering() {
        launchPreview(screen: "ask-card-option-detail", readyTimeout: 8)
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let compact = app.descendants(matching: .any)["ask.option.compact"]
        XCTAssertTrue(compact.waitUntilExists(timeout: 5), "The option row should be on the card")

        scrollTo(compact)
        // The link sits at the row's leading inset, its last line of text.
        compact.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 1))
            .withOffset(CGVector(dx: 40, dy: -14))
            .tap()

        XCTAssertTrue(app.buttons["ask.detail.choose"].waitUntilExists(timeout: 5), "View details must open the page")
        XCTAssertTrue(app.staticTexts["Option 1 of 3"].exists, "The page should be the tapped option's")
        XCTAssertTrue(app.staticTexts["Waiting"].exists, "Opening details must not answer")
        saveScreenshot(name: "ask-option-detail-3-view-details-\(device)")
    }

    /// Scrolls the card until all of `option` stands in it.
    private func scrollTo(_ option: XCUIElement) {
        let scroll = app.scrollViews["chat.ask.scroll"]
        for _ in 0..<6 where option.frame.maxY > scroll.frame.maxY { scroll.swipeUp(velocity: .slow) }
        XCTAssertLessThanOrEqual(option.frame.maxY, scroll.frame.maxY, "The option must be reachable by scrolling")
    }

    private var inCardIgnore: XCUIElement {
        app.buttons["ask.ignore"]
    }
    private var delayPending: XCUIElement {
        app.staticTexts["Delay pending"]
    }
    private var delayIdle: XCUIElement {
        app.staticTexts["Delay idle"]
    }
    private var questionOne: XCUIElement {
        app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Intent question one")).firstMatch
    }
    private var questionTwo: XCUIElement {
        app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Intent question two")).firstMatch
    }
    private var questionThree: XCUIElement {
        app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Intent question three")).firstMatch
    }
    private var replacementQuestion: XCUIElement {
        app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Intent replacement only")).firstMatch
    }

    private func tapOption(_ value: String) {
        let labels = ["alpha": "Alpha", "bravo": "Bravo"]
        let label = labels[value] ?? value.capitalized
        let option = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
        XCTAssertTrue(option.waitUntilExists(timeout: 5), "Missing option \(label)")
        option.tap()
    }

    private func pageDot(_ number: Int) -> XCUIElement {
        app.buttons["Question \(number) of 3"]
    }

    private func waitForDelayPending() {
        XCTAssertTrue(
            delayPending.waitUntilExists(timeout: 2),
            "AskCard must register a pending auto-advance wait after the option tap"
        )
    }

    private func releaseDelay() {
        let release = app.buttons["Release delay"]
        XCTAssertTrue(release.waitUntilExists(timeout: 2), "Release delay control should be visible")
        release.tap()
    }

    private func launchIntentPreview() {
        launchPreview(screen: "ask-card-intent-regression", readyTimeout: 8)
        XCTAssertTrue(questionOne.waitUntilExists(timeout: 5), "Question one should be visible")
    }

    private func saveScreenshot(name: String) {
        let attachment = XCTAttachment(uprightScreenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        let dir = "/tmp/oppi-screenshots"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = "\(dir)/\(name).png"
        try? app.screenshot().uprightPNG.write(to: URL(fileURLWithPath: path))
    }
}
