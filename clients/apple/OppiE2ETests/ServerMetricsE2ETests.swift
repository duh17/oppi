import XCTest

/// Sampling is opt-in, and Server Settings is the on-ramp: the host pill hides
/// Server Metrics while sampling is off. Turning it on there starts the server's
/// sampler and adds the pill item; the page, the server's plugin screen, then
/// draws its samples as charts over a CSV the server wrote: the Oppi server's
/// at once, the host's once a sample with host readings exists. The GPU chart
/// follows the server's own reading: present on a macOS host, absent where
/// there is none.
@MainActor
final class ServerMetricsE2ETests: E2ETestCase {
    override var e2eLaunchesSessionsInboxOnly: Bool { true }
    override var e2eAutoCreatesSessionOnLaunch: Bool { false }

    func testServerMetricsShowsLiveServerSamples() throws {
        let switcher = app.buttons["server.switcher"]
        tap(switcher, named: "server switcher", timeout: 10)
        XCTAssertTrue(
            app.buttons["hostSwitcher.serverSettings"].waitForExistence(timeout: 5),
            "Host pill menu did not open"
        )
        XCTAssertFalse(
            app.buttons["hostSwitcher.serverMetrics"].exists,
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
        tap(app.buttons["hostSwitcher.serverMetrics"], named: "server metrics", timeout: 5)

        XCTAssertTrue(
            app.navigationBars["Server Metrics"].waitForExistence(timeout: 10),
            "Server Metrics navigation title did not appear"
        )
        let charts = app.descendants(matching: .any)["screen.oppi.server-metrics.list.charts.charts"]
        XCTAssertTrue(charts.waitForExistence(timeout: 15), "The page has no charts document")
        // Each chart is found by its spec name; its title is the current value.
        let chart = { (name: String) in
            charts.descendants(matching: .any)["vegaLite.chart.open.\(name)"]
        }
        XCTAssertTrue(chart("server-sessions").waitForExistence(timeout: 15), "The Oppi server's charts did not draw")
        // The sampler writes every 30s by default and the page reads again on the
        // same cadence, so the first host sample can take two intervals. Until
        // then the host CPU chart's value is a dash.
        let hostCPU = charts.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'vegaLite.chart.open.host-cpu' AND NOT label CONTAINS '—'")
        ).firstMatch
        XCTAssertTrue(hostCPU.waitForExistence(timeout: 75), "Host charts never received a sample")

        // The GPU chart is on the page exactly when the server could read a GPU:
        // a macOS host reports one, a Linux or container host has no reader.
        let metrics = try e2eLabAPIJSON(method: "GET", path: "/server/metrics?range=1h")
        let host = (metrics["latest"] as? [String: Any])?["host"] as? [String: Any]
        if host?["gpuBusy"] != nil {
            XCTAssertTrue(chart("host-gpu").waitForExistence(timeout: 35), "The host reports a GPU but the page has no GPU chart")
        } else {
            XCTAssertFalse(chart("host-gpu").exists, "The host has no GPU, so the page must show no GPU chart")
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
