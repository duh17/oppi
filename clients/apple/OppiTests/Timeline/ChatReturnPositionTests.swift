import Testing
import UIKit
@testable import Oppi

/// A reader who scrolled up and opened a file link comes back to the rows
/// they left, whatever the busy session sent meanwhile: new rows, and a
/// timeline reload (a dropped stream reconnects and reloads the chat; a
/// durable session's snapshot replaces it). A reader who was at the bottom
/// comes back to the new bottom.
@MainActor
@Suite("Chat return position", .serialized)
struct ChatReturnPositionTests {
    /// iPad: the file opens in the chat's companion pane, which fills a
    /// portrait iPad mini, so the chat stays mounted behind it, narrowed.
    @Test func detachedReaderKeepsTheirRowAcrossAFilePaneOverTheChat() async throws {
        let host = try await Host.make(device: .iPadMini)
        defer { host.tearDown() }
        let anchor = try host.scrollUpAndPickAnchor()
        let before = try #require(host.screenY(of: anchor))

        try await host.openFileBeside()
        try await host.agentWorksAndTheTimelineReloads()
        try await host.closeFileBeside()

        let after = try #require(host.screenY(of: anchor), "\(anchor) left the screen; top is \(host.topVisibleID ?? "nil")")
        #expect(abs(after - before) <= 1, "\(anchor) moved from \(before) to \(after)")
        #expect(host.chat.scrollController.isJumpToBottomHintVisible, "the jump-to-bottom button should offer the new rows")
    }

    /// iPhone: the file viewer is pushed over the chat and popped back.
    @Test func detachedReaderKeepsTheirRowAcrossAPushedFileViewer() async throws {
        let host = try await Host.make(device: .iPhone)
        defer { host.tearDown() }
        let anchor = try host.scrollUpAndPickAnchor()
        let before = try #require(host.screenY(of: anchor))

        host.pushFileViewer()
        try await host.agentWorksAndTheTimelineReloads()
        try await host.popFileViewer()

        let after = try #require(host.screenY(of: anchor), "\(anchor) left the screen; top is \(host.topVisibleID ?? "nil")")
        #expect(abs(after - before) <= 1, "\(anchor) moved from \(before) to \(after)")
    }

    @Test func readerAtTheBottomComesBackToTheNewBottom() async throws {
        let host = try await Host.make(device: .iPadMini)
        defer { host.tearDown() }
        #expect(host.chat.scrollController.isCurrentlyNearBottom)

        try await host.openFileBeside()
        try await host.agentWorksAndTheTimelineReloads()
        try await host.closeFileBeside()

        let lastID = try #require(host.coordinator.currentIDs.last { $0 != ChatTimelineController.workingIndicatorID })
        #expect(lastID == Host.reloadedTailID, "the reload did not reach the timeline; last row is \(lastID)")
        #expect(host.distanceFromBottom <= 1, "the chat left the bottom by \(host.distanceFromBottom) pt")
    }

    // MARK: - Fixture

    private enum Device {
        case iPhone, iPadMini

        var size: CGSize {
            switch self {
            case .iPhone: CGSize(width: 390, height: 844)
            case .iPadMini: CGSize(width: 744, height: 1133)
            }
        }

        var sizeClass: UIUserInterfaceSizeClass {
            self == .iPhone ? .compact : .regular
        }
    }

    @MainActor
    private final class Host {
        static let reloadedTailID = "reload-tail"

        let chat: ChatViewController
        let stack: UINavigationController
        let timeline: AnchoredCollectionView
        let window: UIWindow
        let connection: ServerConnection
        let frames: ScriptedFrameStreamFactory
        let appNavigation: SceneNavigation
        let appRoot: AppRootEnvironment
        let sessionId: String
        let history: [TraceEvent]

        private init(
            chat: ChatViewController, stack: UINavigationController, timeline: AnchoredCollectionView,
            window: UIWindow, connection: ServerConnection, frames: ScriptedFrameStreamFactory,
            appNavigation: SceneNavigation, appRoot: AppRootEnvironment, sessionId: String, history: [TraceEvent]
        ) {
            self.chat = chat
            self.stack = stack
            self.timeline = timeline
            self.window = window
            self.connection = connection
            self.frames = frames
            self.appNavigation = appNavigation
            self.appRoot = appRoot
            self.sessionId = sessionId
            self.history = history
        }

