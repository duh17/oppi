import XCTest

/// Settings › WireGuard over the settings sweep's in-memory configurations
/// (`WireGuardPreviewFixture`): Add Configuration names a configuration's
/// problem by line and key and saves one that reads, Delete Configuration says
/// which servers stop connecting through it, and a server's settings pick the
/// configuration it is reached through.
@MainActor
final class WireGuardSettingsUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("WireGuard settings tests are simulator-only")
#endif
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
    }

    private var profileRows: XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings.wireGuard.profile."))
    }

    /// A key of 32 bytes, which is all the parser asks of one.
    private static func key(_ byte: UInt8) -> String {
        Data(repeating: byte, count: 32).base64EncodedString()
    }

    func testAddConfigurationShowsTheProblemThenSavesAUsableOne() {
        launchSettingsSweep(page: "wireguard-empty")
        XCTAssertTrue(element("settings.wireGuard.state").waitUntilExists(timeout: 5), "An empty list says it has no configurations")
        XCTAssertEqual(profileRows.count, 0)

        app.buttons["settings.wireGuard.add"].firstMatch.tap()
        let paste = app.buttons["settings.wireGuard.add.paste"].firstMatch
        XCTAssertTrue(paste.waitUntilExists(timeout: 5), "Add Configuration menu did not offer Paste")
        paste.tap()
        let text = app.textViews["settings.wireGuard.add.config"]
        XCTAssertTrue(text.waitUntilExists(timeout: 5), "Add Configuration did not open")
        text.tap()
        let broken = "[Interface]\nPrivateKey = nope\n"
        text.typeText(broken)
        let problem = element("settings.wireGuard.add.problem")
        XCTAssertFalse(problem.exists, "No problem shows before Save")
        app.buttons["settings.wireGuard.add.save"].tap()
        XCTAssertTrue(problem.waitUntilExists(timeout: 5), "Save did not say what is wrong")
        XCTAssertTrue(problem.label.contains("Line 2"), "The problem names its line: \(problem.label)")
        XCTAssertTrue(problem.label.contains("PrivateKey"), "The problem names its key: \(problem.label)")
        XCTAssertTrue(text.exists, "A configuration that cannot be used keeps the sheet open")

        text.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: broken.count))
        text.typeText("""
            [Interface]
            PrivateKey = \(Self.key(1))
            Address = 10.8.0.3/32
            PostUp = true
            [Peer]
            PublicKey = \(Self.key(2))
            Endpoint = vpn.example.net:51820
            AllowedIPs = 10.8.0.0/24

            """)
        XCTAssertTrue(element("settings.wireGuard.add.ignored").waitUntilExists(timeout: 5), "Skipped wg-quick keys are reported")
        app.buttons["settings.wireGuard.add.save"].tap()

        XCTAssertTrue(waitFor(!text.exists, timeout: 5), "Saving a usable configuration closes the sheet")
        XCTAssertTrue(waitFor(self.profileRows.count == 1, timeout: 5), "The saved configuration is listed")
        XCTAssertEqual(profileRows.firstMatch.label, "vpn.example.net", "An unnamed configuration takes its peer's host")
        assertRunning()
    }

    func testAddConfigurationMenuOffersPasteQRAndFile() {
        launchSettingsSweep(page: "wireguard")
        let add = app.buttons["settings.wireGuard.add"].firstMatch
        XCTAssertTrue(add.waitUntilExists(timeout: 5), "Add Configuration did not appear")

        add.tap()
        XCTAssertTrue(app.buttons["settings.wireGuard.add.paste"].firstMatch.waitUntilExists(timeout: 5), "Menu did not offer Paste")
        XCTAssertTrue(app.buttons["settings.wireGuard.add.scanQR"].firstMatch.exists, "Menu did not offer Scan QR Code")
        let chooseFile = app.buttons["settings.wireGuard.add.chooseFile"].firstMatch
        XCTAssertTrue(chooseFile.exists, "Menu did not offer Choose File")

        chooseFile.tap()
        let pickerCancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(pickerCancel.waitUntilExists(timeout: 8), "Document picker did not present")
        pickerCancel.tap()
        XCTAssertTrue(add.waitUntilExists(timeout: 5), "Closing document picker did not return to WireGuard settings")

        add.tap()
        let scanQR = app.buttons["settings.wireGuard.add.scanQR"].firstMatch
        XCTAssertTrue(scanQR.waitUntilExists(timeout: 5), "Menu did not reopen")
        scanQR.tap()
        let qrCancel = app.buttons["settings.wireGuard.qr.cancel"].firstMatch
        XCTAssertTrue(qrCancel.waitUntilExists(timeout: 5), "QR scanner sheet did not present")
        XCTAssertTrue(element("settings.wireGuard.qr.unavailable").exists, "Simulator did not show QR camera unavailable state")
        qrCancel.tap()
        XCTAssertTrue(waitFor(!qrCancel.exists, timeout: 5), "Cancelling QR scanner did not dismiss it")
        assertRunning()
    }

    func testDeleteSaysWhichServersStopUsingTheConfiguration() {
        launchSettingsSweep(page: "wireguard")
        let home = app.buttons["settings.wireGuard.profile.wg-preview-home"]
        XCTAssertTrue(home.waitUntilExists(timeout: 5), "Home is listed")
        XCTAssertEqual(home.value as? String, "mac-studio", "Home's row names the server that uses it")
        XCTAssertEqual(profileRows.count, 2)

        home.tap()
        XCTAssertTrue(element("settings.wireGuard.detail.publicKey").waitUntilExists(timeout: 5), "Home's detail did not open")
        XCTAssertTrue(element("settings.wireGuard.detail.server.sha256:preview-host").exists, "The detail lists the server that uses it")
        let delete = app.buttons["settings.wireGuard.detail.delete"]
        for _ in 0..<4 where !delete.isHittable { app.collectionViews["settings.wireGuard.detail.list"].swipeUp() }
        delete.tap()
        let warning = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "mac-studio will stop connecting through it")
        ).firstMatch
        XCTAssertTrue(warning.waitUntilExists(timeout: 5), "Delete did not ask, naming the server that uses it")
        app.buttons.matching(identifier: "settings.wireGuard.detail.delete.confirm").firstMatch.tap()

        XCTAssertTrue(waitFor(!home.exists, timeout: 5), "Home is still listed after Delete")
        XCTAssertTrue(app.buttons["settings.wireGuard.profile.wg-preview-office"].exists, "Deleting one deleted the other")
        assertRunning()
    }

    func testServerSettingsPicksTheConfigurationAServerUses() {
        launchPreview(
            screen: "settings-sweep",
            environment: ["SCREENSHOT_SWEEP_PAGE": "server-settings-wireguard"],
            colorScheme: "dark",
            ready: nil
        )
        let list = app.collectionViews["server.details.list"]
        let row = app.buttons["server.row.wireGuard"]
        XCTAssertTrue(list.waitUntilExists(timeout: 10), "Server Settings did not appear")
        for _ in 0..<6 where !(row.exists && row.isHittable) { list.swipeUp() }
        XCTAssertEqual(row.value as? String, "Home", "The row names the configuration the server uses")

        row.tap()
        let home = app.buttons["server.wireGuard.profile.wg-preview-home"]
        let office = app.buttons["server.wireGuard.profile.wg-preview-office"]
        let none = app.buttons["server.wireGuard.none"]
        XCTAssertTrue(home.waitUntilExists(timeout: 5), "The WireGuard choice did not open")
        XCTAssertTrue(home.isSelected, "Home is chosen")
        XCTAssertFalse(none.isSelected)

        office.tap()
        XCTAssertTrue(waitFor(office.isSelected && !home.isSelected, timeout: 5), "Choosing Office moves the mark")
        none.tap()
        XCTAssertTrue(waitFor(none.isSelected && !office.isSelected, timeout: 5), "Choosing None moves the mark")

        app.buttons["BackButton"].firstMatch.tap()
        XCTAssertTrue(waitFor((row.value as? String) == "None", timeout: 5), "The row reads None after choosing it")
        assertRunning()
    }

    /// Opens the server's WireGuard choice on a `server-settings-wireguard*` page.
    private func openServerChoice(page: String) {
        launchPreview(
            screen: "settings-sweep",
            environment: ["SCREENSHOT_SWEEP_PAGE": page],
            colorScheme: "dark",
            ready: nil
        )
        let list = app.collectionViews["server.details.list"]
        let row = app.buttons["server.row.wireGuard"]
        XCTAssertTrue(list.waitUntilExists(timeout: 10), "Server Settings did not appear")
        for _ in 0..<6 where !(row.exists && row.isHittable) { list.swipeUp() }
        row.tap()
        XCTAssertTrue(app.buttons["server.wireGuard.none"].waitUntilExists(timeout: 5), "The WireGuard choice did not open")
    }

    func testAMissingConfigurationStaysMarkedUntilAnotherIsChosen() {
        openServerChoice(page: "server-settings-wireguard-missing")
        let missing = app.buttons["server.wireGuard.missing"]
        XCTAssertTrue(missing.exists && missing.isSelected, "The gone configuration is the marked choice")
        XCTAssertFalse(missing.isEnabled, "Missing cannot be chosen again")
        XCTAssertFalse(app.buttons["server.wireGuard.none"].isSelected)

        app.buttons["server.wireGuard.profile.wg-preview-home"].tap()
        XCTAssertTrue(waitFor(!missing.exists, timeout: 5), "Choosing another drops the Missing row")
        XCTAssertTrue(app.buttons["server.wireGuard.profile.wg-preview-home"].isSelected)
        assertRunning()
    }

    func testAddConfigurationFromTheChoiceAsksBeforeDiscardingThenChoosesIt() {
        openServerChoice(page: "server-settings-wireguard-empty")
        app.buttons["server.wireGuard.add"].tap()
        let text = app.textViews["settings.wireGuard.add.config"]
        XCTAssertTrue(text.waitUntilExists(timeout: 5), "Add Configuration did not open")
        text.tap()
        text.typeText("""
            [Interface]
            PrivateKey = \(Self.key(1))
            Address = 10.8.0.3/32
            [Peer]
            PublicKey = \(Self.key(2))
            Endpoint = vpn.example.net:51820
            AllowedIPs = 10.8.0.0/24

            """)

        app.buttons["settings.wireGuard.add.cancel"].tap()
        let discard = app.buttons.matching(identifier: "settings.wireGuard.add.discard").firstMatch
        XCTAssertTrue(discard.waitUntilExists(timeout: 5), "Cancel with text did not ask before discarding")
        // It points at Cancel as a popover; a tap outside it keeps editing.
        app.otherElements["PopoverDismissRegion"].firstMatch.tap()
        XCTAssertTrue(waitFor(!discard.exists, timeout: 5))
        XCTAssertTrue(text.exists, "Keep Editing keeps the sheet and its text")

        app.buttons["settings.wireGuard.add.save"].tap()
        XCTAssertTrue(waitFor(!text.exists, timeout: 5), "Saving closes the sheet")
        let chosen = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "server.wireGuard.profile.")).firstMatch
        XCTAssertTrue(chosen.waitUntilExists(timeout: 5), "The saved configuration is listed")
        XCTAssertTrue(waitFor(chosen.isSelected, timeout: 5), "The saved configuration is the server's choice")
        XCTAssertFalse(app.buttons["server.wireGuard.none"].isSelected)
        assertRunning()
    }
}
