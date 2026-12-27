import PaperKit
import PencilKit
import SwiftUI
import Testing
import UIKit
@testable import Oppi

@Suite("PaperMarkupCanvasSession")
@MainActor
struct PaperMarkupCanvasSessionTests {
    @Test("+ menu offers Scan Object after Camera only where Object Capture runs")
    func plusMenuOffersScanObjectOnlyWhenSupported() {
        let supported = ComposerAttachmentPickers.menu(identifierPrefix: "chat.attach", offersObjectScan: true) { _ in }
        let unsupported = ComposerAttachmentPickers.menu(identifierPrefix: "chat.attach", offersObjectScan: false) { _ in }

        #expect(supported.children.map(\.title) == ["Photo Library", "Camera", "Scan Object", "Choose File"])
        let scan = supported.children.compactMap { $0 as? UIAction }.first { $0.title == "Scan Object" }
        #expect(scan?.identifier.rawValue == "chat.attach.scanObject")
        #expect(unsupported.children.map(\.title) == ["Photo Library", "Camera", "Choose File"])
    }

    @Test("Add to Chat yields a PNG pending image and leaves composer text unchanged")
    func addToChatYieldsPNGPendingImageAndLeavesComposerTextUnchanged() throws {
        let (image, pngData) = try makeRedPNG()
        var composerText = "existing prompt"
        var pendingAttachments: [PendingAttachment] = []

        PaperMarkupCanvasSession.applyAddToChat(
            pngData: pngData,
            image: image,
            recognizedText: "login box",
            composerText: &composerText,
            pendingAttachments: &pendingAttachments
        )

        let attachment = try #require(pendingAttachments.first)
        let encoded = try #require(attachment.imageAttachment)
        let decoded = try #require(Data(base64Encoded: encoded.data, options: .ignoreUnknownCharacters))

        #expect(pendingAttachments.count == 1)
        #expect(attachment.source == .image)
        #expect(encoded.mimeType == "image/png")
        #expect(decoded.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        #expect(composerText == "existing prompt")
        #expect(!composerText.contains("login box"))

        var coverText = "existing prompt"
        var coverAttachments: [PendingAttachment] = []
        let coverAccepted = ComposerShared.applyCanvasToComposer(
            attachment: attachment,
            recognizedText: "8 8 日 8",
            getAttachments: { coverAttachments },
            setAttachments: { coverAttachments = $0 },
            replacingAttachmentID: nil
        )
        #expect(coverAccepted)
        #expect(coverText == "existing prompt")
        #expect(coverAttachments.count == 1)

        let draft = ChatComposerDraftController(initialText: "existing prompt")
        let delivered = ChatViewController.deliverCanvasToComposer(
            attachment: attachment,
            recognizedText: "login box",
            draftController: draft
        )
        #expect(delivered)
        #expect(draft.text == "existing prompt")
        #expect(draft.pendingAttachments.count == 1)
    }

    @Test("Add to Chat leaves composer text unchanged when recognized text is empty")
    func addToChatLeavesComposerTextUnchangedWhenRecognizedTextIsEmpty() throws {
        let (image, pngData) = try makeRedPNG()
        var composerText = "keep me"
        var pendingAttachments: [PendingAttachment] = []

        PaperMarkupCanvasSession.applyAddToChat(
            pngData: pngData,
            image: image,
            recognizedText: "  \n",
            composerText: &composerText,
            pendingAttachments: &pendingAttachments
        )

        #expect(pendingAttachments.count == 1)
        #expect(composerText == "keep me")
    }

