import XCTest

/// A new install's first session, on a server with no model provider signed in
/// (`e2e.sh --native --durable --faux-model --no-provider`). New sessions are durable, so
/// this is what every new user meets before connecting a provider: the chat opens, the
/// refused send shows the app's own notice with a button to Model Providers (never Pi's
/// terminal text), and the same chat answers once a provider is signed in.
/// Skipped on every other lane. Screenshots land in `/tmp/oppi-screenshots/no-provider-*.png`.
@MainActor
final class NoProviderFirstRunE2ETests: E2ETestCase {
    override var e2eLaunchesSessionsInboxOnly: Bool { true }

    func testFirstSessionOpensOffersModelProvidersAndAnswersOnceSignedIn() throws {
        guard E2ELabServerContext.noProvider else {
            throw XCTSkip("Needs e2e.sh --native --durable --faux-model --no-provider")
        }
        XCTAssertTrue(
            waitForElementToExist(app.collectionViews["workspace.sessionList"], timeout: 20),
            "Sessions inbox did not appear"
        )
        XCTAssertTrue(
            waitForElementToExist(
                app.descendants(matching: .any)["workspace.providerSetup.open"].firstMatch, timeout: 15
            ),
            "The session list did not offer to connect a model provider"
        )
        try saveLabScreenshot(name: "no-provider-1-inbox")

        tap(app.buttons["workspace.quickSession.start"], named: "quick session button", timeout: 10)
        let quickInput = app.textViews["chat.input"]
        XCTAssertTrue(waitForElementToExist(quickInput, timeout: 20), "Quick Session input did not appear")
        tap(quickInput, named: "quick session input", timeout: 5)
        quickInput.typeText("E2E_NO_PROVIDER_FIRST")
        tap(app.buttons["chat.send"], named: "quick session send", timeout: 5)
        allowAISharingIfAsked()

        // The session starts without a model, so its chat opens.
        let sessionId = waitForFocusedSessionId(timeout: 30)
        XCTAssertTrue(
            waitForElementToExist(app.textViews["chat.input"], timeout: 30),
            "The chat of a session with no model provider did not open"
        )
        XCTAssertNotNil(try e2eSession(sessionId: sessionId)["serverDurable"], "The first session was not durable")

        // The refused send: the app's notice above the composer, and none of the runtime's text.
        let notice = app.staticTexts["chat.turnRefusal.message"]
        XCTAssertTrue(waitForElementToExist(notice, timeout: 30), "The refused send showed no notice")
        XCTAssertEqual(notice.label, "Connect a model provider to start chatting.")
        for runtimeText in ["No API key", "/login", "node_modules"] {
            let leaked = app.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@", runtimeText, runtimeText)
            )
            XCTAssertEqual(leaked.count, 0, "The chat shows the runtime's text: \(runtimeText)")
        }
        try saveLabScreenshot(name: "no-provider-2-send-refused")

        // Its button opens Model Providers for this server.
        tap(app.buttons["chat.turnRefusal.action"], named: "Model Providers button", timeout: 5)
        XCTAssertTrue(
            app.collectionViews["server.modelProviders.list"].waitForExistence(timeout: 15),
            "The notice's button did not open Model Providers"
        )
        try saveLabScreenshot(name: "no-provider-3-model-providers")

        // Sign in, as Model Providers does when it saves an API key, and go back to the chat.
        _ = try e2eLabAPIJSON(
            method: "PUT",
            path: "/provider-auth/api-key",
            body: ["providerId": "oppi-e2e-faux", "key": "e2e-faux-key"]
        )
        tap(
            app.navigationBars["Model Providers"].buttons.firstMatch,
            named: "back from Model Providers",
            timeout: 5
        )
        XCTAssertTrue(waitForElementToExist(app.textViews["chat.input"], timeout: 15), "The chat did not come back")

        // The refused message is back in the composer: send it again.
        tap(app.buttons["chat.send"], named: "send button", timeout: 5)
        XCTAssertTrue(
            waitForTimelineTextContaining("Durable faux reply to: E2E_NO_PROVIDER_FIRST", timeout: 60),
            "The same chat did not answer the message after a provider was signed in"
        )
        XCTAssertTrue(
            waitForTimelineTextContaining("End of faux reply.", timeout: 120),
            "The answer did not finish"
        )
        XCTAssertEqual(waitForFocusedSessionId(timeout: 5), sessionId)
        XCTAssertFalse(notice.exists, "The notice stayed after the send went through")
        try saveLabScreenshot(name: "no-provider-4-answered")
    }
}
