import XCTest

/// A server whose host cannot boot a sandbox VM (`SCREENSHOT_HOST_OFF`,
/// `capabilities.host`) and whose Provider Sign-In switch is off
/// (`SCREENSHOT_FEATURES_OFF`): the app hides the Sandbox switch, and Model
/// Providers says in one line why it offers no Connect. Terminal and Rex connect
/// from this device to its own saved hosts, so they stay, and their empty pages
/// say so. Runs on the iPhone and the iPad mini.
@MainActor
final class ServerCapabilityGatesUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!

    private static let bareServer = [
        "SCREENSHOT_HOST_OFF": "sandbox",
        "SCREENSHOT_FEATURES_OFF": "liveStreams,providerAuth",
    ]

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Capability gate journeys are simulator-only")
#endif
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    /// The sidebar keeps Terminal and Rex, and each empty page says it connects
    /// from this device to your own computer and how to add one.
    func testTerminalAndRexStayAndSayWhereTheyConnect() {
        launchShellWithSidebar()
        let terminal = app.buttons["workspace.terminal.open"]
        let rex = app.buttons["workspace.rex.open"]
        XCTAssertTrue(terminal.waitUntilExists(timeout: 10), "The sidebar keeps Terminal")
        XCTAssertTrue(rex.exists, "The sidebar keeps Rex")
        attachScreenshot("sidebar-keeps-terminal-rex")

        terminal.tap()
        XCTAssertTrue(app.descendants(matching: .any)["sshTerminal.host.add"].waitUntilExists(timeout: 10), "Terminal offers Add Host")
        XCTAssertTrue(
            labelled("Terminal connects from this device to your own computer").waitUntilExists(timeout: 5),
            "The empty Terminal page says where it connects"
        )
        attachScreenshot("terminal-empty")

        // A phone pushes Terminal over the shell, with Back and no sidebar button: start over.
        launchShellWithSidebar()
        XCTAssertTrue(rex.waitUntilExists(timeout: 10), "The sidebar keeps Rex")
        rex.tap()
        XCTAssertTrue(
            labelled("Rex connects from this device to your own computers").waitUntilExists(timeout: 10),
            "The empty Rex page says where it connects"
        )
        attachScreenshot("rex-empty")
        assertRunning()
    }

    /// Model Providers lists the connected provider with its usage, no Connect on
    /// any row, and the one line that says sign-in is off on this server.
    func testModelProvidersSaysSignInIsOff() {
        launchPreview(
            screen: "settings-sweep",
            environment: Self.bareServer.merging(["SCREENSHOT_SWEEP_PAGE": "model-providers"]) { $1 },
            colorScheme: "dark"
        )
        XCTAssertTrue(app.collectionViews["server.modelProviders.list"].waitUntilExists(timeout: 10), "The providers list did not appear")
        XCTAssertTrue(app.descendants(matching: .any)["server.modelProviders.section.connected"].waitUntilExists(timeout: 10), "The connected group is missing")
        let reason = app.descendants(matching: .any)["server.modelProviders.signInOff"]
        // The line sits right under Connected, which may run past the first screen.
        for _ in 0..<6 where !reason.exists {
            app.collectionViews["server.modelProviders.list"].swipeUp()
        }
        XCTAssertTrue(reason.waitUntilExists(timeout: 10), "The page says why there is no Connect")
        XCTAssertFalse(app.buttons["server.modelProviders.addProvider"].exists, "No Add Provider to connect from")
        XCTAssertFalse(app.buttons["server.modelProviders.openai.connect"].exists, "No Connect on an unconnected provider")
        XCTAssertFalse(app.buttons["server.modelProviders.anthropic.manage"].exists, "No sign-out menu on a connected one")
        attachScreenshot("model-providers-sign-in-off")
        assertRunning()
    }

    /// New Workspace has no Sandbox switch on a server that cannot boot a sandbox VM.
    func testNewWorkspaceHasNoSandboxSwitch() {
        launchPreview(
            screen: "settings-sweep",
            environment: Self.bareServer.merging(["SCREENSHOT_SWEEP_PAGE": "workspace-create"]) { $1 },
            colorScheme: "dark"
        )
        XCTAssertTrue(app.buttons["workspace.create.createWithOppi"].waitUntilExists(timeout: 10), "New Workspace did not appear")
        XCTAssertTrue(
            waitFor(!app.switches["workspace.create.sandbox"].exists, timeout: 10),
            "A server without QEMU offers no Sandbox switch"
        )
        attachScreenshot("new-workspace-no-sandbox")
        assertRunning()
    }

    /// The workspace shell over the bare server, its sidebar showing: the phone's drawer and the
    /// iPad's portrait split keep it behind its button.
    private func launchShellWithSidebar() {
        launchPreview(screen: "workspace-shell", environment: Self.bareServer, colorScheme: "dark", ready: nil)
        let agents = app.buttons["workspace.agents.open"]
        let show = app.buttons["workspace.sidebar.open"]
        XCTAssertTrue(waitFor(agents.exists || show.exists, timeout: 10), "The workspace shell did not appear")
        if !(agents.exists && agents.isHittable), show.exists { show.tap() }
        XCTAssertTrue(waitFor(agents.exists && agents.isHittable, timeout: 10), "The sidebar did not open")
    }

    private func labelled(_ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }
}
