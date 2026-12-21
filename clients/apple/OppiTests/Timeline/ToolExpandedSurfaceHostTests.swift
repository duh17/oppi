import CryptoKit
import SwiftUI
import Testing
import UIKit
import WebKit
@testable import Oppi

@Suite("Tool expanded surface host")
@MainActor
struct ToolExpandedSurfaceHostTests {
    private func snapshotOutputDirectory(_ component: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("oppi-tool-expanded-surface-host-tests", isDirectory: true)
            .appendingPathComponent(component, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }





    @Test func readMediaAttachmentRejectsIncompleteBytesAndDoesNotCacheThem() async throws {
        let imageData = try #require(makeTallReadToolTestImage().jpegData(compressionQuality: 0.85))
        let truncatedData = Data(imageData.prefix(max(2, imageData.count / 3)))
        let attachmentID = "att-incomplete-image-\(UUID().uuidString)"
        let attachment = ToolPresentationBuilder.ToolMediaAttachment(
            kind: "image",
            id: attachmentID,
            mimeType: "image/jpeg",
            fileName: "incomplete.jpg",
            sizeBytes: imageData.count,
            sha256: sha256Hex(imageData),
            width: 80,
            height: 220
        )

        let firstCounter = FetchCounter()
        let firstPreview = NativeExpandedInlineImageView(maxPixelSize: 1_600)
        let firstContainer = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 900))
        firstPreview.translatesAutoresizingMaskIntoConstraints = false
        firstContainer.addSubview(firstPreview)
        NSLayoutConstraint.activate([
            firstPreview.leadingAnchor.constraint(equalTo: firstContainer.leadingAnchor),
            firstPreview.trailingAnchor.constraint(equalTo: firstContainer.trailingAnchor),
            firstPreview.topAnchor.constraint(equalTo: firstContainer.topAnchor),
        ])
        firstPreview.apply(
            attachment: attachment,
            fetcher: { attachmentId in
                #expect(attachmentId == attachmentID)
                await firstCounter.increment()
                return truncatedData
            }
        )

        let firstFetchAttempted = await waitForTimelineCondition(timeoutMs: 1_000) {
            await firstCounter.count == 1
        }
        #expect(firstFetchAttempted)
        try await Task.sleep(for: .milliseconds(120))
        firstContainer.setNeedsLayout()
        firstContainer.layoutIfNeeded()
        #expect(readMediaContentImageView(in: firstPreview) == nil)

