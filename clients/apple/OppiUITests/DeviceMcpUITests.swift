import Network
import XCTest

/// MCP servers on This iPhone in the real app, from a fresh install, against test servers in this test's process on
/// loopback (no outside network): MCP Servers switched on in Experiments; `notes` added with a pasted token (Ready),
/// `locked` without the token its server wants (Needs Sign-In), `blocked` whose origin's permission is then withdrawn
/// in Privacy & Security (Not Allowed, and Allow… grants it again), and `paused` switched off (Off). A chat whose
/// model (the faux provider, scripted) runs one code mode script that reads a note (read-only: no sheet) and writes
/// one (the approval sheet, Allow Once). Dark theme for the captures.
@MainActor
final class DeviceMcpUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!
    private var notes: LocalMCPServer!
    private var locked: LocalMCPServer!
    private var blocked: LocalMCPServer!

    static let token = "ui-test-token"

    /// The script the faux model runs, as code mode receives it.
    static let script = """
    const listed = ALL_TOOLS.filter((tool) => tool.name.startsWith("mcp__")).map((tool) => tool.name).sort();
    const read = await tools.mcp__notes__read_note({});
    const note = await tools.mcp__notes__write_note({ title: "Read the KV docs" });
    return { listed, read, note };
    """

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("The MCP servers journey is simulator-only")
#endif
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        notes = try LocalMCPServer(token: Self.token)
        locked = try LocalMCPServer(token: "a-token-the-app-never-gets")
        blocked = try LocalMCPServer(token: nil)
    }

    override func tearDown() {
        for server in [notes, locked, blocked] { server?.stop() }
        super.tearDown()
    }

    func testAddServersAndRunTheirToolsFromAScript() throws {
        addTeardownBlock { @MainActor [weak self] in
            guard let self, let app, (testRun?.failureCount ?? 0) > 0 else { return }
            attachScreenshot("failure")
            add(XCTAttachment(string: app.debugDescription))
        }
        launchApp()
        let local = app.buttons["onboarding.local"]
        XCTAssertTrue(local.waitUntilExists(timeout: 20), "Onboarding does not offer Continue Without a Computer")
        local.tap()
        let deviceHost = app.buttons["localHome.deviceHost"]
        XCTAssertTrue(deviceHost.waitUntilExists(timeout: 10), "The local home has no This iPhone")
        deviceHost.tap()
        let start = app.buttons["workspace.quickSession.start"]
        XCTAssertTrue(start.waitUntilExists(timeout: 30), "This iPhone's sessions did not appear")

        // Settings › Experiments › MCP Servers: four servers.
        openMcpServers()
        addServer(name: "notes", url: notes.url, token: Self.token, formShot: "3-add-sheet")
        addServer(name: "locked", url: locked.url, token: nil)
        addServer(name: "blocked", url: blocked.url, token: nil)
        // On the origin of `notes`, allowed already: no second question. Its path is not under that of `notes`, so it
        // gets none of its token.
        addServer(name: "paused", url: notes.url + "-paused", token: nil, asks: false)
        // A wrong path: the server answers, with a 404.
        addServer(name: "missing", url: notes.url + "-missing", token: nil, asks: false)
        openServer("paused")
        let enabled = app.switches["settings.deviceMcp.enabled"]
        XCTAssertTrue(enabled.waitUntilExists(timeout: 10), "The server page has no Use in Sessions")
        enabled.tap()
        XCTAssertTrue(statusRow(is: "Off"), "Use in Sessions off does not show Off")
        back()

        // Withdraw the permission for the origin of `blocked`. MCP Servers is a place of its own, so Settings opens
        // from the sidebar again.
        openSettings()
        let privacy = app.buttons["settings.row.privacy"]
        for _ in 0..<4 where !privacy.isHittable { app.swipeUp() }
        privacy.tap()
        let grant = app.buttons["settings.aiServices.mcpServer.http://127.0.0.1:\(blocked.port)"]
        for _ in 0..<4 where !grant.isHittable { app.swipeUp() }
        XCTAssertTrue(grant.waitUntilExists(timeout: 10), "Privacy & Security does not list the server's origin")
        grant.tap()
        let withdraw = app.buttons["settings.aiServices.withdraw"].firstMatch
        XCTAssertTrue(withdraw.waitUntilExists(timeout: 5), "No Withdraw confirmation")
        withdraw.tap()
        back()
        let experiments = app.buttons["settings.row.experiments"]
        for _ in 0..<4 where !experiments.isHittable { app.swipeDown() }
        experiments.tap()
        let page = app.buttons["settings.experiments.deviceMcp.page"]
        for _ in 0..<4 where !page.exists { app.swipeUp() }
        XCTAssertTrue(page.waitUntilExists(timeout: 10), "Experiments has no MCP Servers page")
        page.tap()

        // One status each, from the servers' own answers.
        let statuses = [
            ("notes", "Ready"), ("locked", "Needs Sign-In"), ("blocked", "Not Allowed"), ("paused", "Off"),
            ("missing", "Server Error 404"),
        ]
        for (name, status) in statuses {
            let row = app.buttons["settings.deviceMcp.server.\(name)"]
            XCTAssertTrue(waitForValue(row, status), "\(name) shows \(row.value ?? "nothing"), not \(status)")
        }
        attachScreenshot("1-servers-list")

        // The token server: Replace Token… and Remove Token, no sign-in.
        openServer("notes")
        XCTAssertTrue(statusRow(is: "Ready"))
        XCTAssertTrue(app.buttons["settings.deviceMcp.token"].waitUntilExists(timeout: 5), "No Replace Token…")
        XCTAssertTrue(app.buttons["settings.deviceMcp.removeToken"].exists, "No Remove Token")
        XCTAssertFalse(app.buttons["settings.deviceMcp.signIn"].exists, "A token server offers Sign In")
        attachScreenshot("2-server-token")
        back()

        // The server that wants a sign-in offers one; the withdrawn one offers Allow…, which asks again.
        openServer("locked")
        XCTAssertTrue(statusRow(is: "Needs Sign-In"))
        XCTAssertTrue(app.buttons["settings.deviceMcp.signIn"].exists, "Needs Sign-In offers no Sign In")
        back()
        // A server that answered with an error says so, and without Sign In a token is still offered.
        openServer("missing")
        XCTAssertTrue(statusRow(is: "Server Error 404"))
        XCTAssertTrue(app.buttons["settings.deviceMcp.token"].waitUntilExists(timeout: 5), "Server Error offers no Use a Token…")
        XCTAssertFalse(app.buttons["settings.deviceMcp.signIn"].exists, "Server Error offers Sign In")
        attachScreenshot("7-server-error")
        back()
        openServer("blocked")
        XCTAssertTrue(statusRow(is: "Not Allowed"))
        let allowRow = app.buttons["settings.deviceMcp.allow"]
        XCTAssertTrue(allowRow.waitUntilExists(timeout: 5), "Not Allowed offers no Allow…")
        attachScreenshot("4-server-not-allowed")
        allowRow.tap()
        let consentAllow = app.buttons["aiConsent.allow"]
        XCTAssertTrue(consentAllow.waitUntilExists(timeout: 10), "Allow… did not ask")
        consentAllow.tap()
        XCTAssertTrue(statusRow(is: "Ready"), "Allowed again, the server is not Ready")
        closeSettings()

        // A chat runs the script.
        setPlaceholderProviderKey()
        XCTAssertTrue(start.waitUntilExists(timeout: 10), "Providers did not return to the sessions")
        start.tap()
        let input = app.textViews["chat.input"]
        XCTAssertTrue(input.waitUntilExists(timeout: 20), "Quick Session input did not appear")
        input.tap()
        input.typeText("Find the KV docs and note it")
        app.buttons["chat.send"].tap()
        let consent = app.buttons["aiConsent.allow"]
        if consent.waitForExistence(timeout: 3) { consent.tap() }

        // read_note went without a sheet; write_note is not read-only: the sheet names the session, the server, the
        // tool and its arguments.
        let allowOnce = app.buttons["deviceMcp.approval.allowOnce"]
        XCTAssertTrue(allowOnce.waitUntilExists(timeout: 60), "The approval sheet did not show")
        XCTAssertTrue(app.navigationBars["Run write_note on notes?"].exists, "The sheet has the wrong title")
        XCTAssertTrue(app.staticTexts["deviceMcp.approval.header.session"].exists, "The sheet's header does not name the session")
        XCTAssertTrue(app.staticTexts["deviceMcp.approval.expires"].label.hasPrefix("Expires in"))
        XCTAssertTrue(app.cells["deviceMcp.approval.arguments"].staticTexts.element(boundBy: 1).label.contains("Read the KV docs"))
        XCTAssertEqual(notes.calls, ["read_note {}"], "The read-only call did not go out before the sheet")
        sleep(1)
        attachScreenshot("5-approval-sheet")
        allowOnce.tap()

        let reply = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "Saved the note", "Saved the note")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 60), "The turn did not finish")
        let codemodeRow = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "const listed")).firstMatch
        if codemodeRow.waitForExistence(timeout: 3) {
            codemodeRow.tap()
            sleep(1)
        }
        for _ in 0..<3 { app.swipeUp() }
        sleep(1)
        attachScreenshot("6-script-result")
        add(XCTAttachment(string: app.debugDescription))
        add(XCTAttachment(string: "calls: \(notes.calls)\nrequests: \(notes.authorizations)"))
        XCTAssertEqual(notes.calls, ["read_note {}", #"write_note {"title":"Read the KV docs"}"#])
        // `paused` shares the origin of `notes` but has no token: none of its requests may carry one, and it is off.
        XCTAssertEqual(notes.authorizations(to: "/mcp").filter { $0 != "Bearer \(Self.token)" }, [], "A request to notes went without its token")
        XCTAssertFalse(notes.authorizations(to: "/mcp-paused").isEmpty, "paused was never checked")
        XCTAssertEqual(notes.authorizations(to: "/mcp-paused").filter { !$0.isEmpty }, [], "The token of notes went to paused")
        XCTAssertEqual(blocked.authorizations.map(\.authorization).filter { !$0.isEmpty }, [], "A token went to a server that has none")
        let calls = app.descendants(matching: .any).matching(identifier: "tool.notebook.call")
        XCTAssertEqual(calls.matching(NSPredicate(format: "label CONTAINS %@", ", ok,")).count, 2, "Both MCP calls in the script must succeed")
        assertRunning()
    }

    // MARK: - Steps

    private func openSettings() {
        let settings = app.buttons["workspace.settings.open"]
        if !settings.waitUntilExists(timeout: 5) {
            let sidebar = app.buttons["workspace.sidebar.open"]
            // A place over All Sessions (MCP Servers) has Back where the list has the sidebar button.
            if !sidebar.waitUntilExists(timeout: 3), app.buttons["BackButton"].firstMatch.exists { back() }
            XCTAssertTrue(sidebar.waitUntilExists(timeout: 10), "No sidebar in This iPhone's shell")
            sidebar.tap()
        }
        XCTAssertTrue(settings.waitUntilExists(timeout: 10), "No Settings button in This iPhone's shell")
        settings.tap()
    }

    /// Settings › Experiments: MCP Servers on, then its page, which opens This iPhone's sidebar row.
    private func openMcpServers() {
        openSettings()
        let experiments = app.buttons["settings.row.experiments"]
        XCTAssertTrue(experiments.waitUntilExists(timeout: 10), "Settings has no Experiments")
        experiments.tap()
        // The first tap can land while Settings still animates in.
        if !app.switches["settings.experiments.deviceHost"].waitUntilExists(timeout: 4) { experiments.tap() }
        let toggle = app.switches["settings.experiments.deviceMcp"]
        for _ in 0..<4 where !toggle.exists { app.swipeUp() }
        XCTAssertTrue(toggle.waitUntilExists(timeout: 5), "Experiments has no MCP Servers switch")
        XCTAssertEqual(toggle.value as? String, "0", "MCP Servers must start off")
        toggle.tap()
        let page = app.buttons["settings.experiments.deviceMcp.page"]
        for _ in 0..<3 where !page.exists { app.swipeUp() }
        XCTAssertTrue(page.waitUntilExists(timeout: 5), "MCP Servers on shows no page row")
        page.tap()
        XCTAssertTrue(app.buttons["settings.deviceMcp.add"].waitUntilExists(timeout: 10), "The MCP Servers page did not open")
    }

    /// Adds a server; `asks` says whether its origin's permission is asked for (a first server on it).
    private func addServer(name: String, url: String, token: String?, formShot: String? = nil, asks: Bool = true) {
        app.buttons["settings.deviceMcp.add"].tap()
        let nameField = app.textFields["settings.deviceMcp.add.name"]
        XCTAssertTrue(nameField.waitUntilExists(timeout: 10), "The add sheet did not open")
        nameField.tap()
        nameField.typeText(name)
        let urlField = app.textFields["settings.deviceMcp.add.url"]
        urlField.tap()
        urlField.typeText(url)
        XCTAssertFalse(app.secureTextFields["settings.deviceMcp.add.token"].exists, "Advanced starts open")
        if let formShot { attachScreenshot(formShot) }
        if let token {
            app.cells["settings.deviceMcp.add.advanced"].tap()
            let tokenField = app.secureTextFields["settings.deviceMcp.add.token"]
            XCTAssertTrue(tokenField.waitUntilExists(timeout: 5), "Advanced does not open")
            tokenField.tap()
            tokenField.typeText(token)
        }
        app.buttons["settings.deviceMcp.add.save"].tap()
        if asks {
            let allow = app.buttons["aiConsent.allow"]
            XCTAssertTrue(allow.waitUntilExists(timeout: 10), "Adding \(name) did not ask for consent")
            allow.tap()
        }
        if token != nil { dismissSavePassword() }
        XCTAssertTrue(app.buttons["settings.deviceMcp.server.\(name)"].waitUntilExists(timeout: 10), "\(name) is not listed")
    }

    private func openServer(_ name: String) {
        let row = app.buttons["settings.deviceMcp.server.\(name)"]
        XCTAssertTrue(row.waitUntilExists(timeout: 10), "\(name) is not listed")
        row.tap()
        XCTAssertTrue(app.cells["settings.deviceMcp.status"].waitUntilExists(timeout: 10), "\(name)'s page did not open")
    }

    /// Waits for the server page's Status row to read `status`.
    private func statusRow(is status: String) -> Bool {
        app.cells["settings.deviceMcp.status"].staticTexts[status].waitForExistence(timeout: 15)
    }

    private func waitForValue(_ element: XCUIElement, _ value: String, timeout: TimeInterval = 15) -> Bool {
        let matches = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: element)
        return XCTWaiter().wait(for: [matches], timeout: timeout) == .completed
    }

    private func back() {
        let back = app.buttons["BackButton"].firstMatch
        XCTAssertTrue(back.waitUntilExists(timeout: 5), "No Back button")
        back.tap()
    }

    /// iOS offers to save a typed secure field (the token) as a password once its sheet closes.
    private func dismissSavePassword() {
        let notNow = app.sheets["Save Password?"].buttons["Not Now"]
        guard notNow.waitForExistence(timeout: 4) else { return }
        notNow.tap()
        // It fades out for a while after the tap.
        sleep(2)
    }

    /// Back out of Settings to This iPhone's sessions: All Sessions in the sidebar.
    private func closeSettings() {
        let start = app.buttons["workspace.quickSession.start"]
        for _ in 0..<6 where !start.waitUntilExists(timeout: 2) {
            let allSessions = app.buttons["workspace.allSessions.open"]
            let sidebar = app.buttons["workspace.sidebar.open"]
            if allSessions.exists, allSessions.isHittable {
                allSessions.tap()
            } else if sidebar.exists, sidebar.isHittable {
                sidebar.tap()
            } else if app.buttons["BackButton"].firstMatch.exists {
                app.buttons["BackButton"].firstMatch.tap()
            } else {
                app.navigationBars.buttons.firstMatch.tap()
            }
        }
        XCTAssertTrue(start.exists, "Settings did not return to This iPhone's sessions")
    }

    private func launchApp() {
        let steps: [[String: Any]] = [
            ["type": "toolCall", "name": "codemode", "id": "call_mcp", "arguments": ["code": Self.script]],
            ["type": "text", "text": "Saved the note after reading the KV docs."],
        ]
        let data = (try? JSONSerialization.data(withJSONObject: steps)) ?? Data()
        let json = String(decoding: data, as: UTF8.self)
        let quoted = "\"" + json.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        let application = OppiTestLaunch.makeApp()
        application.launchArguments += [
            "-dev.chenda.Oppi.theme.mode", "manual",
            "-dev.chenda.Oppi.theme.id", "dark",
            "-dev.chenda.Oppi.experiments.deviceHost", "<true/>",
            "-oppi.deviceHostFauxSteps", quoted,
        ]
        application.launch()
        app = application
    }
}

