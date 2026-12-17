import Foundation
import Testing
import UIKit
@testable import Oppi

/// The extension detail page in a real window: the rows it draws from a row's
/// protocol fields and its detail answer, found by their identifiers.
@Suite("Server extension detail page")
@MainActor
struct ServerExtensionDetailViewControllerTests {
    @Test func aBuiltInPluginsAboutCardSaysWhatItIsWhereItIsFromAndWhereItRuns() async throws {
        let row = summary(
            id: "ask", name: "ask", kind: .builtIn, provenance: .init(kind: .builtIn, label: "Oppi"),
            path: "/opt/oppi/plugins/ask/server.js", kinds: [.plugin], source: .builtIn,
            plugin: plugin(runtimes: ["host", "sandbox"], tools: ["ask"])
        )
        let page = try await mount(row: row, detail: ServerExtensionDetail(summary: row))
        defer { page.close() }

        #expect(await page.waitForCell("server.extension.about.type"))
        #expect(page.texts(in: "server.extension.about.type") == ["Type", "Built-in plugin"])
        #expect(page.texts(in: "server.extension.about.from") == ["From", "Oppi", "/opt/oppi/plugins/ask/server.js"],
                "the path is From's subtitle")
        #expect(page.texts(in: "server.extension.about.runsIn") == ["Runs In", "Host and sandbox"])
        #expect(page.texts(in: "server.extension.tool.plugin.ask") == ["ask"])
        #expect(page.controller.sections().compactMap(\.header).filter { $0.contains("Tools") } == ["Tools"],
                "one Tools section, without a Plugin prefix")
    }

    @Test func aPiExtensionsToolsShowTheFirstLineOfTheirDescriptions() async throws {
        let row = summary(
            id: "workflow", name: "workflow", kind: .file,
            provenance: .init(kind: .piAgent, label: "~/.pi/agent/extensions"),
            path: "/Users/alex/.pi/agent/extensions/workflow.ts", kinds: [.piExtension], source: .owner
        )
        let detail = ServerExtensionDetail(
            summary: row,
            contributedTools: ["workflow_run", "workflow_status"],
            contributedToolDetails: [
                ServerToolSummary(name: "workflow_run", description: "Runs a workflow.\nThen reports each step."),
                ServerToolSummary(name: "workflow_status"),
            ]
        )
        let page = try await mount(row: row, detail: detail)
        defer { page.close() }

        #expect(await page.waitForCell("server.extension.tool.piExtension.workflow_run"))
        #expect(page.texts(in: "server.extension.tool.piExtension.workflow_run") == ["workflow_run", "Runs a workflow."])
        #expect(page.texts(in: "server.extension.tool.piExtension.workflow_status") == ["workflow_status"])
        #expect(page.texts(in: "server.extension.about.type") == ["Type", "Owner Pi extension · File"])
        #expect(page.cell("server.extension.about.runsIn") == nil, "a classic extension has no runtimes")
    }

    @Test func aPackageThatIsBothKindsSplitsItsToolsByTheSessionsTheyReach() async throws {
        let row = summary(
            id: "webtools", name: "webtools", kind: .package,
            provenance: .init(kind: .package, label: "npm:@alex/webtools"),
            path: "/opt/node_modules/@alex/webtools/index.ts", packageName: "@alex/webtools",
            kinds: [.plugin, .piExtension], source: .owner,
            plugin: plugin(runtimes: ["host"], tools: ["web_search"])
        )
        let detail = ServerExtensionDetail(summary: row, contributedTools: ["web_search"])
        let page = try await mount(row: row, detail: detail)
        defer { page.close() }

        #expect(await page.waitForCell("server.extension.tool.piExtension.web_search"))
        #expect(page.cell("server.extension.tool.plugin.web_search") != nil, "one row per session kind")
        #expect(page.controller.sections().compactMap(\.header).filter { $0.contains("Tools") }
            == ["Tools in Durable Sessions", "Tools in Pi Sessions"])
        #expect(page.texts(in: "server.extension.about.type") == ["Type", "Owner plugin and Pi extension · Package"])
        #expect(page.texts(in: "server.extension.about.from") == ["From", "@alex/webtools", "/opt/node_modules/@alex/webtools/index.ts"])
    }

    @Test func aToolWithADefinitionOpensItsPageWithItsParametersAndSchema() async throws {
        let schema: JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "timeout": .object(["type": .string("number")]),
                "questions": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("object")]),
                    "description": .string("What to ask"),
                ]),
            ]),
            "required": .array([.string("questions")]),
        ])
        let row = askRow(sections: [])
        let detail = ServerExtensionDetail(
            summary: row,
            toolDefinitions: [ServerToolDefinition(
                name: "ask", description: "Asks the user structured questions.\nBundle them.",
                parameters: schema, from: .plugin
            )],
            promptSections: []
        )
        let page = try await mount(row: row, detail: detail)
        defer { page.close() }

        // The catalog row already names the tool, as a plain row: it opens once the
        // detail brings its definition.
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            page.cell("server.extension.tool.plugin.ask") is UIControl
        }, "the tool row becomes a button once the detail lands")
        #expect(page.texts(in: "server.extension.tool.plugin.ask") == ["ask", "Asks the user structured questions."])
        let toolPage: ServerExtensionToolViewController = try await page.activate("server.extension.tool.plugin.ask")

        #expect(await RowProbe.waitForRow("server.extensionTool.schema", in: toolPage.view))
        #expect(toolPage.shownItems == [.description, .parameter("questions"), .parameter("timeout"), .schema],
                "required parameters first, then the rest by name")
        #expect(RowProbe.texts(in: "server.extensionTool.description", of: toolPage.view)
            == ["Asks the user structured questions.\nBundle them."])
        #expect(RowProbe.texts(in: "server.extensionTool.parameter.questions", of: toolPage.view)
            == ["questions", "array of object · Required", "What to ask"])
        #expect(RowProbe.texts(in: "server.extensionTool.parameter.timeout", of: toolPage.view) == ["timeout", "number"])

        let reader: ServerExtensionReaderViewController = try await page.activate("server.extensionTool.schema", in: toolPage)
        guard case .code(let json, let language, _, _) = reader.content else {
            Issue.record("the schema opens as code")
            return
        }
        #expect(language == "json")
        #expect(try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)) == schema, "the whole schema, as JSON")
    }

    @Test func aSectionWithTextOpensTheReaderWithTheWrapFooter() async throws {
        let text = "Call ask at most once per turn.\n\n- Bundle questions."
        let row = askRow(sections: ["ask-guidelines"])
        let detail = ServerExtensionDetail(
            summary: row,
            toolDefinitions: [],
            promptSections: [ServerPromptSection(name: "ask-guidelines", text: text, perConversation: false)]
        )
        let page = try await mount(row: row, detail: detail)
        defer { page.close() }

        #expect(await page.waitForCell("server.extension.section.ask-guidelines"))
        #expect(page.texts(in: "server.extension.section.ask-guidelines") == ["ask-guidelines", "Call ask at most once per turn."])
        let reader: ServerExtensionReaderViewController = try await page.activate("server.extension.section.ask-guidelines")

        guard case .markdown(let content, _, _, let raw, _) = reader.content else {
            Issue.record("a section opens as Markdown")
            return
        }
        #expect(content.hasPrefix(text))
        #expect(content.contains("a wrapping plugin can change what a session sees"), "the footer says wraps may change it")
        #expect(raw == text, "Raw is the section's own text")
        #expect(reader.hidesNavigationBar, "the reader draws its own Back")
    }

    @Test func aSectionWrittenPerConversationSaysSoAndOpensNothing() async throws {
        let row = askRow(sections: ["project_context"])
        let detail = ServerExtensionDetail(
            summary: row,
            toolDefinitions: [],
            promptSections: [ServerPromptSection(name: "project_context", perConversation: true)]
        )
        let page = try await mount(row: row, detail: detail)
        defer { page.close() }

        #expect(await page.waitForCell("server.extension.section.project_context"))
        let element = try #require(page.cell("server.extension.section.project_context"))
        #expect(element is SidebarListCell, "a read-only row: the cell is the element, no button")
        #expect((element as? SidebarListCell)?.element.isHidden == true)
        #expect((element as? SidebarListCell)?.accessories.isEmpty == true, "no chevron")
        #expect(page.texts(in: "server.extension.section.project_context")
            == ["project_context", "Written for each conversation."])
        #expect(page.controller.sections().compactMap(\.header).filter { $0 == "Prompt Sections" }.count == 1,
                "listed once, from the detail rather than the plugin's names")
    }

    @Test(arguments: [
        (ServerExtensionState.on, "Enabled"),
        (ServerExtensionState.off, "Disabled"),
    ])
    func theStatusRowSaysTheStateOfTheExtension(state: ServerExtensionState, label: String) async throws {
        let row = askRow(sections: [], state: state)
        let page = try await mount(row: row, detail: ServerExtensionDetail(summary: row))
        defer { page.close() }

        #expect(await page.waitForCell("server.extension.status"))
        #expect(page.words(in: "server.extension.status") == [label])
        let toggle = try #require(page.cell("server.extension.enabled") as? UISwitch)
        #expect(toggle.isOn == (state == .on))
    }

    @Test func theTitleStateFindingsAndAboutValuesAreDrawnFromTheRow() async throws {
        let row = askRow(
            sections: [], path: "/opt/oppi/plugins/ask/server.js", state: .error, description: "Asks the user questions.",
            warnings: ["slow start", "slow start", "old api"]
        )
        let page = try await mount(row: row, detail: ServerExtensionDetail(summary: row))
        defer { page.close() }

        #expect(await page.waitForCell("server.extension.status"))
        #expect(page.texts(in: "server.extension.title") == ["ask", "Asks the user questions."])
        #expect(page.words(in: "server.extension.status") == ["Error"])
        #expect(page.texts(in: "server.extension.loadError") == ["Pi could not load this extension."],
                "an error the server gave no reason for still says why")
        let toggle = try #require(page.cell("server.extension.enabled") as? UISwitch)
        #expect(!toggle.isOn)
        #expect(!toggle.isEnabled, "a broken extension's default cannot be changed")

        let sections = page.controller.sections()
        let status = try #require(sections.first { $0.id == .status })
        #expect(status.header == "Status")
        #expect(status.items == [
            .resource(.status), .resource(.loadError("Pi could not load this extension.")),
            .resource(.warning("slow start")), .resource(.warning("old api")),
        ], "each warning once, after the state and why")
        let serverDefault = try #require(sections.first { $0.id == .serverDefault })
        #expect(serverDefault.header == "Server Default")
        #expect(serverDefault.footer == "New sessions use this setting. Reload an active session to apply it now.")
        #expect(sections.first { $0.id == .summary }?.header == nil)

        // The About values are text the person can select and copy.
        #expect(page.selectableTexts(in: "server.extension.about.type") == ["Built-in plugin"])
        #expect(page.selectableTexts(in: "server.extension.about.from") == ["Oppi", "/opt/oppi/plugins/ask/server.js"])
    }

    @Test func aHostWhoseSwitchesApplyAtOnceSaysSoInsteadOfTheReloadHint() async throws {
        let row = askRow(sections: [], state: .off)
        let page = try await mount(row: row, detail: ServerExtensionDetail(summary: row), surfaces: .init(
            version: 1, agents: false, extensions: true, pairingApprovals: false, git: false, serverSettings: false,
            piExtensions: false, reload: false
        ))
        defer { page.close() }

        #expect(await page.waitForCell("server.extension.enabled"))
        #expect(page.controller.sections().first { $0.id == .serverDefault }?.footer
            == "Applies at once, to running and new sessions.")
    }

    @Test func aRequiredPluginsServerDefaultFooterSaysItIsAlwaysOn() async throws {
        let row = summary(
            id: "ask", name: "ask", kind: .builtIn, provenance: .init(kind: .builtIn, label: "Oppi"),
            path: nil, kinds: [.plugin], source: .builtIn,
            plugin: plugin(runtimes: ["host"], tools: ["ask"], required: true)
        )
        let page = try await mount(row: row, detail: ServerExtensionDetail(summary: row))
        defer { page.close() }

        #expect(await page.waitForCell("server.extension.enabled"))
        #expect(page.controller.sections().first { $0.id == .serverDefault }?.footer
            == "Part of the durable session runtime, so it’s always on in durable sessions.")
        let toggle = try #require(page.cell("server.extension.enabled") as? UISwitch)
        #expect(!toggle.isEnabled)
    }

    @Test func aToolPageSaysItTakesNoArgumentsOnlyForAnEmptyPropertyList() {
        let root = makeTestAppRoot()
        let footer = { (schema: JSONValue) in
            ServerExtensionToolViewController(
                tool: ServerToolDefinition(name: "tool", parameters: schema, from: .plugin), root: root
            ).sections().first { $0.id == .parameters }?.footer
        }

        #expect(footer(.object(["type": .string("object"), "properties": .object([:])])) == "The tool takes no arguments.")
        // A schema that says what it takes some other way takes arguments.
        #expect(footer(.object(["anyOf": .array([.object(["type": .string("object")])])])) == nil)
        #expect(footer(.object(["$ref": .string("#/definitions/args")])) == nil)
    }

    // MARK: - Harness

    private func askRow(
        sections: [String],
        path: String? = nil,
        state: ServerExtensionState = .on,
        description: String? = nil,
        warnings: [String] = []
    ) -> ServerExtensionSummary {
        summary(
            id: "ask", name: "ask", kind: .builtIn, provenance: .init(kind: .builtIn, label: "Oppi"),
            path: path, kinds: [.plugin], source: .builtIn,
            plugin: plugin(runtimes: ["host"], tools: ["ask"], sections: sections),
            state: state, description: description, warnings: warnings
        )
    }

    /// The page over `row` and its `detail`, in a window tall enough that every row
    /// is loaded.
    private func mount(
        row: ServerExtensionSummary,
        detail: ServerExtensionDetail,
        surfaces: ServerInfo.ServerSurfacesCapability? = nil
    ) async throws -> MountedDetailPage {
        let answers = ExtensionDetailAnswers(
            catalog: ServerExtensionCatalog(extensions: [row]), detail: detail, enabled: row
        )
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in try answers.answer(for: request) })
        let root = try await makeTestAppRoot(
            readyServerId: ExtensionDetailAnswers.serverId,
            apiClient: makeTestURLProtocolClient(host: ExtensionDetailAnswers.host)
        )
        let connection = root.coordinator.activeConnection
        let api = try #require(connection.apiClient)
        connection.serverResourceStore.switchServer(to: ExtensionDetailAnswers.serverId)
        await connection.serverResourceStore.load(serverId: ExtensionDetailAnswers.serverId, api: api)
        if let surfaces {
            var capabilities = ServerInfo.Capabilities(sessionStream: .init(version: 1), dictationStream: nil, appEventStream: .init(version: 1))
            capabilities.surfaces = surfaces
            connection.serverCapabilities = capabilities
        }
        let page = ServerExtensionDetailViewController(
            target: ServerResourceDetailNavTarget(serverId: ExtensionDetailAnswers.serverId, kind: .extension, resourceId: row.id),
            root: root,
            connection: connection
        )
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 2000)
        let navigation = UINavigationController(rootViewController: page)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        return MountedDetailPage(controller: page, navigation: navigation, window: window, routes: routes)
    }

    private func summary(
        id: String,
        name: String,
        kind: ServerExtensionKind,
        provenance: ServerResourceProvenance,
        path: String?,
        packageName: String? = nil,
        kinds: [ServerExtensionRowKind],
        source: ServerExtensionSource,
        plugin: ServerPluginSummary? = nil,
        state: ServerExtensionState = .on,
        description: String? = nil,
        warnings: [String] = []
    ) -> ServerExtensionSummary {
        ServerExtensionSummary(
            id: id, name: name, description: description, kind: kind, provenance: provenance, path: path,
            packageName: packageName, state: state, loadError: nil, warnings: warnings, isRemovable: false,
            kinds: kinds, source: source, plugin: plugin
        )
    }

    private func plugin(
        runtimes: [String], tools: [String], sections: [String] = [], required: Bool = false
    ) -> ServerPluginSummary {
        ServerPluginSummary(
            extensionName: "plugin", required: required, enabled: true, runtimes: runtimes, tools: tools,
            hooks: [], sections: sections, wraps: [], tasks: [], loadError: nil, kept: false
        )
    }
}

