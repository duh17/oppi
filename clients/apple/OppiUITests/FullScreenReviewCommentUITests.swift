import CoreGraphics
import ImageIO
import XCTest

@MainActor
final class FullScreenReviewCommentUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Full-screen review comment UI test is simulator-only")
#endif
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        app = nil
    }

    func testFullScreenCodeSelectionShowsNativeActionBar() throws {
        launchReviewCommentHarness()

        XCTAssertTrue(
            app.barOverflowButton.waitUntilExists(timeout: 5),
            "The full-screen reader did not expose its … menu"
        )
        XCTAssertFalse(
            app.buttons["workspace-file-editor.edit"].exists,
            "Held text has no pencil; its session is the only edit entry"
        )
        XCTAssertFalse(
            app.buttons["fullscreen-code.review-comments.stash"].exists,
            "Empty full-screen reader should not show staged-comment stash chrome"
        )

        selectHarnessCodeRange()

        let commentAction = try XCTUnwrap(
            waitForActionBarElement(named: "Comment", timeout: 5),
            "Native selection action bar did not expose Comment"
        )
        let copyAction = try XCTUnwrap(
            waitForActionBarElement(named: "Copy", timeout: 2),
            "Native selection action bar did not expose Copy"
        )
        let dictateAction = app.menuItems["review-comment.dictate"]
        XCTAssertTrue(
            dictateAction.waitUntilExists(timeout: 2),
            "Native selection action bar did not expose the dictate-comment mic"
        )
        XCTAssertEqual(dictateAction.label, "Dictate Comment")
        XCTAssertLessThan(dictateAction.frame.minX, commentAction.frame.minX)
        XCTAssertTrue(commentAction.exists)
        XCTAssertTrue(copyAction.exists)
        saveScreenshot(name: "fullscreen-review-comment-action-bar")

        tapElement(commentAction)
        XCTAssertTrue(
            app.descendants(matching: .any)["review-comment.inline-composer"].waitUntilExists(timeout: 5),
            "Native Comment action did not open the inline comment composer"
        )
        saveScreenshot(name: "fullscreen-review-comment-inline-composer")
    }

    func testSavingInlineCommentRevealsStashAndOpensSheet() throws {
        launchReviewCommentHarness()

        XCTAssertFalse(app.buttons["fullscreen-code.review-comments.stash"].exists)

        selectHarnessCodeRange()
        let commentAction = try XCTUnwrap(
            waitForActionBarElement(named: "Comment", timeout: 5),
            "Native selection action bar did not expose Comment"
        )
        tapElement(commentAction)
        XCTAssertTrue(
            app.descendants(matching: .any)["review-comment.inline-composer"].waitUntilExists(timeout: 5),
            "Native Comment action did not open the inline comment composer"
        )

        let input = app.textViews["review-comment.inline-input"]
        XCTAssertTrue(input.waitUntilExists(timeout: 3), "Inline composer did not expose the comment input")
        let fixChip = app.buttons["Fix"]
        if fixChip.waitUntilExists(timeout: 2) {
            tapElement(fixChip)
        } else {
            tapElement(input)
            input.typeText("Looks good")
        }

        let saveButton = app.buttons["review-comment.inline-save"]
        XCTAssertTrue(saveButton.waitUntilExists(timeout: 3), "Inline composer did not expose Save comment")
        if !saveButton.isEnabled {
            tapElement(input)
            input.typeText("Looks good")
        }
        XCTAssertTrue(saveButton.isEnabled, "Save comment stayed disabled after entering a comment")
        tapElement(saveButton)

        XCTAssertTrue(
            app.descendants(matching: .any)["review-comment.inline-composer"].waitUntilGone(timeout: 5),
            "Inline composer should dismiss after a successful save"
        )
        XCTAssertEqual(
            waitForDiagnostic("diag.reviewComment.stagedCount", timeout: 5, matching: { $0 == 1 }),
            1,
            "Inline save did not stage a review comment"
        )

        let stashButton = stashButtonElement()
        XCTAssertTrue(
            stashButton.waitUntilExists(timeout: 5),
            "Saving an inline comment did not reveal the staged-comment stash"
        )
        XCTAssertEqual(stashButton.label, "Staged Comments")
        XCTAssertEqual(stashButton.value as? String, "1 staged comment")

        tapElement(stashButton)
        let stashNavigation = app.navigationBars["1 review comment staged"]
        XCTAssertTrue(
            stashNavigation.waitUntilExists(timeout: 5),
            "Stash button did not present the staged comments sheet"
        )
        let doneButton = stashNavigation.buttons["Close"]
        XCTAssertTrue(doneButton.waitUntilExists(timeout: 2))

        tapElement(doneButton)
        XCTAssertTrue(
            app.barOverflowButton.waitUntilExists(timeout: 5),
            "Closing the stash sheet should return to the document"
        )
        XCTAssertTrue(stashButton.waitUntilExists(timeout: 2))
    }

    func testEmbeddedReviewReaderExposesBackAndSessionActions() throws {
        launchReviewCommentHarness(embedded: true)

        XCTAssertTrue(app.buttons["fullScreen.code.close"].waitUntilExists(timeout: 5))
        let more = app.barOverflowButton
        XCTAssertTrue(more.waitUntilExists(timeout: 2), "The embedded reader lost its … menu")
        XCTAssertFalse(app.buttons["fullscreen-code.review-comments.stash"].exists)

        app.buttons["fullScreen.code.close"].tap()
        XCTAssertEqual(
            waitForDiagnostic("diag.embedded.backCount", timeout: 2, matching: { $0 == 1 }),
            1,
            "Embedded reader back chrome did not call the NavigationStack dismissal action"
        )

        // The … menu is the reader's whole edit entry for held text.
        tapElement(more)
        XCTAssertTrue(
            app.buttons["controlFile.editInSession"].waitUntilExists(timeout: 2),
            "The overflow did not offer Edit with Session"
        )
    }

    /// Customize for the reader's bar, from its … menu, as a sheet: turning
    /// Copy off moves it from the bar into the menu, and Reset to Default
    /// brings it back.
    func testReaderBarCustomizeMovesAButtonIntoTheMenuAndResets() throws {
        launchReviewCommentHarness()
        let copy = app.buttons["fullscreen-code.copy"]
        XCTAssertTrue(copy.waitUntilExists(timeout: 5), "Copy is on the default reader bar")
        saveScreenshot(name: "reader-bar-default")
        openReaderCustomize()
        saveScreenshot(name: "reader-bar-customize")
        let toggle = app.switches["settings.reader.bar.copy"]
        XCTAssertTrue(toggle.waitUntilExists(timeout: 5), "Customize lists Copy")
        toggle.tap()
        app.buttons["barCustomize.done"].tap()
        XCTAssertTrue(copy.waitUntilGone(timeout: 5), "A button turned off leaves the bar")

        tapElement(app.barOverflowButton)
        XCTAssertTrue(app.buttons["fileViewer.menu.copy"].waitUntilExists(timeout: 5), "…and is in the … menu")
        saveScreenshot(name: "reader-bar-menu")
        app.buttons["fileViewer.menu.customize"].tap()
        // Reset to Default sits under the list, below the medium sheet's fold.
        let reset = app.buttons["settings.reader.bar.reset"]
        let list = app.collectionViews["settings.reader.bar.list"]
        for _ in 0..<4 where !(reset.exists && reset.isHittable) { list.swipeUp() }
        XCTAssertTrue(reset.waitUntilExists(timeout: 5), "A customized bar offers Reset to Default")
        reset.tap()
        app.buttons["barCustomize.done"].tap()
        XCTAssertTrue(copy.waitUntilExists(timeout: 5), "Reset to Default puts Copy back on the bar")
    }

    private func openReaderCustomize() {
        let more = app.barOverflowButton
        XCTAssertTrue(more.waitUntilExists(timeout: 5), "The reader has a … menu")
        tapElement(more)
        let customize = app.buttons["fileViewer.menu.customize"]
        XCTAssertTrue(customize.waitUntilExists(timeout: 5), "The … menu offers Edit")
        XCTAssertEqual(customize.label, "Edit", "the customize item is the one word every bar uses")
        customize.tap()
        XCTAssertTrue(app.navigationBars["Edit"].waitUntilExists(timeout: 5), "Edit opened its sheet, titled like the item")
    }

    func testFullScreenCodeSelectionPaintsVisibleHighlight() throws {
        launchReviewCommentHarness()
        let beforeSelection = app.screenshot()

        selectHarnessCodeRange()
        _ = waitForActionBarElement(named: "Comment", timeout: 5)
        let afterSelection = app.screenshot()
        saveScreenshot(beforeSelection, name: "fullscreen-review-comment-before-selection")
        saveScreenshot(afterSelection, name: "fullscreen-review-comment-after-selection")

        let addedTintPixels = try addedSelectionTintPixelCount(before: beforeSelection, after: afterSelection)
        XCTAssertGreaterThan(
            addedTintPixels,
            18_000,
            "Selected text should paint a visible blue highlight, not just blue grab handles. Added tint pixels: \(addedTintPixels)."
        )
    }

    private func launchReviewCommentHarness(
        embedded: Bool = false
    ) {
        app = OppiTestLaunch.makeApp()
        app.launchArguments.append("--fullscreen-review-comment-harness")
        app.launchEnvironment["PI_FULLSCREEN_REVIEW_COMMENT_HARNESS"] = "1"
        if embedded {
            app.launchArguments.append("--fullscreen-embedded-review-harness")
            app.launchEnvironment["PI_FULLSCREEN_REVIEW_COMMENT_HARNESS_EMBEDDED"] = "1"
        }
        app.launch()

        XCTAssertTrue(
            app.descendants(matching: .any)["harness.ready"].waitUntilExists(timeout: 10),
            "Full-screen review comment harness did not become ready"
        )
    }

    private func selectHarnessCodeRange() {
        let selectButton = app.buttons["harness.reviewComment.select"]
        XCTAssertTrue(selectButton.waitUntilExists(timeout: 5), "Select-code harness control did not appear")
        selectButton.tap()
    }

    private func stashButtonElement() -> XCUIElement {
        app.buttons["fullscreen-code.review-comments.stash"].firstMatch
    }

    private func waitForDiagnostic(
        _ id: String,
        timeout: TimeInterval,
        matching predicate: (Int) -> Bool
    ) -> Int {
        let deadline = Date().addingTimeInterval(timeout)
        let element = app.descendants(matching: .any)[id]
        var lastValue: Int?

        while Date() < deadline {
            if element.waitUntilExists(timeout: 0.2), let value = parseDiagnosticValue(element) {
                lastValue = value
                if predicate(value) {
                    return value
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }

        XCTFail("Diagnostic \(id) did not reach an accepted value; last=\(lastValue.map(String.init) ?? "nil")")
        return lastValue ?? -1
    }

    private func parseDiagnosticValue(_ element: XCUIElement) -> Int? {
        let candidates = [element.value as? String, element.label]
        for candidate in candidates {
            guard let raw = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                continue
            }
            if let value = Int(raw) { return value }
            if let range = raw.range(of: "-?\\d+", options: .regularExpression) {
                return Int(String(raw[range]))
            }
        }
        return nil
    }

    private func waitForActionBarElement(named title: String, timeout: TimeInterval) -> XCUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            let candidates = [
                app.buttons[title],
                app.menuItems[title],
                app.staticTexts[title],
                app.descendants(matching: .any)[title],
            ]
            if let match = candidates.first(where: { $0.exists }) {
                return match
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return nil
    }

    private func tapElement(_ element: XCUIElement) {
        if element.isHittable {
            element.tap()
        } else {
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
    }

    private func addedSelectionTintPixelCount(before: XCUIScreenshot, after: XCUIScreenshot) throws -> Int {
        let beforeImage = try rgbaImage(from: before.pngRepresentation)
        let afterImage = try rgbaImage(from: after.pngRepresentation)
        XCTAssertEqual(beforeImage.width, afterImage.width)
        XCTAssertEqual(beforeImage.height, afterImage.height)

        let pixelCount = min(beforeImage.bytes.count, afterImage.bytes.count) / 4
        var count = 0
        for pixel in 0..<pixelCount {
            let offset = pixel * 4
            let beforeR = Int(beforeImage.bytes[offset])
            let beforeG = Int(beforeImage.bytes[offset + 1])
            let beforeB = Int(beforeImage.bytes[offset + 2])
            let afterR = Int(afterImage.bytes[offset])
            let afterG = Int(afterImage.bytes[offset + 1])
            let afterB = Int(afterImage.bytes[offset + 2])
            let afterA = Int(afterImage.bytes[offset + 3])

            let beforeAlreadyBlue = beforeB > beforeR + 18 && beforeB > beforeG + 8
            let afterSelectionBlue = afterB > afterR + 18 && afterB > afterG + 8
            let shiftedTowardBlue = afterB - beforeB >= 8 || beforeR - afterR >= 18
            if afterA > 200, afterSelectionBlue, !beforeAlreadyBlue, shiftedTowardBlue {
                count += 1
            }
        }
        return count
    }

    private struct RGBAImage {
        let width: Int
        let height: Int
        let bytes: [UInt8]
    }

    private func rgbaImage(from pngData: Data) throws -> RGBAImage {
        let imageSource = try XCTUnwrap(CGImageSourceCreateWithData(pngData as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return RGBAImage(width: width, height: height, bytes: bytes)
    }

    private func saveScreenshot(name: String) {
        saveScreenshot(app.screenshot(), name: name)
    }

    private func saveScreenshot(_ screenshot: XCUIScreenshot, name: String) {
        let attachment = XCTAttachment(uprightScreenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        let directory = URL(fileURLWithPath: "/tmp/oppi-screenshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let outputURL = directory.appendingPathComponent("\(name).png")
        try? screenshot.uprightPNG.write(to: outputURL, options: .atomic)
    }
}
