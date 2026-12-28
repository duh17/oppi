import Testing
import UIKit
@testable import Oppi

/// Quick Session's compact composer row (the chat's composer owner): "+", the
/// saved agent, the model, and the thinking level share one line. With long
/// names at a phone's width the agent gives up its name for its round icon
/// first, the model's name keeps at least about eight letters and truncates
/// at the tail, and every control's content stays inside its bounds.
@Suite("Quick Session composer row")
@MainActor
struct QuickSessionComposerRowTests {
    private static let longAgentName = "Release notes reviewer"
    private static let shortAgentName = "Reviewer"
    private static let longModelId = "lmstudio/muse-glimmer-1.5-30b-8bit"
    private static let shortModelId = "lmstudio/muse-1"

    /// The reads Quick Session makes for the workspace it starts in; refused as
    /// an unreachable server is, so a setup task that runs between cases is answered.
    nonisolated private static func sessionReads(_ request: URLRequest) throws -> (Data, HTTPURLResponse)? {
        let path = request.url?.path ?? ""
        guard path.hasSuffix("/quick-actions") || path.hasSuffix("/worktrees") || path == "/skills" else { return nil }
        return try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
    }

    private func makeController(
        width: CGFloat,
        agentName: String?,
        modelId: String,
        category: UIContentSizeCategory = .large,
        regular: Bool = false,
        themeID: ThemeID? = nil
    ) async throws -> (QuickSessionViewController, UIWindow) {
        let routes = TestURLProtocol.routeScope(mockPageRoutes(Self.sessionReads))
        defer { routes.end() }
        let client = makeTestURLProtocolClient(host: "quick-row.test")
        let serverId = "sha256:quick-row-\(UUID().uuidString)"
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: client)
        let connection = try #require(root.coordinator.connection(for: serverId))
        let workspace = makeTestWorkspace(id: "w", name: "Orchard")
        connection.workspaceStore.workspaces = [workspace]