        var coordinator: ChatTimelineController { chat.timeline }
        var topVisibleID: String? { chat.scrollController.currentTopVisibleItemId }
        var serverId: String { connection.currentServerId ?? "" }

        var distanceFromBottom: CGFloat {
            let insets = timeline.adjustedContentInset
            return timeline.contentSize.height + insets.bottom - timeline.bounds.height - timeline.contentOffset.y
        }

        /// The row's top edge on screen, or nil while it is off screen.
        func screenY(of id: String) -> CGFloat? {
            window.layoutIfNeeded()
            guard let index = coordinator.currentIDs.firstIndex(of: id),
                  let attributes = timeline.layoutAttributesForItem(at: IndexPath(item: index, section: 0)) else {
                return nil
            }
            let y = attributes.frame.minY - timeline.contentOffset.y
            guard y > -attributes.frame.height, y < timeline.bounds.height else { return nil }
            return y
        }

        /// A finger drags the timeline up a few screens and lets go; the
        /// anchor is the reply in the middle of the screen.
        func scrollUpAndPickAnchor() throws -> String {
            window.layoutIfNeeded()
            timeline.contentOffset.y = max(-timeline.adjustedContentInset.top, timeline.contentOffset.y - timeline.bounds.height * 2.5)
            timeline.layoutIfNeeded()
            coordinator.scrollViewWillBeginDragging(timeline)
            coordinator.scrollViewDidScroll(timeline)
            coordinator.scrollViewDidEndDragging(timeline, willDecelerate: false)
            window.layoutIfNeeded()
            try #require(!chat.scrollController.isCurrentlyNearBottom, "the drag did not leave the tail")
            let middle = timeline.contentOffset.y + timeline.bounds.height / 2
            let index = try #require(timeline.indexPathsForVisibleItems.sorted().first { indexPath in
                (timeline.layoutAttributesForItem(at: indexPath)?.frame.maxY ?? 0) > middle
            })
            return coordinator.currentIDs[index.item]
        }

        /// A `[[notes.md]]` link tapped in a wide chat opens beside it.
        func openFileBeside() async throws {
            let target = WorkspaceLinkedFileNavTarget(
                serverId: serverId,
                workspaceId: "w1",
                kind: .workspaceFile(path: "notes.md", fileName: "notes.md"),
                sourceSessionId: sessionId
            )
            // `openLinkedFileBeside` past its server check, which a test connection has no id for.
            try #require(chat.opensPanelsBeside, "a wide chat opens files beside itself")
            UIView.performWithoutAnimation {
                chat.showPanel(.linkedFile(target))
                chat.updateAttachedLeaf()
            }
            let opened = await waitForMainActorCondition(timeout: .seconds(3)) { self.chat.attachedLeaf.mountedScreen != nil }
            try #require(opened, "the file pane never mounted")
            settlePaneMotion(in: window)
            window.layoutIfNeeded()
        }

        func closeFileBeside() async throws {
            UIView.performWithoutAnimation {
                chat.showPanel(nil)
                chat.updateAttachedLeaf()
            }
            let closed = await waitForMainActorCondition(timeout: .seconds(3)) { self.chat.attachedLeaf.mountedScreen == nil }
            try #require(closed, "the file pane never closed")
            settlePaneMotion(in: window)
            try await settle()
        }

        /// A tapped `[[notes.md]]` link on a narrow chat: the opener tells the
        /// chat it is about to be covered, then the viewer is pushed.
        func pushFileViewer() {
            NotificationCenter.default.post(
                name: .workspaceLinkedFileWillOpen,
                object: sessionId,
                userInfo: [Notification.Name.workspaceLinkedFileSourceServerIDKey: serverId]
            )
            appNavigation.open(.page(.chatReader(ChatReaderNavTarget(id: UUID()))))
            stack.pushViewController(UIViewController(), animated: false)
            window.layoutIfNeeded()
        }

        func popFileViewer() async throws {
            stack.popViewController(animated: false)
            appNavigation.popShownStack(toDepth: 1)
            try await settle()
        }

        /// What a busy session sends while the reader is in the file: a reply
        /// and a tool stream in, then the stream drops and the reconnect reloads
        /// the timeline (`ChatSessionManager.connect`, or a durable snapshot):
        /// the reducer is rebuilt from the trace and the chat asks for its
        /// placement again.
        func agentWorksAndTheTimelineReloads() async throws {
            chat.reducer.processBatch([
                .agentStart(sessionId: sessionId),
                .toolStart(sessionId: sessionId, toolEventId: "live-tool", tool: "bash", args: ["command": .string("ls")]),
                .toolEnd(sessionId: sessionId, toolEventId: "live-tool"),
                .textDelta(sessionId: sessionId, delta: ChatReturnPositionTests.paragraph(90)),
            ])
            try await settle()
            chat.reducer.loadSession(history + [
                traceEvent(id: "reload-ask", type: .user, text: "One more?"),
                traceEvent(id: Self.reloadedTailID, type: .assistant, text: ChatReturnPositionTests.paragraph(91)),
            ])
            chat.sessionManager.needsInitialScroll = true
            try await settle()
        }

        /// The owned timeline applies on the next main-actor turns.
        func settle() async throws {
            for _ in 0..<4 {
                window.layoutIfNeeded()
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
            window.layoutIfNeeded()
        }

        func tearDown() {
            hideTestWindow(window)
            chat.sessionManager.cleanup()
            frames.finish(index: 0)
            connection.disconnectStream()
        }

        static func make(device: Device) async throws -> Host {
            let sessionId = "return-position-\(UUID().uuidString)"
            let (connection, _) = await makeTestConnection(sessionId: sessionId)
            connection.setSplitStreamCapabilitiesForTesting(sessionStream: true)
            connection.sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "w1", status: .busy))
            let frames = ScriptedFrameStreamFactory()
            connection._connectStreamForTesting = { [weak connection] in
                connection?.wsClient?._setStatusForTesting(.connected)
                return frames.makeStream()
            }
            let appNavigation = SceneNavigation()
            appNavigation.open(.chat(WorkspaceSessionNavTarget(serverId: connection.currentServerId ?? "server-1", sessionId: sessionId)))
            let appRoot = makeTestAppRoot()
            let chat = ChatViewController(
                sessionId: sessionId,
                connection: connection,
                navigation: appNavigation,
                historyPort: FakeChatSessionHistory()
            )
            let stack = UINavigationController(rootViewController: chat)
            let window = makeSceneWindow()
            window.frame = CGRect(origin: .zero, size: device.size)
            window.traitOverrides.appRootEnvironment = appRoot
            window.traitOverrides.horizontalSizeClass = device.sizeClass
            window.rootViewController = PaneHostController(primary: stack)
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            let timeline = try #require(timelineFirstView(ofType: AnchoredCollectionView.self, in: chat.view))
            let history = (0..<30).flatMap { turn in
                [
                    traceEvent(id: "ask-\(turn)", type: .user, text: "Question \(turn)?"),
                    traceEvent(id: "reply-\(turn)", type: .assistant, text: ChatReturnPositionTests.paragraph(turn)),
                ]
            }
            let host = Host(
                chat: chat, stack: stack, timeline: timeline, window: window, connection: connection, frames: frames,
                appNavigation: appNavigation, appRoot: appRoot, sessionId: sessionId, history: history
            )
            let seeded = await waitForMainActorCondition(timeout: .seconds(5)) {
                // The chat's first connect resets its reducer; seed after it.
                if !chat.reducer.items.contains(where: { $0.id == "reply-29" }) { chat.reducer.loadSession(history) }
                window.layoutIfNeeded()
                return host.coordinator.currentIDs.contains("reply-29")
                    && timeline.contentSize.height > timeline.bounds.height * 4
            }
            if !seeded { host.tearDown() }
            try #require(seeded, "the timeline never showed its rows")
            try await host.settle()
            return host
        }
    }

    nonisolated static func paragraph(_ turn: Int) -> String {
        Array(repeating: "Reply \(turn) explains a step in enough words to wrap across a few lines of the chat.", count: 4)
            .joined(separator: " ")
    }
}

private func traceEvent(id: String, type: TraceEventType, text: String) -> TraceEvent {
    TraceEvent(
        id: id, type: type, timestamp: "2026-11-15T18:00:00.000Z", text: text,
        tool: nil, args: nil, output: nil, toolCallId: nil, toolName: nil, isError: nil, thinking: nil
    )
}
