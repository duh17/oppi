import Testing
import UIKit
@testable import Oppi

/// A timeline-opened reader (a document, image, or an extension drawer's
/// full screen) and the title menu's Share redaction review are each one
/// more destination through the chat's attached leaf, the same container
/// Files, Git, Outline, and Context already use: regular width mounts them
/// there instead of a pushed route or a second, full-screen presentation,
/// and narrow width keeps today's behavior untouched.
@MainActor
@Suite("Chat reader and share pane routing")
struct ChatReaderPaneRoutingTests {
    @Test("regular width mounts the reader in the attached leaf, not a pushed route")
    func regularWidthUsesTheAttachedLeaf() async throws {
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.openTimelineReader(.document(content: .fromText("hello", filePath: "notes.md")))

        let mounted = await waitForMainActorCondition(timeout: .seconds(3)) {
            host.chat.attachedLeaf.mountedScreen is ChatReaderViewController
        }
        #expect(mounted, "the reader never mounted in the attached leaf")
        #expect(host.chat.model.readerTarget != nil)
        #expect(host.appNavigation.workspaceStackRouteElements.isEmpty, "no second, pushed presentation path")
    }

    @Test("compact width keeps today's pushed route, not the attached leaf")
    func compactWidthKeepsThePushedRoute() async throws {
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }

        host.chat.openTimelineReader(.document(content: .fromText("hello", filePath: "notes.md")))

        let pushed = await waitForMainActorCondition(timeout: .seconds(3)) {
            host.appNavigation.workspaceStackRouteElements.count == 1
        }
        #expect(pushed)
        if case .chatReader = host.appNavigation.workspaceStackRouteElements.first {
            // expected
        } else {
            Issue.record("Expected a pushed .chatReader route element")
        }
        #expect(host.chat.model.readerTarget == nil)
        #expect(host.chat.attachedLeaf.mountedScreen == nil)
    }

    @Test("closing the reader beside the chat drops its stored payload")
    func closingTheReaderBesideTheChatDropsItsPayload() async throws {
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.openTimelineReader(.document(content: .fromText("hello", filePath: "notes.md")))
        _ = await waitForMainActorCondition(timeout: .seconds(3)) {
            host.chat.attachedLeaf.mountedScreen is ChatReaderViewController
        }
        let target = try #require(host.chat.model.readerTarget)
        #expect(host.appRoot.chatReaderPayloadStore.payload(for: target.id) != nil)

        host.chat.closePanel(.reader(target))
        #expect(host.chat.model.readerTarget == nil)
        #expect(host.appRoot.chatReaderPayloadStore.payload(for: target.id) == nil)

        let detached = await waitForMainActorCondition(timeout: .seconds(3)) {
            host.chat.attachedLeaf.mountedScreen == nil
        }
        #expect(detached)
    }

    @Test("narrowing to compact hands an open reader beside the chat to the pushed route, payload intact")
    func narrowingHandsTheColumnReaderToThePushedRoute() async throws {
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.openTimelineReader(.document(content: .fromText("hello", filePath: "notes.md")))
        _ = await waitForMainActorCondition(timeout: .seconds(3)) {
            host.chat.attachedLeaf.mountedScreen is ChatReaderViewController
        }
        let target = try #require(host.chat.model.readerTarget)

        host.window.traitOverrides.horizontalSizeClass = .compact
        let pushed = await waitForMainActorCondition(timeout: .seconds(3)) {
            host.appNavigation.containsChatReader(target)
                && host.chat.attachedLeaf.mountedScreen == nil
        }
        #expect(pushed, "the reader neither left the attached leaf nor joined the shell's stack")
        #expect(host.chat.model.readerTarget == nil)
        #expect(host.appRoot.chatReaderPayloadStore.payload(for: target.id) != nil, "the pushed reader can still resolve it")
    }


    // MARK: - Extension panels

    /// The id a native widget keyed `jobs` is shown by in its panel pane.
    private static let jobsWidgetId = "widget:jobs"

    /// A classic widget's native surface keyed `jobs`, titled Jobs, with `subtitle`, and pane hints.
    private func jobsWidget(subtitle: String) -> ExtensionUINotification {
        ExtensionUINotification(
            method: "setWidget", message: nil, notifyType: nil, statusKey: nil, statusText: nil,
            title: nil, text: nil, widgetKey: "jobs", widgetLines: [], widgetPlacement: nil,
            nativeSurface: ExtensionUINativeSurface(
                version: 1,
                id: Self.jobsWidgetId,
                source: "widget",
                presentation: ExtensionUINativePresentation(
                    style: "surfacePanel", title: "Jobs", subtitle: subtitle, icon: "terminal", size: "wide"
                ),
                blocks: [.markdown(base: ExtensionUIBlockBase(id: nil, accessibility: nil), markdown: "npm test")],
                fallback: ExtensionUINativeFallback(text: "1 job running", lines: nil)
            )
        )
    }

    private func mountedPanel(_ host: Host) -> ExtensionPanelViewController? {
        host.chat.attachedLeaf.mountedScreen as? ExtensionPanelViewController
    }




    // MARK: - Fixture

    private struct Host {
        let chat: ChatViewController
        let appNavigation: SceneNavigation
        let appRoot: AppRootEnvironment
        let window: UIWindow

        func hide() {
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    private func commitRequest(_ host: Host, sha: String) -> ChatTimelineDestinationRequest {
        ChatTimelineDestinationRequest(
            destination: .commitDetail(sha: sha),
            serverId: nil,
            workspaceId: "ws-test",
            sessionId: host.chat.sessionId,
            reviewCommentSelectionScope: nil,
            sourceView: host.chat.view,
            presenter: host.chat
        )
    }

    private func openedSha(_ host: Host) -> String? {
        (host.chat.attachedLeaf.mountedScreen as? CommitDetailViewController)?.configuration.sha
    }



    private func makeHost(horizontalSizeClass: UIUserInterfaceSizeClass) async throws -> Host {
        let sessionId = "reader-routing-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.sessionStore.upsert(makeTestSession(id: sessionId, status: .ready))

        let appNavigation = SceneNavigation()
        let appRoot = makeTestAppRoot()
        let chat = ChatViewController(
            sessionId: sessionId, connection: connection, navigation: appNavigation, serverIdHint: "sha256:reader-routing"
        )

        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "chat reader routing tests need the test host's window scene"
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1200, height: 900)
        window.traitOverrides.appRootEnvironment = appRoot
        window.traitOverrides.horizontalSizeClass = horizontalSizeClass
        window.rootViewController = PaneHostController(primary: chat)
        window.makeKeyAndVisible()
        chat.view.setNeedsLayout()
        chat.view.layoutIfNeeded()

        return Host(chat: chat, appNavigation: appNavigation, appRoot: appRoot, window: window)
    }
}

private extension UIView {
    func firstSubview(identifiedAs identifier: String) -> UIView? {
        if accessibilityIdentifier == identifier { return self }
        for subview in subviews {
            if let found = subview.firstSubview(identifiedAs: identifier) { return found }
        }
        return nil
    }
}

private extension ChatScreenModel {
    /// The reader the chat's panel shows, if it shows one.
    var readerTarget: ChatReaderNavTarget? {
        if case .reader(let target)? = panel { return target }
        return nil
    }
}