/// A Streamable HTTP MCP server in the test's process on 127.0.0.1, which the simulator's app reaches: `write_note`
/// (not read-only) and `read_note` (read-only), JSON answers, and with a token a 401 without `Bearer <token>`.
/// Answers on every path but one ending in `-missing`, which is a 404. Records each call and every request's path and `Authorization`.
final class LocalMCPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "DeviceMcpUITests.server")
    private let token: String?
    private let lock = NSLock()
    private var recordedCalls: [String] = []
    private var recordedAuthorizations: [(path: String, authorization: String)] = []
    let port: UInt16

    var calls: [String] { lock.withLock { recordedCalls } }
    var authorizations: [(path: String, authorization: String)] { lock.withLock { recordedAuthorizations } }

    /// The `Authorization` of each request to `path`.
    func authorizations(to path: String) -> [String] {
        authorizations.filter { $0.path == path }.map(\.authorization)
    }

    var url: String { "http://127.0.0.1:\(port)/mcp" }

    init(token: String?) throws {
        self.token = token
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        // Nothing connects before the port is known; the real handler follows once `self` is whole.
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 10)
        port = listener.port?.rawValue ?? 0
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: queue)
            receive(connection, Data())
        }
    }

    func stop() {
        listener.cancel()
    }

    private func receive(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self else { return }
            var received = buffer
            if let data { received.append(data) }
            if let end = received.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: received[..<end.lowerBound], as: UTF8.self)
                let lines = head.components(separatedBy: "\r\n")
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
                let length = Int(headers["content-length"] ?? "0") ?? 0
                let body = received[end.upperBound...]
                if body.count >= length {
                    let requestLine = lines.first?.split(separator: " ").map(String.init) ?? []
                    let method = requestLine.first ?? ""
                    let path = requestLine.count > 1 ? requestLine[1] : ""
                    return respond(connection, method: method, path: path, headers: headers, body: Data(body.prefix(length)))
                }
            }
            if complete || error != nil { return connection.cancel() }
            receive(connection, received)
        }
    }

    private func respond(_ connection: NWConnection, method: String, path: String, headers: [String: String], body: Data) {
        let authorization = headers["authorization"] ?? ""
        lock.withLock { recordedAuthorizations.append((path, authorization)) }
        let (status, payload): (String, String)
        if path.hasSuffix("-missing") {
            (status, payload) = ("404 Not Found", "")
        } else if let token, authorization != "Bearer \(token)" {
            (status, payload) = ("401 Unauthorized", "")
        } else if method != "POST" {
            (status, payload) = ("405 Method Not Allowed", "")
        } else {
            (status, payload) = answer(body)
        }
        let data = Data(payload.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + data, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func answer(_ body: Data) -> (String, String) {
        guard let message = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], let method = message["method"] as? String else {
            return ("400 Bad Request", "")
        }
        guard let rawId = message["id"], let idData = try? JSONSerialization.data(withJSONObject: rawId, options: .fragmentsAllowed) else {
            return ("202 Accepted", "")
        }
        let id = String(decoding: idData, as: UTF8.self)
        func reply(_ result: String) -> (String, String) { ("200 OK", #"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#) }
        switch method {
        case "initialize":
            return reply(#"{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"local","version":"1"}}"#)
        case "tools/list":
            return reply(#"""
            {"tools":[
              {"name":"write_note","description":"Saves a note.","inputSchema":{"type":"object","properties":{"title":{"type":"string"}},"required":["title"]}},
              {"name":"read_note","description":"Reads a note.","inputSchema":{"type":"object","properties":{}},"annotations":{"readOnlyHint":true}}
            ]}
            """#)
        case "tools/call":
            let params = message["params"] as? [String: Any] ?? [:]
            let arguments = (try? JSONSerialization.data(withJSONObject: params["arguments"] ?? [:], options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            let name = params["name"] as? String ?? ""
            lock.withLock { recordedCalls.append("\(name) \(arguments)") }
            return reply(name == "read_note" ? #"{"content":[{"type":"text","text":"Buy milk."}]}"# : #"{"content":[{"type":"text","text":"Saved."}]}"#)
        default:
            return ("200 OK", #"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32601,"message":"Method not found"}}"#)
        }
    }
}
