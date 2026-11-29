import Foundation
import XCTest

/// Live documents against a real paired server whose resource sampler is on.
///
/// Server Metrics is the first one: its charts page offers **Live Document**, which opens the
/// same samples as one static document over the server's `metrics/*` sources. The document reads
/// as it opens (the server ships it), keeps the server's pill, leads each chart with its value
/// now, has a range that is this device's own, and asks again as the sampler writes.
///
/// A note the app cannot tell the author of reads nothing until **Load live data**, and neither
/// does a chart in a chat reply, which then keeps the rows it read.
///
/// Screenshots land in `/tmp/oppi-screenshots/live-docs-*-{iphone,ipad}.png`.
@MainActor
final class LiveDocumentE2ETests: E2ETestCase, LiveDocumentJourney {
    nonisolated(unsafe) private var workspaceName = ""
    nonisolated(unsafe) private var notePath = ""

    override var e2eStartsInAutoCreatedChat: Bool { true }
    override var e2eRequiresFreshLaunch: Bool { true }
    override var e2eAutoOpenWorkspaceName: String { workspaceName }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchEnvironment["OPPI_E2E_AUTO_CREATE_SESSION"] = "1"
        application.launchEnvironment["OPPI_E2E_DIAGNOSTICS"] = "1"
    }

    override func seedE2EFixtures() throws {
        // The sources answer only while the sampler runs.
        _ = try e2eLabAPIJSON(method: "PUT", path: "/server/metrics/settings", body: ["enabled": true])
        let suffix = UUID().uuidString.prefix(8).lowercased()
        workspaceName = "live-docs-\(suffix)"
        let workspace = try createLabWorkspaceFileFixture(
            directoryName: workspaceName,
            filename: "README.md",
            base64: Data("# Live documents\n".utf8).base64EncodedString()
        )
        _ = try createLabWorkspace(named: workspaceName, hostMount: workspace.hostMount)
        notePath = try createLabWorkspaceFileFixture(
            directoryName: "live-docs-notes-\(suffix)",
            filename: "server-load.md",
            base64: Data(Self.note.utf8).base64EncodedString()
        ).filePath
    }

    func testANoteAndAChatReplyReadTheirSourcesOnlyAfterLoadLiveData() throws {
        waitForRequiredSplitStreamCapabilities()
        waitForWebSocketConnected()
        let sessionId = waitForFocusedSessionId(timeout: 20)
        try clearE2EHarnessResponses(sessionId: sessionId)
        let message = Self.reply + "\n\nThe note: [[\(notePath)|Open the server load note]]"
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_start"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "text_delta", "delta": message])
        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "message_end", "role": "assistant", "content": message, "persist": true,
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_end"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_settled"])

        // The reply's chart names a source: it shows what it would read, and reads nothing.
        let gate = app.buttons["liveData.gate.load"].firstMatch
        XCTAssertTrue(gate.waitForExistence(timeout: 30), "The reply's chart did not ask first: \(app.debugDescription)")
        XCTAssertFalse(element("vegaLite.chart.open.reply-cpu").exists)
        try shot("chat-gate")
        tap(gate, named: "Load live data")
        XCTAssertTrue(element("vegaLite.chart.open.reply-cpu").waitForExistence(timeout: 30), "The reply's chart did not draw")
        try shot("chat-loaded")

        // The note has controls: its bar leads with Load live data, and each block says what it reads.
        let link = app.links.matching(NSPredicate(format: "label CONTAINS %@", "Open the server load note")).firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 20), "The note link did not appear")
        tap(link, named: "note link")
        let load = app.buttons["document.loadLiveData"]
        XCTAssertTrue(load.waitForExistence(timeout: 25), "The note's bar has no Load live data: \(app.debugDescription)")
        XCTAssertTrue(app.buttons["document.control.range"].exists, "The note's front matter did not become its bar")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'controls:'")).firstMatch.exists, "The front matter drew as text")
        XCTAssertFalse(element("document.stats").exists)
        try shot("note-gate")
        tap(load, named: "Load live data")
        XCTAssertTrue(
            element("document.stats").staticTexts["Sessions"].waitForExistence(timeout: 90),
            "The note's stats did not draw: \(app.debugDescription)"
        )
        XCTAssertTrue(element("vegaLite.chart.open.note-cpu").waitForExistence(timeout: 30), "The note's chart did not draw")
        XCTAssertFalse(load.exists, "Load live data must go once the document is loaded")
        try shot("note-loaded")
        choose("1h", in: "range")
        XCTAssertTrue(element("vegaLite.chart.open.note-cpu").waitForExistence(timeout: 20))
        try shot("note-1h")
    }

    // MARK: Fixtures

    nonisolated private static let reply = """
    Host CPU over the last hour, from the server's own sampler:

    ```vega-lite
    {"name": "reply-cpu", "title": "Host CPU, last hour", "data": {"url": "source:metrics/series.csv?range=1h"}, "height": 120,
     "mark": {"type": "line", "strokeWidth": 1.5},
     "encoding": {"x": {"field": "t", "type": "temporal", "title": null},
                  "y": {"field": "host_cpu", "type": "quantitative", "title": null, "scale": {"domain": [0, 100]}}}}
    ```
    """

    nonisolated private static let note = """
    ---
    controls:
      range:  {type: range, default: 24h, options: [1h, 24h, 7d]}
      period: {type: period, default: auto, options: [1m, 5m, 30m]}
    ---

    # Server load

    A note anyone could have written: it reads this server's sampler, so it asks first.

    ::: {.stats}
    ![](source:metrics/now.csv)
    :::

    ```vega-lite
    {"name": "note-cpu", "title": "Host CPU", "data": {"url": "source:metrics/series.csv"}, "height": 120,
     "mark": {"type": "line", "strokeWidth": 1.5},
     "encoding": {"x": {"field": "t", "type": "temporal", "title": null},
                  "y": {"field": "host_cpu", "type": "quantitative", "title": null, "scale": {"domain": [0, 100]}}}}
    ```

    ![](source:metrics/series.csv?range=1h&period=5m)
    """
}

