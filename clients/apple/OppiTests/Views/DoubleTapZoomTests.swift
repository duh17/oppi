import CoreGraphics
import Testing
import UIKit
@testable import Oppi

@MainActor
@Suite("Double-tap zoom")
struct DoubleTapZoomTests {

    // MARK: - Zoom math

    @Test(arguments: [
        (boundsWidth: 390.0, contentWidth: 1_200.0, expected: 390.0 / 1_200.0),
        (boundsWidth: 390.0, contentWidth: 200.0, expected: 1.0),
        (boundsWidth: 0.0, contentWidth: 1_200.0, expected: 1.0),
        (boundsWidth: 390.0, contentWidth: 0.0, expected: 1.0),
    ])
    func fitScaleMatchesWidthLimitedPhotosFit(
        boundsWidth: CGFloat,
        contentWidth: CGFloat,
        expected: CGFloat
    ) {
        #expect(abs(DoubleTapZoom.fitScale(boundsWidth: boundsWidth, contentWidth: contentWidth) - expected) < 0.0001)
    }

    @Test func scaleJustAboveFitCountsAsZoomedIn() {
        #expect(!DoubleTapZoom.isZoomedIn(scale: 0.40, fitScale: 0.40))
        #expect(!DoubleTapZoom.isZoomedIn(scale: 0.405, fitScale: 0.40))
        #expect(DoubleTapZoom.isZoomedIn(scale: 0.42, fitScale: 0.40))
    }

    @Test func zoomInTargetIsOnePhotosStepFromFitAndClampedToMax() {
        #expect(abs(DoubleTapZoom.targetZoomInScale(fitScale: 0.4, maximumZoomScale: 4) - 1.0) < 0.0001)
        #expect(abs(DoubleTapZoom.targetZoomInScale(fitScale: 1.0, maximumZoomScale: 5) - 2.5) < 0.0001)
        #expect(abs(DoubleTapZoom.targetZoomInScale(fitScale: 1.0, maximumZoomScale: 2.0) - 2.0) < 0.0001)
    }

    @Test func zoomInRectIsCenteredOnTheTap() {
        let rect = DoubleTapZoom.zoomInRect(
            tapInContent: CGPoint(x: 900, y: 80),
            viewport: CGSize(width: 390, height: 700),
            targetScale: 1.0
        )

        #expect(abs(rect.midX - 900) < 0.001)
        #expect(abs(rect.midY - 80) < 0.001)
        #expect(abs(rect.width - 390) < 0.001)
        #expect(abs(rect.height - 700) < 0.001)
    }

    @Test func reducedMotionDisablesTheZoomAnimation() {
        #expect(DoubleTapZoom.shouldAnimate(reduceMotion: false))
        #expect(!DoubleTapZoom.shouldAnimate(reduceMotion: true))
    }

    // MARK: - Diagram viewer

    @Test func zoomableGraphicalViewHasNoSegmentedControl() throws {
        let body = NativeFullScreenRenderedDocumentBody(
            content: .mermaid("graph TD; A-->B"),
            themeID: .dark,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil
        )
        body.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        body.layoutIfNeeded()
        let diagram = try #require(timelineFirstView(ofType: ZoomableGraphicalView.self, in: body))
        #expect(timelineAllViews(in: diagram).contains { $0 is UISegmentedControl } == false)
        #expect(diagram.debugDoubleTapRecognizerCountForTesting == 1)
    }

    @Test func diagramStartsAtFitScale() {
        let hosted = makeDiagram()

        #expect(abs(hosted.diagram.debugZoomScaleForTesting - hosted.diagram.debugFitScaleForTesting) < 0.02)
        #expect(hosted.diagram.debugFitScaleForTesting < 0.5)
    }

