import Foundation
import Testing
import UIKit
@testable import Oppi

/// `oppi://session/<id>?at=<entry>` in the chat it opens: the entry waits before the chat exists, as from a
/// cold start, and its history comes in pages.
@Suite("A chat opened at an entry", .serialized)
@MainActor
struct ChatEntryLinkTests {
    @Test func theChatPagesBackToAnEntryFarUpItsHistoryAndShowsIt() async throws {
        let rig = await Rig(at: 42)
        defer { rig.close() }
        rig.connect()
        #expect(await eventually { rig.chat.scrollController.currentTopVisibleItemId == "42" })
        #expect(!rig.chat.scrollController.isCurrentlyNearBottom)
        #expect(rig.pagesAsked == [1101, 601, 101], "a page at a time, back to the entry")
        #expect(rig.connection.extensionToast == nil)
        // Once: the chat opened again by hand stays where the person left it.
        #expect(rig.navigation.panes.pendingEntry(for: rig.chat.sessionId) == nil)
    }

    /// Entry 1150 is a tool's result, which shows in its call's row.
    @Test func anEntryWithoutARowOfItsOwnShowsInTheRowThatHasIt() async throws {
        let rig = await Rig(at: 1150)
        defer { rig.close() }
        rig.connect()
        #expect(await eventually { rig.chat.scrollController.currentTopVisibleItemId == "call-1150" })
        #expect(rig.pagesAsked.isEmpty)
    }

    /// 1300 is newer than the chat; 1160 is one the server hides.
    @Test(arguments: [1300, 1160])
    func anEntryThatIsNotThereLeavesTheChatAtItsEnd(entry: Int) async throws {
        let rig = await Rig(at: entry)
        defer { rig.close() }
        rig.connect()
        #expect(await eventually { rig.connection.extensionToast?.contains("no longer in this chat") == true })
        #expect(await eventually { rig.chat.scrollController.isCurrentlyNearBottom })
        #expect(rig.chat.scrollController.scrollTargetID == nil)
    }

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10), predicate)
    }
}

/// A durable chat of entries 1 to 1200, of which the first frame brings the newest hundred.
@MainActor
private final class Rig {
    let connection: ServerConnection
    let chat: ChatViewController
    let navigation = SceneNavigation()
    private(set) var pagesAsked: [Int] = []
    private let window = makeSceneWindow()

    init(at entry: Int) async {
        let sessionId = "entry-\(UUID().uuidString)"
        (connection, _) = await makeTestConnection(sessionId: sessionId, fingerprint: "sha256:orchard")
        connection.setSplitStreamCapabilitiesForTesting()
        connection._connectStreamForTesting = { [weak connection] in
            connection?.wsClient?._setStatusForTesting(.connected)
            return AsyncStream { _ in }
        }
        connection.sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "p-1"))
        navigation.panes.openChat(sessionId, at: entry)
        chat = ChatViewController(sessionId: sessionId, connection: connection, navigation: navigation, historyPort: FakeChatSessionHistory())
        window.traitOverrides.appRootEnvironment = makeTestAppRoot()
        connection._sendMessageForTesting = { [weak self] in self?.answer($0) }
        window.rootViewController = UINavigationController(rootViewController: chat)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { self.chat.sessionManager.ownsFocusClaim })
    }

    /// The socket's first messages, some time after the chat is on screen.
    func connect() {
        var session = makeTestSession(id: chat.sessionId, workspaceId: "p-1", status: .ready)
        session.engine = .durable
        send(.connected(session: session))
        send(.conversationStream(.snapshot(.init(
            conversationId: 7, head: 0, hasOlder: true, entries: (1101...1200).flatMap(Self.entries), docs: [:]
        ))))
    }

    private func answer(_ message: ClientMessage) {
        guard case .conversationOlder(let older) = message else { return }
        pagesAsked.append(older.beforeEntryId)
        let first = max(1, older.beforeEntryId - (older.limit ?? 100))
        send(.conversationStream(.older(.init(
            conversationId: 7, entries: (first..<older.beforeEntryId).flatMap(Self.entries), hasOlder: first > 1
        ))))
        send(.commandResult(command: "older", requestId: older.requestId, success: true, data: nil, error: nil))
    }

    private func send(_ message: ServerMessage) {
        connection.routeStreamMessage(StreamMessage(sessionId: chat.sessionId, seq: nil, currentSeq: nil, message: message))
    }

    private static func entries(_ id: Int) -> [ConversationEntryView] {
        switch id {
        case 1149: [Wire.assistant(id, [Wire.toolCall("call-1150", "bash", ["command": "ls"])])]
        case 1150: [Wire.toolResult(id, callId: "call-1150", output: "beds.csv")]
        case 1160: [ConversationEntryView(id: id, kind: "pi.note", hidden: true)]
        default: [Wire.user(id, "Row \(id). " + String(repeating: "Water the seedlings before noon. ", count: 4))]
        }
    }

    func close() {
        hideTestWindow(window)
        window.rootViewController = nil
        connection.disconnectStream()
    }
}
