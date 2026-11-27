import Foundation
import XCTest

/// Session pins and the Pinned screen against the real server. A working
/// session is pinned from its row's swipe, a finished one from its chat's …
/// menu; a failed session, two folders, and two files are pinned through the
/// API. **Pinned** in the sidebar (the iPhone's drawer) lists the sessions
/// as cards with their live status and the folders and files as tiles, and a
/// pinned session opens its chat. Run through `clients/apple/scripts/e2e.sh
/// --native` (iPad: `OPPI_SIM_DEVICE_PROFILE=ipad`).
@MainActor
final class PinnedScreenE2ETests: E2ETestCase {
    nonisolated(unsafe) private var sessionIds: [String: String] = [:]

    override var e2eLaunchesSessionsInboxOnly: Bool { true }
    override var e2eAutoCreatesSessionOnLaunch: Bool { false }
    // The seeded sessions show as Working and Done only to an app launched before them.
    override var e2eRequiresFreshLaunch: Bool { true }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchArguments += [
            "-dev.chenda.Oppi.theme.mode", "manual",
            "-dev.chenda.Oppi.theme.id", "dark",
        ]
    }

    override func seedE2EFixtures() throws {
        let workspaceId = try e2eWorkspaceId()
        let nowMs = Date().timeIntervalSince1970 * 1_000
        let response = try e2eLabAPIJSON(
            method: "POST",
            path: "/e2e/ui/fixtures/session-threads",
            body: [
                "workspaceId": workspaceId,
                "nowMs": nowMs,
                "sessions": [
                    Self.session("working", "Write the 0.56 release notes", "busy", activity: -20_000, cost: 0.84, messages: 14),
                    Self.session("done", "Review the pins protocol change", "ready", activity: 30_000, cost: 1.92, messages: 22),
                    Self.session("failed", "Fix the flaky iPad pane test", "error", activity: -600_000, cost: 0.37, messages: 9),
                    Self.session("stopped", "Draft App Store screenshots", "stopped", activity: -7_200_000, cost: 2.6, messages: 31),
                ],
                "interactions": [],
            ]
        )
        sessionIds = try XCTUnwrap(response["sessionIds"] as? [String: String], "Session fixture ids missing")

        // A docs workspace with two folders and their files.
        let notes = try createLabWorkspaceFileFixture(
            directoryName: "release-notes", filename: "0.56.md",
            base64: Data("# 0.56\n\n- Session pins\n".utf8).base64EncodedString()
        )
        _ = try createLabWorkspaceFileFixture(
            directoryName: "release-notes", filename: "app-store-checklist.md",
            base64: Data("# App Store checklist\n".utf8).base64EncodedString()
        )
        _ = try createLabWorkspaceFileFixture(
            directoryName: "screenshots", filename: "README.md",
            base64: Data("# Screenshots\n".utf8).base64EncodedString()
        )
        let docs = try createLabWorkspace(named: "Oppi Docs", hostMount: (notes.hostMount as NSString).deletingLastPathComponent)
        for target: [String: Any] in [
            ["kind": "session", "id": try XCTUnwrap(sessionIds["failed"])],
            ["kind": "files", "workspace": docs, "path": "release-notes"],
            ["kind": "files", "workspace": docs, "path": "screenshots"],
            Self.docsFile(docs, "release-notes/0.56.md"),
            Self.docsFile(docs, "release-notes/app-store-checklist.md"),
        ] {
            _ = try e2eLabAPIJSON(method: "POST", path: "/pins", body: ["target": target])
        }
    }

    override func tearDownWithError() throws {
        // Pins outlive a case on the shared server; leave none behind.
        if let revision = try? e2eLabAPIJSON(method: "GET", path: "/pins")["revision"] as? Int {
            _ = try? e2eLabAPIJSON(method: "PUT", path: "/pins", body: ["baseRevision": revision, "pins": [Any]()])
        }
        try super.tearDownWithError()
    }

    func testPinSessionsAndOpenOneFromPinned() throws {
        let working = try XCTUnwrap(sessionIds["working"])
        let done = try XCTUnwrap(sessionIds["done"])
        let failed = try XCTUnwrap(sessionIds["failed"])
        let list = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(list.waitForExistence(timeout: 20), "All Sessions did not appear")
        beat()

        // Pin from the row: swipe left, then Pin.
        let workingRow = app.buttons["session.nav.\(working)"]
        XCTAssertTrue(revealSessionRow(workingRow, in: list), "the working session's row")
        workingRow.swipeLeft()
        tap(app.buttons["Pin"], named: "swipe Pin", timeout: 5)
        XCTAssertTrue(waitForPin(sessionId: working), "the server keeps the row's pin")
        beat()

        // Pin from the chat's … menu.
        let doneRow = app.buttons["session.nav.\(done)"]
        XCTAssertTrue(revealSessionRow(doneRow, in: list), "the finished session's row")
        tap(doneRow, named: "finished session")
        tap(app.buttons["chat.toolbar.more"], named: "chat …", timeout: 15)
        beat(0.8)
        tap(app.buttons["chat.toolbar.menu.pin"], named: "Pin Session", timeout: 5)
        XCTAssertTrue(waitForPin(sessionId: done), "the server keeps the chat's pin")
        beat()
        tap(app.buttons["chat.toolbar.more"], named: "chat …", timeout: 5)
        XCTAssertTrue(app.buttons["chat.toolbar.menu.unpin"].waitForExistence(timeout: 5), "the menu now says Unpin Session")
        beat(0.8)
        // Close the menu with a tap on empty timeline space: the menu covers the bar.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.32)).tap()
        XCTAssertTrue(app.buttons["chat.toolbar.menu.unpin"].waitForNonExistence(timeout: 5), "the menu closed")

        // Back to All Sessions, then open Pinned from the sidebar (the
        // iPhone's drawer; on iPad the split sidebar may already show it).
        beat(0.8)
        tap(app.buttons["chat.toolbar.back"], named: "chat Back", timeout: 5)
        beat()
        let pinned = openPinnedScreen()
        for id in [working, done, failed] {
            XCTAssertTrue(pinned.buttons["session.nav.\(id)"].waitForExistence(timeout: 10), "pinned session \(id) shows as its session row")
        }
        XCTAssertTrue(pinned.cells["pinned.pin.\(try docsKey("release-notes/0.56.md"))"].exists, "the pinned file's tile")
        XCTAssertTrue(pinned.cells["pinned.pin.\(try docsKey("release-notes"))"].exists, "the pinned folder's tile")
        beat(2)
        try saveLabScreenshot(name: "pinned-screen")

        // A pinned session opens its chat.
        tap(pinned.buttons["session.nav.\(working)"], named: "pinned working session")
        XCTAssertTrue(app.buttons["chat.toolbar.more"].waitForExistence(timeout: 15), "the pinned session's chat opens")
        beat(2)
    }

    /// Edit's reorder control moves a session card, and Done saves the order. A
    /// list with a drag delegate starts a drag from that control that nothing
    /// drops, so Edit leaves the cards' drag out until Done; with the delegate
    /// set it lifted the card and put it back where it was.
    func testEditMovesAPinnedSessionWithItsReorderControl() throws {
        let working = try XCTUnwrap(sessionIds["working"])
        let done = try XCTUnwrap(sessionIds["done"])
        // Pinned for this case only, in this order, after the fixture's own session pin.
        try pinSessions([working, done])

        let pinned = openPinnedScreen()
        let workingCard = pinned.cells.containing(.button, identifier: "session.nav.\(working)").firstMatch
        let doneCard = pinned.cells.containing(.button, identifier: "session.nav.\(done)").firstMatch
        XCTAssertTrue(workingCard.waitUntilExists(timeout: 10), "the working session's card")
        XCTAssertTrue(doneCard.waitUntilExists(timeout: 10), "the finished session's card")
        XCTAssertEqual(pinnedSessions([working, done]), [working, done], "the cards start in the saved order")
        XCTAssertLessThan(workingCard.frame.minY, doneCard.frame.minY, "the working session's card is above")

        tap(app.buttons["pinned.edit"], named: "Pinned's Edit", timeout: 5)
        XCTAssertTrue(waitUntil(timeout: 5) { app.buttons["pinned.edit"].label == "Done" }, "Edit turns into Done")
        dragByReorderControl(workingCard, below: doneCard)
        XCTAssertTrue(
            waitUntil { workingCard.frame.minY > doneCard.frame.minY },
            "the working session's card moves below the finished one: \(workingCard.frame) \(doneCard.frame)"
        )
        XCTAssertEqual(pinnedSessions([working, done]), [working, done], "nothing is saved before Done")
        try saveLabScreenshot(name: "pinned-screen-edited")

        tap(app.buttons["pinned.edit"], named: "Pinned's Done", timeout: 5)
        XCTAssertTrue(
            waitUntil { self.pinnedSessions([working, done]) == [done, working] },
            "Done saves the new order: \(pinnedSessions([working, done]))"
        )
    }

    // MARK: Helpers

    /// Pinned from the sidebar (the iPhone's drawer, or the split sidebar that
    /// already shows it), awaited as the screen's list.
    @discardableResult
    private func openPinnedScreen() -> XCUIElement {
        if !pinnedRowIsHittable {
            let drawer = app.buttons["workspace.sidebar.open"]
            if drawer.waitForExistence(timeout: 3) {
                tap(drawer, named: "workspace drawer")
            } else {
                revealSplitSidebarIfNeeded(in: app)
            }
            beat()
        }
        tap(app.buttons["workspace.pinned.open"], named: "Pinned", timeout: 10)
        let pinned = app.collectionViews["pinned.list"]
        XCTAssertTrue(pinned.waitForExistence(timeout: 10), "the Pinned screen")
        return pinned
    }

    /// Pins each session in `ids`, in that order, as the API does.
    private func pinSessions(_ ids: [String]) throws {
        for id in ids {
            _ = try e2eLabAPIJSON(method: "POST", path: "/pins", body: ["target": ["kind": "session", "id": id]])
        }
    }

    /// The session pins among `ids`, in the order the server keeps them.
    private func pinnedSessions(_ ids: [String]) -> [String] {
        let pins = (try? e2eLabAPIJSON(method: "GET", path: "/pins")["pins"] as? [[String: Any]]) ?? []
        return pins.compactMap { pin -> String? in
            guard let target = pin["target"] as? [String: Any], target["kind"] as? String == "session" else { return nil }
            return (target["id"] as? String).flatMap { ids.contains($0) ? $0 : nil }
        }
    }

    private var pinnedRowIsHittable: Bool {
        let row = app.buttons["workspace.pinned.open"]
        return row.exists && row.isHittable
    }

    private static func session(_ key: String, _ name: String, _ status: String, activity: Double, cost: Double, messages: Int) -> [String: Any] {
        [
            "key": key, "name": name, "status": status,
            "createdAtOffsetMs": activity - 3_600_000, "lastActivityOffsetMs": activity,
            "model": "anthropic/claude-opus-5-5", "cost": cost,
            "contextTokens": 64_000, "contextWindow": 1_000_000, "messageCount": messages,
        ]
    }

    /// The pin row key of a docs workspace path (`<workspace>:<path>`).
    private func docsKey(_ path: String) throws -> String {
        let pins = try XCTUnwrap(e2eLabAPIJSON(method: "GET", path: "/pins")["pins"] as? [[String: Any]])
        let target = try XCTUnwrap(pins.compactMap { $0["target"] as? [String: Any] }.first { $0["path"] as? String == path })
        return "\(try XCTUnwrap(target["workspace"] as? String)):\(path)"
    }

    private static func docsFile(_ workspace: String, _ path: String) -> [String: Any] {
        ["kind": "file", "origin": "workspace", "workspace": workspace, "worktree": NSNull(), "path": path, "line": NSNull()]
    }

    private func waitForPin(sessionId: String, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let pins = (try? e2eLabAPIJSON(method: "GET", path: "/pins")["pins"] as? [[String: Any]]) ?? []
            if pins.contains(where: { ($0["target"] as? [String: Any])?["id"] as? String == sessionId }) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        return false
    }

    private func beat(_ seconds: TimeInterval = 1.5) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
