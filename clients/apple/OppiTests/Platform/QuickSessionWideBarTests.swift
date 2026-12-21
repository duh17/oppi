import Testing
import UIKit
@testable import Oppi

/// Quick Session at regular width: the destination bar above the composer
/// replaces the compact pills, and the composer's bottom right holds Agent,
/// model, and thinking.
@Suite("Quick Session wide bar")
@MainActor
struct QuickSessionWideBarTests {
    private func makeController(regular: Bool, onDismiss: @escaping () -> Void = {}) async throws
        -> (QuickSessionViewController, UIWindow) {
        let routes = TestURLProtocol.routeScope(mockPageRoutes { _ in nil })
        defer { routes.end() }
        let client = makeTestURLProtocolClient(host: "quick-session-wide.test")
        let root = try await makeTestAppRoot(readyServerId: "sha256:qs-wide-\(UUID().uuidString)", apiClient: client)
        let controller = QuickSessionViewController(root: root, onDismiss: onDismiss)
        // The simulator is an iPhone, so regular width is a trait override.
        if regular { controller.traitOverrides.horizontalSizeClass = .regular }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: regular ? 744 : 390, height: 1000)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        return (controller, window)
    }

    @Test("A bar control keeps its identifier and a VoiceOver label")
    func barControlsAreLabelled() async throws {
        let (controller, window) = try await makeController(regular: true)
        defer { controller.tearDown(); window.isHidden = true; window.rootViewController = nil }
        let bar = controller.wideBar
        #expect(bar.workspace.accessibilityIdentifier == "quickSession.workspacePicker")
        #expect(bar.worktree.accessibilityIdentifier == "quickSession.worktreePicker")
        #expect(bar.engine.accessibilityIdentifier == "quickSession.durableEngine")
        #expect(bar.incognito.accessibilityIdentifier == "quickSession.incognito")
        for control in [bar.workspace, bar.incognito] {
            #expect(control.accessibilityLabel?.isEmpty == false)
        }
        #expect(bar.incognito.accessibilityTraits.contains(.toggleButton))
    }

    @Test("Esc closes an open picker first, then Quick Session")
    func escapeClosesPickerThenSession() async throws {
        var closed = 0
        let (controller, window) = try await makeController(regular: true) { closed += 1 }
        defer { controller.tearDown(); window.isHidden = true; window.rootViewController = nil }
        let escape = try #require(controller.keyCommands?.first { $0.input == UIKeyCommand.inputEscape })

        controller.model.showWorkspacePicker = true
        controller.perform(escape.action)
        #expect(!controller.model.showWorkspacePicker)
        #expect(closed == 0)

        controller.perform(escape.action)
        #expect(closed == 1)
    }

    @Test("Esc steps aside while an input method is composing in the composer")
    func escapeLeavesMarkedTextToTheInputMethod() async throws {
        let (controller, window) = try await makeController(regular: true)
        defer { controller.tearDown(); window.isHidden = true; window.rootViewController = nil }
        let escape = try #require(controller.keyCommands?.first { $0.input == UIKeyCommand.inputEscape })
        let action = try #require(escape.action)
        #expect(controller.canPerformAction(action, withSender: escape))

        let textView = controller.composer.bar.textView
        textView.markedTextRangeOverrideForTesting = textView.textRange(
            from: textView.beginningOfDocument,
            to: textView.beginningOfDocument
        )
        #expect(!controller.canPerformAction(action, withSender: escape))

        textView.markedTextRangeOverrideForTesting = nil
        #expect(controller.canPerformAction(action, withSender: escape))
    }
}