    @Test func diagramDoubleTapZoomsInThenBackToFit() {
        let hosted = makeDiagram()
        let fit = hosted.diagram.debugFitScaleForTesting

        hosted.diagram.debugToggleZoomForTesting(at: CGPoint(x: 900, y: 80))
        #expect(hosted.diagram.debugZoomScaleForTesting > fit + 0.05)

        hosted.diagram.debugToggleZoomForTesting(at: CGPoint(x: 900, y: 80))
        #expect(abs(hosted.diagram.debugZoomScaleForTesting - fit) < 0.02)
    }

    @Test func diagramLayoutDoesNotResetAUserZoom() {
        let hosted = makeDiagram()

        hosted.diagram.debugToggleZoomForTesting(at: CGPoint(x: 600, y: 120))
        let zoomed = hosted.diagram.debugZoomScaleForTesting
        #expect(zoomed > hosted.diagram.debugFitScaleForTesting + 0.05)

        hosted.diagram.setNeedsLayout()
        hosted.diagram.layoutIfNeeded()
        #expect(abs(hosted.diagram.debugZoomScaleForTesting - zoomed) < 0.02)
    }

    /// A live resize (rotation, split view, Stage Manager) lays the full
    /// screen diagram out once, at the width it settles at, and a resize that
    /// keeps the same layout width leaves the reader's zoom alone.
    @Test(.timeLimit(.minutes(1))) func fullScreenDiagramLaysOutOnceWhenAResizeSettles() async throws {
        let body = NativeFullScreenRenderedDocumentBody(
            content: .mermaid("""
            flowchart LR
                A[Receive webhook] --> B[Validate signature] --> C[Enqueue job]
                C --> D[Worker picks up] --> E[Write to database] --> F[Notify subscribers]
            """),
            themeID: .dark,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil
        )
        body.frame = CGRect(x: 0, y: 0, width: 1_000, height: 700)
        body.layoutIfNeeded()
        let diagram = try #require(timelineFirstView(ofType: ZoomableGraphicalView.self, in: body))
        #expect(body.debugMermaidLayoutCountForTesting == 1, "the first width lays out at once")
        // The first layout reaches the screen before anyone resizes it.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }

        diagram.debugToggleZoomForTesting(at: CGPoint(x: 200, y: 40))
        let zoomed = diagram.debugZoomScaleForTesting
        #expect(zoomed > diagram.debugFitScaleForTesting + 0.05)
        // Past the widest layout width every step maps to the same layout.
        for width in stride(from: 1_010, through: 1_200, by: 10) {
            body.frame.size.width = CGFloat(width)
            body.layoutIfNeeded()
        }
        // No layout may follow, so hold the count past three settle delays; the
        // wait ends at the first layout that does.
        #expect(await waitForMainActorConditionToStayTrue(for: MermaidWidthSettle.delay * 3) {
            body.layoutIfNeeded()
            return body.debugMermaidLayoutCountForTesting == 1
        })
        #expect(abs(diagram.debugZoomScaleForTesting - zoomed) < 0.02, "same layout, so the zoom stays")

        for width in stride(from: 1_000, through: 380, by: -20) {
            body.frame.size.width = CGFloat(width)
            body.layoutIfNeeded()
            #expect(body.debugMermaidLayoutCountForTesting == 1, "no layout while the width is changing")
        }
        _ = await waitForMainActorCondition(timeout: .seconds(10)) {
            body.layoutIfNeeded()
            return body.debugMermaidLayoutCountForTesting >= 2
        }
        #expect(await waitForMainActorConditionToStayTrue(for: MermaidWidthSettle.delay * 2) {
            body.layoutIfNeeded()
            return body.debugMermaidLayoutCountForTesting == 2
        }, "one layout once the width settles")
        #expect(diagram.debugNaturalSizeForTesting.width <= 380, "laid out for the settled width")
    }

    // MARK: - Mermaid at reading size

    /// Full screen opens a Mermaid diagram at the size inline shows it: whole
    /// when it fits, else shrunk only down to 0.9 and scrolled from its
    /// leading top corner. A pinch still shows the whole drawing.
    @Test(arguments: [
        // Fits: natural size, nothing to scroll.
        (natural: CGSize(width: 300, height: 200), scale: 1.0, scrollsX: false, scrollsY: false),
        // A little wider: shrinks to fit the width.
        (natural: CGSize(width: 420, height: 200), scale: 390.0 / 420.0, scrollsX: false, scrollsY: false),
        // Much wider: 0.9, scrolling sideways.
        (natural: CGSize(width: 1_200, height: 400), scale: 0.9, scrollsX: true, scrollsY: false),
        // Taller than the screen: natural size, scrolling down from the top.
        (natural: CGSize(width: 300, height: 2_000), scale: 1.0, scrollsX: false, scrollsY: true),
    ] as [(natural: CGSize, scale: CGFloat, scrollsX: Bool, scrollsY: Bool)])
    func mermaidRestsAtReadingSizeFromTheLeadingTopCorner(
        fixture: (natural: CGSize, scale: CGFloat, scrollsX: Bool, scrollsY: Bool)
    ) {
        let (natural, scale, scrollsX, scrollsY) = fixture
        let hosted = makeDiagram(size: natural, readingSize: true)
        let scrollView = hosted.diagram.debugScrollViewForTesting

        #expect(abs(scrollView.zoomScale - scale) < 0.005)
        #expect((scrollView.contentSize.width > scrollView.bounds.width + 0.5) == scrollsX)
        #expect((scrollView.contentSize.height > scrollView.bounds.height + 0.5) == scrollsY)
        #expect(abs(scrollView.contentOffset.x + scrollView.adjustedContentInset.left) < 0.5)
        #expect(abs(scrollView.contentOffset.y + scrollView.adjustedContentInset.top) < 0.5)
        let overview = min(1, 390 / natural.width, 700 / natural.height)
        #expect(abs(scrollView.minimumZoomScale - overview) < 0.005, "a pinch shows the whole diagram")
        #expect(scrollView.maximumZoomScale > scale)
    }

    @Test func mermaidDoubleTapTogglesReadingSizeAndTheWholeDiagram() {
        let hosted = makeDiagram(size: CGSize(width: 1_200, height: 400), readingSize: true)
        let scrollView = hosted.diagram.debugScrollViewForTesting
        #expect(abs(scrollView.zoomScale - 0.9) < 0.005)

        hosted.diagram.debugToggleZoomForTesting(at: CGPoint(x: 600, y: 200))
        #expect(abs(scrollView.zoomScale - 390.0 / 1_200.0) < 0.005, "zooms out to the whole diagram")
        hosted.diagram.setNeedsLayout()
        hosted.diagram.layoutIfNeeded()
        #expect(abs(scrollView.zoomScale - 390.0 / 1_200.0) < 0.005, "a layout keeps the reader's zoom")

        hosted.diagram.debugToggleZoomForTesting(at: CGPoint(x: 600, y: 200))
        #expect(abs(scrollView.zoomScale - 0.9) < 0.005, "back to reading size")
    }

    @Test func mermaidThatFitsTheScreenDoubleTapsIn() {
        let hosted = makeDiagram(size: CGSize(width: 300, height: 200), readingSize: true)
        let scrollView = hosted.diagram.debugScrollViewForTesting

        hosted.diagram.debugToggleZoomForTesting(at: CGPoint(x: 150, y: 100))
        #expect(scrollView.zoomScale > 1.5)
        hosted.diagram.debugToggleZoomForTesting(at: CGPoint(x: 150, y: 100))
        #expect(abs(scrollView.zoomScale - 1) < 0.005)
    }

    /// The full-screen body opens every Mermaid diagram by the inline rule.
    @Test func fullScreenMermaidOpensAtTheInlineReadingScale() throws {
        let body = NativeFullScreenRenderedDocumentBody(
            content: .mermaid("""
            sequenceDiagram
                participant A as Agent
                participant S as Oppi server
                participant P as Your iPhone / iPad / Mac app
                participant W as Watch companion
                participant C as Cloud relay service
                A->>S: oppi render note.md --width phone
                S->>W: forward the request to every paired companion
                W->>C: upload the rendered pages for safekeeping
                C->>P: notify the app that the pages are ready
            """),
            themeID: .dark,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil
        )
        body.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        body.layoutIfNeeded()
        let diagram = try #require(timelineFirstView(ofType: ZoomableGraphicalView.self, in: body))
        diagram.layoutIfNeeded()
        let natural = diagram.debugNaturalSizeForTesting
        try #require(natural.width > 390 / 0.9, "the fixture must be too wide to fit at 0.9")

        #expect(abs(diagram.debugZoomScaleForTesting - 0.9) < 0.005)
        #expect(diagram.debugZoomScaleForTesting > diagram.debugFitScaleForTesting + 0.05)
    }

    @Test func diagramUsesDoubleTapNotSingleTapForZoom() {
        let hosted = makeDiagram()

        #expect(hosted.diagram.debugDoubleTapRecognizerCountForTesting == 1)
        #expect(hosted.diagram.debugSingleTapRecognizerCountForTesting == 0)
    }

    // MARK: - Fullscreen image and SVG

    @Test func fullscreenImageDoubleTapZoomsInThenBackToFit() throws {
        let controller = FullScreenImageViewController(image: makeTestImage())
        let hosted = try attachFullscreenViewer(controller)

        #expect(doubleTapRecognizerCount(on: hosted.scrollView) == 1)
        #expect(abs(hosted.scrollView.zoomScale - 1.0) < 0.01)

        controller.debugToggleZoomForTesting(at: CGPoint(x: 80, y: 60))
        #expect(hosted.scrollView.zoomScale > 1.2)

        controller.debugToggleZoomForTesting(at: CGPoint(x: 80, y: 60))
        #expect(abs(hosted.scrollView.zoomScale - 1.0) < 0.02)
    }

    @Test func fullscreenSVGDoubleTapZoomsInThenBackToFit() throws {
        let controller = FullScreenImageDataPreviewViewController(
            data: Self.svgData,
            mimeType: "image/svg+xml",
            title: "Preview"
        )
        let hosted = try attachFullscreenViewer(controller)

        #expect(doubleTapRecognizerCount(on: hosted.scrollView) == 1)
        #expect(abs(hosted.scrollView.zoomScale - 1.0) < 0.01)

        controller.debugToggleZoomForTesting(at: CGPoint(x: 80, y: 60))
        #expect(hosted.scrollView.zoomScale > 1.2)

        controller.debugToggleZoomForTesting(at: CGPoint(x: 80, y: 60))
        #expect(abs(hosted.scrollView.zoomScale - 1.0) < 0.02)
    }

    @Test func focusedLatexSupportsPinchPanAndDoubleTapZoom() throws {
        let controller = FullScreenCodeViewController.makeHarnessController(
            content: .latex(
                content: #"\int_0^1 x^2 \, dx = \frac{1}{3}"#,
                filePath: nil
            ),
            reviewCommentSelectionContext: nil
        )
        let hosted = try attachFullscreenViewer(controller)
        let body = try #require(
            timelineFirstView(ofType: NativeFullScreenRenderedDocumentBody.self, in: controller.view)
        )
        let fit = hosted.scrollView.minimumZoomScale

        #expect(hosted.scrollView.pinchGestureRecognizer?.isEnabled == true)
        #expect(hosted.scrollView.panGestureRecognizer.isEnabled)
        #expect(hosted.scrollView.maximumZoomScale > hosted.scrollView.minimumZoomScale)
        #expect(hosted.scrollView.delegate === body)
        #expect(body.viewForZooming(in: hosted.scrollView) != nil)
        #expect(doubleTapRecognizerCount(on: hosted.scrollView) == 1)

        body.debugToggleLatexZoomForTesting(at: CGPoint(x: 80, y: 60))
        #expect(hosted.scrollView.zoomScale > fit + 0.05)

        body.debugToggleLatexZoomForTesting(at: CGPoint(x: 80, y: 60))
        #expect(abs(hosted.scrollView.zoomScale - fit) < 0.02)
    }

    @Test func latexTextSizeLaysFormulasOutLargerAtFitZoom() throws {
        FullScreenReaderPreferencesStore.shared.resetPreferences(for: .renderedDocument)
        defer { FullScreenReaderPreferencesStore.shared.resetPreferences(for: .renderedDocument) }
        let controller = FullScreenCodeViewController.makeHarnessController(
            content: .latex(
                content: #"\int_0^1 x^2 \, dx = \frac{1}{3}"#,
                filePath: nil
            ),
            reviewCommentSelectionContext: nil
        )
        let hosted = try attachFullscreenViewer(controller)
        let body = try #require(
            timelineFirstView(ofType: NativeFullScreenRenderedDocumentBody.self, in: controller.view)
        )
        let fit = hosted.scrollView.minimumZoomScale
        let heightBefore = hosted.scrollView.contentSize.height
        body.debugToggleLatexZoomForTesting(at: CGPoint(x: 80, y: 60))
        #expect(hosted.scrollView.zoomScale > fit + 0.05)

        controller.setReaderTextScaleForTesting(FullScreenReaderPreferences.maximumTextScale)
        controller.view.layoutIfNeeded()

        // A new text size starts over, as a freshly opened formula would: at fit
        // zoom, still zoomable by one double tap, with larger formulas.
        let scrollView = try #require(
            timelineAllViews(in: controller.view)
                .compactMap { $0 as? UIScrollView }
                .first { $0.maximumZoomScale > 1 }
        )
        #expect(abs(scrollView.zoomScale - fit) < 0.02)
        #expect(doubleTapRecognizerCount(on: scrollView) == 1)
        #expect(scrollView.contentSize.height > heightBefore + 1)
    }

    // MARK: - Fixtures

    private struct HostedDiagram {
        let host: UIView
        let diagram: ZoomableGraphicalView
    }

    private struct HostedViewer {
        let window: UIWindow
        let scrollView: UIScrollView
    }

    private func makeDiagram(
        size: CGSize = CGSize(width: 1_200, height: 400),
        readingSize: Bool = false
    ) -> HostedDiagram {
        let animationsWereEnabled = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(animationsWereEnabled) }

        let diagram = ZoomableGraphicalView(size: size) { _, _ in }
        if readingSize {
            diagram.restingScale = MermaidInlinePresentation.readingScale(availableWidth:naturalWidth:)
        }
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        diagram.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(diagram)
        NSLayoutConstraint.activate([
            diagram.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            diagram.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            diagram.topAnchor.constraint(equalTo: host.topAnchor),
            diagram.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        host.setNeedsLayout()
        host.layoutIfNeeded()
        return HostedDiagram(host: host, diagram: diagram)
    }

    private func attachFullscreenViewer(_ controller: UIViewController) throws -> HostedViewer {
        let animationsWereEnabled = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(animationsWereEnabled) }

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let scrollView = try #require(
            timelineAllViews(in: controller.view)
                .compactMap { $0 as? UIScrollView }
                .first { $0.maximumZoomScale > 1 }
        )
        return HostedViewer(window: window, scrollView: scrollView)
    }

    private func doubleTapRecognizerCount(on view: UIView) -> Int {
        (view.gestureRecognizers ?? []).compactMap { $0 as? UITapGestureRecognizer }
            .filter { $0.numberOfTapsRequired == 2 }
            .count
    }

    private func makeTestImage() -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 120))
        return renderer.image { context in
            UIColor.darkGray.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
        }
    }

    private static let svgData = Data("""
    <svg xmlns="http://www.w3.org/2000/svg" width="320" height="180">
      <rect width="320" height="180" fill="#111827"/>
    </svg>
    """.utf8)
}
