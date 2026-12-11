import XCTest

/// Captures every Settings → Voice & Dictation On-Device Model state (dark theme) on iPhone and iPad.
@MainActor
final class CohereSettingsUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Cohere settings previews are simulator-only")
#endif
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
    }

    func testCaptureAllCohereSettingsStates() {
        let states: [(page: String, shot: String, expectsAction: Bool)] = [
            ("voice-cohere-none", "settings-nano-none", true),
            ("voice-cohere-downloading", "settings-downloading", true),
            ("voice-cohere-preparing", "settings-preparing", true),
            ("voice-cohere-ready", "settings-ready", true),
            ("voice-cohere-error", "settings-error", true),
            ("voice-cohere-unsupported", "settings-unsupported", false),
            ("voice-cohere-server-nodictation", "settings-server-nodictation", true),
        ]

        for entry in states {
            launchSettingsSweep(page: entry.page)
            XCTAssertTrue(
                app.staticTexts.matching(
                    NSPredicate(format: "label CONTAINS[c] %@", "On-Device Model")
                ).firstMatch.waitUntilExists(timeout: 8),
                "On-Device Model section header did not appear for \(entry.page)"
            )
            XCTAssertTrue(
                element("settings.voice.models.nano").waitUntilExists(timeout: 8),
                "Nano row did not appear for \(entry.page)"
            )
            if entry.expectsAction {
                XCTAssertTrue(
                    app.buttons["settings.voice.models.nano.action"].waitUntilExists(timeout: 5),
                    "Nano action button did not appear for \(entry.page)"
                )
            } else {
                XCTAssertFalse(
                    app.buttons["settings.voice.models.nano.action"].exists,
                    "Unsupported state should not show Nano action button"
                )
            }
            attachScreenshot(entry.shot)

            if entry.page == "voice-cohere-none" {
                // Capture open Dictation Engine menu with both choices
                app.buttons["settings.voice.engine"].firstMatch.tap()
                let serverChoice = app.buttons.matching(
                    NSPredicate(format: "label CONTAINS %@", "Server")
                ).firstMatch
                XCTAssertTrue(
                    serverChoice.waitUntilExists(timeout: 5),
                    "Engine menu did not open"
                )
                attachScreenshot("settings-menu")
                // Dismiss menu
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.1)).tap()
            }

            if entry.page == "voice-cohere-ready" {
                // Capture Delete confirmation action sheet
                app.buttons["settings.voice.models.nano.action"].firstMatch.tap()
                let deleteMenuAction = app.buttons["Delete Model"].firstMatch
                XCTAssertTrue(deleteMenuAction.waitUntilExists(timeout: 5), "Ready menu did not offer Delete Model")
                deleteMenuAction.tap()
                let sheetConfirm = app.staticTexts.matching(
                    NSPredicate(format: "label CONTAINS %@", "It frees")
                ).firstMatch
                XCTAssertTrue(
                    sheetConfirm.waitUntilExists(timeout: 5),
                    "Delete confirmation sheet did not appear"
                )
                attachScreenshot("settings-delete")
            }
            assertRunning()
        }
    }
}