        let secondCounter = FetchCounter()
        let secondPreview = NativeExpandedInlineImageView(maxPixelSize: 1_600)
        let secondContainer = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 900))
        secondPreview.translatesAutoresizingMaskIntoConstraints = false
        secondContainer.addSubview(secondPreview)
        NSLayoutConstraint.activate([
            secondPreview.leadingAnchor.constraint(equalTo: secondContainer.leadingAnchor),
            secondPreview.trailingAnchor.constraint(equalTo: secondContainer.trailingAnchor),
            secondPreview.topAnchor.constraint(equalTo: secondContainer.topAnchor),
        ])
        secondPreview.apply(
            attachment: attachment,
            fetcher: { attachmentId in
                #expect(attachmentId == attachmentID)
                await secondCounter.increment()
                return imageData
            }
        )

        let decoded = await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in
            secondContainer.setNeedsLayout()
            secondContainer.layoutIfNeeded()
            return readMediaContentImageView(in: secondPreview) != nil
        }
        #expect(decoded)
        #expect(await secondCounter.count == 1)
    }

    @Test func readMediaAttachmentImageFetchSurvivesPreviewRecreation() async throws {
        let imageData = try #require(makeTallReadToolTestImage().pngData())
        let fetchGate = AttachmentFetchGate(data: imageData)
        let attachment = ToolPresentationBuilder.ToolMediaAttachment(
            kind: "image",
            id: "att-recreated-preview-image",
            mimeType: "image/png",
            fileName: "recreated.png",
            sizeBytes: imageData.count,
            width: 80,
            height: 220
        )

        do {
            let firstPreview = NativeExpandedInlineImageView(maxPixelSize: 1_600)
            firstPreview.apply(
                attachment: attachment,
                fetcher: { attachmentId in
                    #expect(attachmentId == "att-recreated-preview-image")
                    return await fetchGate.fetch()
                }
            )
        }

        let firstFetchStarted = await waitForTimelineCondition(timeoutMs: 1_000) {
            await fetchGate.fetchCount == 1
        }
        #expect(firstFetchStarted)

        let secondPreview = NativeExpandedInlineImageView(maxPixelSize: 1_600)
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 900))
        secondPreview.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(secondPreview)
        NSLayoutConstraint.activate([
            secondPreview.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            secondPreview.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            secondPreview.topAnchor.constraint(equalTo: container.topAnchor),
        ])
        secondPreview.apply(
            attachment: attachment,
            fetcher: { attachmentId in
                #expect(attachmentId == "att-recreated-preview-image")
                return await fetchGate.fetch()
            }
        )

        try await Task.sleep(for: .milliseconds(80))
        #expect(await fetchGate.fetchCount == 1, "Recreating an expanded image row should attach to the in-flight attachment fetch instead of starting a second request")

        await fetchGate.release()
        let decoded = await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in
            container.setNeedsLayout()
            container.layoutIfNeeded()
            return readMediaContentImageView(in: secondPreview) != nil
        }
        #expect(decoded)
    }

    /// Pi's read result, before and since it names the file (a path may hold spaces and brackets).
    @Test(arguments: [
        "Read image file [image/png]",
        "Read image file /tmp/generated.png [image/png]",
        "Read image file shots/run [2] final.png [image/png]",
    ])
    func readMediaImageAttachmentHidesReadToolBoilerplate(boilerplate: String) async throws {
        let imageData = try #require(makeReadToolTestImage(size: CGSize(width: 120, height: 80)).pngData())
        let attachment = ToolPresentationBuilder.ToolMediaAttachment(
            kind: "image",
            id: "att-generated-image",
            mimeType: "image/png",
            fileName: "generated.png",
            sizeBytes: imageData.count,
            width: 120,
            height: 80
        )
        let view = NativeExpandedReadMediaView()
        let filePath = "/tmp/generated.png"
        view.apply(
            output: boilerplate,
            isError: false,
            filePath: filePath,
            startLine: 1,
            attachments: [attachment],
            themeID: ThemeRuntimeState.currentThemeID(),
            audioPlayer: nil,
            media: SessionMediaAccess(fetchAttachment: { attachmentId in
                #expect(attachmentId == "att-generated-image")
                return imageData
            })
        )

        let decoded = await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in
            view.setNeedsLayout()
            view.layoutIfNeeded()
            return readMediaContentImageView(in: view) != nil
        }
        #expect(decoded)

        let visibleLabelText = timelineAllLabels(in: view)
            .filter { !$0.isHidden && $0.alpha > 0 }
            .map(timelineRenderedText)
            .filter { !$0.isEmpty }

        #expect(!visibleLabelText.contains(filePath))
        #expect(!visibleLabelText.contains { $0.contains("Read image file") })
        #expect(!visibleLabelText.contains("Image"))
    }


    @Test func readMediaAttachmentImageHidesReadDebugMetadata() async throws {
        let imageData = try #require(makeReadToolTestImage(size: CGSize(width: 120, height: 80)).pngData())
        let attachment = ToolPresentationBuilder.ToolMediaAttachment(
            kind: "image",
            id: "att-resized-image",
            mimeType: "image/png",
            fileName: "generated.png",
            sizeBytes: imageData.count,
            width: 120,
            height: 80
        )
        let view = NativeExpandedReadMediaView()
        view.apply(
            output: "Read image file [image/png]\n[Image: original 240x160, displayed at 120x80. Multiply coordinates by 2.00 to map to original image.]",
            isError: false,
            filePath: "/tmp/generated.png",
            startLine: 1,
            attachments: [attachment],
            themeID: ThemeRuntimeState.currentThemeID(),
            audioPlayer: nil,
            media: SessionMediaAccess(fetchAttachment: { _ in imageData })
        )

        let decoded = await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in
            view.setNeedsLayout()
            view.layoutIfNeeded()
            return readMediaContentImageView(in: view) != nil
        }
        #expect(decoded)

        let visibleLabelText = timelineAllLabels(in: view)
            .filter { !$0.isHidden && $0.alpha > 0 }
            .map(timelineRenderedText)
            .filter { !$0.isEmpty }

        #expect(!visibleLabelText.contains("Read image file [image/png]"))
        #expect(!visibleLabelText.contains { $0.contains("original 240x160") })
    }

    // MARK: Reconnect refetch

    @Test func readMediaAttachmentImageRefetchesWhenConnectionReturnsAfterNotReady() async throws {
        let imageData = try #require(makeReadToolTestImage(size: CGSize(width: 120, height: 80)).pngData())
        let attachment = makeReconnectAttachment(id: "att-reconnect-not-ready", data: imageData)
        let connection = ServerConnection()
        let fetches = AttachmentFetchRecorder { attempt in
            if attempt == 1 { throw APIError.server(status: 503, message: "Server client is not ready") }
            return imageData
        }
        let view = NativeExpandedReadMediaView()
        applyReconnectRow(view, attachment: attachment, fetches: fetches, connection: connection)

        #expect(await waitForImageUnavailable(in: view))
        #expect(fetches.count == 1)

        connection.setAPIClientForTesting(makeReconnectClient())

        let decoded = await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in
            view.setNeedsLayout()
            view.layoutIfNeeded()
            return readMediaContentImageView(in: view) != nil
        }
        #expect(decoded, "The failed image loads once a route commits, with no redraw")
        #expect(fetches.count == 2)
    }

    @Test(arguments: ["notFound", "sizeMismatch"])
    func readMediaAttachmentImageDoesNotRefetchFailuresReconnectCannotHeal(failure: String) async throws {
        let imageData = try #require(makeReadToolTestImage(size: CGSize(width: 120, height: 80)).pngData())
        let attachment = makeReconnectAttachment(id: "att-reconnect-\(failure)", data: imageData)
        let connection = ServerConnection()
        let fetches = AttachmentFetchRecorder { _ in
            if failure == "notFound" { throw APIError.server(status: 404, message: "Not found") }
            return imageData.prefix(imageData.count - 1)
        }
        let view = NativeExpandedReadMediaView()
        applyReconnectRow(view, attachment: attachment, fetches: fetches, connection: connection)

        #expect(await waitForImageUnavailable(in: view))
        connection.setAPIClientForTesting(makeReconnectClient())

        let refetched = await waitForTimelineCondition(timeoutMs: 300) { @MainActor in fetches.count > 1 }
        #expect(!refetched)
        #expect(fetches.count == 1)
    }

    @Test func readMediaAttachmentImageRefetchesAtMostOncePerRouteCommit() async throws {
        let imageData = try #require(makeReadToolTestImage(size: CGSize(width: 120, height: 80)).pngData())
        let attachment = makeReconnectAttachment(id: "att-reconnect-unreachable", data: imageData)
        let connection = ServerConnection()
        connection.setAPIClientForTesting(makeReconnectClient())
        let fetches = AttachmentFetchRecorder { _ in throw URLError(.cannotConnectToHost) }
        let view = NativeExpandedReadMediaView()
        applyReconnectRow(view, attachment: attachment, fetches: fetches, connection: connection)

        #expect(await waitForImageUnavailable(in: view))
        #expect(fetches.count == 1)

        connection.setAPIClientForTesting(makeReconnectClient())
        #expect(await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in fetches.count == 2 })
        let extraRefetch = await waitForTimelineCondition(timeoutMs: 300) { @MainActor in fetches.count > 2 }
        #expect(!extraRefetch, "A refetch that fails on the new route waits for the next commit")

        connection.setAPIClientForTesting(makeReconnectClient())
        #expect(await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in fetches.count == 3 })
        #expect(await waitForImageUnavailable(in: view))
    }

    @Test func readMediaAttachmentReplacedBeforeReconnectDoesNotRefetch() async throws {
        let imageData = try #require(makeReadToolTestImage(size: CGSize(width: 120, height: 80)).pngData())
        let failed = makeReconnectAttachment(id: "att-reconnect-replaced", data: imageData)
        let replacement = makeReconnectAttachment(id: "att-reconnect-replacement", data: imageData)
        let connection = ServerConnection()
        let failedFetches = AttachmentFetchRecorder { _ in
            throw APIError.server(status: 503, message: "Server client is not ready")
        }
        let replacementFetches = AttachmentFetchRecorder { _ in imageData }
        let view = NativeExpandedReadMediaView()
        applyReconnectRow(view, attachment: failed, fetches: failedFetches, connection: connection)
        #expect(await waitForImageUnavailable(in: view))

        // Reuse: the row now shows a different attachment.
        applyReconnectRow(view, attachment: replacement, fetches: replacementFetches, connection: connection)
        #expect(await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in
            view.layoutIfNeeded()
            return readMediaContentImageView(in: view) != nil
        })

        connection.setAPIClientForTesting(makeReconnectClient())
        let refetched = await waitForTimelineCondition(timeoutMs: 300) { @MainActor in failedFetches.count > 1 }
        #expect(!refetched)
        #expect(failedFetches.count == 1)
    }

    @Test func inlineImageAttachmentChangeCancelsPendingRefetch() async throws {
        let imageData = try #require(makeReadToolTestImage(size: CGSize(width: 120, height: 80)).pngData())
        let failed = makeReconnectAttachment(id: "att-reconnect-inline-old", data: imageData)
        let replacement = makeReconnectAttachment(id: "att-reconnect-inline-new", data: imageData)
        let connection = ServerConnection()
        let failedFetches = AttachmentFetchRecorder { _ in throw URLError(.timedOut) }
        let replacementFetches = AttachmentFetchRecorder { _ in
            throw APIError.server(status: 404, message: "Not found")
        }
        let preview = NativeExpandedInlineImageView(maxPixelSize: 1_600)
        preview.apply(attachment: failed, fetcher: failedFetches.fetch, reconnect: connection.sessionContent.reconnectSignal)
        #expect(await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in
            preview.accessibilityLabel == "Image unavailable"
        })

        preview.apply(attachment: replacement, fetcher: replacementFetches.fetch, reconnect: connection.sessionContent.reconnectSignal)
        #expect(await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in replacementFetches.count == 1 })

        connection.setAPIClientForTesting(makeReconnectClient())
        let refetched = await waitForTimelineCondition(timeoutMs: 300) { @MainActor in failedFetches.count > 1 }
        #expect(!refetched)
        #expect(failedFetches.count == 1)
    }

    @Test func readMediaAttachmentImageRetriesWhenFetcherBecomesAvailable() async throws {
        let imageData = try #require(makeTallReadToolTestImage().pngData())
        let attachment = ToolPresentationBuilder.ToolMediaAttachment(
            kind: "image",
            id: "att-late-fetcher-image",
            mimeType: "image/png",
            fileName: "late.png",
            sizeBytes: imageData.count,
            width: 80,
            height: 220
        )
        let baseConfiguration = makeTimelineToolConfiguration(
            title: "read /tmp/late.png",
            expandedContent: .readMedia(output: "", filePath: "/tmp/late.png", startLine: 1, attachments: [attachment]),
            toolNamePrefix: "read",
            isExpanded: true
        )
        let view = ToolTimelineRowContentView(configuration: baseConfiguration)
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 360, height: 1_600))
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
        ])
        container.setNeedsLayout()
        container.layoutIfNeeded()
        #expect(readMediaContentImageView(in: view) == nil)
        let showsUnavailable = timelineAllLabels(in: view).contains {
            !$0.isHidden && $0.text == "Image unavailable"
        }
        let hasAnimatingIndicator = timelineAllViews(in: view)
            .compactMap { $0 as? UIActivityIndicatorView }
            .contains { $0.isAnimating }
        let unavailableViewport = timelineAllViews(in: view).first {
            $0.accessibilityIdentifier == "toolRow.readMedia.imageViewport"
        }
        #expect(showsUnavailable)
        #expect(!hasAnimatingIndicator)
        #expect(unavailableViewport?.accessibilityLabel == "Image unavailable")
        #expect(unavailableViewport?.accessibilityValue == nil)

        view.configuration = baseConfiguration.withSessionMedia(SessionMediaAccess(fetchAttachment: { attachmentId in
            #expect(attachmentId == "att-late-fetcher-image")
            return imageData
        }))

        let decoded = await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in
            container.setNeedsLayout()
            container.layoutIfNeeded()
            return readMediaContentImageView(in: view) != nil
        }
        #expect(decoded)
    }








    @Test func svgPaintReadinessRejectsBlankHostAndBackgroundOnlyFrames() {
        let size = CGSize(width: 360, height: 210)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        for background in [
            UIColor.white,
            UIColor(red: 250.0 / 255, green: 249.0 / 255, blue: 246.0 / 255, alpha: 1),
        ] {
            let blank = renderer.image { context in
                background.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
            #expect(countBrightBackgroundPixelsNearHorizontalEdges(in: blank) > 5_000)
            #expect(countNonBackgroundPixels(in: blank, minYFraction: 0.78, maxYFraction: 0.98) == 0)
            #expect(!hasPaintedSVGContent(in: blank))
        }
    }






    /// A WKWebView costs milliseconds of main-thread time per row (far more on
    /// WebKit's first start), so raster previews must not build one.
    @Test func rasterReadMediaPreviewNeverBuildsAWebRenderer() async throws {
        let preview = NativeExpandedInlineImageView(maxPixelSize: 1_600)
        #expect(firstToolSubview(ofType: AnimatedImageWebContainerView.self, in: preview) == nil)

        let container = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 900))
        preview.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(preview)
        NSLayoutConstraint.activate([
            preview.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            preview.topAnchor.constraint(equalTo: container.topAnchor),
        ])
        let imageData = try #require(makeTallReadToolTestImage().pngData())
        preview.apply(
            attachment: ToolPresentationBuilder.ToolMediaAttachment(
                kind: "image",
                id: "att-raster-no-web",
                mimeType: "image/png",
                fileName: "raster.png",
                sizeBytes: imageData.count,
                width: 80,
                height: 220
            ),
            fetcher: { _ in imageData }
        )

        let decoded = await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in
            container.layoutIfNeeded()
            return readMediaContentImageView(in: preview) != nil
        }
        #expect(decoded)
        #expect(firstToolSubview(ofType: AnimatedImageWebContainerView.self, in: preview) == nil)
    }

    @Test func svgReadMediaPreviewUsesSingleTapFullscreenActivation() async throws {
        let preview = NativeExpandedInlineImageView(maxPixelSize: 1_600)
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 360, height: 260))
        preview.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(preview)
        NSLayoutConstraint.activate([
            preview.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            preview.topAnchor.constraint(equalTo: container.topAnchor),
        ])
        preview.apply(
            base64: Data(Self.brentCrudeSVGFromTempDirectory.utf8).base64EncodedString(),
            mimeType: "image/svg+xml"
        )

        let ready = await waitForTimelineCondition(timeoutMs: 1_400) { @MainActor in
            container.setNeedsLayout()
            container.layoutIfNeeded()
            return firstToolSubview(ofType: AnimatedImageWebContainerView.self, in: preview) != nil
                && firstToolSubview(ofType: ReviewCommentWKWebView.self, in: preview) != nil
        }
        #expect(ready)

        let animatedView = try #require(firstToolSubview(ofType: AnimatedImageWebContainerView.self, in: preview))
        let webView = try #require(firstToolSubview(ofType: ReviewCommentWKWebView.self, in: preview))
        let singleTap = animatedView.gestureRecognizers?.contains {
            guard let tap = $0 as? UITapGestureRecognizer else { return false }
            return tap.numberOfTapsRequired == 1
        } ?? false

        #expect(singleTap, "SVG previews should open full screen with one tap, matching static image previews")
        #expect(!webView.isUserInteractionEnabled, "The nested WKWebView should not swallow taps meant for the preview card")
    }


    private static let readMediaViewportFillColor = UIColor(red: 0.07, green: 0.22, blue: 0.86, alpha: 1)
    private static let readMediaViewportLetterboxProbeColor = UIColor(red: 1, green: 0, blue: 1, alpha: 1)

    private func makeModeratePortraitReadMediaImage(size: CGSize) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            Self.readMediaViewportFillColor.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    private func aspectFittedRect(of imageSize: CGSize, in bounds: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return .zero
        }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let fitted = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(
            x: bounds.midX - fitted.width / 2,
            y: bounds.midY - fitted.height / 2,
            width: fitted.width,
            height: fitted.height
        )
    }

    private func assertExpandedReadMediaImageFillsViewport(
        in cell: UICollectionViewCell,
        hostView: UIView,
        hostSize: CGSize,
        phase: String
    ) throws {
        let view = try #require(firstToolSubview(ofType: ToolTimelineRowContentView.self, in: cell.contentView))
        try assertExpandedReadMediaImageFillsViewport(
            in: view,
            hostView: hostView,
            hostSize: hostSize,
            phase: phase,
            cell: cell
        )
    }

    private func assertExpandedReadMediaImageFillsViewport(
        in view: ToolTimelineRowContentView,
        hostView: UIView,
        hostSize: CGSize,
        phase: String,
        cell: UICollectionViewCell? = nil
    ) throws {
        let preview = try #require(firstToolSubview(ofType: NativeExpandedInlineImageView.self, in: view))
        let imageView = try #require(readMediaContentImageView(in: preview))
        let image = try #require(imageView.image)
        let scrollView = view.expandedScrollView
        let diagnostics = readMediaViewportDiagnostics(
            phase: phase,
            cell: cell,
            row: view,
            scrollView: scrollView,
            preview: preview,
            imageView: imageView,
            image: image,
            hostBounds: hostView.bounds
        )

        let inset = scrollView.adjustedContentInset
        #expect(
            abs(scrollView.contentOffset.x + inset.left) < 1,
            "\(phase): horizontal offset must stay pinned; \(diagnostics)"
        )
        #expect(
            scrollView.contentSize.width <= scrollView.bounds.width + 1,
            "\(phase): content must not be wider than the viewport; \(diagnostics)"
        )

        let expectedLeadingInRow = scrollView.convert(
            CGPoint(x: scrollView.bounds.minX + inset.left, y: 0),
            to: view
        ).x
        let expectedWidth = max(0, scrollView.bounds.width - inset.left - inset.right)
        let previewFrameInRow = preview.convert(preview.bounds, to: view)
        let imageFrameInRow = imageView.convert(imageView.bounds, to: view)
        let expectedHeight = ImageViewportSizing.fittedHeight(
            forWidth: expectedWidth,
            heightToWidthRatio: image.size.height / max(image.size.width, 1),
            surface: .primaryMedia,
            screenHeight: hostSize.height
        )
        #expect(
            abs(preview.bounds.width - expectedWidth) < 1,
            "\(phase): image host width must match the viewport; \(diagnostics)"
        )
        #expect(
            abs(imageView.bounds.width - preview.bounds.width) < 1
                && abs(imageView.bounds.height - preview.bounds.height) < 1
                && abs(imageView.bounds.minX) < 1
                && abs(imageView.bounds.minY) < 1,
            "\(phase): image view bounds must match the host; \(diagnostics)"
        )
        #expect(
            abs(preview.bounds.height - expectedHeight) < 2,
            "\(phase): image host height must stay on the portrait aspect; \(diagnostics)"
        )
        #expect(
            abs(previewFrameInRow.minX - expectedLeadingInRow) < 1,
            "\(phase): image host leading must match viewport leading; \(diagnostics)"
        )
        #expect(
            abs(imageFrameInRow.minX - expectedLeadingInRow) < 1,
            "\(phase): image view leading must match viewport leading; \(diagnostics)"
        )

        let fittedInImageView = aspectFittedRect(of: image.size, in: imageView.bounds)
        let fittedInRow = imageView.convert(fittedInImageView, to: view)
        #expect(
            abs(fittedInRow.minX - expectedLeadingInRow) < 1,
            "\(phase): aspect-fit bitmap leading must match viewport leading; \(diagnostics)"
        )
        #expect(
            abs(fittedInRow.width - expectedWidth) < 2,
            "\(phase): aspect-fit bitmap must fill viewport width; \(diagnostics)"
        )
    }

    private func readMediaViewportDiagnostics(
        phase: String,
        cell: UICollectionViewCell?,
        row: ToolTimelineRowContentView,
        scrollView: UIScrollView,
        preview: NativeExpandedInlineImageView,
        imageView: UIImageView,
        image: UIImage,
        hostBounds: CGRect
    ) -> String {
        let inset = scrollView.adjustedContentInset
        let fitted = aspectFittedRect(of: image.size, in: imageView.bounds)
        let presentation = imageView.layer.presentation()
        return [
            "phase=\(phase)",
            "offset=\(scrollView.contentOffset)",
            "inset=\(inset)",
            "contentSize=\(scrollView.contentSize)",
            "scrollBounds=\(scrollView.bounds)",
            "rowBounds=\(row.bounds)",
            "hostViewBounds=\(hostBounds)",
            "hostFrame=\(preview.convert(preview.bounds, to: row))",
            "previewFrame=\(preview.frame)",
            "imageFrame=\(imageView.convert(imageView.bounds, to: row))",
            "imageBounds=\(imageView.bounds)",
            "imageSize=\(image.size)",
            "fittedInImageView=\(fitted)",
            "fittedInRow=\(imageView.convert(fitted, to: row))",
            "presentationFrame=\(String(describing: presentation?.frame))",
            "presentationBounds=\(String(describing: presentation?.bounds))",
            "presentationPosition=\(String(describing: presentation?.position))",
            "cell=\(cell.map { String(describing: ObjectIdentifier($0)) } ?? "nil")",
            "row=\(ObjectIdentifier(row))",
            "preview=\(ObjectIdentifier(preview))",
            "imageView=\(ObjectIdentifier(imageView))",
            "scrollView=\(ObjectIdentifier(scrollView))",
        ].joined(separator: " ")
    }

    private func readMediaFillRatio(
        in image: UIImage,
        xFraction: CGFloat,
        yFraction: CGFloat,
        matching color: UIColor
    ) -> CGFloat {
        guard let raster = rasterize(image) else { return 0 }
        let x = min(raster.width - 1, max(0, Int(CGFloat(raster.width) * xFraction)))
        let yCenter = min(raster.height - 1, max(0, Int(CGFloat(raster.height) * yFraction)))
        let yMin = max(0, yCenter - 8)
        let yMax = min(raster.height - 1, yCenter + 8)
        let xMin = max(0, x - 2)
        let xMax = min(raster.width - 1, x + 2)
        var match = 0
        var total = 0
        for y in yMin...yMax {
            for sampleX in xMin...xMax {
                total += 1
                if raster.pixel(x: sampleX, y: y).matches(color) {
                    match += 1
                }
            }
        }
        return total == 0 ? 0 : CGFloat(match) / CGFloat(total)
    }

    private func makeTallReadToolTestImage() -> UIImage {
        makeReadToolTestImage(size: CGSize(width: 80, height: 220))
    }

    private func makeReadToolTestImage(size: CGSize) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.white.setFill()
            context.fill(CGRect(
                x: size.width * 0.25,
                y: size.height * 0.08,
                width: size.width * 0.5,
                height: size.height * 0.84
            ))
        }
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private struct ReadMediaSnapshotResult {
        let rowSize: CGSize
        let imageFrame: CGRect
        let outputURL: URL
    }

    private func renderReadMediaSnapshot(
        image: UIImage,
        filePath: String,
        outputURL: URL
    ) async throws -> ReadMediaSnapshotResult {
        let imageData = try #require(image.pngData())
        let output = "Read image file [image/png]\n\ndata:image/png;base64,\(imageData.base64EncodedString())"
        let configuration = makeTimelineToolConfiguration(
            title: "read \(filePath)",
            expandedContent: .readMedia(output: output, filePath: filePath, startLine: 1, attachments: []),
            toolNamePrefix: "read",
            isExpanded: true
        )
        let view = ToolTimelineRowContentView(configuration: configuration)
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 360, height: 1_400))
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
        ])
        container.setNeedsLayout()
        container.layoutIfNeeded()
        view.configuration = configuration

        let decoded = await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in
            container.setNeedsLayout()
            container.layoutIfNeeded()
            return readMediaContentImageView(in: view) != nil
        }
        #expect(decoded)

        let rowSize = view.systemLayoutSizeFitting(
            CGSize(width: 360, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        view.frame = CGRect(origin: .zero, size: rowSize)
        container.frame = CGRect(origin: .zero, size: rowSize)
        container.setNeedsLayout()
        container.layoutIfNeeded()

        let renderedImageView = try #require(readMediaContentImageView(in: view))
        let imageFrame = renderedImageView.convert(renderedImageView.bounds, to: view)
        let snapshot = UIGraphicsImageRenderer(size: rowSize).image { _ in
            view.drawHierarchy(in: CGRect(origin: .zero, size: rowSize), afterScreenUpdates: true)
        }
        try #require(snapshot.pngData()).write(to: outputURL, options: .atomic)

        return ReadMediaSnapshotResult(rowSize: rowSize, imageFrame: imageFrame, outputURL: outputURL)
    }

    private func makeReconnectAttachment(id: String, data: Data) -> ToolPresentationBuilder.ToolMediaAttachment {
        ToolPresentationBuilder.ToolMediaAttachment(
            kind: "image",
            id: id,
            mimeType: "image/png",
            fileName: "generated.png",
            sizeBytes: data.count,
            width: 120,
            height: 80
        )
    }

    private func makeReconnectClient() -> APIClient {
        APIClient(
            baseURL: testUnwrap(URL(string: "http://reconnect.test:7749")),
            token: "sk_test",
            configuration: .ephemeral
        )
    }

    private func applyReconnectRow(
        _ view: NativeExpandedReadMediaView,
        attachment: ToolPresentationBuilder.ToolMediaAttachment,
        fetches: AttachmentFetchRecorder,
        connection: ServerConnection
    ) {
        view.apply(
            output: "Read image file [image/png]",
            isError: false,
            filePath: "/tmp/generated.png",
            startLine: 1,
            attachments: [attachment],
            themeID: ThemeRuntimeState.currentThemeID(),
            audioPlayer: nil,
            media: SessionMediaAccess(fetchAttachment: fetches.fetch),
            attachmentReconnect: connection.sessionContent.reconnectSignal
        )
    }

    private func waitForImageUnavailable(in view: UIView) async -> Bool {
        await waitForTimelineCondition(timeoutMs: 1_000) { @MainActor in
            firstToolSubview(ofType: NativeExpandedInlineImageView.self, in: view)?.accessibilityLabel == "Image unavailable"
        }
    }

    private func readMediaContentImageView(in root: UIView) -> UIImageView? {
        timelineAllImageViews(in: root)
            .filter { view in
                guard !view.isHidden, let image = view.image else { return false }
                return image.size.width * image.size.height > 1_000
            }
            .max { lhs, rhs in
                let lhsPixels = (lhs.image?.size.width ?? 0) * (lhs.image?.size.height ?? 0)
                let rhsPixels = (rhs.image?.size.width ?? 0) * (rhs.image?.size.height ?? 0)
                return lhsPixels < rhsPixels
            }
    }

    private func renderBrentSVGReadMediaPreviewSnapshot(outputURL: URL) async throws -> UIImage {
        let hostSize = CGSize(width: 360, height: 700)
        let view = ToolTimelineRowContentView(configuration: makeTimelineToolConfiguration(
            title: "read /tmp/brent.svg",
            expandedContent: .readMedia(
                output: Self.brentCrudeSVGFromTempDirectory,
                filePath: "/tmp/brent.svg",
                startLine: 1
            , attachments: []),
            toolNamePrefix: "read",
            isExpanded: true
        ))
        view.translatesAutoresizingMaskIntoConstraints = false

        let hostController = UIViewController()
        hostController.view.frame = CGRect(origin: .zero, size: hostSize)
        hostController.view.backgroundColor = .systemBackground
        hostController.view.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: hostController.view.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: hostController.view.trailingAnchor),
            view.topAnchor.constraint(equalTo: hostController.view.topAnchor),
        ])

        let window = makeTestWindow(frame: CGRect(origin: .zero, size: hostSize))
        window.rootViewController = hostController
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let ready = await waitForTimelineCondition(timeoutMs: 1_400) { @MainActor in
            hostController.view.setNeedsLayout()
            hostController.view.layoutIfNeeded()
            view.setNeedsLayout()
            view.layoutIfNeeded()
            guard let inlinePreview = firstToolSubview(ofType: NativeExpandedInlineImageView.self, in: view),
                  let webView = firstToolSubview(ofType: ReviewCommentWKWebView.self, in: inlinePreview),
                  !inlinePreview.isHidden,
                  !webView.isHidden else {
                return false
            }
            let imageReady = try? await webView.evaluateJavaScript("document.images.length === 1 && document.images[0].complete && document.images[0].naturalWidth > 0") as? Bool
            return imageReady == true
                && inlinePreview.bounds.width > 300
                && inlinePreview.bounds.height > 180
                && webView.bounds.width >= inlinePreview.bounds.width - 1
                && webView.bounds.height >= inlinePreview.bounds.height - 1
        }
        #expect(ready, "Expected expanded read-media SVG preview to finish loading before snapshot")

        let inlinePreview = try #require(firstToolSubview(ofType: NativeExpandedInlineImageView.self, in: view))
        let previewFrame = inlinePreview.convert(inlinePreview.bounds, to: hostController.view)
        let screenshot = await waitForPaintedSnapshot(timeoutMs: 3_000) {
            hostController.view.setNeedsLayout()
            hostController.view.layoutIfNeeded()
            return UIGraphicsImageRenderer(size: previewFrame.size).image { _ in
                hostController.view.drawHierarchy(
                    in: CGRect(
                        x: -previewFrame.minX,
                        y: -previewFrame.minY,
                        width: hostSize.width,
                        height: hostSize.height
                    ),
                    afterScreenUpdates: true
                )
            }
        }
        try #require(screenshot.pngData()).write(to: outputURL, options: .atomic)
        return screenshot
    }

    private func renderBrentSVGPreviewSnapshot(outputURL: URL) async throws -> UIImage {
        let previewSize = CGSize(width: 360, height: 210)
        let preview = AnimatedImageWebContainerView(frame: CGRect(origin: .zero, size: previewSize))
        preview.translatesAutoresizingMaskIntoConstraints = false

        let hostController = UIViewController()
        hostController.view.frame = CGRect(origin: .zero, size: previewSize)
        hostController.view.backgroundColor = .systemBackground
        hostController.view.addSubview(preview)
        NSLayoutConstraint.activate([
            preview.leadingAnchor.constraint(equalTo: hostController.view.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: hostController.view.trailingAnchor),
            preview.topAnchor.constraint(equalTo: hostController.view.topAnchor),
            preview.bottomAnchor.constraint(equalTo: hostController.view.bottomAnchor),
        ])

        let window = makeTestWindow(frame: CGRect(origin: .zero, size: previewSize))
        window.rootViewController = hostController
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let svgData = Data(Self.brentCrudeSVGFromTempDirectory.utf8)
        let dataURLString = "data:image/svg+xml;base64,\(svgData.base64EncodedString())"
        preview.apply(dataURLString: dataURLString)
        hostController.view.setNeedsLayout()
        hostController.view.layoutIfNeeded()

        let webView = try #require(firstToolSubview(ofType: ReviewCommentWKWebView.self, in: preview))
        let ready = await waitForTimelineCondition(timeoutMs: 1_400) { @MainActor in
            hostController.view.setNeedsLayout()
            hostController.view.layoutIfNeeded()
            let imageReady = try? await webView.evaluateJavaScript("document.images.length === 1 && document.images[0].complete && document.images[0].naturalWidth > 0") as? Bool
            return imageReady == true
                && webView.bounds.width >= previewSize.width - 1
                && webView.bounds.height >= previewSize.height - 1
        }
        #expect(ready, "Expected SVG web view image to finish loading before snapshot")

        let screenshot = await waitForPaintedSnapshot(timeoutMs: 3_000) {
            hostController.view.setNeedsLayout()
            hostController.view.layoutIfNeeded()
            return UIGraphicsImageRenderer(size: previewSize).image { _ in
                hostController.view.drawHierarchy(
                    in: CGRect(origin: .zero, size: previewSize),
                    afterScreenUpdates: true
                )
            }
        }
        try #require(screenshot.pngData()).write(to: outputURL, options: .atomic)
        return screenshot
    }

    private func waitForPaintedSnapshot(
        timeoutMs: Int,
        pollMs: Int = 50,
        capture: () -> UIImage
    ) async -> UIImage {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(timeoutMs))
        var latest = capture()
        while ContinuousClock.now < deadline {
            if hasPaintedSVGContent(in: latest) {
                return latest
            }
            try? await Task.sleep(for: .milliseconds(pollMs))
            latest = capture()
        }
        return latest
    }

    private func hasPaintedSVGContent(in image: UIImage) -> Bool {
        // A light-mode host is already bright before WebKit paints. Wait for
        // the same width and lower-axis evidence asserted by both callers,
        // not the host background or a partially painted SVG. A clipped chart
        // still exhausts the existing deadline and fails the pixel assertions.
        countBrightBackgroundPixelsNearHorizontalEdges(in: image) > 5_000
            && countNonBackgroundPixels(in: image, minYFraction: 0.78, maxYFraction: 0.98) > 300
    }

    private func countNonBackgroundPixels(
        in image: UIImage,
        minYFraction: CGFloat,
        maxYFraction: CGFloat
    ) -> Int {
        guard let raster = rasterize(image) else { return 0 }
        let minY = max(0, min(raster.height - 1, Int(CGFloat(raster.height) * minYFraction)))
        let maxY = max(minY, min(raster.height, Int(CGFloat(raster.height) * maxYFraction)))
        var count = 0
        for y in minY..<maxY {
            for x in 0..<raster.width {
                let pixel = raster.pixel(x: x, y: y)
                if pixel.alpha > 200 && (pixel.red < 235 || pixel.green < 235 || pixel.blue < 235) {
                    count += 1
                }
            }
        }
        return count
    }

    private func countBrightBackgroundPixelsNearHorizontalEdges(in image: UIImage) -> Int {
        guard let raster = rasterize(image) else { return 0 }
        let edgeWidth = max(1, Int(CGFloat(raster.width) * 0.06))
        let minY = max(0, Int(CGFloat(raster.height) * 0.25))
        let maxY = min(raster.height, Int(CGFloat(raster.height) * 0.75))
        var count = 0
        for y in minY..<maxY {
            for x in 0..<edgeWidth where raster.pixel(x: x, y: y).isBrightSVGBackground {
                count += 1
            }
            for x in max(edgeWidth, raster.width - edgeWidth)..<raster.width
                where raster.pixel(x: x, y: y).isBrightSVGBackground {
                count += 1
            }
        }
        return count
    }

    private func rasterize(_ image: UIImage) -> RasterImage? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return RasterImage(width: width, height: height, bytesPerRow: bytesPerRow, pixels: pixels)
    }

    private struct RasterImage {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let pixels: [UInt8]

        func pixel(x: Int, y: Int) -> Pixel {
            let offset = y * bytesPerRow + x * 4
            return Pixel(
                red: pixels[offset],
                green: pixels[offset + 1],
                blue: pixels[offset + 2],
                alpha: pixels[offset + 3]
            )
        }
    }

    private struct Pixel {
        let red: UInt8
        let green: UInt8
        let blue: UInt8
        let alpha: UInt8

        var isBrightSVGBackground: Bool {
            alpha > 200 && red > 245 && green > 240 && blue > 235
        }

        func matches(_ color: UIColor, tolerance: Int = 40) -> Bool {
            var redComponent: CGFloat = 0
            var greenComponent: CGFloat = 0
            var blueComponent: CGFloat = 0
            var alphaComponent: CGFloat = 0
            guard color.getRed(&redComponent, green: &greenComponent, blue: &blueComponent, alpha: &alphaComponent) else {
                return false
            }
            return abs(Int(red) - Int(redComponent * 255)) <= tolerance
                && abs(Int(green) - Int(greenComponent * 255)) <= tolerance
                && abs(Int(blue) - Int(blueComponent * 255)) <= tolerance
                && abs(Int(alpha) - Int(alphaComponent * 255)) <= tolerance
        }
    }

    private func firstToolSubview<T: UIView>(ofType type: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let match = firstToolSubview(ofType: type, in: subview) { return match }
        }
        return nil
    }

    private actor FetchCounter {
        private(set) var count = 0

        func increment() {
            count += 1
        }
    }

    private actor AttachmentFetchGate {
        let data: Data
        private(set) var fetchCount = 0
        private var continuations: [CheckedContinuation<Data, Never>] = []

        init(data: Data) {
            self.data = data
        }

        func fetch() async -> Data {
            fetchCount += 1
            return await withCheckedContinuation { continuation in
                continuations.append(continuation)
            }
        }

        func release() {
            let waiting = continuations
            continuations.removeAll()
            for continuation in waiting {
                continuation.resume(returning: data)
            }
        }
    }

    // Exact regression fixture copied from `/tmp/brent.svg` after the reported SVG preview failure.
    private static let brentCrudeSVGFromTempDirectory = #"""
