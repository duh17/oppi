import CoreGraphics
import Foundation
import UIKit
import XCTest

/// Full sandboxed HTML proof corpus for Oppi's hosted `oppi-view://` + `oppi-cdn://`
/// web host and on-device CDN cache.
///
/// Loads every page from `OppiE2ETests/Fixtures/hosted-corpus/` (bundled as a folder
/// reference) across three modes in three app launches:
/// 1. `test01OnlineColdCache`: fresh CDN cache directory, online fetches allowed.
/// 2. `test02OfflineAfterCache`: reuses Case 1's filled cache directory with
///    `OPPI_E2E_CDN_OFFLINE=1` (proves zero network needed once cached).
/// 3. `test03OfflineColdCache`: fresh empty cache directory with
///    `OPPI_E2E_CDN_OFFLINE=1` (proves bundled r187 works, r160 falls back with
///    mismatch notice, and non-bundled libraries/addons show offline notices cleanly).
///
/// Run through:
/// `clients/apple/scripts/e2e.sh --native --only-testing OppiE2ETests/HostedHTMLProofCorpusE2ETests`
@MainActor
final class HostedHTMLProofCorpusE2ETests: E2ETestCase {
    private enum CorpusCase: String {
        case online = "online"
        case offlineAfterCache = "offline-after-cache"
        case offlineCold = "offline-cold"

        var shortLabel: String {
            switch self {
            case .online: "online"
            case .offlineAfterCache: "cached"
            case .offlineCold: "cold"
            }
        }
    }

    private enum PageKind {
        /// Official three.js r187 example (zero page modifications beyond import map + flat local asset paths).
        case officialThree(
            hasOrbitControls: Bool,
            usesUnbundledAddons: Bool,
            pinnedMismatchRevision: String?,
            settleSeconds: TimeInterval
        )
        /// CDN-loaded JS library page (d3, Chart.js, Leaflet) with status + touch probe elements.
        case libraryCDN(
            readySubstring: String,
            touchKind: LibraryTouchKind
        )
        /// Probe exposing JS-initiated fetch/Image loads to pinned npm CDN URLs.
        case cdnAssetFetchProbe
        /// Owner's self-grading device test page (`01`..`11`).
        case ownerSelfGrading(OwnerPageSpec)
    }

    private enum LibraryTouchKind {
        case canvasTap
        case leafletPanAndTap
    }

    private struct OwnerPageSpec {
        let checks: [String]
        let hasInteractiveDemo: Bool
        let hasOrbitControls: Bool
        let tapNormalizedY: CGFloat
        let expectedOnlineChecks: [String: CheckState]
        let expectedOfflineColdChecks: [String: CheckState]
        let expectedNoticeOnline: String?
        let expectedNoticeOfflineCold: String?
    }

    private enum CheckState: String {
        case pass
        case fail
        case wait
        case missing
    }

    private struct CorpusPage {
        let id: String
        let filename: String
        let category: String
        let kind: PageKind
    }

    private struct PixelStats {
        let distinctColors: Int
        let nonBackgroundRatio: Double
    }

    private struct CorpusRecord: Encodable {
        let pageId: String
        let filename: String
        let category: String
        let mode: String
        let status: String // "pass" | "expected-failure" | "fail"
        let signal: String
        let notices: [String]
        let screenshot: String
        let note: String?
    }

    private final class BundleAnchor {}

    // Shared across the three test methods in alphabetical execution order.
    nonisolated(unsafe) private static let runID = UUID().uuidString.prefix(8).lowercased()
    nonisolated(unsafe) private static var sharedHostFolder: String?
    nonisolated(unsafe) private static var resultsInitialized = false

    private var currentCase: CorpusCase {
        if name.contains("test02OfflineAfterCache") { return .offlineAfterCache }
        if name.contains("test03OfflineColdCache") { return .offlineCold }
        return .online
    }