    @Test("empty cancel dismisses immediately")
    func emptyCancelDismissesImmediately() {
        #expect(PaperMarkupCanvasSession.cancelDisposition(isDirty: false) == .dismiss)
        #expect(
            PaperMarkupCanvasHostController(image: makeImage(width: 8, height: 8)).cancelDisposition == .dismiss
        )
    }

    @Test("dirty cancel asks before discarding")
    func dirtyCancelAsksBeforeDiscarding() {
        #expect(PaperMarkupCanvasSession.cancelDisposition(isDirty: true) == .confirmDiscard)

        let host = PaperMarkupCanvasHostController(image: makeImage(width: 8, height: 8))
        host.markChangedForTesting()
        #expect(host.cancelDisposition == .confirmDiscard)
        #expect(PaperMarkupCanvasSession.DiscardPrompt.title == "Discard Drawing?")
        #expect(PaperMarkupCanvasSession.DiscardPrompt.discardAction == "Discard")
        #expect(PaperMarkupCanvasSession.DiscardPrompt.keepAction == "Keep Editing")
    }

    @Test("markup host presents full screen and never writes the source image back")
    func markupHostPresentsFullScreenAndNeverWritesSourceImageBack() throws {
        let original = try makeRedPNG().0
        let copied = PaperMarkupCanvasSession.copiedImage(from: original)
        let controller = PaperMarkupCanvasHostController.makeFullScreenController(
            image: copied
        )

        #expect(controller.modalPresentationStyle == .fullScreen)
        #expect(copied !== original)
        #expect(PaperMarkupCanvasSession.writesBackToSourceFile == false)
        #expect(PaperMarkupCanvasSession.annotateSource(for: .rasterImage) == .currentImage)
        #expect(PaperMarkupCanvasSession.annotateSource(for: .svg) == .renderedSnapshot)
        #expect(PaperMarkupCanvasSession.annotateSource(for: .html) == .renderedSnapshot)
    }

    @Test("fullscreen image viewer exposes Annotate next to Share and Save")
    func fullscreenImageViewerExposesAnnotateNextToShareAndSave() throws {
        let viewController = FullScreenImageViewController(image: try makeRedPNG().0)
        viewController.loadViewIfNeeded()
        viewController.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        viewController.view.layoutIfNeeded()

        let annotate = try #require(viewController.floatingAnnotateButtonForTesting)
        #expect(annotate.accessibilityIdentifier == PaperMarkupCanvasSession.AnnotateAction.imageViewerIdentifier)
        #expect(annotate.accessibilityLabel == "Annotate")
        #expect(annotate.frame.midX < viewController.view.bounds.midX)
        #expect(annotate.frame.midY > viewController.view.bounds.midY)

        let rightItems = viewController.navigationItem.rightBarButtonItems ?? []
        #expect(rightItems.contains { $0.accessibilityLabel == "Share" })
        #expect(rightItems.contains { $0.accessibilityLabel == "Save" })
        #expect(firstSubview(ofType: UIToolbar.self, in: viewController.view) == nil)
    }

    @Test("image annotate opens the shared markup host with a copy of the current image")
    func imageAnnotateOpensSharedMarkupHostWithCopiedImage() throws {
        let original = try makeRedPNG().0
        let viewController = FullScreenImageViewController(image: original)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = viewController
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        viewController.loadViewIfNeeded()

        viewController.debugAnnotateForTesting()

        let presented = viewController.presentedViewController
        let host = presented as? PaperMarkupCanvasHostController
            ?? (presented as? UINavigationController)?
            .viewControllers.first as? PaperMarkupCanvasHostController
        let unwrapped = try #require(host)

        #expect(unwrapped.modalPresentationStyle == .fullScreen || presented?.modalPresentationStyle == .fullScreen)
        #expect(unwrapped.backgroundImageForTesting !== original)
    }

    @Test("SVG viewer exposes Annotate and snapshots the rendered view")
    func svgViewerExposesAnnotateAndSnapshotsTheRenderedView() throws {
        let controller = FullScreenImageDataPreviewViewController(
            data: Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"8\" height=\"8\"></svg>".utf8),
            mimeType: "image/svg+xml",
            title: "Preview"
        )
        let navigation = UINavigationController(rootViewController: controller)
        navigation.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        navigation.loadViewIfNeeded()
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()

        let annotate = try #require(controller.floatingAnnotateButtonForTesting)
        #expect(annotate.accessibilityIdentifier == PaperMarkupCanvasSession.AnnotateAction.dataViewerIdentifier)
        #expect(annotate.accessibilityLabel == "Annotate")
        #expect(controller.navigationItem.rightBarButtonItems?.isEmpty ?? true)
        #expect(controller.annotateSourceForTesting == PaperMarkupCanvasSession.AnnotateSource.renderedSnapshot)
        #expect(annotate.frame.midX < controller.view.bounds.midX)
        #expect(annotate.frame.midY > controller.view.bounds.midY)
        #expect(controller.view.subviews.last === annotate)
        controller.markRenderReadyForTesting()
        let hitPoint = annotate.convert(
            CGPoint(x: annotate.bounds.midX, y: annotate.bounds.midY),
            to: controller.view
        )
        let hit = controller.view.hitTest(hitPoint, with: nil)
        #expect(hit === annotate || (hit?.isDescendant(of: annotate) ?? false))
    }

    @Test("SVG and GIF page follows a theme change")
    func dataImagePageFollowsThemeChange() throws {
        let original = ThemeRuntimeState.currentThemeID()
        defer { ThemeRuntimeState.setThemeID(original) }
        ThemeRuntimeState.setThemeID(.dark)
        let controller = FullScreenImageDataPreviewViewController(
            data: Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"8\" height=\"8\"></svg>".utf8),
            mimeType: "image/svg+xml",
            title: "Preview",
            presentationMode: .page
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.loadViewIfNeeded()
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        let annotate = try #require(controller.floatingAnnotateButtonForTesting)
        #expect(controller.view.backgroundColor == ThemeID.dark.palette.ui.bg)
        #expect(annotate.configuration?.background.backgroundColor == ThemeSurfaceStyle.resolve(.floatingControl, palette: ThemeID.dark.palette).fill)

        ThemeRuntimeState.setThemeID(.light)
        NotificationCenter.default.post(name: .oppiThemeDidChange, object: nil)

        #expect(controller.view.backgroundColor == ThemeID.light.palette.ui.bg)
        #expect(annotate.configuration?.background.backgroundColor == ThemeSurfaceStyle.resolve(.floatingControl, palette: ThemeID.light.palette).fill)
        #expect(controller.overrideUserInterfaceStyle == .light)
    }

    @Test("HTML viewer exposes Annotate and snapshots the rendered view")
    func htmlViewerExposesAnnotateAndSnapshotsTheRenderedView() throws {
        let controller = FullScreenCodeViewController(
            content: .html(content: "<p>hello</p>", filePath: "note.html")
        )
        controller.loadViewIfNeeded()
        controller.view.layoutIfNeeded()

        let navigation = try #require(controller.children.first as? UINavigationController)
        let contentController = try #require(navigation.topViewController)
        let annotate = controller.floatingAnnotateButtonForTesting
        #expect(annotate?.accessibilityIdentifier == PaperMarkupCanvasSession.AnnotateAction.htmlViewerIdentifier)
        #expect(annotate?.accessibilityLabel == "Annotate")
        #expect(
            contentController.navigationItem.rightBarButtonItems?.contains {
                $0.accessibilityIdentifier == PaperMarkupCanvasSession.AnnotateAction.htmlViewerIdentifier
            } != true
        )
        #expect(controller.installedBodyViewForTesting is HTMLRenderView)
        #expect(controller.annotateSourceForTesting == PaperMarkupCanvasSession.AnnotateSource.renderedSnapshot)
    }

    @Test("mermaid viewer keeps Share top-right and Annotate bottom-left of Reader")
    func mermaidViewerKeepsShareTopRightAndAnnotateBottomLeftOfReader() throws {
        let controller = FullScreenCodeViewController(
            content: .mermaid(content: "flowchart TD; A-->B", filePath: "flow.mmd")
        )
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()

        let navigation = try #require(controller.children.first as? UINavigationController)
        let contentController = try #require(navigation.topViewController)
        #expect(
            contentController.navigationItem.rightBarButtonItems?.contains {
                $0.accessibilityIdentifier == PaperMarkupCanvasSession.AnnotateAction.htmlViewerIdentifier
            } != true
        )
        #expect(controller.shareableContentForTesting != nil)
        func showsViewingOptions() -> Bool {
            contentController.navigationItem.rightBarButtonItems?.contains {
                $0.accessibilityIdentifier == "fullscreen.viewingOptions.button"
            } == true
        }
        #expect(!showsViewingOptions())

        let annotateFrame = try #require(controller.floatingAnnotateButtonFrameForTesting)
        #expect(annotateFrame.midX < controller.view.bounds.midX)
        #expect(controller.floatingAnnotateButtonForTesting?.accessibilityIdentifier
            == PaperMarkupCanvasSession.AnnotateAction.htmlViewerIdentifier)

        controller.toggleSourceForTesting()
        controller.view.layoutIfNeeded()
        #expect(controller.floatingAnnotateButtonForTesting == nil)
        #expect(showsViewingOptions())
    }

    @Test("Add to Chat delivers only to the origin destination")
    func addToChatDeliversOnlyToOriginDestination() throws {
        let (image, pngData) = try makeRedPNG()
        let attachment = PaperMarkupCanvasSession.makePendingImageAttachment(pngData: pngData, image: image)

        var originCount = 0
        var otherCount = 0
        let origin = ComposerCanvasDestination(sessionId: "session-origin") { received, _ in
            originCount += 1
            #expect(received.id == attachment.id)
            return true
        }
        let other = ComposerCanvasDestination(sessionId: "session-other") { _, _ in
            otherCount += 1
            return true
        }

        let host = PaperMarkupCanvasHostController(
            image: makeImage(width: 8, height: 8),
            destination: origin
        )
        let outcome = host.completeAddToChatForTesting(
            attachment: attachment,
            recognizedText: "login box"
        )

        #expect(other.sessionId == "session-other")
        #expect(outcome == .accepted)
        #expect(originCount == 1)
        #expect(otherCount == 0)
        #expect(host.didDismissForTesting)
        #expect(host.destinationSessionIdForTesting == "session-origin")
        #expect(host.lastFailureMessageForTesting == nil)
    }

    @Test("Add to Chat without a destination keeps the canvas and shows a failure")
    func addToChatWithoutDestinationKeepsCanvasAndShowsFailure() throws {
        let (image, pngData) = try makeRedPNG()
        let attachment = PaperMarkupCanvasSession.makePendingImageAttachment(pngData: pngData, image: image)
        let host = PaperMarkupCanvasHostController(image: makeImage(width: 8, height: 8))

        let outcome = host.completeAddToChatForTesting(
            attachment: attachment,
            recognizedText: "note"
        )

        #expect(outcome == .missingDestination)
        #expect(host.didDismissForTesting == false)
        #expect(host.lastFailureMessageForTesting == PaperMarkupCanvasSession.AddToChatFailure.missingDestinationMessage)
        #expect(host.isShowingExportProgressForTesting == false)
    }

    @Test("Add to Chat stays open when the destination rejects the attachment")
    func addToChatStaysOpenWhenDestinationRejects() throws {
        let (image, pngData) = try makeRedPNG()
        let attachment = PaperMarkupCanvasSession.makePendingImageAttachment(pngData: pngData, image: image)
        let destination = ComposerCanvasDestination(sessionId: "session-origin") { _, _ in false }
        let host = PaperMarkupCanvasHostController(
            image: makeImage(width: 8, height: 8),
            destination: destination
        )

        let outcome = host.completeAddToChatForTesting(
            attachment: attachment,
            recognizedText: "note"
        )

        #expect(outcome == .rejected)
        #expect(host.didDismissForTesting == false)
        #expect(host.lastFailureMessageForTesting == PaperMarkupCanvasSession.AddToChatFailure.destinationRejectedMessage)
    }

    @Test("image annotate carries an origin-owned destination into the markup host")
    func imageAnnotateCarriesOriginOwnedDestination() throws {
        let original = try makeRedPNG().0
        let destination = ComposerCanvasDestination(sessionId: "chat-origin") { _, _ in true }
        let viewController = FullScreenImageViewController(
            image: original,
            addToChatDestination: destination
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = viewController
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        viewController.loadViewIfNeeded()

        viewController.debugAnnotateForTesting()

        let presented = viewController.presentedViewController
        let host = presented as? PaperMarkupCanvasHostController
            ?? (presented as? UINavigationController)?
            .viewControllers.first as? PaperMarkupCanvasHostController
        let unwrapped = try #require(host)

        #expect(unwrapped.destinationSessionIdForTesting == "chat-origin")
        #expect(unwrapped.backgroundImageForTesting !== original)
    }

    @Test("raster export caps the long edge")
    func rasterExportCapsLongEdge() {
        #expect(PaperMarkupCanvasSession.cappedPixelSize(CGSize(width: 4_032, height: 3_024)) == CGSize(width: 2_000, height: 1_500))
        #expect(PaperMarkupCanvasSession.cappedPixelSize(CGSize(width: 800, height: 600)) == CGSize(width: 800, height: 600))
    }

    @Test("copied raster is bounded once and the host does not copy it again")
    func copiedRasterIsBoundedOnceAndHostDoesNotCopyAgain() throws {
        let original = makeImage(width: 2_400, height: 1_600)
        let copied = PaperMarkupCanvasSession.copiedImage(from: original)
        let host = PaperMarkupCanvasHostController(image: copied)
        let pixels = try #require(copied.cgImage)

        #expect(copied !== original)
        #expect(pixels.width == 2_000)
        #expect(pixels.height == 1_333)
        #expect(host.backgroundImageForTesting === copied)
    }

    @Test("snapshot failures preserve the WebKit error")
    func snapshotFailuresPreserveWebKitError() {
        let webKitError = NSError(
            domain: "WKErrorDomain",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "snapshot failed"]
        )

        let failure = PaperMarkupCanvasSession.renderedSnapshot(image: nil, error: webKitError)
        let success = PaperMarkupCanvasSession.renderedSnapshot(image: UIImage(), error: webKitError)

        guard case .failure(let error) = failure else {
            Issue.record("expected snapshot failure to keep the WebKit error")
            return
        }
        #expect((error as NSError).domain == "WKErrorDomain")
        #expect((error as NSError).localizedDescription == "snapshot failed")
        guard case .success = success else {
            Issue.record("expected a rendered image to succeed")
            return
        }
    }

    @Test("SVG annotate stays disabled until the rendered view is ready")
    func svgAnnotateStaysDisabledUntilRenderedViewIsReady() throws {
        let controller = FullScreenImageDataPreviewViewController(
            data: Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"8\" height=\"8\"></svg>".utf8),
            mimeType: "image/svg+xml",
            title: "Preview"
        )
        let navigation = UINavigationController(rootViewController: controller)
        navigation.loadViewIfNeeded()
        controller.loadViewIfNeeded()

        let annotate = try #require(controller.floatingAnnotateButtonForTesting)
        #expect(annotate.accessibilityIdentifier == PaperMarkupCanvasSession.AnnotateAction.dataViewerIdentifier)
        #expect(annotate.isEnabled == false)

        controller.markRenderReadyForTesting()
        #expect(annotate.isEnabled == true)
        #expect(controller.isShowingSnapshotProgressForTesting == false)
    }

    @Test("HTML annotate stays disabled until the rendered view is ready")
    func htmlAnnotateStaysDisabledUntilRenderedViewIsReady() throws {
        let controller = FullScreenCodeViewController(
            content: .html(content: "<p>hello</p>", filePath: "note.html")
        )
        controller.loadViewIfNeeded()
        controller.view.layoutIfNeeded()

        let navigation = try #require(controller.children.first as? UINavigationController)
        let contentController = try #require(navigation.topViewController)
        let annotate = try #require(controller.floatingAnnotateButtonForTesting)
        #expect(annotate.accessibilityIdentifier == PaperMarkupCanvasSession.AnnotateAction.htmlViewerIdentifier)
        #expect(annotate.isEnabled == false)

        controller.markRenderReadyForTesting()
        #expect(annotate.isEnabled == true)
        #expect(controller.isShowingSnapshotProgressForTesting == false)
    }

    @Test("ask or review mode rejects Add to Chat and keeps the canvas")
    func askOrReviewModeRejectsAddToChatAndKeepsCanvas() throws {
        for mode: ChatComposerDraftController.Mode in [.ask, .reviewComment] {
            let (image, pngData) = try makeRedPNG()
            let attachment = PaperMarkupCanvasSession.makePendingImageAttachment(
                pngData: pngData,
                image: image
            )

            let destinationDraft = ChatComposerDraftController(initialText: "keep me")
            destinationDraft.setMode(mode)
            let destination = ComposerCanvasDestination(sessionId: "session-origin") { received, recognized in
                ChatViewController.deliverCanvasToComposer(
                    attachment: received,
                    recognizedText: recognized,
                    draftController: destinationDraft
                )
            }
            let destinationHost = PaperMarkupCanvasHostController(
                image: makeImage(width: 8, height: 8),
                destination: destination
            )
            let destinationOutcome = destinationHost.completeAddToChatForTesting(
                attachment: attachment,
                recognizedText: "note"
            )

            #expect(destinationOutcome == .rejected)
            #expect(destinationHost.didDismissForTesting == false)
            #expect(
                destinationHost.lastFailureMessageForTesting
                    == PaperMarkupCanvasSession.AddToChatFailure.destinationRejectedMessage
            )
            #expect(destinationDraft.pendingAttachments.isEmpty)
            #expect(destinationDraft.text != "note")
            destinationDraft.setMode(.message)
            #expect(destinationDraft.text == "keep me")

            let callbackDraft = ChatComposerDraftController(initialText: "keep me")
            callbackDraft.setMode(mode)
            let callbackHost = PaperMarkupCanvasHostController(
                image: makeImage(width: 8, height: 8),
                onAddToChat: { received, recognized in
                    ChatViewController.deliverCanvasToComposer(
                        attachment: received,
                        recognizedText: recognized,
                        draftController: callbackDraft
                    )
                }
            )
            let callbackOutcome = callbackHost.completeAddToChatForTesting(
                attachment: attachment,
                recognizedText: "note"
            )

            #expect(callbackOutcome == .rejected)
            #expect(callbackHost.didDismissForTesting == false)
            #expect(
                callbackHost.lastFailureMessageForTesting
                    == PaperMarkupCanvasSession.AddToChatFailure.destinationRejectedMessage
            )
            #expect(callbackDraft.pendingAttachments.isEmpty)
            #expect(callbackDraft.text != "note")
            callbackDraft.setMode(.message)
            #expect(callbackDraft.text == "keep me")
        }
    }

    @Test("cancel during export does not deliver")
    func cancelDuringExportDoesNotDeliver() async {
        var delivered = 0
        let destination = ComposerCanvasDestination(sessionId: "session-origin") { _, _ in
            delivered += 1
            return true
        }
        let host = PaperMarkupCanvasHostController(
            image: makeImage(width: 8, height: 8),
            destination: destination
        )
        host.loadViewIfNeeded()

        await host.debugAddToChatAndWaitUntilExportHeldForTesting()
        host.debugCancelForTesting()
        await host.debugFinishHeldExportForTesting()

        #expect(delivered == 0)
        #expect(host.didDismissForTesting)
        #expect(host.isShowingExportProgressForTesting == false)
    }

    @Test("present(image:from: chat presenter) Add to Chat accepts")
    func presentFromChatPresenterAddToChatAccepts() throws {
        ComposerCanvasActiveDestination.resetForTesting()
        defer { ComposerCanvasActiveDestination.resetForTesting() }
        var acceptedCount = 0
        let destination = ComposerCanvasDestination(sessionId: "chat-origin") { _, _ in
            acceptedCount += 1
            return true
        }
        let presenter = UIViewController()
        presenter.composerCanvasDestination = destination

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        presenter.loadViewIfNeeded()

        FullScreenImageViewController.present(image: try makeRedPNG().0, from: presenter)

        // Later rediscovery from the sheet must not be required.
        presenter.composerCanvasDestination = nil

        let navigation = try #require(presenter.presentedViewController as? UINavigationController)
        let viewer = try #require(navigation.viewControllers.first as? FullScreenImageViewController)
        let host = viewer.makeAnnotateHostForTesting()
        #expect(host.destinationSessionIdForTesting == "chat-origin")

        let (image, pngData) = try makeRedPNG()
        let attachment = PaperMarkupCanvasSession.makePendingImageAttachment(
            pngData: pngData,
            image: image
        )
        let outcome = host.completeAddToChatForTesting(
            attachment: attachment,
            recognizedText: "note"
        )

        #expect(outcome == .accepted)
        #expect(acceptedCount == 1)
        #expect(host.didDismissForTesting)
        #expect(viewer.didDismissAfterCanvasDeliveryForTesting)
    }

    @Test("missing destination still fail-closed off-chat")
    func missingDestinationStillFailClosedOffChat() throws {
        ComposerCanvasActiveDestination.resetForTesting()
        defer { ComposerCanvasActiveDestination.resetForTesting() }
        let presenter = UIViewController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        presenter.loadViewIfNeeded()

        FullScreenImageViewController.present(image: try makeRedPNG().0, from: presenter)

        // A destination that appears after presentation must not be rediscovered.
        presenter.composerCanvasDestination = ComposerCanvasDestination(sessionId: "late-chat") { _, _ in
            true
        }

        let navigation = try #require(presenter.presentedViewController as? UINavigationController)
        let viewer = try #require(navigation.viewControllers.first as? FullScreenImageViewController)
        let host = viewer.makeAnnotateHostForTesting()
        let (image, pngData) = try makeRedPNG()
        let attachment = PaperMarkupCanvasSession.makePendingImageAttachment(
            pngData: pngData,
            image: image
        )
        let outcome = host.completeAddToChatForTesting(
            attachment: attachment,
            recognizedText: "note"
        )

        #expect(outcome == .missingDestination)
        #expect(host.didDismissForTesting == false)
        #expect(host.lastFailureMessageForTesting == PaperMarkupCanvasSession.AddToChatFailure.missingDestinationMessage)
        #expect(viewer.didDismissAfterCanvasDeliveryForTesting == false)
    }

    @Test("SVG present captures origin destination and refuses later rediscovery")
    func svgPresentCapturesOriginAndRefusesLaterRediscovery() throws {
        ComposerCanvasActiveDestination.resetForTesting()
        defer { ComposerCanvasActiveDestination.resetForTesting() }
        var acceptedCount = 0
        let destination = ComposerCanvasDestination(sessionId: "chat-origin") { _, _ in
            acceptedCount += 1
            return true
        }
        let presenter = UIViewController()
        presenter.composerCanvasDestination = destination

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        presenter.loadViewIfNeeded()

        FullScreenImageDataPreviewPresenter.present(
            data: Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"8\" height=\"8\"></svg>".utf8),
            mimeType: "image/svg+xml",
            title: "Preview",
            from: presenter
        )

        presenter.composerCanvasDestination = nil

        let navigation = try #require(presenter.presentedViewController as? UINavigationController)
        let viewer = try #require(navigation.viewControllers.first as? FullScreenImageDataPreviewViewController)
        let host = viewer.makeAnnotateHostForTesting()
        #expect(host.destinationSessionIdForTesting == "chat-origin")

        let (image, pngData) = try makeRedPNG()
        let outcome = host.completeAddToChatForTesting(
            attachment: PaperMarkupCanvasSession.makePendingImageAttachment(
                pngData: pngData,
                image: image
            ),
            recognizedText: "note"
        )

        #expect(outcome == .accepted)
        #expect(acceptedCount == 1)
        #expect(host.didDismissForTesting)
    }

    @Test("SVG missing destination still fail-closed off-chat")
    func svgMissingDestinationStillFailClosedOffChat() throws {
        ComposerCanvasActiveDestination.resetForTesting()
        defer { ComposerCanvasActiveDestination.resetForTesting() }
        let presenter = UIViewController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        presenter.loadViewIfNeeded()

        FullScreenImageDataPreviewPresenter.present(
            data: Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"8\" height=\"8\"></svg>".utf8),
            mimeType: "image/svg+xml",
            title: "Preview",
            from: presenter
        )

        presenter.composerCanvasDestination = ComposerCanvasDestination(sessionId: "late-chat") { _, _ in
            true
        }

        let navigation = try #require(presenter.presentedViewController as? UINavigationController)
        let viewer = try #require(navigation.viewControllers.first as? FullScreenImageDataPreviewViewController)
        let host = viewer.makeAnnotateHostForTesting()
        let (image, pngData) = try makeRedPNG()
        let outcome = host.completeAddToChatForTesting(
            attachment: PaperMarkupCanvasSession.makePendingImageAttachment(
                pngData: pngData,
                image: image
            ),
            recognizedText: "note"
        )

        #expect(outcome == .missingDestination)
        #expect(host.didDismissForTesting == false)
        #expect(host.lastFailureMessageForTesting == PaperMarkupCanvasSession.AddToChatFailure.missingDestinationMessage)
    }

    @Test("HTML present captures origin destination and refuses later rediscovery")
    func htmlPresentCapturesOriginAndRefusesLaterRediscovery() throws {
        ComposerCanvasActiveDestination.resetForTesting()
        defer { ComposerCanvasActiveDestination.resetForTesting() }
        var acceptedCount = 0
        let destination = ComposerCanvasDestination(sessionId: "chat-origin") { _, _ in
            acceptedCount += 1
            return true
        }
        let presenter = UIViewController()
        presenter.composerCanvasDestination = destination
        let sourceView = UIView(frame: CGRect(x: 0, y: 0, width: 80, height: 80))
        presenter.view.addSubview(sourceView)

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        presenter.loadViewIfNeeded()

        ToolTimelineRowPresentationHelpers.presentFullScreenContent(
            .html(content: "<p>hello</p>", filePath: "note.html"),
            from: sourceView
        )

        presenter.composerCanvasDestination = nil

        let viewer = try #require(presenter.presentedViewController as? FullScreenCodeViewController)
        let host = viewer.makeAnnotateHostForTesting()
        #expect(host.destinationSessionIdForTesting == "chat-origin")

        let (image, pngData) = try makeRedPNG()
        let outcome = host.completeAddToChatForTesting(
            attachment: PaperMarkupCanvasSession.makePendingImageAttachment(
                pngData: pngData,
                image: image
            ),
            recognizedText: "note"
        )

        #expect(outcome == .accepted)
        #expect(acceptedCount == 1)
        #expect(host.didDismissForTesting)
    }

    @Test("HTML annotate does not steal a live chat destination")
    func htmlAnnotateDoesNotStealLiveChatDestination() throws {
        ComposerCanvasActiveDestination.resetForTesting()
        defer { ComposerCanvasActiveDestination.resetForTesting() }

        let controller = FullScreenCodeViewController(
            content: .html(content: "<p>hello</p>", filePath: "note.html")
        )
        ComposerCanvasActiveDestination.push(
            ComposerCanvasDestination(sessionId: "other-chat") { _, _ in true }
        )

        let host = controller.makeAnnotateHostForTesting()
        let (image, pngData) = try makeRedPNG()
        let outcome = host.completeAddToChatForTesting(
            attachment: PaperMarkupCanvasSession.makePendingImageAttachment(
                pngData: pngData,
                image: image
            ),
            recognizedText: "note"
        )

        #expect(outcome == .missingDestination)
        #expect(host.didDismissForTesting == false)
        #expect(host.lastFailureMessageForTesting == PaperMarkupCanvasSession.AddToChatFailure.missingDestinationMessage)
    }

    @Test("pending composer annotate uses full image bytes not the strip thumbnail")
    func pendingComposerAnnotateUsesFullImageBytesNotStripThumbnail() throws {
        let full = try makeRedPNG()
        let thumb = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        let pending = PendingAttachment(
            id: "pending-full",
            source: .image,
            displayName: "Image",
            thumbnail: thumb,
            imageAttachment: ImageAttachment(
                data: full.1.base64EncodedString(),
                mimeType: "image/png"
            ),
            localFileData: nil,
            localMimeType: nil
        )

        let image = try #require(ComposerShared.image(forPendingAttachment: pending))
        #expect(image.size.width == 8)
        #expect(image.size.height == 8)
        #expect(image.size != thumb.size)
    }

    @Test("annotating a pending composer photo replaces that attachment")
    func annotatingPendingComposerPhotoReplacesThatAttachment() throws {
        let original = try makeRedPNG()
        let replacement = try makeRedPNG()
        let existing = PaperMarkupCanvasSession.makePendingImageAttachment(
            pngData: original.1,
            image: original.0
        )
        let next = PaperMarkupCanvasSession.makePendingImageAttachment(
            pngData: replacement.1,
            image: replacement.0
        )
        let pending = ComposerShared.replacedPendingAttachments(
            [existing],
            with: next,
            replacingAttachmentID: existing.id
        )

        #expect(pending.count == 1)
        #expect(pending.first?.id == next.id)
    }

    @Test("visible chat destination updates from session A to B and survives cover")
    func visibleChatDestinationUpdatesFromAToBAndClearsOnDisappear() {
        ComposerCanvasActiveDestination.resetForTesting()
        defer { ComposerCanvasActiveDestination.resetForTesting() }

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let anchor = ComposerCanvasDestinationAnchorController()
        host.addChild(anchor)
        host.view.addSubview(anchor.view)
        anchor.didMove(toParent: host)
        anchor.viewDidAppear(false)

        let first = ComposerCanvasDestination(sessionId: "session-a") { _, _ in true }
        let second = ComposerCanvasDestination(sessionId: "session-b") { _, _ in true }
        anchor.destination = first
        #expect(ComposerCanvasActiveDestination.current?.sessionId == "session-a")

        anchor.destination = second
        #expect(ComposerCanvasActiveDestination.current?.sessionId == "session-b")

        // Covering the chat (wiki-link push) must not drop Add to Chat.
        anchor.viewDidDisappear(false)
        #expect(ComposerCanvasActiveDestination.current?.sessionId == "session-b")
    }

    @Test("visible chat destination pops only when the chat is removed")
    func visibleChatDestinationPopsOnlyWhenChatIsRemoved() {
        ComposerCanvasActiveDestination.resetForTesting()
        defer { ComposerCanvasActiveDestination.resetForTesting() }

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let anchor = ComposerCanvasDestinationAnchorController()
        host.addChild(anchor)
        host.view.addSubview(anchor.view)
        anchor.didMove(toParent: host)
        anchor.viewDidAppear(false)
        anchor.destination = ComposerCanvasDestination(sessionId: "session-a") { _, _ in true }
        #expect(ComposerCanvasActiveDestination.current?.sessionId == "session-a")

        anchor.viewDidDisappear(false)
        #expect(ComposerCanvasActiveDestination.current?.sessionId == "session-a")

        anchor.willMove(toParent: nil)
        anchor.view.removeFromSuperview()
        anchor.removeFromParent()
        #expect(ComposerCanvasActiveDestination.current == nil)
    }

    @Test("visible chat destination pops while still in the window")
    func visibleChatDestinationPopsWhileStillInTheWindow() {
        ComposerCanvasActiveDestination.resetForTesting()
        defer { ComposerCanvasActiveDestination.resetForTesting() }

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let anchor = ComposerCanvasDestinationAnchorController()
        host.addChild(anchor)
        host.view.addSubview(anchor.view)
        anchor.didMove(toParent: host)
        anchor.viewDidAppear(false)
        anchor.destination = ComposerCanvasDestination(sessionId: "session-a") { _, _ in true }
        #expect(ComposerCanvasActiveDestination.current?.sessionId == "session-a")

        anchor.willMove(toParent: nil)
        anchor.removeFromParent()
        #expect(anchor.view.window != nil)
        #expect(ComposerCanvasActiveDestination.current == nil)
    }

    @Test("visible chat destination keeps one owner when the same session rebuilds")
    func visibleChatDestinationKeepsOneOwnerWhenTheSameSessionRebuilds() {
        ComposerCanvasActiveDestination.resetForTesting()
        defer { ComposerCanvasActiveDestination.resetForTesting() }

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let anchor = ComposerCanvasDestinationAnchorController()
        host.addChild(anchor)
        host.view.addSubview(anchor.view)
        anchor.didMove(toParent: host)
        anchor.viewDidAppear(false)

        var firstCount = 0
        var secondCount = 0
        let first = ComposerCanvasDestination(sessionId: "session-a") { _, _ in
            firstCount += 1
            return true
        }
        anchor.destination = first
        let owned = ComposerCanvasActiveDestination.current

        let second = ComposerCanvasDestination(sessionId: "session-a") { _, _ in
            secondCount += 1
            return true
        }
        anchor.destination = second

        #expect(ComposerCanvasActiveDestination.current === owned)
        #expect(ComposerCanvasActiveDestination.current?.sessionId == "session-a")

        let attachment = PaperMarkupCanvasSession.makePendingImageAttachment(
            pngData: Data([0x89, 0x50, 0x4E, 0x47]),
            image: makeImage(width: 8, height: 8)
        )
        let outcome = ComposerCanvasDelivery.deliver(
            attachment: attachment,
            recognizedText: "note",
            to: ComposerCanvasActiveDestination.current
        )

        #expect(outcome == .accepted)
        #expect(firstCount == 0)
        #expect(secondCount == 1)
    }

    @Test("timeline attachment presentFullScreenImage uses the visible chat destination")
    func timelineAttachmentPresentFullScreenImageUsesVisibleChatDestination() throws {
        ComposerCanvasActiveDestination.resetForTesting()
        defer { ComposerCanvasActiveDestination.resetForTesting() }

        var acceptedCount = 0
        let destination = ComposerCanvasDestination(sessionId: "timeline-chat") { _, _ in
            acceptedCount += 1
            return true
        }
        ComposerCanvasActiveDestination.push(destination)

        let presenter = UIViewController()
        let sourceView = UIView(frame: CGRect(x: 0, y: 0, width: 80, height: 80))
        presenter.view.addSubview(sourceView)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        presenter.loadViewIfNeeded()

        ToolTimelineRowPresentationHelpers.presentFullScreenImage(try makeRedPNG().0, from: sourceView)

        let navigation = try #require(presenter.presentedViewController as? UINavigationController)
        let viewer = try #require(navigation.viewControllers.first as? FullScreenImageViewController)
        let host = viewer.makeAnnotateHostForTesting()
        #expect(host.destinationSessionIdForTesting == "timeline-chat")

        let (image, pngData) = try makeRedPNG()
        let outcome = host.completeAddToChatForTesting(
            attachment: PaperMarkupCanvasSession.makePendingImageAttachment(
                pngData: pngData,
                image: image
            ),
            recognizedText: "note"
        )

        #expect(outcome == .accepted)
        #expect(acceptedCount == 1)
    }

    @Test("diagram present uses the visible chat destination and refuses later rediscovery")
    func diagramPresentUsesVisibleChatDestinationAndRefusesLaterRediscovery() throws {
        ComposerCanvasActiveDestination.resetForTesting()
        defer { ComposerCanvasActiveDestination.resetForTesting() }

        var acceptedCount = 0
        let destination = ComposerCanvasDestination(sessionId: "timeline-chat") { _, _ in
            acceptedCount += 1
            return true
        }
        ComposerCanvasActiveDestination.push(destination)

        let presenter = UIViewController()
        let sourceView = UIView(frame: CGRect(x: 0, y: 0, width: 80, height: 80))
        presenter.view.addSubview(sourceView)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        presenter.loadViewIfNeeded()

        ToolTimelineRowPresentationHelpers.presentFullScreenContent(
            .mermaid(content: "graph TD; A-->B", filePath: nil),
            from: sourceView
        )

        ComposerCanvasActiveDestination.push(
            ComposerCanvasDestination(sessionId: "later-chat") { _, _ in true }
        )

        let viewer = try #require(presenter.presentedViewController as? FullScreenCodeViewController)
        let host = viewer.makeAnnotateHostForTesting()
        #expect(host.destinationSessionIdForTesting == "timeline-chat")

        let (image, pngData) = try makeRedPNG()
        let outcome = host.completeAddToChatForTesting(
            attachment: PaperMarkupCanvasSession.makePendingImageAttachment(
                pngData: pngData,
                image: image
            ),
            recognizedText: "note"
        )

        #expect(outcome == .accepted)
        #expect(acceptedCount == 1)
    }

    @Test("initial fit does not use raw 2000pt paper as the starting viewport")
    func initialFitDoesNotUseRaw2000ptPaperAsStartingViewport() throws {
        let image = makeImage(width: 2_000, height: 1_500)
        let viewBounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        let obscured = CGRect(x: 0, y: 744, width: 390, height: 100)

        let markupBounds = CGRect(origin: .zero, size: image.size)
        let unobscured = PaperMarkupCanvasViewport.unobscuredRect(
            in: viewBounds,
            obscuredFrame: obscured
        )
        let zoomRange = PaperMarkupCanvasViewport.zoomRangeAllowingAspectFit(
            markupSize: markupBounds.size,
            unobscuredSize: unobscured.size
        )

        #expect(unobscured.height == 744)
        #expect(zoomRange.lowerBound < 1)
        #expect(zoomRange.lowerBound <= unobscured.width / 2_000 + 0.0001)
        #expect(PaperMarkupCanvasViewport.contentVisibleFrame(for: markupBounds) == markupBounds)

        let host = PaperMarkupCanvasHostController(image: image)
        let window = makeTestWindow(frame: viewBounds)
        let navigation = UINavigationController(rootViewController: host)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.loadViewIfNeeded()
        host.view.layoutIfNeeded()
        host.debugApplyInitialFitForTesting()

        #expect(host.didApplyInitialFitForTesting)
        #expect(host.markupBoundsForTesting?.width == 2_000)
        #expect(host.markupBoundsForTesting?.height == 1_500)
        let appliedRange = try #require(host.zoomRangeForTesting)
        #expect(appliedRange.lowerBound < 1)
        #expect(appliedRange.lowerBound <= 390 / 2_000 + 0.05)
    }

    @Test("tiny loupe insert is scaled into the visible photo")
    func tinyLoupeInsertIsScaledIntoTheVisiblePhoto() throws {
        let source = CGRect(x: 980, y: 740, width: 80, height: 80)
        let visible = CGRect(x: 0, y: 600, width: 2000, height: 800)
        let transform = try #require(
            PaperMarkupInsertScaling.transform(source: source, visibleMarkup: visible)
        )
        let scaled = source.applying(transform)
        #expect(scaled.width > 200)
        #expect(abs(scaled.midX - visible.midX) < 1)
        #expect(abs(scaled.midY - visible.midY) < 1)
    }

    @Test("composer attachment strip hit targets meet HIG minimum")
    func composerAttachmentStripHitTargetsMeetHIGMinimum() {
        #expect(ComposerShared.attachmentThumbnailSize >= 72)
        #expect(ComposerShared.attachmentTileSize >= 80)
        #expect(ComposerShared.attachmentRemoveHitSize >= 44)
    }

    @Test("insert is tray accessory not nav +")
    func insertIsTrayAccessoryNotNavPlus() throws {
        let host = PaperMarkupCanvasHostController(image: makeImage(width: 80, height: 60))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let navigation = UINavigationController(rootViewController: host)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.loadViewIfNeeded()
        host.view.layoutIfNeeded()

        let navItems = host.navigationItem.rightBarButtonItems ?? []
        #expect(navItems.contains { $0.accessibilityIdentifier == "composer.canvas.addToChat" })
        #expect(navItems.contains { $0.accessibilityIdentifier == "canvas.undo" && !$0.isEnabled })
        #expect(navItems.contains { $0.accessibilityIdentifier == "canvas.redo" && !$0.isEnabled })
        #expect(!navItems.contains { $0.accessibilityLabel == "Insert" })
        #expect(!navItems.contains { $0.image == UIImage(systemName: "plus") })

        let insert = try #require(host.toolPickerAccessoryItemForTesting)
        #expect(insert.accessibilityLabel == "Insert")

        let features = try #require(host.supportedFeatureSetForTesting)
        #expect(features.contains(.drawing))
        #expect(features.contains(.text))
        #expect(features.contains(.stickers))
        #expect(features.contains(.loupes))
        #expect(!features.contains(.links))
        #expect(!features.contains(.images))
        #expect(host.toolPickerColorUserInterfaceStyleForTesting == .light)

        host.debugPresentInsertForTesting()
        let presentedInsert = host.presentedViewController
        #expect(presentedInsert is MarkupEditViewController)
        #expect(presentedInsert?.modalPresentationStyle == .popover)
        #expect((presentedInsert?.preferredContentSize.width ?? 0) >= 240)
        #expect((presentedInsert?.preferredContentSize.height ?? 0) < 500)
    }

    @Test("last inking tool payload round-trips color and width")
    func lastInkingToolPayloadRoundTripsColorAndWidth() throws {
        let green = UIColor(red: 0.12, green: 0.84, blue: 0.27, alpha: 1)
        let payload = try #require(
            PaperMarkupCanvasSession.LastInkingTool.payload(
                from: PKInkingTool(.pen, color: green, width: 7)
            )
        )
        let saved = try #require(PaperMarkupCanvasSession.LastInkingTool.tool(from: payload))
        #expect(saved.inkType == .pen)
        #expect(saved.width == 7)
        #expect(rgbaMatches(saved.color, green))

        PaperMarkupCanvasSession.LastInkingTool.resetForTesting()
        defer { PaperMarkupCanvasSession.LastInkingTool.resetForTesting() }
        PaperMarkupCanvasSession.LastInkingTool.save(saved)
        let loaded = try #require(PaperMarkupCanvasSession.LastInkingTool.load())
        #expect(loaded.inkType == .pen)
        #expect(loaded.width == 7)
        #expect(rgbaMatches(loaded.color, green))
    }

    @Test("tool picker persists state and applies selected ink to PaperKit")
    func toolPickerPersistsStateAndAppliesSelectedInkToPaperKit() throws {
        PaperMarkupCanvasSession.LastInkingTool.resetForTesting()
        defer { PaperMarkupCanvasSession.LastInkingTool.resetForTesting() }

        let green = UIColor(red: 0.12, green: 0.84, blue: 0.27, alpha: 1)
        let item = PKToolPickerInkingItem(
            type: .pen,
            color: green,
            width: PKInkingTool.InkType.pen.defaultWidth
        )
        let fromItem = try #require(PaperMarkupCanvasSession.drawingTool(from: item) as? PKInkingTool)
        #expect(rgbaMatches(fromItem.color, green))

        let host = presentedCanvasHost()
        defer { host.view.window?.isHidden = true }

        #expect(
            host.toolPickerStateAutosaveNameForTesting
                == PaperMarkupCanvasSession.toolPickerStateAutosaveName
        )
        #expect(host.toolPickerColorUserInterfaceStyleForTesting == .light)

        host.debugSelectInkingColorForTesting(green)
        let applied = try #require(host.drawingToolColorForTesting)
        #expect(rgbaMatches(applied, green))
        let persisted = try #require(PaperMarkupCanvasSession.LastInkingTool.load())
        #expect(persisted.inkType == .pen)
        #expect(rgbaMatches(persisted.color, green))
    }

    @Test("second canvas host restores the saved ink color")
    func secondCanvasHostRestoresTheSavedInkColor() throws {
        PaperMarkupCanvasSession.LastInkingTool.resetForTesting()
        defer { PaperMarkupCanvasSession.LastInkingTool.resetForTesting() }

        let green = UIColor(red: 0.12, green: 0.84, blue: 0.27, alpha: 1)
        let first = presentedCanvasHost()
        first.debugSelectInkingColorForTesting(green)
        let persisted = try #require(PaperMarkupCanvasSession.LastInkingTool.load())
        #expect(persisted.inkType == .pen)
        #expect(rgbaMatches(persisted.color, green))
        first.view.window?.isHidden = true

        let second = presentedCanvasHost()
        defer { second.view.window?.isHidden = true }
        let restored = try #require(second.drawingToolColorForTesting)
        #expect(rgbaMatches(restored, green))
    }

    @Test("export failure keeps the canvas and shows an actionable error")
    func exportFailureKeepsCanvasAndShowsActionableError() async {
        let destination = ComposerCanvasDestination(sessionId: "session-origin") { _, _ in true }
        let host = PaperMarkupCanvasHostController(
            image: makeImage(width: 8, height: 8),
            destination: destination
        )
        host.loadViewIfNeeded()

        await host.debugAddToChatForTesting(failExport: true)

        #expect(host.didDismissForTesting == false)
        #expect(host.isShowingExportProgressForTesting == false)
        #expect(host.lastFailureMessageForTesting == PaperMarkupCanvasSession.AddToChatFailure.exportMessage)
        #expect(PaperMarkupCanvasSession.ExportProgress.title == "Adding to Chat…")
    }

    private func makeImage(width: CGFloat, height: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    private func presentedCanvasHost() -> PaperMarkupCanvasHostController {
        let host = PaperMarkupCanvasHostController(image: makeImage(width: 8, height: 8))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UINavigationController(rootViewController: host)
        window.makeKeyAndVisible()
        host.loadViewIfNeeded()
        host.view.layoutIfNeeded()
        return host
    }

    private func rgbaMatches(_ lhs: UIColor, _ rhs: UIColor) -> Bool {
        var lhsR: CGFloat = 0, lhsG: CGFloat = 0, lhsB: CGFloat = 0, lhsA: CGFloat = 0
        var rhsR: CGFloat = 0, rhsG: CGFloat = 0, rhsB: CGFloat = 0, rhsA: CGFloat = 0
        guard lhs.getRed(&lhsR, green: &lhsG, blue: &lhsB, alpha: &lhsA),
              rhs.getRed(&rhsR, green: &rhsG, blue: &rhsB, alpha: &rhsA)
        else { return false }
        return abs(lhsR - rhsR) < 0.02
            && abs(lhsG - rhsG) < 0.02
            && abs(lhsB - rhsB) < 0.02
            && abs(lhsA - rhsA) < 0.02
    }

    private func firstSubview<T: UIView>(ofType type: T.Type, in root: UIView) -> T? {
        if let match = root as? T {
            return match
        }
        for child in root.subviews {
            if let match = firstSubview(ofType: type, in: child) {
                return match
            }
        }
        return nil
    }
}
