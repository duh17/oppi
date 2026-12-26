import Foundation
import Testing
import UIKit
@testable import Oppi

/// The line above the composer that says a chat's server doesn't answer, on a chat the app restored at
/// launch: before its connection was ever tried.
@Suite("Chat notice of a server that doesn't answer", .serialized)
@MainActor
struct ChatUnreachedNoticeTests {
    private struct Restored {
        let coordinator: ConnectionCoordinator
        let connection: ServerConnection
        let server: PairedServer
        let chat: ChatViewController
        let window: UIWindow
        /// Lets the held attempt fail; later ones fail at once.
        let fail: () -> Void

        @MainActor var notice: String? {
            chat.setNeedsUpdateProperties()
            window.layoutIfNeeded()
            func find(_ view: UIView) -> UILabel? {
                guard !view.isHidden else { return nil }
                if let label = view as? UILabel, label.accessibilityIdentifier == "chat.unreached.message" { return label }
                return view.subviews.lazy.compactMap(find).first
            }
            return find(chat.view)?.text
        }

        @MainActor func end() {
            window.rootViewController = UIViewController()
            window.isHidden = true
            chat.sessionManager.cleanup()
            coordinator.sceneDidResignActive()
        }
    }

    private func restore(named name: String = "Studio") throws -> Restored {
        let credentials = makeTestCredentials(host: "studio.tail1234.ts.net", name: "studio-host", fingerprint: "sha256:unreached")
        var server = try #require(PairedServer(from: credentials, sortOrder: 0))
        server.ownName = name
        let store = ServerStore()
        store.replaceServersForPreview([server])
        let coordinator = ConnectionCoordinator(serverStore: store)
        coordinator.initialSetupRetrySleep = { _ in try await Task.sleep(for: .seconds(60)) }
        let gate = AsyncStream<Void>.makeStream()
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            for await _ in gate.stream {}
            throw URLError(.timedOut)
        }
        // As a launch does: the stores and the window's chat first, the connection after them.
        let connection = coordinator.activatePairedServerShell(server)
        connection.sessionStore.upsert(makeTestSession(id: "s", workspaceId: "w"))
        let chat = ChatViewController(
            sessionId: "s", connection: connection, navigation: SceneNavigation(), historyPort: FakeChatSessionHistory()
        )
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = makeTestAppRoot(coordinator: coordinator)
        window.rootViewController = chat
        window.makeKeyAndVisible()
        return Restored(coordinator: coordinator, connection: connection, server: server, chat: chat, window: window, fail: { gate.continuation.finish() })
    }

    @Test("Nothing until an attempt failed; then the name the app lists the server by")
    func atLaunch() async throws {
        let restored = try restore()
        defer { restored.end() }
        #expect(restored.connection.availability == .offline)
        #expect(restored.notice == nil, "no attempt was made yet")

        let preparing = Task { await restored.coordinator.ensureConnectionReady(for: restored.server) }
        #expect(await waitForMainActorCondition { restored.coordinator.preparingServerIds.contains(restored.server.id) })
        #expect(restored.notice == nil, "the first attempt is under way")

        restored.fail()
        _ = await preparing.value
        #expect(await waitForMainActorCondition { restored.notice != nil })
        #expect(restored.notice == "Studio can\u{2019}t be reached. What you write stays here.")
        #expect(!restored.chat.composerDraftController.text.contains("Studio"))
    }

    @Test("In the foreground a server first gets its time to wake, by the same name")
    func whileItWakes() async throws {
        let restored = try restore()
        defer { restored.end() }
        restored.coordinator.sceneDidBecomeActive()
        restored.fail()
        _ = await restored.coordinator.ensureConnectionReady(for: restored.server)
        #expect(await waitForMainActorCondition { restored.notice == "Connecting to Studio\u{2026} (waking up)" })
    }
}
