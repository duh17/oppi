import XCTest

/// Pins against the real server: a folder of the server's home folder is
/// pinned from its row's menu, shows in the Home root's Pinned section, and
/// opens from there as that folder's File Browser.
@MainActor
final class FileBrowserPinsE2ETests: E2ETestCase {
    override var e2eLaunchesSessionsInboxOnly: Bool { true }
    override var e2eAutoCreatesSessionOnLaunch: Bool { false }

    override func tearDownWithError() throws {
        // Pins outlive a case on the shared server; leave none behind.
        if let revision = try? e2eLabAPIJSON(method: "GET", path: "/pins")["revision"] as? Int {
            _ = try? e2eLabAPIJSON(method: "PUT", path: "/pins", body: ["baseRevision": revision, "pins": [Any]()])
        }
        try super.tearDownWithError()
    }

    func testPinAHomeFolderAndOpenItFromPinned() {
        tap(app.buttons["workspace.files.open"], named: "Files", timeout: 10)

        // The home folder's first row, whatever its name: folders sort first and
        // hidden files show by default, so a home with many dot-folders still
        // builds this row on screen while a later, unhidden one stays off it.
        let folders = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH 'fileBrowser.row.' AND identifier ENDSWITH '/'"
        ))
        let folder = folders.firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 15), "the home folder lists a folder")
        let name = String(folder.identifier.dropFirst("fileBrowser.row.".count).dropLast())

        folder.press(forDuration: 1.0)
        tap(app.buttons["fileBrowser.pin.add"], named: "Pin", timeout: 5)

        let pinned = app.cells["fileBrowser.pin.~/\(name)"]
        XCTAssertTrue(pinned.waitForExistence(timeout: 10), "\(name) shows in the Pinned section")
        XCTAssertTrue(
            (try? e2eLabAPIJSON(method: "GET", path: "/pins")["pins"] as? [[String: Any]])?.count == 1,
            "the server keeps the pin"
        )
        folder.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["fileBrowser.pin.remove"].waitForExistence(timeout: 5), "the pinned folder's menu offers Unpin")
        // Close the menu with a tap outside it, on the bar.
        app.navigationBars.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["fileBrowser.pin.remove"].waitForNonExistence(timeout: 5), "the menu closed")

        tap(pinned, named: "pinned \(name)", timeout: 5)
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 10), "the pin opens \(name) in the File Browser")
    }

    /// Edit's reorder control moves a pin, and Done saves the new order. A list
    /// with a drag delegate starts a drag from that control that nothing drops,
    /// so Edit leaves the rows' drag out until Done; with the delegate set it
    /// lifted the pin and put it back where it was.
    func testEditMovesAPinWithItsReorderControl() throws {
        // Two folders of one workspace, pinned in a known order.
        let first = try createLabWorkspaceFileFixture(
            directoryName: "pins-first", filename: "notes.md",
            base64: Data("# First\n".utf8).base64EncodedString()
        )
        _ = try createLabWorkspaceFileFixture(
            directoryName: "pins-second", filename: "notes.md",
            base64: Data("# Second\n".utf8).base64EncodedString()
        )
        let workspace = try createLabWorkspace(
            named: "Pins Edit Lab", hostMount: (first.hostMount as NSString).deletingLastPathComponent
        )
        let ids = try replacePins(with: [
            ["kind": "files", "workspace": workspace, "path": "pins-first"],
            ["kind": "files", "workspace": workspace, "path": "pins-second"],
        ])

        tap(app.buttons["workspace.files.open"], named: "Files", timeout: 10)
        let firstPin = app.cells["fileBrowser.pin.\(workspace):pins-first"]
        let secondPin = app.cells["fileBrowser.pin.\(workspace):pins-second"]
        XCTAssertTrue(firstPin.waitForExistence(timeout: 15), "the first pinned folder")
        XCTAssertTrue(secondPin.waitForExistence(timeout: 15), "the second pinned folder")
        XCTAssertLessThan(firstPin.frame.minY, secondPin.frame.minY, "Pinned starts in the saved order")

        tap(app.buttons["fileBrowser.pinned.edit"], named: "Pinned's Edit", timeout: 5)
        XCTAssertTrue(waitUntil(timeout: 5) { app.buttons["fileBrowser.pinned.edit"].label == "Done" }, "Edit turns into Done")
        dragByReorderControl(firstPin, below: secondPin)
        XCTAssertTrue(
            waitUntil { firstPin.frame.minY > secondPin.frame.minY },
            "the first pin moves below the second: \(firstPin.frame) \(secondPin.frame)"
        )
        XCTAssertEqual(pinnedIds(), ids, "nothing is saved before Done")
        try saveLabScreenshot(name: "file-browser-pins-edited")

        tap(app.buttons["fileBrowser.pinned.edit"], named: "Pinned's Done", timeout: 5)
        XCTAssertTrue(
            waitUntil { self.pinnedIds() == Array(ids.reversed()) },
            "Done saves the new order: \(pinnedIds())"
        )
    }

    // MARK: Helpers

    /// Puts exactly `targets` in the server's pins, in that order, and answers
    /// their ids: `PUT /pins` rewrites the whole list, so a case starts from a
    /// known order and none of whatever an earlier case left.
    @discardableResult
    private func replacePins(with targets: [[String: Any]]) throws -> [String] {
        var ids: [String] = []
        for target in targets {
            let added = try e2eLabAPIJSON(method: "POST", path: "/pins", body: ["target": target])
            ids.append(try XCTUnwrap(added["pinId"] as? String, "Pin add response missing pinId"))
        }
        let revision = try XCTUnwrap(
            e2eLabAPIJSON(method: "GET", path: "/pins")["revision"] as? Int, "Pins read missing revision"
        )
        _ = try e2eLabAPIJSON(
            method: "PUT", path: "/pins",
            body: ["baseRevision": revision, "pins": ids.map { ["id": $0] }]
        )
        return ids
    }

    /// The server's pins, in their saved order.
    private func pinnedIds() -> [String] {
        let pins = (try? e2eLabAPIJSON(method: "GET", path: "/pins")["pins"] as? [[String: Any]]) ?? []
        return pins.compactMap { $0["id"] as? String }
    }
}
