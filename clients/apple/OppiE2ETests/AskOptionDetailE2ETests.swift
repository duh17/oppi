import Foundation
import UIKit
import XCTest

/// An Ask whose question explains itself and whose options each carry a detail
/// page, against the real server: the card shows the context and marks the
/// options with details; their "View details" link opens the page in the reader with the
/// workspace screenshot it embeds; the reader pages between the options; its
/// HTML mockup link opens the file as the visible screen, from a page opened on
/// the card or over the expanded sheet; and Choose answers with that option's
/// value, in the same answer format as a tap.
///
/// The screenshots and HTML mockups live in a lab workspace
/// (`Fixtures/ask-layout-*`). The harness sends the request the `ask` tool
/// would, so no model turn is needed. Run through
/// `clients/apple/scripts/e2e.sh --native --only-testing OppiE2ETests/AskOptionDetailE2ETests`
/// (iPad: `OPPI_SIM_DEVICE_PROFILE=ipad`); screenshots land in
/// `/tmp/oppi-screenshots/ask-previews-*.png`.
@MainActor
final class AskOptionDetailE2ETests: E2ETestCase {
    nonisolated(unsafe) private var sessionId = ""

    private static let requestId = "ask-layout-previews"
    private static let layouts: [(value: String, label: String, description: String, detail: String)] = [
        (
            "compact",
            "Compact rows",
            "One line per session, most rows on screen",
            """
            ![Compact rows](ask-layout-compact.png)

            One line per session with a status dot and the time since it last changed. About **16 rows** fit on an iPhone 16 Pro, twice today's list.

            - Fastest to scan a long list
            - Loses the last-message preview; you open a session to see where it stands

            [Open the HTML mockup](ask-layout-compact.html)
            """
        ),
        (
            "cards",
            "Cards with a preview",
            "Two lines of the latest message under each title",
            """
            ![Cards with a preview](ask-layout-cards.png)

            Each session is a card with the latest message and its tags. A waiting session says what it waits for.

            - Shows where every session stands without opening it
            - Only **5 sessions** fit on screen, so long lists scroll more

            [Open the HTML mockup](ask-layout-cards.html)
            """
        ),
        (
            "grouped",
            "Grouped by status",
            "Needs you, Working, Done today, Earlier",
            """
            ![Grouped by status](ask-layout-grouped.png)

            Sessions sort into **Needs you**, **Working**, **Done today**, and a folded **Earlier** group.

            - What needs you is always first
            - A session moves between groups as it changes, which can feel jumpy

            [Open the HTML mockup](ask-layout-grouped.html)
            """
        ),
    ]