/// What both suites do on a document: find a block, save a screenshot, pick a control's choice.
@MainActor
private protocol LiveDocumentJourney: E2ETestCase {}

extension LiveDocumentJourney {
    var profile: String { UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone" }

    func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    func shot(_ name: String) throws {
        try saveLabScreenshot(name: "live-docs-\(name)-\(profile)")
    }

    /// Picks `choice` in a control's menu and waits for the control to say so.
    func choose(_ choice: String, in control: String) {
        let button = app.buttons["document.control.\(control)"]
        tap(button, named: "\(control) control", timeout: 20)
        tap(app.buttons[choice], named: "\(control) \(choice)", timeout: 10)
        XCTAssertTrue(
            waitUntil(timeout: 10) { button.value as? String == choice },
            "The \(control) control did not take \(choice): \(String(describing: button.value))"
        )
    }
}

/// Server Metrics as a live document, beside the charts page it is compared with.
@MainActor
final class ServerMetricsDocumentE2ETests: E2ETestCase, LiveDocumentJourney {
    override var e2eLaunchesSessionsInboxOnly: Bool { true }
    override var e2eAutoCreatesSessionOnLaunch: Bool { false }

    override func seedE2EFixtures() throws {
        // The host pill lists Server Metrics, and the sources answer, only while the sampler runs.
        _ = try e2eLabAPIJSON(method: "PUT", path: "/server/metrics/settings", body: ["enabled": true])
    }

    func testServerMetricsOpensAsALiveDocumentBesideItsChartsPage() throws {
        tap(app.buttons["server.switcher"], named: "server switcher", timeout: 20)
        tap(app.buttons["hostSwitcher.serverMetrics"], named: "server metrics", timeout: 10)
        XCTAssertTrue(app.navigationBars["Server Metrics"].waitForExistence(timeout: 15), "Server Metrics did not open")

        // Today's page: charts the server templates over a CSV it wrote.
        let page = element("screen.oppi.server-metrics.list.charts.charts")
        XCTAssertTrue(page.waitForExistence(timeout: 20), "The charts page has no document")
        XCTAssertTrue(
            page.descendants(matching: .any)["vegaLite.chart.open.server-sessions"].waitForExistence(timeout: 20),
            "The charts page did not draw"
        )
        try shot("charts-page-1")
        app.swipeUp()
        try shot("charts-page-2")
        app.swipeDown()

        // The same samples as a live document, one tap away.
        tap(app.buttons["screen.oppi.server-metrics.list.bar.document"], named: "Live Document", timeout: 10)
        let document = element("screen.oppi.server-metrics.document.document.document")
        XCTAssertTrue(document.waitForExistence(timeout: 20), "The document page did not open")
        // The server's own page: it reads as it opens, with no tap, and still names its server.
        XCTAssertFalse(app.buttons["document.loadLiveData"].exists, "The server's own page must not ask to load")
        XCTAssertTrue(app.buttons["server.switcher"].waitForExistence(timeout: 10), "The document page lost the server pill")
        let chart = { (name: String) in document.descendants(matching: .any)["vegaLite.chart.open.\(name)"] }
        let cpu = chart("server-cpu")
        XCTAssertTrue(cpu.waitForExistence(timeout: 30), "The document's charts did not draw")
        // Each chart leads with the sampler's latest reading, which a server just started takes
        // a moment to have: until then the value is a dash.
        let memory = chart("server-memory")
        XCTAssertTrue(
            waitUntil(timeout: 90) { memory.label.contains("RSS") },
            "The charts have no headline values: \(memory.label)"
        )
        XCTAssertTrue(chart("server-sessions").label.contains("active"), "Sessions has no headline")
        XCTAssertFalse(element("vegaLite.card").exists, "A block shows a card instead of its source")
        let range = app.buttons["document.control.range"]
        XCTAssertEqual(range.label, "Range")
        XCTAssertEqual(range.value as? String, "24h", "A document opens at its controls' defaults")
        try shot("document-24h-1")
        app.swipeUp()
        try shot("document-24h-2")
        app.swipeUp()
        try shot("document-24h-3")
        app.swipeDown()
        app.swipeDown()

        // A control's value is this device's: every source is asked again with it.
        choose("1h", in: "range")
        XCTAssertTrue(cpu.waitForExistence(timeout: 20), "The charts did not stay drawn through the change")
        try shot("document-1h")
        let oneHour = try e2eLabAPIJSON(method: "GET", path: "/server/metrics?range=1h")
        XCTAssertNotNil(oneHour["latest"], "The sampler has no sample to show")

        // The headlines ask again as their answer ages: the sampler writes every 30 s, and the
        // server's own CPU and memory move with every sample.
        let reading = { ["host-cpu", "host-memory", "server-cpu", "server-memory"].map { chart($0).label }.joined(separator: "; ") }
        let before = reading()
        XCTAssertTrue(before.contains("RSS"), "The charts hold no headline values: \(before)")
        XCTAssertTrue(
            waitUntil(timeout: 120) { reading() != before },
            "The headlines did not refresh on their own: \(before)"
        )
        try shot("document-refreshed")
    }
}
