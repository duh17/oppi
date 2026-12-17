import Testing
import UIKit
@testable import Oppi

/// A host that lists its session commands (`capabilities.sessionCommands`, the
/// in-process device host) gets none it does not run: typed `/compact` and
/// `/reload` stay in the composer, and Stop with a queued message stops the
/// turn without first asking for the queue back. A server that lists none
/// runs every command, as before.
@Suite("Chat commands follow the host's sessionCommands")
@MainActor
struct HostSessionCommandsTests {
    @MainActor private final class Rig {
        let connection: ServerConnection
        let chat: ChatViewController
        let window: UIWindow
        var sent: [ClientMessage] = []
        var stops = 0

        init(sessionId: String, commands: [String]?) async {
            let (connection, _) = await makeTestConnection(sessionId: sessionId)
            connection.setSplitStreamCapabilitiesForTesting()
            connection.serverCapabilities?.sessionCommands = commands.map { .init(version: 1, commands: $0) }
            connection.sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "w1"))
            self.connection = connection
            chat = ChatViewController(sessionId: sessionId, connection: connection, navigation: SceneNavigation())
            window = makeSceneWindow()
            window.traitOverrides.appRootEnvironment = makeTestAppRoot()
            window.rootViewController = UINavigationController(rootViewController: chat)
            window.makeKeyAndVisible()
            connection._sendMessageForTesting = { [weak self] in self?.sent.append($0) }
            chat.actionHandler._sendStopForTesting = { [weak self] _ in self?.stops += 1 }
        }

        func close() { hideTestWindow(window) }

        func queueFollowUp() {
            connection.messageQueueStore.apply(
                MessageQueueState(
                    version: 1,
                    steering: [],
                    followUp: [MessageQueueItem(id: "q1", message: "queued", createdAt: 1)]
                ),
                for: chat.sessionId
            )
        }

        var sentTakeQueue: Bool {
            sent.contains { if case .takeQueue = $0 { true } else { false } }
        }
    }

    private static let deviceCommands = ["prompt", "stop", "get_queue", "get_state"]

    @Test("Typed /compact and /reload stay in the composer on a host that does not run them",
          arguments: ["/compact", "/reload"])
    func typedCommandIsRefusedLocally(command: String) async throws {
        let rig = await Rig(sessionId: "commands-\(UUID().uuidString)", commands: Self.deviceCommands)
        defer { rig.close() }
        rig.chat.composerSetText(command)

        rig.chat.sendPrompt()

        // Typing `/` may ask for the command list; the command itself never goes.
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            !rig.sent.contains { message in
                switch message {
                case .compact, .reload: true
                default: false
                }
            }
        }, "the command reached the host: \(rig.sent)")
        #expect(rig.chat.composerDraftController.text == command, "the draft stays")
    }

    @Test("Stop with a queued message stops the turn on a host without take_queue")
    func stopWithQueueOnHostWithoutTakeQueue() async throws {
        let rig = await Rig(sessionId: "stop-\(UUID().uuidString)", commands: Self.deviceCommands)
        defer { rig.close() }
        rig.queueFollowUp()
        #expect(rig.chat.hasQueuedMessages)

        rig.chat.stopTurn()

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { rig.stops == 1 }, "Stop was sent")
        #expect(!rig.sentTakeQueue, "the host cannot hand the queue back")
    }

    @Test("Stop with a queued message asks for the queue back first on a server that runs every command")
    func stopWithQueueOnServerRestoresFirst() async throws {
        let rig = await Rig(sessionId: "stop-\(UUID().uuidString)", commands: nil)
        defer { rig.close() }
        rig.queueFollowUp()

        rig.chat.stopTurn()

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { rig.sentTakeQueue }, "take_queue went first")
        #expect(rig.stops == 0, "Stop waits for the queue to come back")
    }
}