        if let themeID { root.themeStore.selectedThemeID = themeID }
        let controller = QuickSessionViewController(root: root, onDismiss: {})
        controller.traitOverrides.preferredContentSizeCategory = category
        if regular { controller.traitOverrides.horizontalSizeClass = .regular }
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: width, height: 874)
        window.traitOverrides.appRootEnvironment = root
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()

        controller.model.selectWorkspace(workspace, serverId: serverId)
        if let agentName {
            let agent = AgentDefinitionSummary(
                id: "agent-reviewer",
                name: agentName,
                icon: .defaultValue,
                description: "Reviews changes.",
                sessionDefaults: AgentSessionDefaults(model: modelId, thinkingLevel: .high),
                status: .active,
                version: 1,
                createdAt: Date(timeIntervalSince1970: 1),
                updatedAt: Date(timeIntervalSince1970: 1),
                archivedAt: nil
            )
            controller.model.availableAgents = [agent]
            controller.model.selectedAgentId = agent.id
        } else {
            controller.model.availableAgents = []
            controller.model.selectedAgentId = nil
        }
        if agentName == nil {
            controller.model.workspaceDefaults = APIClient.SessionDefaults(model: modelId, thinking: .high)
        }
        controller.model.isInitialized = true
        controller.setNeedsUpdateProperties()
        controller.updatePropertiesIfNeeded()
        controller.composer.setNeedsUpdateProperties()
        controller.composer.updatePropertiesIfNeeded()
        window.layoutIfNeeded()
        return (controller, window)
    }

    private func view(_ identifier: String, in view: UIView) -> UIView? {
        if view.isHidden || view.alpha == 0 { return nil }
        if view.accessibilityIdentifier == identifier { return view }
        for child in view.subviews {
            if let match = self.view(identifier, in: child) { return match }
        }
        return nil
    }

    private func labels(in view: UIView) -> [UILabel] {
        (view as? UILabel).map { [$0] } ?? view.subviews.flatMap { labels(in: $0) }
    }

    /// `view`'s frame after every clipping ancestor cuts it, in `root`'s space.
    private func visibleFrame(of view: UIView, in root: UIView) -> CGRect {
        var rect = view.convert(view.bounds, to: root)
        var ancestor = view.superview
        while let current = ancestor {
            if current.clipsToBounds {
                rect = rect.intersection(current.convert(current.bounds, to: root))
            }
            if current === root { break }
            ancestor = current.superview
        }
        return rect
    }

    /// The button is not clipped by any ancestor, and every visible piece of
    /// its content is drawn inside its bounds.
    private func expectContentInsideBounds(_ button: UIView, in root: UIView, _ context: String) {
        let buttonFrame = button.convert(button.bounds, to: root)
        let visible = visibleFrame(of: button, in: root)
        #expect(
            abs(visible.width - buttonFrame.width) < 0.5 && abs(visible.height - buttonFrame.height) < 0.5,
            "\(context): button \(buttonFrame) is clipped to \(visible)"
        )
        func check(_ view: UIView) {
            guard !view.isHidden, view.alpha > 0, view.bounds.width > 0.5, view.bounds.height > 0.5 else { return }
            let frame = view.convert(view.bounds, to: button)
            #expect(
                button.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame),
                "\(context): \(type(of: view)) \(frame) spills outside \(button.bounds)"
            )
            for child in view.subviews { check(child) }
        }
        for child in button.subviews { check(child) }
    }

    private func assertRowFits(_ controller: QuickSessionViewController, width: CGFloat, agentName: String) throws {
        let root: UIView = controller.view
        let attach = try #require(view("chat.attach", in: root))
        let agent = try #require(view("quickSession.agentPicker", in: root) as? ComposerToolbarPillButton)
        let model = try #require(view("session.toolbar.model", in: root) as? ComposerToolbarPillButton)
        let thinking = try #require(view("session.toolbar.thinking", in: root) as? ComposerToolbarPillButton)

        // No control is cut: every button is fully visible and every piece of
        // its content lies inside its bounds.
        for button in [attach, agent, model, thinking] {
            expectContentInsideBounds(button, in: root, "width \(width), \(button.accessibilityIdentifier ?? "control")")
        }
        // The agent gives up its name for a round button with its whole icon.
        #expect(abs(agent.bounds.width - agent.bounds.height) < 0.5, "agent is not round: \(agent.bounds)")
        let agentLabel = try #require(labels(in: agent).first { $0.text == agentName })
        #expect(agentLabel.isHidden, "agent kept its name at \(width) pt")
        #expect(agent.accessibilityLabel?.contains("Agent") == true)
        #expect(agent.accessibilityLabel?.contains(agentName) == true)
        #expect(agent.accessibilityValue == agentName)
        // The model keeps about eight letters and truncates its tail with an ellipsis.
        let modelLabel = try #require(labels(in: model).first { $0.text == "muse-glimmer-1.5-30b-8bit" })
        #expect(modelLabel.lineBreakMode == .byTruncatingTail)
        #expect(modelLabel.bounds.width < modelLabel.intrinsicContentSize.width - 1, "model kept its whole name at \(width) pt")
        let keptLetters = (String("muse-glimmer-1.5-30b-8bit".prefix(8)) as NSString)
            .size(withAttributes: [.font: modelLabel.font!]).width
        #expect(modelLabel.bounds.width >= keptLetters - 1, "model kept only \(modelLabel.bounds.width) pt at \(width) pt")
        // "+" and the thinking level keep their size.
        let thinkingLabel = try #require(labels(in: thinking).first { $0.text == "high" })
        #expect(thinkingLabel.bounds.width >= thinkingLabel.intrinsicContentSize.width - 0.5)
        // Every control still answers a 44 pt touch band around its middle.
        for button in [attach, agent, model, thinking] {
            #expect(button.point(inside: CGPoint(x: button.bounds.midX, y: button.bounds.midY), with: nil))
            if button.bounds.height <= 44 {
                #expect(button.point(inside: CGPoint(x: button.bounds.midX, y: button.bounds.midY + 21), with: nil))
            }
        }
    }

    @Test("A long agent and model at 402 pt keep every button whole")
    func longNamesAt402() async throws {
        let (controller, window) = try await makeController(
            width: 402, agentName: Self.longAgentName, modelId: Self.longModelId
        )
        defer { controller.tearDown(); hideTestWindow(window); window.rootViewController = nil }
        try assertRowFits(controller, width: 402, agentName: Self.longAgentName)
    }

    @Test("A long agent and model at 375 pt keep every button whole")
    func longNamesAt375() async throws {
        let (controller, window) = try await makeController(
            width: 375, agentName: Self.longAgentName, modelId: Self.longModelId
        )
        defer { controller.tearDown(); hideTestWindow(window); window.rootViewController = nil }
        try assertRowFits(controller, width: 375, agentName: Self.longAgentName)
    }

    @Test("Short names still fit in whole")
    func shortNamesStayWhole() async throws {
        let (controller, window) = try await makeController(
            width: 402, agentName: Self.shortAgentName, modelId: Self.shortModelId
        )
        defer { controller.tearDown(); hideTestWindow(window); window.rootViewController = nil }
        let root: UIView = controller.view
        let agent = try #require(view("quickSession.agentPicker", in: root) as? ComposerToolbarPillButton)
        let model = try #require(view("session.toolbar.model", in: root) as? ComposerToolbarPillButton)
        let agentLabel = try #require(labels(in: agent).first { $0.text == Self.shortAgentName })
        let modelLabel = try #require(labels(in: model).first { $0.text == "muse-1" })
        #expect(!agentLabel.isHidden && !modelLabel.isHidden)
        #expect(agentLabel.bounds.width >= agentLabel.intrinsicContentSize.width - 0.5)
        #expect(modelLabel.bounds.width >= modelLabel.intrinsicContentSize.width - 0.5)
        for button in [agent, model] { expectContentInsideBounds(button, in: root, "short names") }
    }

    @Test("No saved agents leaves the model and thinking whole")
    func noSavedAgents() async throws {
        let (controller, window) = try await makeController(
            width: 402, agentName: nil, modelId: Self.longModelId
        )
        defer { controller.tearDown(); hideTestWindow(window); window.rootViewController = nil }
        let root: UIView = controller.view
        let agent = try #require(view("quickSession.agentPicker", in: root) as? ComposerToolbarPillButton)
        let model = try #require(view("session.toolbar.model", in: root) as? ComposerToolbarPillButton)
        let thinking = try #require(view("session.toolbar.thinking", in: root) as? ComposerToolbarPillButton)
        for button in [agent, model, thinking] { expectContentInsideBounds(button, in: root, "no saved agents") }
        let modelLabel = try #require(labels(in: model).first { $0.text == "muse-glimmer-1.5-30b-8bit" })
        #expect(modelLabel.bounds.width < modelLabel.intrinsicContentSize.width - 1)
        let thinkingLabel = try #require(labels(in: thinking).first { $0.text == "high" })
        #expect(thinkingLabel.bounds.width >= thinkingLabel.intrinsicContentSize.width - 0.5)
        #expect(agent.accessibilityLabel?.contains("Agent") == true)
    }

    @Test("Every width, text size, name script, and no-agent row keeps its controls whole")
    func matrixOfWidthsTextSizesAndNames() async throws {
        let cases: [(CGFloat, UIContentSizeCategory, String?, String, Bool)] = [
            (440, .large, Self.longAgentName, Self.longModelId, false),
            (375, .large, "发布说明审阅助手", "local/模型名称很长很长很长", false),
            (402, .large, Self.longAgentName, Self.longModelId, false),
            (402, .large, Self.longAgentName, Self.longModelId, true),
            (402, .large, nil, Self.longModelId, false),
            (375, .accessibilityExtraExtraExtraLarge, Self.longAgentName, Self.longModelId, false),
            (402, .accessibilityExtraExtraExtraLarge, "发布说明审阅助手", "local/模型名称很长很长很长", false),
            (402, .accessibilityExtraExtraExtraLarge, nil, Self.longModelId, false),
        ]
        for (width, category, agentName, modelId, regular) in cases {
            let (controller, window) = try await makeController(
                width: width, agentName: agentName, modelId: modelId, category: category, regular: regular
            )
            defer { controller.tearDown(); hideTestWindow(window); window.rootViewController = nil }
            window.layoutIfNeeded()
            let root: UIView = controller.view
            let identifiers = ["chat.attach", "quickSession.agentPicker", "session.toolbar.model", "session.toolbar.thinking"]
            for id in identifiers {
                guard let control = view(id, in: root) else { continue }
                expectContentInsideBounds(control, in: root, "\(width) \(category.rawValue) \(agentName ?? "Pi") \(id)")
            }
            if category.isAccessibilityCategory {
                let thinking = try #require(view("session.toolbar.thinking", in: root) as? ComposerToolbarPillButton)
                let label = try #require(labels(in: thinking).first { $0.text == "high" })
                #expect(label.bounds.width >= label.intrinsicContentSize.width - 0.5)
            }
            #expect(controller.wideBarContainer.isHidden == !controller.usesWideLayout)
        }
    }

    @Test("The composer's bottom strip covers the list with the theme background")
    func composerBackingCoversKeyboardGap() async throws {
        let (controller, window) = try await makeController(
            width: 402, agentName: Self.longAgentName, modelId: Self.longModelId
        )
        defer { controller.tearDown(); hideTestWindow(window); window.rootViewController = nil }
        window.layoutIfNeeded()
        let root: UIView = controller.view
        let composerView: UIView = controller.composer.view
        let backing = try #require(view("quickSession.composerBacking", in: root))
        #expect(!backing.isHidden)
        #expect(backing.backgroundColor != nil)
        #expect(backing.backgroundColor?.cgColor.alpha == 1)
        let backingFrame = backing.convert(backing.bounds, to: root)
        let composerFrame = composerView.convert(composerView.bounds, to: root)
        // The 8 pt bottom padding of the composer is covered, and nothing else shows through.
        #expect(backingFrame.minY <= composerFrame.maxY - 7.5, "backing starts at \(backingFrame.minY), composer ends \(composerFrame.maxY)")
        #expect(backingFrame.maxY >= composerFrame.maxY - 0.5)
    }
}