    override var e2eStartsInAutoCreatedChat: Bool { true }
    override var e2eRequiresFreshLaunch: Bool { true }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchEnvironment["OPPI_E2E_AUTO_CREATE_SESSION"] = "1"
        application.launchEnvironment["OPPI_E2E_DIAGNOSTICS"] = "1"
        switch currentCase {
        case .online:
            application.launchEnvironment["OPPI_E2E_CDN_CACHE_DIR"] = "OppiCDNCache-corpus-warm-\(Self.runID)"
            application.launchEnvironment.removeValue(forKey: "OPPI_E2E_CDN_OFFLINE")
        case .offlineAfterCache:
            // Reuse exact cache directory populated by test01OnlineColdCache.
            application.launchEnvironment["OPPI_E2E_CDN_CACHE_DIR"] = "OppiCDNCache-corpus-warm-\(Self.runID)"
            application.launchEnvironment["OPPI_E2E_CDN_OFFLINE"] = "1"
        case .offlineCold:
            application.launchEnvironment["OPPI_E2E_CDN_CACHE_DIR"] = "OppiCDNCache-corpus-cold-\(Self.runID)"
            application.launchEnvironment["OPPI_E2E_CDN_OFFLINE"] = "1"
        }
    }

    override func seedE2EFixtures() throws {
        if Self.sharedHostFolder != nil {
            return
        }
        guard let corpusURL = Bundle(for: BundleAnchor.self)
            .resourceURL?
            .appendingPathComponent("hosted-corpus", isDirectory: true)
        else {
            XCTFail("hosted-corpus folder missing from OppiE2ETests bundle")
            return
        }

        let fm = FileManager.default
        let items = try fm.contentsOfDirectory(
            at: corpusURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertFalse(items.isEmpty, "hosted-corpus directory is empty")

        let dirName = "hosted-corpus-\(Self.runID)"
        var folder = ""
        var seededHidden = false

        for fileURL in items {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let name = fileURL.lastPathComponent
            if name == ".DS_Store" || name == "ATTRIBUTION.md" { continue }
            let data = try Data(contentsOf: fileURL)
            let fixture = try createLabWorkspaceFileFixture(
                directoryName: dirName,
                filename: name,
                base64: data.base64EncodedString()
            )
            folder = (fixture.filePath as NSString).deletingLastPathComponent
            if name == ".hidden.json" { seededHidden = true }
        }

        // Xcode folder resource copy skips leading dotfiles; ensure `.hidden.json`
        // exists on the server so page 11 exercises dotfile refusal (HTTP 403), not 404.
        if !seededHidden {
            let secret = Data(#"{"secret":"should never be readable"}"#.utf8)
            let fixture = try createLabWorkspaceFileFixture(
                directoryName: dirName,
                filename: ".hidden.json",
                base64: secret.base64EncodedString()
            )
            folder = (fixture.filePath as NSString).deletingLastPathComponent
        }

        Self.sharedHostFolder = folder
    }

    // MARK: - Test Cases (3 launches total)

    func test01OnlineColdCache() throws {
        try runCorpus(mode: .online)
    }

    func test02OfflineAfterCache() throws {
        try runCorpus(mode: .offlineAfterCache)
    }

    func test03OfflineColdCache() throws {
        try runCorpus(mode: .offlineCold)
    }

    // MARK: - Corpus Runner

    private func runCorpus(mode: CorpusCase) throws {
        let hostFolder = try XCTUnwrap(Self.sharedHostFolder, "Corpus fixtures were not seeded")
        waitForRequiredSplitStreamCapabilities()
        waitForWebSocketConnected()
        let sessionId = waitForFocusedSessionId(timeout: 20)

        let previousContinue = continueAfterFailure
        continueAfterFailure = true
        defer { continueAfterFailure = previousContinue }

        for page in Self.corpusPages {
            let linkLabel = "Corpus \(mode.shortLabel) \(page.id)"
            try postLink(sessionId: sessionId, path: "\(hostFolder)/\(page.filename)", label: linkLabel)
            openChatLink(linkLabel)

            let webView = app.webViews.firstMatch
            guard webView.waitForExistence(timeout: 20) else {
                let shot = "corpus-\(mode.rawValue)-\(page.id)"
                _ = try? saveLabScreenshot(name: shot)
                recordResult(CorpusRecord(
                    pageId: page.id,
                    filename: page.filename,
                    category: page.category,
                    mode: mode.rawValue,
                    status: "fail",
                    signal: "WKWebView did not appear",
                    notices: [],
                    screenshot: "\(shot).png",
                    note: "Failed to open page from chat link"
                ))
                XCTFail("[\(mode.rawValue)] \(page.id): WKWebView did not appear")
                goBackToChat()
                continue
            }

            switch page.kind {
            case let .officialThree(hasOrbit, usesUnbundledAddons, mismatchRev, settleSeconds):
                try verifyOfficialThreePage(
                    page: page,
                    mode: mode,
                    hasOrbitControls: hasOrbit,
                    usesUnbundledAddons: usesUnbundledAddons,
                    pinnedMismatchRevision: mismatchRev,
                    settleSeconds: settleSeconds
                )
            case let .libraryCDN(readySubstring, touchKind):
                try verifyLibraryCDNPage(
                    page: page,
                    mode: mode,
                    readySubstring: readySubstring,
                    touchKind: touchKind
                )
            case .cdnAssetFetchProbe:
                try verifyCDNAssetFetchProbe(page: page, mode: mode)
            case let .ownerSelfGrading(spec):
                try verifyOwnerSelfGradingPage(page: page, mode: mode, spec: spec)
            }

            goBackToChat()
        }
    }

    // MARK: - Per-Category Verifiers

    private func verifyOfficialThreePage(
        page: CorpusPage,
        mode: CorpusCase,
        hasOrbitControls: Bool,
        usesUnbundledAddons: Bool,
        pinnedMismatchRevision: String?,
        settleSeconds: TimeInterval
    ) throws {
        let shotName = "corpus-\(mode.rawValue)-\(page.id)"
        let expectUnavailableOffline = (mode == .offlineCold && usesUnbundledAddons)
        let expectMismatchNotice = (mode == .offlineCold && pinnedMismatchRevision != nil)

        if expectUnavailableOffline {
            let noticeFound = waitFor(timeout: 20, interval: 0.5) { !self.activeNotices().isEmpty }
            let notices = activeNotices()
            try saveLabScreenshot(name: shotName)
            let hasOfflineNotice = notices.contains {
                $0.contains("Not available offline:") || $0.contains("Blocked:") || $0.contains("did not load")
            }
            XCTAssertTrue(
                noticeFound && hasOfflineNotice,
                "[\(mode.rawValue)] \(page.id): expected offline notice for unbundled addons, got: \(notices)"
            )
            assertNoInPageAllowInternetButton(pageId: page.id, mode: mode)
            XCTAssertTrue(
                app.webViews.firstMatch.buttons["Dismiss"].firstMatch.exists,
                "[\(mode.rawValue)] \(page.id): expected Dismiss button on offline notice"
            )
            XCTAssertTrue(app.webViews.firstMatch.exists, "[\(mode.rawValue)] \(page.id): webView disappeared")
            recordResult(CorpusRecord(
                pageId: page.id,
                filename: page.filename,
                category: page.category,
                mode: mode.rawValue,
                status: (noticeFound && hasOfflineNotice) ? "pass" : "fail",
                signal: "expected offline notice for unbundled three/addons modules",
                notices: notices,
                screenshot: "\(shotName).png",
                note: "Unbundled three/addons/* unavailable in cold offline cache; page did not crash"
            ))
            return
        }

        // Wait until the canvas area (below the #info header) becomes non-blank.
        let rendered = waitForNonBlankRender(
            timeout: mode == .online ? 35 : 20,
            minColors: 6,
            minNonBgRatio: 0.02,
            excludeTopBanner: true
        )
        // Give textures/shaders/HDR a brief moment to settle after first non-blank frame.
        hold(for: settleSeconds)

        let webView = app.webViews.firstMatch
        guard webView.exists else {
            try saveLabScreenshot(name: shotName)
            XCTFail("[\(mode.rawValue)] \(page.id): webView disappeared before sampling")
            return
        }
        let webFrame = webView.frame
        let beforeShot = app.screenshot()
        let stats = analyzePixels(screenshot: beforeShot, webViewFrame: webFrame, excludeTopBanner: true)
        let notices = activeNotices()

        var touchSignal = "touch skipped (no OrbitControls in official example)"
        var touchPassed = true

        if hasOrbitControls {
            dragAcrossViewport()
            hold(for: 0.7)
            let afterShot = app.screenshot()
            let diffRatio = pixelDiffRatio(
                before: beforeShot,
                after: afterShot,
                webViewFrame: webFrame
            )
            touchPassed = diffRatio > 0.01
            touchSignal = String(format: "OrbitControls drag diff=%.1f%%", diffRatio * 100)
            XCTAssertTrue(
                touchPassed,
                "[\(mode.rawValue)] \(page.id): OrbitControls drag did not visibly change rendered pixels (\(touchSignal))"
            )
            try saveScreenshotImage(afterShot, name: shotName)
        } else {
            try saveScreenshotImage(beforeShot, name: shotName)
        }

        XCTAssertTrue(
            rendered && stats.distinctColors >= 6 && stats.nonBackgroundRatio >= 0.02,
            "[\(mode.rawValue)] \(page.id): page looked blank (colors=\(stats.distinctColors), nonBg=\(String(format: "%.1f%%", stats.nonBackgroundRatio * 100)))"
        )

        let baseSignal = "colors=\(stats.distinctColors), nonBg=\(String(format: "%.1f%%", stats.nonBackgroundRatio * 100)), \(touchSignal)"

        if expectMismatchNotice, let rev = pinnedMismatchRevision {
            let expected = "Offline: using built-in three r187 instead of the r\(rev) this page asked for."
            let found = waitFor(timeout: 12, interval: 0.5) { self.activeNotices().contains { $0.contains(expected) } }
            let finalNotices = activeNotices()
            XCTAssertTrue(
                found,
                "[\(mode.rawValue)] \(page.id): expected fallback notice '\(expected)', got: \(finalNotices)"
            )
            assertInfoNoticeChrome(notices: finalNotices, pageId: page.id, mode: mode)
            if found {
                try saveLabScreenshot(name: shotName)
            }
            recordResult(CorpusRecord(
                pageId: page.id,
                filename: page.filename,
                category: page.category,
                mode: mode.rawValue,
                status: (rendered && touchPassed && found) ? "pass" : "fail",
                signal: "\(baseSignal), offline fallback info notice present",
                notices: finalNotices,
                screenshot: "\(shotName).png",
                note: nil
            ))
        } else {
            XCTAssertTrue(
                notices.isEmpty,
                "[\(mode.rawValue)] \(page.id): unexpected error notice(s): \(notices)"
            )
            recordResult(CorpusRecord(
                pageId: page.id,
                filename: page.filename,
                category: page.category,
                mode: mode.rawValue,
                status: (rendered && touchPassed && notices.isEmpty) ? "pass" : "fail",
                signal: baseSignal,
                notices: notices,
                screenshot: "\(shotName).png",
                note: nil
            ))
        }
    }

    private func verifyLibraryCDNPage(
        page: CorpusPage,
        mode: CorpusCase,
        readySubstring: String,
        touchKind: LibraryTouchKind
    ) throws {
        let shotName = "corpus-\(mode.rawValue)-\(page.id)"

        if mode == .offlineCold {
            let noticeFound = waitFor(timeout: 20) { !self.activeNotices().isEmpty }
            let notices = activeNotices()
            try saveLabScreenshot(name: shotName)
            let hasOffline = notices.contains {
                $0.contains("Not available offline:") || $0.contains("Blocked:") || $0.contains("Could not load")
            }
            XCTAssertTrue(
                noticeFound && hasOffline,
                "[\(mode.rawValue)] \(page.id): expected offline/blocked notice, got: \(notices)"
            )
            assertNoInPageAllowInternetButton(pageId: page.id, mode: mode)
            XCTAssertTrue(
                app.webViews.firstMatch.buttons["Dismiss"].firstMatch.exists,
                "[\(mode.rawValue)] \(page.id): expected Dismiss button on offline notice"
            )
            XCTAssertTrue(app.webViews.firstMatch.exists, "[\(mode.rawValue)] \(page.id): webView disappeared")
            recordResult(CorpusRecord(
                pageId: page.id,
                filename: page.filename,
                category: page.category,
                mode: mode.rawValue,
                status: (noticeFound && hasOffline) ? "pass" : "fail",
                signal: "expected offline notice; page intact",
                notices: notices,
                screenshot: "\(shotName).png",
                note: nil
            ))
            return
        }

        let readyElement = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", readySubstring))
            .firstMatch
        let loaded = readyElement.waitForExistence(timeout: mode == .online ? 45 : 25)
        let readyText = loaded ? readyElement.label : "missing '\(readySubstring)'"
        XCTAssertTrue(loaded, "[\(mode.rawValue)] \(page.id): did not reach '\(readySubstring)' (notices: \(activeNotices()))")

        var touchPassed = false
        var touchDetail = ""

        switch touchKind {
        case .canvasTap:
            let web = app.webViews.firstMatch
            web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).tap()
            let probeEl = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label BEGINSWITH 'touches '"))
                .firstMatch
            touchPassed = waitFor(timeout: 10) {
                let count = Self.counts(in: probeEl.exists ? probeEl.label : "")["touches"] ?? 0
                return count > 0
            }
            touchDetail = probeEl.exists ? probeEl.label : "no probe"
        case .leafletPanAndTap:
            let probeEl = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label BEGINSWITH 'moves '"))
                .firstMatch
            let beforeMoves = Self.counts(in: probeEl.exists ? probeEl.label : "")["moves"] ?? 0
            dragAcrossViewport()
            hold(for: 0.4)
            app.webViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55)).tap()
            touchPassed = waitFor(timeout: 10) {
                let counts = Self.counts(in: probeEl.exists ? probeEl.label : "")
                return (counts["moves"] ?? 0) > beforeMoves || (counts["taps"] ?? 0) > 0
            }
            touchDetail = probeEl.exists ? probeEl.label : "no probe"
        }

        XCTAssertTrue(touchPassed, "[\(mode.rawValue)] \(page.id): touch did not reach page (\(touchDetail))")

        let shot = app.screenshot()
        let stats = analyzePixels(screenshot: shot, webViewFrame: app.webViews.firstMatch.frame)
        let notices = activeNotices()
        try saveScreenshotImage(shot, name: shotName)

        let pixelsOK = stats.distinctColors >= 4 && stats.nonBackgroundRatio >= 0.015
        XCTAssertTrue(
            pixelsOK,
            "[\(mode.rawValue)] \(page.id): rendered area looked blank (colors=\(stats.distinctColors), nonBg=\(String(format: "%.1f%%", stats.nonBackgroundRatio * 100)))"
        )
        XCTAssertTrue(notices.isEmpty, "[\(mode.rawValue)] \(page.id): unexpected notices: \(notices)")

        let passed = loaded && touchPassed && pixelsOK && notices.isEmpty
        recordResult(CorpusRecord(
            pageId: page.id,
            filename: page.filename,
            category: page.category,
            mode: mode.rawValue,
            status: passed ? "pass" : "fail",
            signal: "\(readyText); \(touchDetail); colors=\(stats.distinctColors), nonBg=\(String(format: "%.1f%%", stats.nonBackgroundRatio * 100))",
            notices: notices,
            screenshot: "\(shotName).png",
            note: nil
        ))
    }

    /// Probes JS `fetch()` + `new Image()` against allowlisted pinned `/npm/` CDN URLs.
    /// By design, only `<script src>`, `<link href>`, module imports, and import maps are
    /// routed through `oppi-cdn://`; JS-initiated `fetch()` and `new Image()` of `https://`
    /// CDN URLs remain blocked by CSP + `networkBlockerRules`, showing the blocked notice
    /// pointing to `··· > Allow Internet` while keeping the page intact.
    private func verifyCDNAssetFetchProbe(page: CorpusPage, mode: CorpusCase) throws {
        let shotName = "corpus-\(mode.rawValue)-\(page.id)"
        let donePredicate = NSPredicate(format: "label CONTAINS 'img: '")
        let statusEl = app.descendants(matching: .any).matching(donePredicate).firstMatch
        let probeFinished = statusEl.waitForExistence(timeout: 15)
        let expectedURLs = [
            "https://cdn.jsdelivr.net/npm/three@0.187.0/package.json",
            "https://cdn.jsdelivr.net/npm/leaflet@1.9.4/dist/images/marker-icon.png",
        ]
        _ = waitFor(timeout: 8, interval: 0.4) {
            let current = self.activeNotices()
            return expectedURLs.allSatisfy { url in current.contains { $0.contains("Blocked: \(url)") } }
        }

        let statusText = statusEl.exists ? statusEl.label.replacingOccurrences(of: "\n", with: " | ") : "probe did not finish"
        let notices = activeNotices()
        try saveLabScreenshot(name: shotName)

        let fetchBlocked = statusText.contains("fetch: blocked")
        let imgBlocked = statusText.contains("img: blocked")
        let pageIntact = probeFinished && app.webViews.firstMatch.exists

        XCTAssertTrue(
            pageIntact && fetchBlocked && imgBlocked,
            "[\(mode.rawValue)] \(page.id): expected JS fetch()/Image() to remain blocked by design with page intact, status='\(statusText)', notices=\(notices)"
        )
        let noticeOK = assertBlockedNoticeChrome(
            notices: notices,
            expectedURLs: expectedURLs,
            pageId: page.id,
            mode: mode
        )

        let passed = pageIntact && fetchBlocked && imgBlocked && noticeOK
        recordResult(CorpusRecord(
            pageId: page.id,
            filename: page.filename,
            category: page.category,
            mode: mode.rawValue,
            status: passed ? "pass" : "fail",
            signal: "\(statusText); blocked by design, page intact",
            notices: notices,
            screenshot: "\(shotName).png",
            note: "Designed behavior: only <script src>, <link href>, module imports, and import maps route through the CDN cache; JS fetch()/Image() of https CDN URLs stays blocked until Allow Internet."
        ))
    }

    private func verifyOwnerSelfGradingPage(
        page: CorpusPage,
        mode: CorpusCase,
        spec: OwnerPageSpec
    ) throws {
        let shotName = "corpus-\(mode.rawValue)-\(page.id)"
        let expectedStates = (mode == .offlineCold) ? spec.expectedOfflineColdChecks : spec.expectedOnlineChecks
        let expectedNotice = (mode == .offlineCold) ? spec.expectedNoticeOfflineCold : spec.expectedNoticeOnline

        if spec.hasInteractiveDemo {
            let drawnEl = app.webViews.firstMatch.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS '✅' AND label CONTAINS '3D shapes drawn on screen'"))
                .firstMatch
            _ = drawnEl.waitForExistence(timeout: mode == .online ? 35 : 20)

            // Perform tap, mid-page left-to-right drag (exercises full-width back gesture
            // suppression while a hosted page is shown), and pinch gestures.
            let web = app.webViews.firstMatch
            guard web.exists else {
                try saveLabScreenshot(name: shotName)
                XCTFail("[\(mode.rawValue)] \(page.id): webView disappeared before gestures")
                return
            }

            // 1. Tap middle sphere at viewport center.
            let tapY = spec.tapNormalizedY
            web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: tapY)).tap()
            let tapHitEl = web.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS '✅' AND label CONTAINS 'tap hit a shape'"))
                .firstMatch
            if !tapHitEl.waitForExistence(timeout: 2.5) {
                for fallbackY in [CGFloat(0.50), CGFloat(0.58), CGFloat(0.68), CGFloat(0.76)] where abs(fallbackY - tapY) > 0.04 {
                    web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: fallbackY)).tap()
                    if tapHitEl.waitForExistence(timeout: 1.5) { break }
                }
            }

            // 2. Single-finger mid-page left-to-right drag across canvas (> 8 pointermove events).
            web.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.65))
                .press(forDuration: 0.05, thenDragTo: web.coordinate(withNormalizedOffset: CGVector(dx: 0.78, dy: 0.65)))
            let dragEl = web.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS '✅' AND label CONTAINS 'drag reached the page'"))
                .firstMatch
            _ = dragEl.waitForExistence(timeout: 4)

            // 3. Two-finger pinch on canvas.
            web.pinch(withScale: 1.8, velocity: 1.0)
            let pinchEl = web.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS '✅' AND label CONTAINS 'pinch reached the page'"))
                .firstMatch
            _ = pinchEl.waitForExistence(timeout: 5)
        } else {
            // Non-interactive owner page (07, 09, 11): wait until verdict/checks settle.
            let timeout: TimeInterval = (page.id == "07-not-bundled" && mode == .offlineCold) ? 14 : (mode == .online ? 30 : 15)
            let allExpectPass = expectedStates.values.allSatisfy { $0 == .pass }
            if allExpectPass {
                let passVerdict = app.webViews.firstMatch.descendants(matching: .any)
                    .matching(NSPredicate(format: "label CONTAINS '✅ PASS'"))
                    .firstMatch
                _ = passVerdict.waitForExistence(timeout: timeout)
            } else {
                _ = waitFor(timeout: timeout, interval: 0.6) {
                    let states = self.readOwnerChecks(spec.checks)
                    return expectedStates.allSatisfy { name, expected in states[name] == expected }
                }
            }
        }

        // Wait for expected notice if applicable (e.g. page 06 offline-cold mismatch notice, page 11 blocked notice).
        if let expectedNotice {
            _ = waitFor(timeout: 10, interval: 0.5) {
                self.activeNotices().contains { $0.contains(expectedNotice) }
            }
        }

        let states = readOwnerChecks(spec.checks)
        let notices = activeNotices()
        let shot = app.screenshot()
        let stats = analyzePixels(screenshot: shot, webViewFrame: app.webViews.firstMatch.frame)
        try saveScreenshotImage(shot, name: shotName)

        var mismatches: [String] = []
        for check in spec.checks {
            let expected = expectedStates[check] ?? .pass
            let actual = states[check] ?? .missing
            if actual != expected {
                mismatches.append("\(check): expected \(expected.rawValue), got \(actual.rawValue)")
            }
        }

        XCTAssertTrue(
            mismatches.isEmpty,
            "[\(mode.rawValue)] \(page.id): check mismatches: \(mismatches.joined(separator: "; ")) (notices: \(notices))"
        )

        let pixelsOK = stats.distinctColors >= 3 && stats.nonBackgroundRatio >= 0.005
        XCTAssertTrue(
            pixelsOK,
            "[\(mode.rawValue)] \(page.id): page looked blank (colors=\(stats.distinctColors), nonBg=\(String(format: "%.1f%%", stats.nonBackgroundRatio * 100)))"
        )

        var noticeOK = true
        if let expectedNotice {
            if expectedNotice.hasPrefix("Blocked: ") {
                let blockedURL = String(expectedNotice.dropFirst("Blocked: ".count))
                noticeOK = assertBlockedNoticeChrome(
                    notices: notices,
                    expectedURLs: [blockedURL],
                    pageId: page.id,
                    mode: mode
                )
            } else {
                noticeOK = notices.contains { $0.contains(expectedNotice) }
                XCTAssertTrue(
                    noticeOK,
                    "[\(mode.rawValue)] \(page.id): expected notice containing '\(expectedNotice)', got: \(notices)"
                )
                if expectedNotice.hasPrefix("Offline: using built-in") {
                    assertInfoNoticeChrome(notices: notices, pageId: page.id, mode: mode)
                } else {
                    assertNoInPageAllowInternetButton(pageId: page.id, mode: mode)
                    XCTAssertTrue(
                        app.webViews.firstMatch.buttons["Dismiss"].firstMatch.exists,
                        "[\(mode.rawValue)] \(page.id): expected Dismiss button on notice"
                    )
                }
            }
        } else {
            noticeOK = notices.isEmpty
            XCTAssertTrue(
                notices.isEmpty,
                "[\(mode.rawValue)] \(page.id): unexpected notice(s): \(notices)"
            )
        }

        let summary = spec.checks.map { name -> String in
            let st = states[name] ?? .missing
            let icon = st == .pass ? "✅" : (st == .fail ? "❌" : "⏳")
            return "\(icon)\(name)"
        }.joined(separator: ", ")

        let passed = mismatches.isEmpty && pixelsOK && noticeOK
        recordResult(CorpusRecord(
            pageId: page.id,
            filename: page.filename,
            category: page.category,
            mode: mode.rawValue,
            status: passed ? "pass" : "fail",
            signal: "\(summary) | colors=\(stats.distinctColors), nonBg=\(String(format: "%.1f%%", stats.nonBackgroundRatio * 100))",
            notices: notices,
            screenshot: "\(shotName).png",
            note: mismatches.isEmpty ? nil : mismatches.joined(separator: "; ")
        ))
    }

    // MARK: - Navigation & Chat Helpers

    private func postLink(sessionId: String, path: String, label: String) throws {
        let message = "[[\(path)|\(label)]]"
        try clearE2EHarnessResponses(sessionId: sessionId)
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_start"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "text_delta", "delta": message])
        try sendE2EHarnessMessage(sessionId: sessionId, [
            "type": "message_end", "role": "assistant", "content": message, "persist": true,
        ])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_end"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_settled"])
    }

    private func openChatLink(_ label: String) {
        let link = app.links.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
        if !link.waitForExistence(timeout: 15) {
            let timeline = app.descendants(matching: .any)["chat.timeline"]
            if timeline.exists { timeline.swipeUp() }
        }
        XCTAssertTrue(link.waitForExistence(timeout: 10), "\(label) link did not appear")
        if !link.isHittable {
            let timeline = app.descendants(matching: .any)["chat.timeline"]
            if timeline.exists { timeline.swipeUp() }
            hold(for: 0.4)
        }
        tap(link, named: label)
        // Transient lookup notice retry (matches HostedHTMLPageE2ETests) — only scan if WebView
        // did not appear right away so healthy page opens avoid a full-tree predicate wait.
        if !app.webViews.firstMatch.waitForExistence(timeout: 5) {
            let notice = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS 'right now'"))
                .firstMatch
            if notice.waitForExistence(timeout: 2) {
                tap(app.buttons["Done"], named: "Notice Done")
                hold(for: 1.5)
                tap(link, named: label)
            }
        }
    }

    private func goBackToChat() {
        let timeline = app.descendants(matching: .any)["chat.timeline"]
        for _ in 0..<4 {
            if timeline.exists && timeline.isHittable { break }
            let back = app.navigationBars.buttons.element(boundBy: 0)
            guard back.waitForExistence(timeout: 5) else { break }
            back.tap()
            hold(for: 0.4)
        }
        XCTAssertTrue(timeline.waitForExistence(timeout: 10), "Back did not return to chat")
    }

    // MARK: - Accessibility & Notice Reading

    private static let blockedNoticeLead =
        "Internet is off for this page. To allow it, use ··· > Allow Internet."

    private static let noticePredicate = NSPredicate(
        format: "label CONTAINS 'Not available offline:' OR label CONTAINS 'Blocked:' OR label CONTAINS 'Internet is off for this page' OR label CONTAINS 'Could not load ' OR label CONTAINS 'Offline: using built-in' OR label CONTAINS 'Download limit reached' OR label CONTAINS 'A module this page imports did not load'"
    )

    private func activeNotices() -> [String] {
        let matches = app.descendants(matching: .any).matching(Self.noticePredicate).allElementsBoundByIndex
        var seen: Set<String> = []
        var result: [String] = []
        for el in matches where el.exists {
            let text = el.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, seen.insert(text).inserted {
                result.append(text)
            }
        }
        return result
    }

    private func assertNoInPageAllowInternetButton(pageId: String, mode: CorpusCase) {
        let inPageAllow = app.webViews.firstMatch.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Allow Internet'")).firstMatch
        XCTAssertFalse(
            inPageAllow.exists,
            "[\(mode.rawValue)] \(pageId): notice must not render an in-page Allow Internet button"
        )
    }

    @discardableResult
    private func assertBlockedNoticeChrome(
        notices: [String],
        expectedURLs: [String],
        pageId: String,
        mode: CorpusCase
    ) -> Bool {
        let joined = notices.joined(separator: "\n")
        let hasLead = joined.contains(Self.blockedNoticeLead)
        XCTAssertTrue(
            hasLead,
            "[\(mode.rawValue)] \(pageId): expected blocked lead '\(Self.blockedNoticeLead)', got: \(notices)"
        )
        var allURLsOK = true
        for url in expectedURLs {
            let line = "Blocked: \(url)"
            let hasLine = joined.contains(line)
            let hasTrailingPeriod = joined.contains("\(line).")
            XCTAssertTrue(
                hasLine && !hasTrailingPeriod,
                "[\(mode.rawValue)] \(pageId): expected '\(line)' without trailing period, got: \(notices)"
            )
            if !hasLine || hasTrailingPeriod { allURLsOK = false }
        }
        assertNoInPageAllowInternetButton(pageId: pageId, mode: mode)
        let hasDismiss = app.webViews.firstMatch.buttons["Dismiss"].firstMatch.exists
        XCTAssertTrue(
            hasDismiss,
            "[\(mode.rawValue)] \(pageId): expected Dismiss (✕) button on blocked notice"
        )
        return hasLead && allURLsOK && hasDismiss
    }

    private func assertInfoNoticeChrome(notices: [String], pageId: String, mode: CorpusCase) {
        let joined = notices.joined(separator: "\n")
        XCTAssertFalse(
            joined.contains(Self.blockedNoticeLead) || joined.contains("Blocked:"),
            "[\(mode.rawValue)] \(pageId): info fallback notice should not include blocked-request text: \(notices)"
        )
        assertNoInPageAllowInternetButton(pageId: pageId, mode: mode)
        XCTAssertTrue(
            app.webViews.firstMatch.buttons["Dismiss"].firstMatch.exists,
            "[\(mode.rawValue)] \(pageId): expected Dismiss (✕) button on info notice"
        )
    }

    private static let ownerCheckPredicate = NSPredicate(
        format: "label CONTAINS '✅' OR label CONTAINS '❌' OR label CONTAINS '⏳'"
    )

    private func readOwnerChecks(_ checkNames: [String]) -> [String: CheckState] {
        let web = app.webViews.firstMatch
        let elements = web.descendants(matching: .any).matching(Self.ownerCheckPredicate).allElementsBoundByIndex
        var lines: [String] = []
        for el in elements where el.exists {
            let label = el.label
            if !label.isEmpty {
                lines.append(contentsOf: label.components(separatedBy: .newlines))
            }
        }

        var states: [String: CheckState] = [:]
        for name in checkNames {
            // Prefer the most specific line matching `name`.
            if let match = lines.first(where: { $0.contains(name) }) {
                if match.contains("✅") {
                    states[name] = .pass
                } else if match.contains("❌") {
                    states[name] = .fail
                } else if match.contains("⏳") {
                    states[name] = .wait
                } else {
                    states[name] = .missing
                }
            } else {
                states[name] = .missing
            }
        }
        return states
    }

    // MARK: - Pixel Sampling & Gesture Helpers

    /// Mid-page left-to-right drag across the canvas (full-width back gesture is
    /// disabled while a hosted page is shown, so the drag reaches OrbitControls / Leaflet).
    private func dragAcrossViewport() {
        let web = app.webViews.firstMatch
        web.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.58))
            .press(forDuration: 0.05, thenDragTo: web.coordinate(withNormalizedOffset: CGVector(dx: 0.78, dy: 0.45)))
    }

    private func waitForNonBlankRender(
        timeout: TimeInterval,
        minColors: Int,
        minNonBgRatio: Double,
        excludeTopBanner: Bool = false
    ) -> Bool {
        waitFor(timeout: timeout, interval: 0.6) {
            let web = self.app.webViews.firstMatch
            guard web.exists else { return false }
            let shot = self.app.screenshot()
            let stats = self.analyzePixels(
                screenshot: shot,
                webViewFrame: web.frame,
                excludeTopBanner: excludeTopBanner
            )
            return stats.distinctColors >= minColors && stats.nonBackgroundRatio >= minNonBgRatio
        }
    }

    /// Samples a 60x80 grid across the webView viewport (excluding nav bar and bottom home/notice strip).
    private func analyzePixels(
        screenshot: XCUIScreenshot,
        webViewFrame: CGRect,
        excludeTopBanner: Bool = false
    ) -> PixelStats {
        guard let rgba = sampleGridRGBA(
            screenshot: screenshot,
            webViewFrame: webViewFrame,
            cols: 60,
            rows: 80,
            excludeTopBanner: excludeTopBanner
        ) else {
            return PixelStats(distinctColors: 0, nonBackgroundRatio: 0)
        }
        let pixelCount = rgba.count / 4
        guard pixelCount > 0 else { return PixelStats(distinctColors: 0, nonBackgroundRatio: 0) }

        var buckets: [Int: Int] = [:]
        var dominantKey = 0
        var dominantCount = 0

        for idx in 0..<pixelCount {
            let o = idx * 4
            let key = ((Int(rgba[o]) >> 4) << 8) | ((Int(rgba[o + 1]) >> 4) << 4) | (Int(rgba[o + 2]) >> 4)
            let next = (buckets[key] ?? 0) + 1
            buckets[key] = next
            if next > dominantCount {
                dominantCount = next
                dominantKey = key
            }
        }

        let bgR = ((dominantKey >> 8) & 0xF) * 17
        let bgG = ((dominantKey >> 4) & 0xF) * 17
        let bgB = (dominantKey & 0xF) * 17

        var nonBg = 0
        for idx in 0..<pixelCount {
            let o = idx * 4
            let dist = abs(Int(rgba[o]) - bgR) + abs(Int(rgba[o + 1]) - bgG) + abs(Int(rgba[o + 2]) - bgB)
            if dist > 24 { nonBg += 1 }
        }

        return PixelStats(
            distinctColors: buckets.count,
            nonBackgroundRatio: Double(nonBg) / Double(pixelCount)
        )
    }

    private func pixelDiffRatio(
        before: XCUIScreenshot,
        after: XCUIScreenshot,
        webViewFrame: CGRect
    ) -> Double {
        guard let a = sampleGridRGBA(screenshot: before, webViewFrame: webViewFrame, cols: 60, rows: 80),
              let b = sampleGridRGBA(screenshot: after, webViewFrame: webViewFrame, cols: 60, rows: 80),
              a.count == b.count, !a.isEmpty
        else { return 0 }

        let pixelCount = a.count / 4
        var changed = 0
        for idx in 0..<pixelCount {
            let o = idx * 4
            let dist = abs(Int(a[o]) - Int(b[o]))
                + abs(Int(a[o + 1]) - Int(b[o + 1]))
                + abs(Int(a[o + 2]) - Int(b[o + 2]))
            if dist > 24 { changed += 1 }
        }
        return Double(changed) / Double(pixelCount)
    }

    private func sampleGridRGBA(
        screenshot: XCUIScreenshot,
        webViewFrame: CGRect,
        cols: Int,
        rows: Int,
        excludeTopBanner: Bool = false
    ) -> [UInt8]? {
        guard let cgImage = screenshot.image.cgImage else { return nil }
        let screenFrame = app.frame
        guard screenFrame.width > 0, screenFrame.height > 0 else { return nil }

        let scaleX = CGFloat(cgImage.width) / screenFrame.width
        let scaleY = CGFloat(cgImage.height) / screenFrame.height

        // Stay strictly inside the page content area: below the navigation bar (and optional #info banner),
        // above the notice/home area.
        let topPt = excludeTopBanner ? max(webViewFrame.minY + 75, 190) : max(webViewFrame.minY, 110)
        let bottomPt = min(webViewFrame.maxY, screenFrame.height - 150)
        guard bottomPt > topPt + 40 else { return nil }

        let cropRect = CGRect(
            x: max(0, webViewFrame.minX * scaleX),
            y: max(0, topPt * scaleY),
            width: min(CGFloat(cgImage.width), webViewFrame.width * scaleX),
            height: min(CGFloat(cgImage.height) - topPt * scaleY, (bottomPt - topPt) * scaleY)
        ).integral

        guard cropRect.width >= 10, cropRect.height >= 10,
              let cropped = cgImage.cropping(to: cropRect)
        else { return nil }

        var buffer = [UInt8](repeating: 0, count: cols * rows * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &buffer,
            width: cols,
            height: rows,
            bitsPerComponent: 8,
            bytesPerRow: cols * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .low
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: cols, height: rows))
        return buffer
    }

    private func saveScreenshotImage(_ screenshot: XCUIScreenshot, name: String) throws {
        let attachment = XCTAttachment(uprightScreenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        let directory = URL(fileURLWithPath: "/tmp/oppi-screenshots", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let outputURL = directory.appendingPathComponent("\(name).png")
        try screenshot.uprightPNG.write(to: outputURL, options: .atomic)
    }

    private func recordResult(_ record: CorpusRecord) {
        let dir = URL(fileURLWithPath: "/tmp/oppi-screenshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("corpus_results.jsonl")
        if !Self.resultsInitialized {
            Self.resultsInitialized = true
            try? FileManager.default.removeItem(at: file)
        }
        guard let data = try? JSONEncoder().encode(record),
              var line = String(data: data, encoding: .utf8)
        else { return }
        line += "\n"
        if FileManager.default.fileExists(atPath: file.path),
           let handle = try? FileHandle(forWritingTo: file) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: file, options: .atomic)
        }
    }

    private func waitFor(
        timeout: TimeInterval,
        interval: TimeInterval = 0.25,
        _ condition: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(interval))
        } while Date() < deadline
        return condition()
    }

    private static func counts(in label: String) -> [String: Int] {
        var result: [String: Int] = [:]
        for match in label.matches(of: /(\w+) (\d+)/) {
            result[String(match.1)] = Int(match.2)
        }
        return result
    }

    // MARK: - Corpus Definition (21 Pages)

    private static let demoChecksWithOrbit = [
        "module script ran",
        "three.js loaded",
        "OrbitControls addon loaded",
        "drag reached the page",
        "pinch reached the page",
        "tap hit a shape",
        "3D shapes drawn on screen",
    ]

    private static func allPass(_ names: [String]) -> [String: CheckState] {
        Dictionary(uniqueKeysWithValues: names.map { ($0, CheckState.pass) })
    }

    private static let corpusPages: [CorpusPage] = [
        // 1. Official three.js r187 examples (+ r160 mismatch + CDN asset fetch probe)
        CorpusPage(
            id: "three-cube",
            filename: "webgl_geometry_cube.html",
            category: "Official three.js",
            kind: .officialThree(
                hasOrbitControls: false,
                usesUnbundledAddons: false,
                pinnedMismatchRevision: nil,
                settleSeconds: 0.6
            )
        ),
        CorpusPage(
            id: "three-anim-morph",
            filename: "webgl_animation_skinning_morph.html",
            category: "Official three.js",
            kind: .officialThree(
                hasOrbitControls: false,
                usesUnbundledAddons: true,
                pinnedMismatchRevision: nil,
                settleSeconds: 1.0
            )
        ),
        CorpusPage(
            id: "three-gltf-hdr",
            filename: "webgl_loader_gltf_variants.html",
            category: "Official three.js",
            kind: .officialThree(
                hasOrbitControls: true,
                usesUnbundledAddons: true,
                pinnedMismatchRevision: nil,
                settleSeconds: 2.0
            )
        ),
        CorpusPage(
            id: "three-clearcoat",
            filename: "webgl_materials_physical_clearcoat.html",
            category: "Official three.js",
            kind: .officialThree(
                hasOrbitControls: true,
                usesUnbundledAddons: true,
                pinnedMismatchRevision: nil,
                settleSeconds: 2.0
            )
        ),
        CorpusPage(
            id: "three-unreal-bloom",
            filename: "webgl_postprocessing_unreal_bloom_selective.html",
            category: "Official three.js",
            kind: .officialThree(
                hasOrbitControls: true,
                usesUnbundledAddons: true,
                pinnedMismatchRevision: nil,
                settleSeconds: 1.0
            )
        ),
        CorpusPage(
            id: "three-orbit-r160",
            filename: "misc_controls_orbit_r160.html",
            category: "Official three.js",
            kind: .officialThree(
                hasOrbitControls: true,
                usesUnbundledAddons: false,
                pinnedMismatchRevision: "160",
                settleSeconds: 0.8
            )
        ),
        CorpusPage(
            id: "cdn-asset-fetch-probe",
            filename: "cdn_asset_fetch_probe.html",
            category: "CDN Asset Probe",
            kind: .cdnAssetFetchProbe
        ),

        // 2. Third-party CDN libraries
        CorpusPage(
            id: "lib-d3",
            filename: "lib_d3.html",
            category: "CDN Libraries",
            kind: .libraryCDN(readySubstring: "d3 rendered, sum=351, canvas lit", touchKind: .canvasTap)
        ),
        CorpusPage(
            id: "lib-chartjs",
            filename: "lib_chartjs.html",
            category: "CDN Libraries",
            kind: .libraryCDN(readySubstring: "Chart.js 4.4.1 rendered, canvas lit", touchKind: .canvasTap)
        ),
        CorpusPage(
            id: "lib-leaflet",
            filename: "lib_leaflet.html",
            category: "CDN Libraries",
            kind: .libraryCDN(readySubstring: "Leaflet 1.9.4 rendered, polygons=3, markers=3/3", touchKind: .leafletPanAndTap)
        ),

        // 3. Owner's 11 self-grading device test pages
        CorpusPage(
            id: "01-bare-imports",
            filename: "01-bare-imports.html",
            category: "Owner 11",
            kind: .ownerSelfGrading(OwnerPageSpec(
                checks: demoChecksWithOrbit + ["revision is r187"],
                hasInteractiveDemo: true,
                hasOrbitControls: true,
                tapNormalizedY: 0.50,
                expectedOnlineChecks: allPass(demoChecksWithOrbit + ["revision is r187"]),
                expectedOfflineColdChecks: allPass(demoChecksWithOrbit + ["revision is r187"]),
                expectedNoticeOnline: nil,
                expectedNoticeOfflineCold: nil
            ))
        ),
        CorpusPage(
            id: "02-jsdelivr-importmap",
            filename: "02-jsdelivr-importmap.html",
            category: "Owner 11",
            kind: .ownerSelfGrading(OwnerPageSpec(
                checks: demoChecksWithOrbit + ["revision is r187"],
                hasInteractiveDemo: true,
                hasOrbitControls: true,
                tapNormalizedY: 0.50,
                expectedOnlineChecks: allPass(demoChecksWithOrbit + ["revision is r187"]),
                expectedOfflineColdChecks: allPass(demoChecksWithOrbit + ["revision is r187"]),
                expectedNoticeOnline: nil,
                expectedNoticeOfflineCold: nil
            ))
        ),
        CorpusPage(
            id: "03-unpkg-urls",
            filename: "03-unpkg-urls.html",
            category: "Owner 11",
            kind: .ownerSelfGrading(OwnerPageSpec(
                checks: demoChecksWithOrbit + ["revision is r187"],
                hasInteractiveDemo: true,
                hasOrbitControls: true,
                tapNormalizedY: 0.50,
                expectedOnlineChecks: allPass(demoChecksWithOrbit + ["revision is r187"]),
                expectedOfflineColdChecks: allPass(demoChecksWithOrbit + ["revision is r187"]),
                expectedNoticeOnline: nil,
                expectedNoticeOfflineCold: nil
            ))
        ),
        CorpusPage(
            id: "04-esm-sh",
            filename: "04-esm-sh.html",
            category: "Owner 11",
            kind: .ownerSelfGrading(OwnerPageSpec(
                checks: demoChecksWithOrbit + ["revision is r187"],
                hasInteractiveDemo: true,
                hasOrbitControls: true,
                tapNormalizedY: 0.50,
                expectedOnlineChecks: allPass(demoChecksWithOrbit + ["revision is r187"]),
                expectedOfflineColdChecks: allPass(demoChecksWithOrbit + ["revision is r187"]),
                expectedNoticeOnline: nil,
                expectedNoticeOfflineCold: nil
            ))
        ),
        CorpusPage(
            id: "05-cdnjs",
            filename: "05-cdnjs.html",
            category: "Owner 11",
            kind: .ownerSelfGrading(OwnerPageSpec(
                checks: [
                    "module script ran",
                    "three.js loaded",
                    "revision is r187",
                    "drag reached the page",
                    "pinch reached the page",
                    "tap hit a shape",
                    "3D shapes drawn on screen",
                ],
                hasInteractiveDemo: true,
                hasOrbitControls: false,
                tapNormalizedY: 0.50,
                expectedOnlineChecks: allPass([
                    "module script ran",
                    "three.js loaded",
                    "revision is r187",
                    "drag reached the page",
                    "pinch reached the page",
                    "tap hit a shape",
                    "3D shapes drawn on screen",
                ]),
                expectedOfflineColdChecks: allPass([
                    "module script ran",
                    "three.js loaded",
                    "revision is r187",
                    "drag reached the page",
                    "pinch reached the page",
                    "tap hit a shape",
                    "3D shapes drawn on screen",
                ]),
                expectedNoticeOnline: nil,
                expectedNoticeOfflineCold: nil
            ))
        ),
        CorpusPage(
            id: "06-old-version",
            filename: "06-old-version.html",
            category: "Owner 11",
            kind: .ownerSelfGrading(OwnerPageSpec(
                checks: demoChecksWithOrbit + ["revision is r160"],
                hasInteractiveDemo: true,
                hasOrbitControls: true,
                tapNormalizedY: 0.50,
                expectedOnlineChecks: allPass(demoChecksWithOrbit + ["revision is r160"]),
                expectedOfflineColdChecks: {
                    var map = allPass(demoChecksWithOrbit)
                    map["revision is r160"] = .fail
                    return map
                }(),
                expectedNoticeOnline: nil,
                expectedNoticeOfflineCold: "Offline: using built-in three r187 instead of the r160 this page asked for."
            ))
        ),
        CorpusPage(
            id: "07-not-bundled",
            filename: "07-not-bundled.html",
            category: "Owner 11",
            kind: .ownerSelfGrading(OwnerPageSpec(
                checks: ["module script ran"],
                hasInteractiveDemo: false,
                hasOrbitControls: false,
                tapNormalizedY: 0.50,
                expectedOnlineChecks: ["module script ran": .pass],
                expectedOfflineColdChecks: ["module script ran": .fail],
                expectedNoticeOnline: nil,
                expectedNoticeOfflineCold: "Not available offline:"
            ))
        ),
        CorpusPage(
            id: "08-gltf-loader",
            filename: "08-gltf-loader.html",
            category: "Owner 11",
            kind: .ownerSelfGrading(OwnerPageSpec(
                checks: demoChecksWithOrbit + ["revision is r187", "GLTFLoader parsed a model"],
                hasInteractiveDemo: true,
                hasOrbitControls: true,
                tapNormalizedY: 0.50,
                expectedOnlineChecks: allPass(demoChecksWithOrbit + ["revision is r187", "GLTFLoader parsed a model"]),
                expectedOfflineColdChecks: allPass(demoChecksWithOrbit + ["revision is r187", "GLTFLoader parsed a model"]),
                expectedNoticeOnline: nil,
                expectedNoticeOfflineCold: nil
            ))
        ),
        CorpusPage(
            id: "09-plain-docs-example",
            filename: "09-plain-docs-example.html",
            category: "Owner 11",
            kind: .ownerSelfGrading(OwnerPageSpec(
                checks: [
                    "module script ran",
                    "three.js loaded",
                    "canvas fills the screen",
                    "no page scrolling",
                    "no body margin",
                    "canvas takes touches (touch-action none)",
                    "colour scheme follows system",
                ],
                hasInteractiveDemo: false,
                hasOrbitControls: false,
                tapNormalizedY: 0.50,
                expectedOnlineChecks: allPass([
                    "module script ran",
                    "three.js loaded",
                    "canvas fills the screen",
                    "no page scrolling",
                    "no body margin",
                    "canvas takes touches (touch-action none)",
                    "colour scheme follows system",
                ]),
                expectedOfflineColdChecks: allPass([
                    "module script ran",
                    "three.js loaded",
                    "canvas fills the screen",
                    "no page scrolling",
                    "no body margin",
                    "canvas takes touches (touch-action none)",
                    "colour scheme follows system",
                ]),
                expectedNoticeOnline: nil,
                expectedNoticeOfflineCold: nil
            ))
        ),
        CorpusPage(
            id: "10-tricky-markup",
            filename: "10-tricky-markup.html",
            category: "Owner 11",
            kind: .ownerSelfGrading(OwnerPageSpec(
                checks: demoChecksWithOrbit + [
                    "alias resolves to the same module",
                    "commented-out map ignored",
                ],
                hasInteractiveDemo: true,
                hasOrbitControls: true,
                tapNormalizedY: 0.50,
                expectedOnlineChecks: allPass(demoChecksWithOrbit + [
                    "alias resolves to the same module",
                    "commented-out map ignored",
                ]),
                expectedOfflineColdChecks: allPass(demoChecksWithOrbit + [
                    "alias resolves to the same module",
                    "commented-out map ignored",
                ]),
                expectedNoticeOnline: nil,
                expectedNoticeOfflineCold: nil
            ))
        ),
        CorpusPage(
            id: "11-sibling-file",
            filename: "11-sibling-file.html",
            category: "Owner 11",
            kind: .ownerSelfGrading(OwnerPageSpec(
                checks: [
                    "module script ran",
                    "read 11-data.json beside the page",
                    "hidden file refused",
                    "internet blocked",
                ],
                hasInteractiveDemo: false,
                hasOrbitControls: false,
                tapNormalizedY: 0.50,
                expectedOnlineChecks: allPass([
                    "module script ran",
                    "read 11-data.json beside the page",
                    "hidden file refused",
                    "internet blocked",
                ]),
                expectedOfflineColdChecks: allPass([
                    "module script ran",
                    "read 11-data.json beside the page",
                    "hidden file refused",
                    "internet blocked",
                ]),
                // Page 11 intentionally calls fetch("https://example.com/") to assert internet is blocked,
                // which triggers the on-page CSP blocked notice pointing to ··· > Allow Internet.
                expectedNoticeOnline: "Blocked: https://example.com/",
                expectedNoticeOfflineCold: "Blocked: https://example.com/"
            ))
        ),
    ]
}