<svg xmlns="http://www.w3.org/2000/svg" width="720" height="420" viewBox="0 0 720 420">
  <rect width="100%" height="100%" rx="24" fill="#faf9f6"/>
  <text x="28" y="36" font-family="-apple-system,BlinkMacSystemFont,Segoe UI,sans-serif" font-size="22" font-weight="700" fill="#1f2937">Brent Crude (BZ=F)</text>
  <text x="28" y="64" font-family="ui-monospace,SFMono-Regular,Menlo,monospace" font-size="16" fill="#374151">Last 113.95  -4.08 (-3.5%)  Apr28 -&gt; May03</text>
  <line x1="72" y1="76" x2="72" y2="366" stroke="#d6d3d1"/>
  <line x1="72" y1="366" x2="692" y2="366" stroke="#d6d3d1"/>
  <text x="18" y="81" font-family="ui-monospace,SFMono-Regular,Menlo,monospace" font-size="13" fill="#6b7280">118.82</text>
  <text x="18" y="366" font-family="ui-monospace,SFMono-Regular,Menlo,monospace" font-size="13" fill="#6b7280">107.38</text>
  <polyline points="72.0,96.0 278.7,197.9 485.3,346.0 692.0,199.4" fill="none" stroke="#b45309" stroke-width="4" stroke-linecap="round" stroke-linejoin="round"/>
  <circle cx="72.0" cy="96.0" r="4" fill="#b45309"><title>Apr28 118.03</title></circle><circle cx="278.7" cy="197.9" r="4" fill="#b45309"><title>Apr29 114.01</title></circle><circle cx="485.3" cy="346.0" r="4" fill="#b45309"><title>Apr30 108.17</title></circle><circle cx="692.0" cy="199.4" r="4" fill="#b45309"><title>May03 113.95</title></circle>
  <text x="72" y="398" font-family="ui-monospace,SFMono-Regular,Menlo,monospace" font-size="14" fill="#6b7280">Apr28</text>
  <text x="692" y="398" text-anchor="end" font-family="ui-monospace,SFMono-Regular,Menlo,monospace" font-size="14" fill="#6b7280">May03</text>
</svg>
"""#
}

@MainActor
private final class ToolInvalidationCountingLayout: UICollectionViewFlowLayout {
    private(set) var invalidationCount = 0

    override func invalidateLayout() {
        invalidationCount += 1
        super.invalidateLayout()
    }
}

@MainActor
private final class ToolInteractionTrackingCollectionView: UICollectionView {
    var testIsTracking = false

    override var isTracking: Bool { testIsTracking }
}

/// Counts attachment fetches; `respond` gets the 1-based attempt number.
@MainActor
private final class AttachmentFetchRecorder {
    private(set) var count = 0
    private let respond: @MainActor (Int) throws -> Data

    init(respond: @escaping @MainActor (Int) throws -> Data) {
        self.respond = respond
    }

    var fetch: (String) async throws -> Data {
        { [self] _ in try await record() }
    }

    private func record() async throws -> Data {
        count += 1
        return try respond(count)
    }
}
