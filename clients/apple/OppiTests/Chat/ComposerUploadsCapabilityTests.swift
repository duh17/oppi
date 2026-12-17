import Testing
import UIKit
@testable import Oppi

/// A server that leaves `uploadProtocol` out of `/server/info` (the in-process
/// device host) takes no uploads, so no composer path offers one: the attach
/// button, image paste, the expanded composer's attach, a file dropped from
/// outside the app, and a Quick Session launch with files. A server that sends
/// it keeps every path.
@Suite("Composer attach follows uploadProtocol")
@MainActor
struct ComposerUploadsCapabilityTests {
    @Test("The server info's uploadProtocol is what the app reads")
    func uploadProtocolReachesTheAppCapabilities() {
        #expect(makeTestServerInfo(uploads: true).appCapabilities?.offersUploads == true)
        #expect(makeTestServerInfo(uploads: false).appCapabilities?.offersUploads == false)
    }

    @Test("A chat offers attach, image paste, and outside drops only where the server takes uploads",
          arguments: [true, false])
    func chatAttachPaths(uploads: Bool) async throws {
        let sessionId = "uploads-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.setSplitStreamCapabilitiesForTesting(uploads: uploads)
        connection.sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "w1"))
        let chat = ChatViewController(sessionId: sessionId, connection: connection, navigation: SceneNavigation())
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = makeTestAppRoot()
        window.rootViewController = UINavigationController(rootViewController: chat)
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        #expect(chat.composerContent.allowsAttachments == uploads)
        let bar = chat.composer.bar
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bar.isViewLoaded && bar.textView.acceptsImagePaste == uploads
        }, "image paste follows uploadProtocol")

        let expanded = chat.makeExpandedComposer()
        expanded.loadViewIfNeeded()
        func find(_ id: String, in view: UIView) -> UIView? {
            if view.accessibilityIdentifier == id { return view }
            return view.subviews.lazy.compactMap { find(id, in: $0) }.first
        }
        let attach = try #require(find("expanded.attach", in: expanded.view))
        #expect(attach.isHidden == !uploads)

        // A file from Files or a photo becomes an upload.
        #expect(chat.takesDrop(nil) == uploads)
    }

    @Test("Annotate Add to Chat exposes a canvas destination and accepts PNGs only where the server takes uploads",
          arguments: [true, false])
    func canvasAddToChatFollowsUploads(uploads: Bool) async throws {
        ComposerCanvasActiveDestination.resetForTesting()
        defer { ComposerCanvasActiveDestination.resetForTesting() }

        let sessionId = "canvas-uploads-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        connection.setSplitStreamCapabilitiesForTesting(uploads: uploads)
        connection.sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: "w1"))
        let chat = ChatViewController(sessionId: sessionId, connection: connection, navigation: SceneNavigation())
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = makeTestAppRoot()
        window.rootViewController = UINavigationController(rootViewController: chat)
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return chat.isViewLoaded && chat.canvasAnchor.sessionId == sessionId
        }, "chat wires its canvas anchor on appear")

        #expect((chat.activeCanvasDestination != nil) == uploads)
        #expect((chat.canvasAnchor.destination != nil) == uploads)
        #expect(ReviewCommentSelectionActiveRouter.router(for: sessionId) != nil,
                "review-comment routing stays wired without uploads")

        let stamped = ChatViewController.stampedTimelineReaderPayload(
            .document(content: .html(content: "<p>hi</p>", filePath: "note.html")),
            sessionId: sessionId,
            composerDestination: chat.activeCanvasDestination
        )
        #expect((stamped.destination != nil) == uploads)

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
        let image = renderer.image { ctx in
            UIColor.blue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let pngData = try #require(image.pngData())
        let attachment = PaperMarkupCanvasSession.makePendingImageAttachment(pngData: pngData, image: image)

        let accepted = chat.canvasDestination.accept(attachment: attachment, recognizedText: "")
        #expect(accepted == uploads)
        #expect(chat.composerDraftController.pendingAttachments.count == (uploads ? 1 : 0))
    }

    @Test("Quick Session hides attach and refuses a launch with files on a server without uploads")
    func quickSessionRefusesFilesWithoutUploads() async throws {
        let routes = TestURLProtocol.routeScope(mockPageRoutes { _ in nil })
        defer { routes.end() }
        let root = try await makeTestAppRoot(
            readyServerId: "sha256:uploads-\(UUID().uuidString)",
            apiClient: makeTestURLProtocolClient(host: "uploads-capability.test")
        )
        let connection = try #require(root.coordinator.activeConnection)
        connection.workspaceStore.isLoaded = true
        let model = QuickSessionModel(root: root)

        connection.setSplitStreamCapabilitiesForTesting(uploads: true)
        #expect(model.acceptsAttachments)

        connection.setSplitStreamCapabilitiesForTesting(uploads: false)
        #expect(!model.acceptsAttachments)
        model.pendingAttachments = [PendingAttachment.localFile(name: "notes.txt", data: Data("hi".utf8), mimeType: "text/plain")]
        model.handleSend()
        #expect(model.error == "This server can't receive attachments. Remove them, or choose a workspace on another server.")
        #expect(!model.isCreating)
        #expect(model.pendingAttachments.count == 1, "the files stay for the person to remove")
    }
}
