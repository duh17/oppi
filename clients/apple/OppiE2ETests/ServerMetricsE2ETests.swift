import XCTest

/// Sampling is opt-in, and Server Settings is the on-ramp: the server lists its
/// Server Metrics view in the host pill's menu only while sampling is on. Turning it
/// on there starts the server's sampler and lists the item; the page, the server's view, is a
/// live document over the server's samples: the Oppi server's charts at once,
/// each led by the latest sample once one exists. The GPU chart's value follows
/// the server's own reading: a number on a macOS host, a dash where there is none.
@MainActor
final class ServerMetricsE2ETests: E2ETestCase {
    override var e2eLaunchesSessionsInboxOnly: Bool { true }
    override var e2eAutoCreatesSessionOnLaunch: Bool { false }
    /// A launch after the seed reads the server's menu with sampling off.
    override var e2eRequiresFreshLaunch: Bool { true }

    override func seedE2EFixtures() throws {
        // Another case may have left sampling on.
        _ = try e2eLabAPIJSON(method: "PUT", path: "/server/metrics/settings", body: ["enabled": false])
    }

    func testServerMetricsShowsLiveServerSamples() throws {
        let switcher = app.buttons["server.switcher"]
        tap(switcher, named: "server switcher", timeout: 10)
        XCTAssertTrue(
            app.buttons["hostSwitcher.serverSettings"].waitForExistence(timeout: 5),
            "Host pill menu did not open"
        )
        XCTAssertFalse(
            app.buttons["hostSwitcher.view.oppi.server-metrics"].exists,
            "Server Metrics must stay out of the pill while sampling is off"
        )
        tap(app.buttons["hostSwitcher.serverSettings"], named: "server settings", timeout: 5)
        XCTAssertTrue(app.navigationBars["Server Settings"].waitForExistence(timeout: 10), "Server settings did not open")

        let toggle = app.switches["server.metrics.enabled"]
        for _ in 0..<8 where !(toggle.exists && toggle.isHittable) {
            app.swipeUp()
        }
        tap(toggle, named: "server metrics toggle", timeout: 10)

        tap(switcher, named: "server switcher", timeout: 10)
        tap(app.buttons["hostSwitcher.view.oppi.server-metrics"], named: "server metrics", timeout: 5)

        XCTAssertTrue(
            app.navigationBars["Server Metrics"].waitForExistence(timeout: 10),
            "Server Metrics navigation title did not appear"
        )
        let document = app.descendants(matching: .any)["screen.oppi.server-metrics.list.document.document"]
        XCTAssertTrue(document.waitForExistence(timeout: 15), "The page has no document")
        // Each chart is found by its spec name; its title is the current value.
        let chart = { (name: String) in
            document.descendants(matching: .any)["vegaLite.chart.open.\(name)"]
        }
        XCTAssertTrue(chart("server-sessions").waitForExistence(timeout: 15), "The Oppi server's charts did not draw")
        // The sampler writes every 30s by default, and a headline with no sample yet asks again
        // within seconds, so the first value can take two intervals. Until then it is a dash.
        let hasValue = { (name: String) in
            document.descendants(matching: .any).matching(
                NSPredicate(format: "identifier == %@ AND NOT label CONTAINS '—'", "vegaLite.chart.open.\(name)")
            ).firstMatch
        }
        XCTAssertTrue(hasValue("host-cpu").waitForExistence(timeout: 75), "Host charts never received a sample")

        // The GPU chart has a value exactly when the server could read a GPU: a macOS host
        // reports one, a Linux or container host has no reader.
        let metrics = try e2eLabAPIJSON(method: "GET", path: "/server/metrics?range=1h")
        let host = (metrics["latest"] as? [String: Any])?["host"] as? [String: Any]
        if host?["gpuBusy"] != nil {
            XCTAssertTrue(hasValue("host-gpu").waitForExistence(timeout: 35), "The host reports a GPU but the GPU chart has no value")
        } else {
            XCTAssertTrue(chart("host-gpu").label.contains("—"), "The host has no GPU, so the GPU chart must show a dash")
        }

        let screenshot = app.screenshot()
        let attachment = XCTAttachment(uprightScreenshot: screenshot)
        attachment.name = "server-metrics"
        attachment.lifetime = .keepAlways
        add(attachment)
        let directory = URL(fileURLWithPath: "/tmp/oppi-screenshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? screenshot.uprightPNG.write(
            to: directory.appendingPathComponent("server-metrics.png"),
            options: .atomic
        )
    }
}