/// A detail page on screen, and what a test reads off it.
@MainActor
struct MountedDetailPage {
    let controller: ServerExtensionDetailViewController
    let navigation: UINavigationController
    let window: UIWindow
    let routes: TestURLProtocol.RouteScope

    func close() {
        hideTestWindow(window)
        window.rootViewController = nil
        routes.end()
    }

    /// Waits for the row `identifier` once the detail has landed.
    func waitForCell(_ identifier: String) async -> Bool {
        await RowProbe.waitForRow(identifier, in: controller.view)
    }

    /// The loaded row or row button whose identifier is `identifier`.
    func cell(_ identifier: String) -> UIView? {
        RowProbe.row(identifier, in: controller.view)
    }

    /// The row's text in reading order.
    func texts(in identifier: String) -> [String] {
        RowProbe.texts(in: identifier, of: controller.view)
    }

    /// The row's words without the symbol drawn before them.
    func words(in identifier: String) -> [String] {
        texts(in: identifier).map { $0.trimmingCharacters(in: CharacterSet.letters.inverted) }
    }

    /// The row's text a person can select and copy.
    func selectableTexts(in identifier: String) -> [String] {
        RowProbe.selectableTexts(in: identifier, of: controller.view)
    }

    /// Taps the row button `identifier` on `screen` (the detail page by default) and
    /// returns the page it pushed.
    func activate<Pushed: UIViewController>(
        _ identifier: String,
        in screen: UIViewController? = nil
    ) async throws -> Pushed {
        let host = screen ?? controller
        let button = try #require(RowProbe.row(identifier, in: host.view) as? UIControl, "\(identifier) is a button")
        button.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { navigation.topViewController is Pushed },
                "\(identifier) pushes its page")
        let pushed = try #require(navigation.topViewController as? Pushed)
        pushed.loadViewIfNeeded()
        return pushed
    }
}

