import Testing
import UIKit
import WebKit
@testable import Oppi

@Suite("Full-screen markdown async rendering")
struct FullScreenMarkdownAsyncRenderTests {
    /// Regression: the full-screen markdown reader renders LaTeX (and Mermaid)
    /// blocks synchronously so self-sizing cells measure their final height on
    /// the first layout pass. Previously the async formula settlement called
    /// `forceInvalidateEnclosingCollectionViewLayout`, which — inside the
    /// reader's plain collection view — invalidated layout with no viewport
    /// anchor, re-estimated off-screen cells at the 44pt placeholder height,
    /// and visibly jumped the scroll position while reading near a formula.
    @MainActor
    @Test("reader LaTeX settlement must not shift scroll offset or content size")
    func staticReaderLatexSettlementKeepsScrollStable() async throws {
        let before = (0..<3).map { "Filler prose before the formula, paragraph \($0), long enough to build scroll height." }
            .joined(separator: "\n\n")
        let after = (0..<30).map { "Filler prose after the formula, paragraph \($0), long enough to build scroll height." }
            .joined(separator: "\n\n")
        let formula = #"""
        $$
        \begin{bmatrix}1\\2\\3\\4\end{bmatrix}
        $$
        """#
        let content = "# Orchestration\n\n\(before)\n\n\(formula)\n\n\(after)"

        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        body.layoutIfNeeded()
        let collectionView = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collectionView.layoutIfNeeded()
        await drainMarkdownHeightFlush()
        body.layoutIfNeeded()
        collectionView.layoutIfNeeded()

        // The formula cell sits near the top of the document, so it is on
        // screen from the initial layout pass.
        let latexView = timelineFirstView(ofType: NativeLatexBlockView.self, in: collectionView)
        let formulaView = try #require(
            latexView,
            "formula cell was not instantiated at initial layout"
        )

        // Core assertion: the reader renders LaTeX synchronously, so the
        // formula is fully settled at first self-sizing. An async render
        // (.live) would leave the placeholder code block here and resize the
        // cell later — the source of the reader's scroll jumps.
        #expect(
            formulaView.accessibilityIdentifier == "latex.formula.open",
            "LaTeX block was not rendered synchronously in the full-screen reader"
        )

        // Behavioral guard: after draining any pending async settlement, the
        // viewport must not have moved and the document must not have resized.
        let offsetBefore = collectionView.contentOffset.y
        let contentSizeBefore = collectionView.contentSize.height
        try await Task.sleep(for: .milliseconds(600))
        body.layoutIfNeeded()
        collectionView.layoutIfNeeded()

        #expect(
            abs(collectionView.contentOffset.y - offsetBefore) < 1,
            "scroll offset jumped after LaTeX settlement: \(offsetBefore) -> \(collectionView.contentOffset.y)"
        )
        #expect(
            abs(collectionView.contentSize.height - contentSizeBefore) < 1,
            "content size changed after LaTeX settlement: \(contentSizeBefore) -> \(collectionView.contentSize.height)"
        )

        // Cell reuse: scroll the formula off screen and back. The reused cell
        // must re-settle synchronously (render cache hit, no async resize),
        // otherwise every re-entry into the LaTeX region repeats the jump.
        collectionView.contentOffset.y = max(
            -collectionView.adjustedContentInset.top,
            collectionView.contentSize.height
                - collectionView.bounds.height
                + collectionView.adjustedContentInset.bottom
        )
        collectionView.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        collectionView.contentOffset.y = -collectionView.adjustedContentInset.top
        collectionView.layoutIfNeeded()

        let reusedLatexView = try #require(
            timelineFirstView(ofType: NativeLatexBlockView.self, in: collectionView),
            "formula cell was not re-created after scrolling back"
        )
        #expect(
            reusedLatexView.accessibilityIdentifier == "latex.formula.open",
            "reused LaTeX cell did not settle synchronously after scrolling back"
        )
        #expect(
            abs(collectionView.contentOffset.y - (-collectionView.adjustedContentInset.top)) < 1,
            "scroll offset jumped after formula cell reuse"
        )
    }

    /// Mermaid blocks share the reader's synchronous height-changing render
    /// path with LaTeX; pin the same settlement contract for diagrams.
    @MainActor
    @Test("reader Mermaid diagram must render synchronously")
    func staticReaderMermaidSettlementIsSynchronous() async throws {
        let after = (0..<6).map { "Prose after the diagram, paragraph \($0)." }
            .joined(separator: "\n\n")
        let content = """
        # Diagrams

        ```mermaid
        graph TD
        A-->B
        ```

        \(after)
        """

        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        body.layoutIfNeeded()
        let collectionView = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collectionView.layoutIfNeeded()
        await drainMarkdownHeightFlush()
        body.layoutIfNeeded()
        collectionView.layoutIfNeeded()

        let mermaidView = try #require(
            timelineFirstView(ofType: NativeMermaidBlockView.self, in: collectionView),
            "diagram cell was not instantiated at initial layout"
        )
        let diagramImageView = try #require(
            timelineAllImageViews(in: mermaidView).first(where: { !$0.isHidden }),
            "diagram image view was not visible after synchronous render"
        )
        #expect(
            diagramImageView.image != nil,
            "Mermaid diagram was not rendered synchronously in the full-screen reader"
        )

        // Behavioral guard: draining the runloop must not resize the document.
        let contentSizeBefore = collectionView.contentSize.height
        let offsetBefore = collectionView.contentOffset.y
        try await Task.sleep(for: .milliseconds(600))
        body.layoutIfNeeded()
        collectionView.layoutIfNeeded()
        #expect(
            abs(collectionView.contentSize.height - contentSizeBefore) < 1,
            "content size changed after Mermaid settlement: \(contentSizeBefore) -> \(collectionView.contentSize.height)"
        )
        #expect(
            abs(collectionView.contentOffset.y - offsetBefore) < 1,
            "scroll offset jumped after Mermaid settlement"
        )

        // Shared park/reuse guard: scroll the diagram off screen and back.
        // The segment views must survive leave-and-return whether the cell was
        // recycled (park host reinstall) or kept alive by UIKit (no dequeue).
        collectionView.contentOffset.y = max(
            -collectionView.adjustedContentInset.top,
            collectionView.contentSize.height
                - collectionView.bounds.height
                + collectionView.adjustedContentInset.bottom
        )
        collectionView.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        collectionView.contentOffset.y = -collectionView.adjustedContentInset.top
        collectionView.layoutIfNeeded()

        let reusedMermaidView = try #require(
            timelineFirstView(ofType: NativeMermaidBlockView.self, in: collectionView),
            "diagram view did not survive scrolling away and back"
        )
        let reusedDiagramImage = try #require(
            timelineAllImageViews(in: reusedMermaidView).first(where: { !$0.isHidden }),
            "reused diagram image view was not visible after scrolling back"
        )
        #expect(
            reusedDiagramImage.image != nil,
            "reused Mermaid diagram did not stay rendered after scrolling back"
        )
    }

    /// Regression: embedded rendered visuals must be able to drill down from
    /// the already-presented Markdown reader without replacing or rebuilding it.
    @MainActor
    @Test("reader Mermaid and LaTeX taps open one focused preview and preserve position")
    func readerVisualTapsOpenFocusedPreviewWithoutStacking() async throws {
        let animationsWereEnabled = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(animationsWereEnabled) }

        let before = (0..<2)
            .map { "Reader-position filler paragraph \($0), long enough to offset the visual blocks." }
            .joined(separator: "\n\n")
        let after = (0..<24)
            .map { "Trailing filler paragraph \($0), long enough to keep the document scrollable." }
            .joined(separator: "\n\n")
        let content = """
        # Visual previews

        \(before)

        ```mermaid
        graph TD
        A-->B
        ```

        $$
        \\int_0^1 x^2 \\, dx = \\frac{1}{3}
        $$

        \(after)
        """
        let fixture = makeWindowedReader(content: content)
        defer { fixture.window.isHidden = true }

        let collectionView = try #require(
            timelineFirstView(ofType: UICollectionView.self, in: fixture.reader.view)
        )
        collectionView.layoutIfNeeded()
        let readingOffset = min(
            280,
            max(
                -collectionView.adjustedContentInset.top,
                collectionView.contentSize.height
                    - collectionView.bounds.height
                    + collectionView.adjustedContentInset.bottom
            )
        )
        collectionView.setContentOffset(
            CGPoint(x: collectionView.contentOffset.x, y: readingOffset),
            animated: false
        )
        collectionView.layoutIfNeeded()
        let preservedReadingOffset = collectionView.contentOffset.y

        let mermaid = try #require(
            timelineFirstView(ofType: NativeMermaidBlockView.self, in: fixture.reader.view)
        )
        #expect(
            UIApplication.shared.sendAction(
                NSSelectorFromString("handleTap"),
                to: mermaid,
                from: nil,
                for: nil
            )
        )
        let mermaidPreview = try #require(
            fixture.reader.presentedViewController as? FullScreenCodeViewController,
            "Mermaid tap from the full-screen Markdown reader did not open a focused preview"
        )
        mermaidPreview.loadViewIfNeeded()
        let mermaidAppeared = await waitForTimelineCondition(timeoutMs: 500) { @MainActor in
            mermaidPreview.view.window != nil && mermaidPreview.transitionCoordinator == nil
        }
        #expect(mermaidAppeared)

        // Replaying the source action while the focused viewer is already open
        // must not grow another modal layer.
        _ = UIApplication.shared.sendAction(
            NSSelectorFromString("handleTap"),
            to: mermaid,
            from: nil,
            for: nil
        )
        #expect(mermaidPreview.presentedViewController == nil)
        fixture.reader.dismiss(animated: false)
        let mermaidDismissed = await waitForTimelineCondition(timeoutMs: 500) { @MainActor in
            fixture.reader.presentedViewController == nil
        }
        #expect(mermaidDismissed)
        #expect(abs(collectionView.contentOffset.y - preservedReadingOffset) < 1)

        let latex = try #require(
            timelineFirstView(ofType: NativeLatexBlockView.self, in: fixture.reader.view)
        )
        #expect(
            UIApplication.shared.sendAction(
                NSSelectorFromString("handleTap"),
                to: latex,
                from: nil,
                for: nil
            )
        )
        let latexPreview = try #require(
            fixture.reader.presentedViewController as? FullScreenCodeViewController,
            "LaTeX tap from the full-screen Markdown reader did not open a focused preview"
        )
        #expect(latexPreview !== mermaidPreview)
        latexPreview.loadViewIfNeeded()
        let latexAppeared = await waitForTimelineCondition(timeoutMs: 500) { @MainActor in
            latexPreview.view.window != nil && latexPreview.transitionCoordinator == nil
        }
        #expect(latexAppeared)
        fixture.reader.dismiss(animated: false)
        let latexDismissed = await waitForTimelineCondition(timeoutMs: 500) { @MainActor in
            fixture.reader.presentedViewController == nil
        }
        #expect(latexDismissed)
        #expect(abs(collectionView.contentOffset.y - preservedReadingOffset) < 1)
    }

    @MainActor
    @Test("image inspection derives MIME from bytes without a usable extension")
    func imageInspectionDerivesMimeTypeFromBytes() throws {
        let gif = try #require(Data(
            base64Encoded: "R0lGODlhAgACAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQACgAAACwAAAAAAgACAAAIBgABCAQQEAAh+QQBCgABACwAAAAAAgACAIEAAP8AAAAAAAAAAAAIBgABCAQQEAA7"
        ))
        let webP = try #require(Data(
            base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA"
        ))
        let png = try #require(makePreviewTestImage().pngData())

        #expect(ImageMediaInspector.inspect(data: gif, mimeType: nil).normalizedMimeType == "image/gif")
        #expect(ImageMediaInspector.inspect(data: gif, mimeType: nil).isAnimated)
        #expect(!ImageMediaInspector.inspect(data: gif, mimeType: nil).prefersWebRenderer)
        #expect(ImageMediaInspector.inspect(data: webP, mimeType: nil).normalizedMimeType == "image/webp")
        #expect(
            ImageMediaInspector.inspect(data: png, mimeType: "image/gif").normalizedMimeType == "image/png",
            "PNG/APNG bytes must override a stale extension-derived GIF hint"
        )
    }

    @MainActor
    @Test("reader image taps route raster, animated, and SVG previews", .timeLimit(.minutes(1)))
    func readerImageTapsRouteToZoomablePreviewFamilies() async throws {
        let raster = try #require(makePreviewTestImage().pngData())
        let animated = try #require(Data(
            base64Encoded: "R0lGODlhAgACAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQACgAAACwAAAAAAgACAAAIBgABCAQQEAAh+QQBCgABACwAAAAAAgACAIEAAP8AAAAAAAAAAAAIBgABCAQQEAA7"
        ))
        let svg = Data("""
        <svg xmlns="http://www.w3.org/2000/svg" width="320" height="180">
          <rect width="320" height="180" fill="#111827"/>
        </svg>
        """.utf8)
        let cases: [(path: String, data: Data, expectedMimeType: String?)] = [
            ("preview.png", raster, nil),
            ("preview-without-extension", animated, "image/gif"),
            ("preview.svg", svg, "image/svg+xml"),
        ]

        let animationsWereEnabled = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(animationsWereEnabled) }

        for previewCase in cases {
            let fixture = makeWindowedReader(
                content: "# Image preview\n\n![Visual](\(previewCase.path))",
                workspaceFiles: [previewCase.path: previewCase.data]
            )
            let imageView = try #require(
                timelineFirstView(ofType: NativeMarkdownImageView.self, in: fixture.reader.view)
            )
            let loaded: Bool
            if previewCase.expectedMimeType == "image/svg+xml" {
                loaded = await waitForMarkdownSVGShown(imageView, layingOut: fixture.reader.view)
                    && imageView.debugWebRendererSettledForTesting
            } else {
                loaded = await waitForMainActorCondition(timeout: .seconds(10)) {
                    fixture.reader.view.layoutIfNeeded()
                    return imageView.debugHasRasterPreviewForTesting
                }
            }
            #expect(loaded, "\(previewCase.path) did not settle into its tappable Markdown image renderer")

            if previewCase.expectedMimeType == "image/svg+xml" {
                #expect(imageView.debugDataPreviewMimeTypeForTesting == previewCase.expectedMimeType)
                let renderer = try #require(imageView.debugWebRendererForTesting)
                #expect(
                    await webImageElementDecoded(renderer),
                    "\(previewCase.path) finished navigation but WebKit did not decode the image element"
                )
                let tapTarget = try #require(imageView.debugDataPreviewTapTargetForTesting)
                tapTarget.sendActions(for: .touchUpInside)
            } else {
                if previewCase.expectedMimeType == "image/gif" {
                    #expect(imageView.debugDataPreviewMimeTypeForTesting == "image/gif")
                    #expect(imageView.debugWebRendererForTesting == nil)
                }
                imageView.debugOpenRasterPreviewForTesting()
            }

            let opened = await waitForTimelineCondition(timeoutMs: 500) { @MainActor in
                presentedController(in: fixture.reader) is UINavigationController
            }
            #expect(opened, "\(previewCase.path) tap did not open image preview chrome")
            let navigation = try #require(
                presentedController(in: fixture.reader) as? UINavigationController
            )
            if previewCase.expectedMimeType != nil {
                #expect(navigation.viewControllers.first is FullScreenImageDataPreviewViewController)
            } else {
                #expect(navigation.viewControllers.first is FullScreenImageViewController)
            }

            navigation.loadViewIfNeeded()
            _ = await waitForTimelineCondition(timeoutMs: 500) { @MainActor in
                navigation.view.window != nil && navigation.transitionCoordinator == nil
            }
            navigation.presentingViewController?.dismiss(animated: false)
            _ = await waitForTimelineCondition(timeoutMs: 500) { @MainActor in
                presentedController(in: fixture.reader) == nil
            }
            fixture.window.isHidden = true
        }
    }

    @MainActor
    @Test("extensionless session GIF keeps byte-detected MIME on cache hit")
    func extensionlessSessionAnimatedImageKeepsMimeTypeOnCacheHit() async throws {
        let animated = try #require(Data(
            base64Encoded: "R0lGODlhAgACAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQACgAAACwAAAAAAgACAAAIBgABCAQQEAAh+QQBCgABACwAAAAAAgACAIEAAP8AAAAAAAAAAAAIBgABCAQQEAA7"
        ))
        let sessionID = "session-\(UUID().uuidString)"
        let url = try #require(SessionFileURL.make(
            workspaceID: "workspace-visual-preview",
            sessionID: sessionID,
            filePath: "generated/animation"
        ))
        let host = UIViewController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        var fetchCount = 0
        // Counts reads that returned bytes: a shown copy is asked about again, and answered 304.
        let fetch: NativeMarkdownImageView.FetchSessionFile = { _, _, path, held in
            let read = testFileRead(animated, at: path, holding: held)
            if case .modified = read { fetchCount += 1 }
            return read
        }

        let first = makeWindowedMarkdownImageView(in: host.view)
        first.apply(
            url: url,
            alt: "Animated preview",
            fetchWorkspaceFile: nil,
            fetchSessionFile: fetch
        )
        let firstSettled = await waitForTimelineCondition(timeoutMs: 10_000) { @MainActor in
            host.view.layoutIfNeeded()
            return first.debugHasRasterPreviewForTesting
                && first.debugDataPreviewMimeTypeForTesting == "image/gif"
        }
        #expect(firstSettled)
        #expect(first.debugWebRendererForTesting == nil)
        #expect(fetchCount == 1)

        first.removeFromSuperview()
        let cached = makeWindowedMarkdownImageView(in: host.view)
        cached.apply(
            url: url,
            alt: "Animated preview",
            fetchWorkspaceFile: nil,
            fetchSessionFile: fetch
        )
        let cacheHitSettled = await waitForTimelineCondition(timeoutMs: 10_000) { @MainActor in
            host.view.layoutIfNeeded()
            return cached.debugHasRasterPreviewForTesting
                && cached.debugDataPreviewMimeTypeForTesting == "image/gif"
        }
        #expect(cacheHitSettled)
        #expect(fetchCount == 1, "Cache hit unexpectedly fetched the session image again")
        #expect(cached.debugWebRendererForTesting == nil)

        cached.debugOpenRasterPreviewForTesting()
        let opened = await waitForTimelineCondition(timeoutMs: 500) { @MainActor in
            host.presentedViewController is UINavigationController
        }
        #expect(opened, "The animated image tap did not open focused preview chrome")
        let navigation = try #require(host.presentedViewController as? UINavigationController)
        #expect(navigation.viewControllers.first is FullScreenImageDataPreviewViewController)
        host.dismiss(animated: false)
    }

    /// Regression: entering a Mermaid cell can schedule a layout pass while a
    /// streaming reader is still following the tail. If the user starts an
    /// upward drag at the bottom before that queued follow executes, the queued
    /// block must yield to the user's new viewport instead of snapping back.
    @MainActor
    @Test("queued tail follow must not override an upward scroll near Mermaid")
    func queuedTailFollowYieldsToUpwardScroll() async {
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        scrollView.contentSize = CGSize(width: 390, height: 4_000)
        let bottomY = scrollView.contentSize.height - scrollView.bounds.height
        scrollView.contentOffset.y = bottomY

        let coordinator = TailFollowScrollCoordinator(
            scrollView: scrollView,
            shouldAutoFollowTail: true,
            performLayout: {}
        )

        // Model the Mermaid cell's visible-height reconciliation queuing a
        // follow from a layout pass just before the upward drag takes control.
        coordinator.scheduleAutoFollowToBottomIfNeeded()
        coordinator.handleWillBeginDragging()
        // UIKit may report an initial didScroll while the finger is still
        // inside the near-bottom threshold. That must not re-arm following
        // before the upward drag has moved far enough to leave the threshold.
        coordinator.handleDidScroll(isUserDriven: true, isStreaming: true)
        let upwardY = bottomY - 240
        scrollView.contentOffset.y = upwardY

        // The queued block can run before UIKit delivers the next
        // user-driven didScroll callback, so drag-begin itself must revoke it.
        await drainMarkdownHeightFlush()

        #expect(
            abs(scrollView.contentOffset.y - upwardY) < 1,
            "queued tail follow snapped the upward scroll back to the bottom"
        )
        #expect(!coordinator.shouldAutoFollowTail)

        // Reaching the live tail and releasing should still opt back into the
        // normal streaming follow behavior.
        scrollView.contentOffset.y = bottomY
        coordinator.handleDidEndDragging(willDecelerate: false, isStreaming: true)
        #expect(coordinator.shouldAutoFollowTail)
    }

    @MainActor
    @Test("async graphical placeholders configure code-block accessibility")
    func asyncGraphicalPlaceholdersConfigureCodeBlockAccessibility() throws {
        let graphicalViews: [UIView] = [
            NativeMermaidBlockView(),
            NativeLatexBlockView(),
        ]

        for graphicalView in graphicalViews {
            let codeBlock = try #require(
                timelineFirstView(ofType: NativeCodeBlockView.self, in: graphicalView)
            )
            #expect(codeBlock.debugWrapButtonAccessibilityLabelForTesting == "Wrap code lines")
            #expect(codeBlock.debugWrapButtonAccessibilityValueForTesting == "Off")
        }
    }

    @MainActor
    private func makeWindowedReader(
        content: String,
        workspaceFiles: [String: Data] = [:]
    ) -> (window: UIWindow, reader: FullScreenCodeViewController) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first else {
            fatalError("Missing UIWindowScene for FullScreenMarkdownAsyncRenderTests")
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let resourceAccess: MarkdownResourceAccess = workspaceFiles.isEmpty ? .empty : MarkdownResourceAccess(
            identity: .init(
                workspaceID: "workspace-visual-preview",
                serverBaseURL: URL(string: "https://example.com/api")!
            ),
            fetchWorkspaceFile: served { _, path in
                guard let data = workspaceFiles[path] else {
                    throw CocoaError(.fileNoSuchFile)
                }
                return data
            }
        )
        let reader = FullScreenCodeViewController(
            content: .markdown(
                content: content,
                filePath: "preview.md",
                resourceAccess: resourceAccess
            )
        )
        window.rootViewController = reader
        window.makeKeyAndVisible()
        reader.loadViewIfNeeded()
        reader.view.frame = window.bounds
        reader.view.layoutIfNeeded()
        return (window, reader)
    }

    @MainActor
    private func presentedController(in root: UIViewController) -> UIViewController? {
        if let presented = root.presentedViewController {
            return presented
        }
        for child in root.children {
            if let presented = presentedController(in: child) {
                return presented
            }
        }
        return nil
    }

    @MainActor
    private func makeWindowedMarkdownImageView(in host: UIView) -> NativeMarkdownImageView {
        let view = NativeMarkdownImageView()
        view.frame = CGRect(x: 20, y: 100, width: 350, height: 220)
        host.addSubview(view)
        host.layoutIfNeeded()
        return view
    }

    @MainActor
    private func webImageElementDecoded(_ webView: WKWebView) async -> Bool {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(
                "document.images.length === 1 && document.images[0].complete && document.images[0].naturalWidth > 0 && document.images[0].naturalHeight > 0"
            ) { value, error in
                continuation.resume(returning: error == nil && (value as? Bool) == true)
            }
        }
    }

    @MainActor
    private func makePreviewTestImage() -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 100))
        return renderer.image { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
        }
    }

    @MainActor
    @Test("cancelling the parent render task cancels the detached build")
    func cancellingParentRenderTaskCancelsDetachedBuild() async {
        let probe = DetachedCancellationProbe()

        let parent = Task { @MainActor in
            let _: Void? = await withCancellableDetachedTask(priority: .userInitiated) {
                await probe.markStarted()
                for _ in 0..<25 where !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                if Task.isCancelled {
                    await probe.markCancelled()
                }
                return nil
            }
        }

        await probe.waitUntilStarted()
        parent.cancel()
        _ = await parent.value

        #expect(await probe.wasCancelled)
    }
}

@Suite("Full-screen markdown code-block wrap height")
@MainActor
struct FullScreenMarkdownCodeBlockWrapHeightTests {
    @Test("wrap grows the code item, moves following content, and does not force-invalidate")
    func wrapGrowsCodeItemAndFollowingContentThenUnwrapShrinks() async throws {
        let longCommand = """
        ./scripts/sim-pool.sh run -- xcodebuild -project Oppi.xcodeproj -scheme OppiUnitTests test -only-testing:OppiTests/FullScreenMarkdownCodeBlockWrapHeightTests/wrapGrowsCodeItemAndFollowingContentThenUnwrapShrinks
        """.trimmingCharacters(in: .whitespacesAndNewlines)
        let content = """
        # Reader wrap

        ```bash
        \(longCommand)
        ```

        Following prose must reflow when the fenced command wraps or unwraps.
        """

        let fixture = try await makeReaderFixture(content: content)
        defer { fixture.tearDown() }

        let codeItem = try #require(fixture.body.debugRenderedSegmentsForTesting.firstIndex {
            if case .codeBlock = $0 { return true }
            return false
        })
        let followingItem = codeItem + 1
        #expect(fixture.body.debugRenderedSegmentCountForTesting > followingItem)

        let codeIndexPath = IndexPath(item: codeItem, section: 0)
        let followingIndexPath = IndexPath(item: followingItem, section: 0)
        let unwrappedReserved = try #require(fixture.body.debugReservedHeightForTesting(codeItem))
        let unwrappedLayoutHeight = try #require(
            fixture.collectionView.layoutAttributesForItem(at: codeIndexPath)?.frame.height
        )
        let unwrappedFollowingMinY = try #require(
            fixture.collectionView.layoutAttributesForItem(at: followingIndexPath)?.frame.minY
        )

        var forcedInvalidationCount = 0
        ToolTimelineRowPresentationHelpers.forcedEnclosingLayoutInvalidationHookForTesting = { target in
            if target === fixture.collectionView {
                forcedInvalidationCount += 1
            }
        }

        let wrapButton = try #require(wrapControl(in: fixture.body))
        wrapButton.sendActions(for: .touchUpInside)
        await drainMarkdownHeightFlush()
        fixture.body.debugLayoutVisibleMarkdownCellsForTesting()

        let wrappedReserved = try #require(fixture.body.debugReservedHeightForTesting(codeItem))
        let wrappedLayoutHeight = try #require(
            fixture.collectionView.layoutAttributesForItem(at: codeIndexPath)?.frame.height
        )
        let wrappedFollowingMinY = try #require(
            fixture.collectionView.layoutAttributesForItem(at: followingIndexPath)?.frame.minY
        )
        let codeTextView = try #require(codeBlockTextView(in: fixture.body))
        codeTextView.layoutManager.ensureLayout(for: codeTextView.textContainer)
        let usedRect = codeTextView.layoutManager.usedRect(for: codeTextView.textContainer)
        let usedHeight = ceil(usedRect.height)
        let usedInCollection = codeTextView.convert(usedRect, to: fixture.collectionView)
        let wrappedItemFrame = try #require(
            fixture.collectionView.layoutAttributesForItem(at: codeIndexPath)?.frame
        )

        #expect(
            wrappedReserved > unwrappedReserved + 8,
            "reserved height did not grow after wrap (\(unwrappedReserved) -> \(wrappedReserved))"
        )
        #expect(
            wrappedLayoutHeight > unwrappedLayoutHeight + 8,
            "layout height did not grow after wrap (\(unwrappedLayoutHeight) -> \(wrappedLayoutHeight))"
        )
        #expect(
            wrappedFollowingMinY > unwrappedFollowingMinY + 8,
            "following item did not move down after wrap (\(unwrappedFollowingMinY) -> \(wrappedFollowingMinY))"
        )
        #expect(
            codeTextView.bounds.height >= usedHeight - 1,
            "wrapped code text is clipped (bounds: \(codeTextView.bounds.height), used: \(usedHeight))"
        )
        #expect(
            usedInCollection.maxY <= wrappedItemFrame.maxY + 1,
            "wrapped code usedRect overflows the reader item (used maxY: \(usedInCollection.maxY), item maxY: \(wrappedItemFrame.maxY))"
        )
        #expect(
            forcedInvalidationCount == 0,
            "reader wrap must not call collectionView.invalidateLayout via the helper"
        )

        wrapButton.sendActions(for: .touchUpInside)
        await drainMarkdownHeightFlush()
        fixture.body.debugLayoutVisibleMarkdownCellsForTesting()

        let restoredReserved = try #require(fixture.body.debugReservedHeightForTesting(codeItem))
        let restoredLayoutHeight = try #require(
            fixture.collectionView.layoutAttributesForItem(at: codeIndexPath)?.frame.height
        )
        let restoredFollowingMinY = try #require(
            fixture.collectionView.layoutAttributesForItem(at: followingIndexPath)?.frame.minY
        )
        #expect(abs(restoredReserved - unwrappedReserved) < 1)
        #expect(abs(restoredLayoutHeight - unwrappedLayoutHeight) < 1)
        #expect(abs(restoredFollowingMinY - unwrappedFollowingMinY) < 1)
        #expect(forcedInvalidationCount == 0)
    }

    @Test("JSON pretty-wrap measures displayed pretty text and unwrap restores the original")
    func jsonPrettyWrapMeasuresDisplayedPrettyTextThenUnwrapRestoresOriginal() async throws {
        let compactJSON = #"{"ok":true,"data":{"timed_out":true,"items":[1,2,3,4,5,6,7,8]}}"#
        let content = """
        # JSON wrap

        ```json
        \(compactJSON)
        ```

        Trailing prose after the JSON fence.
        """

        let fixture = try await makeReaderFixture(content: content)
        defer { fixture.tearDown() }

        let codeItem = try #require(fixture.body.debugRenderedSegmentsForTesting.firstIndex {
            if case .codeBlock = $0 { return true }
            return false
        })
        let followingItem = codeItem + 1
        let codeIndexPath = IndexPath(item: codeItem, section: 0)
        let followingIndexPath = IndexPath(item: followingItem, section: 0)
        let unwrappedReserved = try #require(fixture.body.debugReservedHeightForTesting(codeItem))
        let unwrappedFollowingMinY = try #require(
            fixture.collectionView.layoutAttributesForItem(at: followingIndexPath)?.frame.minY
        )

        let wrapButton = try #require(wrapControl(in: fixture.body))
        wrapButton.sendActions(for: .touchUpInside)
        await drainMarkdownHeightFlush()
        fixture.body.debugLayoutVisibleMarkdownCellsForTesting()

        let codeTextView = try #require(codeBlockTextView(in: fixture.body))
        let displayed = codeTextView.attributedText?.string ?? codeTextView.text ?? ""
        #expect(displayed != compactJSON)
        #expect(displayed.contains("\n"))
        codeTextView.layoutManager.ensureLayout(for: codeTextView.textContainer)
        let usedHeight = ceil(codeTextView.layoutManager.usedRect(for: codeTextView.textContainer).height)
        let wrappedReserved = try #require(fixture.body.debugReservedHeightForTesting(codeItem))
        let wrappedLayoutHeight = try #require(
            fixture.collectionView.layoutAttributesForItem(at: codeIndexPath)?.frame.height
        )
        let wrappedFollowingMinY = try #require(
            fixture.collectionView.layoutAttributesForItem(at: followingIndexPath)?.frame.minY
        )
        #expect(wrappedReserved > unwrappedReserved + 8)
        #expect(wrappedLayoutHeight > unwrappedReserved + 8)
        #expect(wrappedFollowingMinY > unwrappedFollowingMinY + 8)
        #expect(codeTextView.bounds.height >= usedHeight - 1)

        wrapButton.sendActions(for: .touchUpInside)
        await drainMarkdownHeightFlush()
        fixture.body.debugLayoutVisibleMarkdownCellsForTesting()

        let restoredText = try #require(codeBlockTextView(in: fixture.body))
        let restoredDisplayed = restoredText.attributedText?.string ?? restoredText.text ?? ""
        #expect(restoredDisplayed == compactJSON)
        #expect(abs((fixture.body.debugReservedHeightForTesting(codeItem) ?? 0) - unwrappedReserved) < 1)
        #expect(
            abs(
                (fixture.collectionView.layoutAttributesForItem(at: followingIndexPath)?.frame.minY ?? 0)
                    - unwrappedFollowingMinY
            ) < 1
        )
    }

    @Test("wrap during interaction defers layout replacement until interaction ends")
    func wrapDuringInteractionDefersLayoutReplacement() async throws {
        let longCommand = String(repeating: "oppi-reader-wrap-command-", count: 12)
        let content = """
        # Interaction wrap

        ```bash
        \(longCommand)
        ```

        Following prose after the wrapped command.
        """

        let fixture = try await makeReaderFixture(content: content)
        defer {
            fixture.body.debugSetCollectionUserInteractingForTesting(nil)
            fixture.tearDown()
        }

        let codeItem = try #require(fixture.body.debugRenderedSegmentsForTesting.firstIndex {
            if case .codeBlock = $0 { return true }
            return false
        })
        let followingItem = codeItem + 1
        let codeIndexPath = IndexPath(item: codeItem, section: 0)
        let followingIndexPath = IndexPath(item: followingItem, section: 0)
        let unwrappedLayoutHeight = try #require(
            fixture.collectionView.layoutAttributesForItem(at: codeIndexPath)?.frame.height
        )
        let unwrappedFollowingMinY = try #require(
            fixture.collectionView.layoutAttributesForItem(at: followingIndexPath)?.frame.minY
        )

        fixture.body.debugSetCollectionUserInteractingForTesting(true)
        let wrapButton = try #require(wrapControl(in: fixture.body))
        wrapButton.sendActions(for: .touchUpInside)
        await drainMarkdownHeightFlush()
        fixture.body.debugLayoutVisibleMarkdownCellsForTesting()

        let interactingLayoutHeight = try #require(
            fixture.collectionView.layoutAttributesForItem(at: codeIndexPath)?.frame.height
        )
        let interactingFollowingMinY = try #require(
            fixture.collectionView.layoutAttributesForItem(at: followingIndexPath)?.frame.minY
        )
        #expect(abs(interactingLayoutHeight - unwrappedLayoutHeight) < 1)
        #expect(abs(interactingFollowingMinY - unwrappedFollowingMinY) < 1)
        #expect(fixture.body.debugNeedsLayoutReplaceAfterInteractionForTesting)
        #expect((fixture.body.debugReservedHeightForTesting(codeItem) ?? 0) > unwrappedLayoutHeight + 8)

        fixture.body.debugSetCollectionUserInteractingForTesting(false)
        fixture.body.setNeedsLayout()
        fixture.body.layoutIfNeeded()
        await drainMarkdownHeightFlush()
        fixture.body.debugLayoutVisibleMarkdownCellsForTesting()

        let appliedLayoutHeight = try #require(
            fixture.collectionView.layoutAttributesForItem(at: codeIndexPath)?.frame.height
        )
        let appliedFollowingMinY = try #require(
            fixture.collectionView.layoutAttributesForItem(at: followingIndexPath)?.frame.minY
        )
        #expect(appliedLayoutHeight > unwrappedLayoutHeight + 8)
        #expect(appliedFollowingMinY > unwrappedFollowingMinY + 8)
        #expect(!fixture.body.debugNeedsLayoutReplaceAfterInteractionForTesting)
    }

    @MainActor
    private struct ReaderFixture {
        let body: NativeFullScreenMarkdownBody
        let collectionView: UICollectionView
        let window: UIWindow

        func tearDown() {
            ToolTimelineRowPresentationHelpers.forcedEnclosingLayoutInvalidationHookForTesting = nil
            window.isHidden = true
        }
    }

    private func makeReaderFixture(content: String) async throws -> ReaderFixture {
        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        body.layoutIfNeeded()
        let collectionView = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collectionView.layoutIfNeeded()
        await drainMarkdownHeightFlush()
        body.debugLayoutVisibleMarkdownCellsForTesting()
        return ReaderFixture(body: body, collectionView: collectionView, window: window)
    }

    private func wrapControl(in root: UIView) -> UIButton? {
        timelineAllViews(in: root).compactMap { $0 as? UIButton }.first {
            $0.accessibilityIdentifier == "markdown.codeBlock.wrap"
        }
    }

    private func codeBlockTextView(in root: UIView) -> UITextView? {
        let codeBlock = timelineFirstView(ofType: NativeCodeBlockView.self, in: root)
        return codeBlock.flatMap { timelineAllTextViews(in: $0).first }
    }
}

private func drainMarkdownHeightFlush() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        DispatchQueue.main.async {
            continuation.resume()
        }
    }
}

private actor DetachedCancellationProbe {
    private var started = false
    private var cancelled = false
    private var startedContinuations: [CheckedContinuation<Void, Never>] = []

    var wasCancelled: Bool { cancelled }

    func markStarted() {
        started = true
        let continuations = startedContinuations
        startedContinuations.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
    }

    func markCancelled() {
        cancelled = true
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { continuation in
            startedContinuations.append(continuation)
        }
    }
}