    override var e2eLaunchesSessionsInboxOnly: Bool { true }
    override var e2eAutoCreatesSessionOnLaunch: Bool { false }
    override var e2eRequiresFreshLaunch: Bool { true }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchArguments += [
            "-dev.chenda.Oppi.theme.mode", "manual",
            "-dev.chenda.Oppi.theme.id", "dark",
        ]
    }

    override func seedE2EFixtures() throws {
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let directory = "session-list-\(suffix)"
        var hostMount = ""
        for layout in Self.layouts {
            for ext in ["png", "html"] {
                let name = "ask-layout-\(layout.value)"
                hostMount = try createLabWorkspaceFileFixture(
                    directoryName: directory,
                    filename: "\(name).\(ext)",
                    base64: try E2EFixtures.data(name, ext).base64EncodedString()
                ).hostMount
            }
        }
        let workspaceId = try createLabWorkspace(named: "Session list \(suffix)", hostMount: hostMount)
        let created = try e2eLabAPIJSON(
            method: "POST",
            path: "/workspaces/\(workspaceId)/sessions",
            body: ["name": "Session list redesign"]
        )
        sessionId = try XCTUnwrap((created["session"] as? [String: Any])?["id"] as? String, "Session create missing id")
    }

    func testOptionDetailsOpenInTheReaderPageAndChoose() throws {
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        XCTAssertTrue(app.collectionViews["workspace.sessionList"].waitForExistence(timeout: 20), "All Sessions did not appear")
        openSessionDeepLink(id: sessionId)
        _ = try e2eLabAPIJSON(method: "DELETE", path: "/e2e/ui/sessions/\(sessionId)/responses")

        try sendHarnessMessage([
            "type": "extension_ui_request",
            "id": Self.requestId,
            "method": "ask",
            "allowCustom": true,
            "questions": [[
                "id": "layout",
                "question": "Which layout should the session list use on iPhone?",
                "context": """
                Some workspaces now hold **60+ sessions**, and finding the one that needs you takes scrolling. \
                All three layouts keep today's swipe actions and search. Each option has a screenshot and an HTML mockup.
                """,
                "options": Self.layouts.map { layout in
                    [
                        "value": layout.value,
                        "label": layout.label,
                        "description": layout.description,
                        "detail": layout.detail,
                    ]
                },
            ]],
        ])

        // The card: the question, its context under it, and every option marked as having details.
        let compact = cardOption("compact")
        XCTAssertTrue(compact.waitForExistence(timeout: 15), "The Ask card did not appear")
        XCTAssertEqual(compact.value as? String, "Not selected")
        Thread.sleep(forTimeInterval: 1.5)
        try saveLabScreenshot(name: "ask-previews-card-\(device)")

        // "View details" opens the option's page without answering.
        tapViewDetails(of: compact)
        let choose = app.buttons["ask.detail.choose"]
        XCTAssertTrue(choose.waitForExistence(timeout: 10), "The option's detail page did not open")
        XCTAssertTrue(app.staticTexts["Compact rows"].exists, "The detail page does not name its option")
        XCTAssertTrue(app.staticTexts["Option 1 of 3"].exists)
        XCTAssertTrue(
            try harnessResponses().isEmpty,
            "Opening an option's details must not answer the Ask"
        )
        Thread.sleep(forTimeInterval: 2)
        try saveLabScreenshot(name: "ask-previews-detail-compact-\(device)")

        // The reader's bar pages through the options.
        tap(app.buttons["ask.detail.next"], named: "next option", timeout: 5)
        XCTAssertTrue(app.staticTexts["Option 2 of 3"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Cards with a preview"].exists)
        Thread.sleep(forTimeInterval: 2)
        try saveLabScreenshot(name: "ask-previews-detail-cards-\(device)")
        tap(app.buttons["ask.detail.next"], named: "next option", timeout: 5)
        XCTAssertTrue(app.staticTexts["Option 3 of 3"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["ask.detail.next"].isEnabled, "The last option has no next page")
        Thread.sleep(forTimeInterval: 2)
        try saveLabScreenshot(name: "ask-previews-detail-grouped-\(device)")

        // The mockup link opens the file above the option's page.
        try openMockupLink(route: "card", device: device)

        // From a detail opened over the expanded sheet it opens above both.
        openSessionDeepLink(id: sessionId)
        tap(app.descendants(matching: .any)["ask.expand"], named: "expand", timeout: 10)
        let sheetOption = app.scrollViews["ask.approval.scroll"].buttons["ask.option.cards"]
        XCTAssertTrue(sheetOption.waitForExistence(timeout: 10), "The cards option is not in the sheet")
        tapViewDetails(of: sheetOption, in: app.scrollViews["ask.approval.scroll"], leadingInset: 16)
        XCTAssertTrue(choose.waitForExistence(timeout: 10), "The detail did not open over the sheet")
        Thread.sleep(forTimeInterval: 1)
        try saveLabScreenshot(name: "ask-previews-detail-over-sheet-\(device)")
        try openMockupLink(route: "sheet", device: device)

        // Choose answers with the shown option, as a tap on its row would.
        tap(app.buttons["ask.expanded.collapse"], named: "collapse", timeout: 5)
        let grouped = cardOption("grouped")
        XCTAssertTrue(grouped.waitForExistence(timeout: 10), "The grouped option is not on the card")
        tapViewDetails(of: grouped)
        XCTAssertTrue(app.staticTexts["Option 3 of 3"].waitForExistence(timeout: 10))
        XCTAssertTrue(
            try harnessResponses().isEmpty,
            "Following links and paging must not answer the Ask"
        )
        tap(choose, named: "choose", timeout: 5)
        allowAISharingIfAsked()
        let response = try waitForHarnessResponse()
        let value = try XCTUnwrap(response["value"] as? String, "The answer has no value: \(response)")
        let answers = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any],
            "The answer is not a JSON object: \(value)"
        )
        XCTAssertEqual(answers["layout"] as? String, "grouped")
        XCTAssertEqual(answers.count, 1)
        XCTAssertFalse(choose.exists, "The detail page did not close after Choose")
    }

    /// An option row on the inline card; the expanded sheet draws rows with the same ids.
    private func cardOption(_ value: String) -> XCUIElement {
        app.scrollViews["chat.ask.scroll"].buttons["ask.option.\(value)"]
    }

    /// Taps a row's "View details ›" link, the last line at the row's leading
    /// inset (12 pt on the card, 16 pt in the sheet). The row is one VoiceOver
    /// element, so the link is reached by position. A row cut off at the
    /// bottom of its scroll view scrolls fully into view first.
    private func tapViewDetails(
        of row: XCUIElement,
        in scroll: XCUIElement? = nil,
        leadingInset: CGFloat = 12
    ) {
        let scroll = scroll ?? app.scrollViews["chat.ask.scroll"]
        var swipes = 0
        while row.frame.maxY > scroll.frame.maxY, swipes < 3 {
            scroll.swipeUp()
            swipes += 1
        }
        row.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 1))
            .withOffset(CGVector(dx: leadingInset + 28, dy: -14))
            .tap()
    }

    /// Taps the open detail page's mockup link and requires the file to be the
    /// screen in front, above the page, which is there again once the file closes.
    private func openMockupLink(route: String, device: String) throws {
        let link = app.links["Open the HTML mockup"]
        var swipes = 0
        while !(link.exists && link.isHittable), swipes < 6 {
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(link.isHittable, "The mockup link is not reachable in the detail (\(route))")
        link.tap()
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 15), "The mockup did not open (\(route))")
        XCTAssertTrue(
            page.staticTexts["Search 64 sessions"].waitForExistence(timeout: 15),
            "The mockup's content did not render (\(route))"
        )
        XCTAssertTrue(page.isHittable, "The mockup opened behind another screen (\(route))")
        Thread.sleep(forTimeInterval: 1)
        try saveLabScreenshot(name: "ask-previews-mockup-from-\(route)-\(device)")

        // Closed, it gives back the option it was opened from.
        // The option's page under it has a way out by the same name, out of reach.
        let leave = try XCTUnwrap(
            app.buttons.matching(identifier: "fullScreen.code.close").allElementsBoundByIndex.last(where: \.isHittable),
            "The mockup has no way out (\(route))"
        )
        tap(leave, named: "close mockup", timeout: 5)
        let choose = app.buttons["ask.detail.choose"]
        XCTAssertTrue(choose.waitForExistence(timeout: 10) && choose.isHittable, "The option's page did not come back (\(route))")
        tap(app.buttons["fullScreen.code.close"].firstMatch, named: "close option", timeout: 5)
    }

    // MARK: Harness

    /// The harness drops a message no socket is attached for; retry until the chat's stream is.
    private func sendHarnessMessage(_ message: [String: Any]) throws {
        let deadline = Date().addingTimeInterval(10)
        var subscribers = 0
        repeat {
            let response = try e2eLabAPIJSON(
                method: "POST",
                path: "/e2e/ui/sessions/\(sessionId)/message",
                body: message
            )
            subscribers = response["subscriberCount"] as? Int ?? 0
            if subscribers == 0 { RunLoop.current.run(until: Date().addingTimeInterval(0.25)) }
        } while subscribers == 0 && Date() < deadline
        XCTAssertGreaterThan(subscribers, 0, "No socket was attached for \(sessionId), so the Ask was dropped")
    }

    private func harnessResponses() throws -> [[String: Any]] {
        let response = try e2eLabAPIJSON(method: "GET", path: "/e2e/ui/sessions/\(sessionId)/responses")
        return (response["responses"] as? [[String: Any]] ?? []).filter { $0["id"] as? String == Self.requestId }
    }

    private func waitForHarnessResponse(timeout: TimeInterval = 10) throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let response = try harnessResponses().first { return response }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTFail("No answer recorded for \(Self.requestId)")
        return [:]
    }
}
