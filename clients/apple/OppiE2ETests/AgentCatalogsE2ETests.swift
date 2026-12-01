import XCTest

/// Edit Agent's Plugins and MCP Servers against a real paired server whose owner has a Pi package
/// named like one of Oppi's built-in plugins (`~/.pi/agent/extensions/background-jobs`, a link to
/// Oppi's own package on a developer's Mac): the Plugins page lists that name once and saves it,
/// and MCP Servers lists the global servers. Dark theme; screenshots in `/tmp/oppi-screenshots/`.
///
/// Run with `e2e.sh --native`: the package is a folder on the server's Mac. Skipped in Docker.
@MainActor
final class AgentCatalogsE2ETests: E2ETestCase {
    private static let mcpServer = "e2e-agent-mcp"

    nonisolated(unsafe) private var package: URL?
    nonisolated(unsafe) private var addedMcpServer = false

    override var e2eLaunchesSessionsInboxOnly: Bool { true }
    override var e2eAutoCreatesSessionOnLaunch: Bool { false }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchArguments += [
            "-dev.chenda.Oppi.theme.mode", "manual",
            "-dev.chenda.Oppi.theme.id", "dark",
        ]
    }

    override func tearDownWithError() throws {
        // The server outlives a case: take the package and the MCP server away again.
        if let package { try? FileManager.default.removeItem(at: package) }
        if addedMcpServer {
            _ = try? e2eLabAPIJSON(method: "DELETE", path: "/mcp/scopes/global/servers/\(Self.mcpServer)")
        }
        try super.tearDownWithError()
    }

    func testEditAgentListsALinkedBuiltInOnceAndTheGlobalMcpServers() throws {
        try installOwnerPackage(named: "background-jobs")
        let listed = try e2eLabAPIJSON(method: "GET", path: "/server/resources/extensions?plugins=true")
        let jobs = (listed["extensions"] as? [[String: Any]] ?? []).filter { $0["name"] as? String == "background-jobs" }
        XCTAssertEqual(jobs.count, 2, "The server lists the owner's package beside the built-in")
        XCTAssertEqual(
            jobs.filter { $0["agentSelectable"] as? Bool == true }.map { $0["source"] as? String },
            ["built-in"],
            "Only the built-in is an Agent's choice"
        )
        _ = try e2eLabAPIJSON(method: "POST", path: "/mcp/scopes/global/servers", body: [
            "name": Self.mcpServer, "url": "http://127.0.0.1:9/mcp",
        ])
        addedMcpServer = true
        let created = try e2eLabAPIJSON(method: "POST", path: "/agents", body: [
            "name": "Catalogs \(UUID().uuidString.prefix(6))",
        ])
        let agentId = try XCTUnwrap((created["agent"] as? [String: Any])?["id"] as? String)

        tap(app.buttons["workspace.sidebar.open"], named: "workspace sidebar button")
        tap(app.buttons["workspace.agents.open"], named: "Agents")
        tap(app.buttons["agents.row.\(agentId)"], named: "the Agent", timeout: 15)
        tap(app.buttons["agents.detail.edit"], named: "Edit")

        // Plugins: the package and the built-in share a name, which is one row. The editor's
        // capability rows sit below the fold on a phone.
        let editor = app.collectionViews["agent.nativeEdit.list"]
        let plugins = app.buttons["agent.nativeEdit.plugins"]
        XCTAssertTrue(scrollToElement(plugins, in: editor, timeout: 20), "Edit Agent has no Plugins row")
        tap(plugins, named: "Plugins")
        XCTAssertTrue(app.navigationBars["Plugins"].waitForExistence(timeout: 15), "Plugins did not open")
        let plugin = app.buttons["agent.nativeEdit.plugin.background-jobs"]
        XCTAssertTrue(scrollToElement(plugin, in: app.collectionViews["agent.nativeEdit.plugin.list"], timeout: 15),
                      "background-jobs is not offered")
        XCTAssertEqual(app.buttons.matching(identifier: "agent.nativeEdit.plugin.background-jobs").count, 1)
        tap(plugin, named: "background-jobs")
        XCTAssertTrue(waitFor(plugin, valueBeginsWith: "Selected"), "background-jobs was not chosen")
        try saveLabScreenshot(name: "agent-catalogs-iphone-1-plugins")
        tap(app.buttons["BackButton"].firstMatch, named: "Back from Plugins")

        // MCP Servers: the global list, no spinner left.
        let mcpServers = app.buttons["agent.nativeEdit.mcpServers"]
        XCTAssertTrue(scrollToElement(mcpServers, in: editor, timeout: 20), "Edit Agent has no MCP Servers row")
        tap(mcpServers, named: "MCP Servers")
        XCTAssertTrue(app.navigationBars["MCP Servers"].waitForExistence(timeout: 15), "MCP Servers did not open")
        let server = app.buttons["agent.nativeEdit.mcp.\(Self.mcpServer)"]
        XCTAssertTrue(server.waitForExistence(timeout: 45), "The global MCP server is not listed")
        tap(server, named: Self.mcpServer)
        XCTAssertTrue(waitFor(server, valueBeginsWith: "Selected"), "The MCP server was not chosen")
        try saveLabScreenshot(name: "agent-catalogs-iphone-2-mcp")
        tap(app.buttons["BackButton"].firstMatch, named: "Back from MCP Servers")

        tap(app.buttons["agent.nativeEdit.save"], named: "Save", timeout: 15)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let agent = try? self.e2eLabAPIJSON(method: "GET", path: "/agents/\(agentId)")
            let capabilities = ((agent?["agent"] as? [String: Any])?["definition"] as? [String: Any])?["capabilities"] as? [String: Any]
            return capabilities?["plugins"] as? [String] == ["background-jobs"]
                && (capabilities?["mcp"] as? [String: Any])?[Self.mcpServer] != nil
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 20), .completed, "The Agent does not name both")
    }

    /// A Pi package in the server's own `extensions` folder, which holds the seeded Skills' sibling.
    private func installOwnerPackage(named name: String) throws {
        let skills = try e2eLabAPIJSON(method: "GET", path: "/server/resources/skills")["skills"] as? [[String: Any]] ?? []
        guard let skill = skills.compactMap({ $0["path"] as? String }).first(where: { $0.contains("/pi-agent/skills/") }),
              let agentDir = skill.components(separatedBy: "/skills/").first,
              FileManager.default.fileExists(atPath: agentDir) else {
            throw XCTSkip("Needs e2e.sh --native: the server's Pi folder is on this Mac")
        }
        let root = URL(fileURLWithPath: agentDir).appendingPathComponent("extensions/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        package = root
        try #"{"name":"\#(name)","pi":{"extensions":["./index.ts"]}}"#
            .write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try "export default function () {}\n"
            .write(to: root.appendingPathComponent("index.ts"), atomically: true, encoding: .utf8)
    }

    private func waitFor(_ element: XCUIElement, valueBeginsWith prefix: String, timeout: TimeInterval = 15) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH %@", prefix), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}