/// Finds a list's rows by identifier and reads what they draw.
@MainActor
enum RowProbe {
    /// Waits until the row `identifier` is loaded under `root`.
    static func waitForRow(_ identifier: String, in root: UIView) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(5)) { row(identifier, in: root) != nil }
    }

    /// The visible view under `root` whose identifier is `identifier`: a read-only
    /// row's cell or a row's button.
    static func row(_ identifier: String, in root: UIView) -> UIView? {
        root.layoutIfNeeded()
        return find(identifier, in: root)
    }

    /// The row's text in reading order: every label and text view in its cell.
    static func texts(in identifier: String, of root: UIView) -> [String] {
        guard let row = row(identifier, in: root) else { return [] }
        let cell = sequence(first: row, next: \.superview).first { $0 is UICollectionViewCell } ?? row
        return texts(in: cell)
    }

    /// The row's text views that select: the values a person can copy.
    static func selectableTexts(in identifier: String, of root: UIView) -> [String] {
        guard let row = row(identifier, in: root) else { return [] }
        let cell = sequence(first: row, next: \.superview).first { $0 is UICollectionViewCell } ?? row
        return selectableTexts(in: cell)
    }

    private static func selectableTexts(in view: UIView) -> [String] {
        if view.isHidden { return [] }
        if let text = view as? UITextView { return text.isSelectable ? [text.text] : [] }
        return view.subviews.flatMap(selectableTexts(in:))
    }

    private static func find(_ identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier, !view.isHidden { return view }
        for subview in view.subviews {
            if let found = find(identifier, in: subview) { return found }
        }
        return nil
    }

    private static func texts(in view: UIView) -> [String] {
        if view.isHidden { return [] }
        if let label = view as? UILabel { return label.text.map { [$0] } ?? [] }
        if let text = view as? UITextView { return [text.text] }
        return view.subviews.flatMap(texts(in:))
    }
}
