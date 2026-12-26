import Foundation
import Testing
import UIKit
@testable import Oppi

/// Experiment 0: mixed-document correctness oracle for the full-screen reader.
///
/// Same UIKit shape as `OpenHostMarkdownReportCrashTests`: load a fixture,
/// build `NativeFullScreenMarkdownBody`, layout, and force every item to
/// measure. Hang, crash, overflow, or raw-source fallback is a red result.
@Suite("Full-screen markdown stress corpus")
@MainActor
struct FullScreenMarkdownStressCorpusTests {
    private static let deferredRenderByteThreshold = 200 * 1024
    private static let crashedReportByteCount = 12_487
    private static let mixedItemCountBand = 20...200

    @Test("mixed stress fixture covers the corpus and stays under the deferred-render threshold")
    func mixedStressFixtureCoversCorpusUnderDeferredRenderThreshold() throws {
        let content = try mixedStressFixture()
        #expect(content.utf8.count < Self.deferredRenderByteThreshold)
        #expect(content.utf8.count > 8_000, "fixture must be tall enough that virtualization matters")

        for marker in [
            "# Mixed Markdown Stress Corpus",
            "**bold**",
            "`inline code`",
            "[plain link](https://example.invalid/docs)",
            "synthetic-list-fence",
            "synthetic-ordered-list-fence",
            "https://example.invalid/wrap",
            "synthetic-code-fence",
            "<br/>",
            "sequenceDiagram",
            "```latex",
            "$$",
            "$a^2 + b^2 = c^2$",
            "[[notes/synthetic-corpus.md|corpus note]]",
            "[[/tmp/oppi-markdown-stress.log]]",
            "[[Sources/App.swift#L12-L18|focused code]]",
            "fixtures/synthetic-diagram.png",
            "https://example.invalid/remote-chart.png",
            "<span>inline html</span>",
            "<div>",
            "STRESS_CORPUS_PARCEL_20",
        ] {
            #expect(content.contains(marker), "fixture missing required case: \(marker)")
        }

        let blocks = parseCommonMark(content)
        let segments = FlatSegment.build(
            from: blocks,
            themeID: .dark,
            workspaceID: "ws-markdown-stress",
            serverBaseURL: testUnwrap(URL(string: "https://server.example.com")),
            sourceDirectory: "docs"
        )
        #expect(!blocks.isEmpty)
        #expect(Self.mixedItemCountBand.contains(segments.count), "segment count \(segments.count) left the oracle band")

        var mermaid = 0
        var latex = 0
        var tables = 0
        var images = 0
        var code = 0
        var breaks = 0
        for segment in segments {
            switch segment {
            case .mermaidDiagram:
                mermaid += 1
            case .geoJSONMap, .vegaLiteChart, .dataTable, .layout:
                break
            case .latexBlock:
                latex += 1
            case .table:
                tables += 1
            case .image:
                images += 1
            case .video:
                break
            case .audio:
                break
            case .usdz, .liveStream, .page:
                break
            case .codeBlock:
                code += 1
            case .thematicBreak:
                breaks += 1
            case .text:
                break
            }
        }
        #expect(mermaid == 2, "expected flowchart + sequence diagram, got \(mermaid)")
        #expect(latex >= 2, "expected latex fence + display math, got \(latex)")
        #expect(tables == 1)
        #expect(images == 2, "expected relative + remote image segments, got \(images)")
        // Nested list fences are required in the source; CommonMark may keep
        // only the standalone python fence as a top-level code segment.
        #expect(code >= 1, "expected the standalone python fence, got \(code)")
        #expect(breaks >= 10, "expected enough thematic breaks for virtualization, got \(breaks)")
    }

    @Test(
        "document reader lays out the mixed stress fixture without hanging or falling back to raw source",
        .timeLimit(.minutes(1))
    )
    func documentReaderLaysOutMixedStressFixtureWithoutHanging() async throws {
        ToolTimelineRowPresentationHelpers.debugResetNestedLayoutInvalidationCountForTesting()
        let content = try mixedStressFixture()
        let pngData = try #require(Self.tinyPNGData())
        let imageProbe = WorkspaceImageFetchProbe()

        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            resourceAccess: MarkdownResourceAccess(
                identity: .init(
                    workspaceID: "ws-markdown-stress",
                    serverBaseURL: testUnwrap(URL(string: "https://server.example.com"))
                ),
                fetchWorkspaceFile: served { workspaceID, path in
                    await imageProbe.record(workspaceID: workspaceID, path: path)
                    return pngData
                }
            ),
            sourceFilePath: "docs/mixed-markdown-stress-corpus.md"
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        body.layoutIfNeeded()
        let collectionView = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collectionView.layoutIfNeeded()

        // Force every segment to measure. Visible-only layout can hide a
        // hang or overflow that happens while self-sizing later cells.
        let itemCount = collectionView.numberOfItems(inSection: 0)
        for item in 0..<itemCount {
            let attributes = collectionView.layoutAttributesForItem(at: IndexPath(item: item, section: 0))
            let frame = try #require(attributes?.frame, "missing layout attributes for item \(item)")
            #expect(frame.width.isFinite && frame.height.isFinite, "item \(item) laid out with a non-finite frame")
            #expect(frame.height > 0, "item \(item) collapsed to zero height")
            #expect(frame.maxX <= collectionView.bounds.width + 24, "item \(item) overflowed the reader width")
        }
        collectionView.collectionViewLayout.invalidateLayout()
        collectionView.layoutIfNeeded()
        if collectionView.contentSize.height > collectionView.bounds.height {
            collectionView.contentOffset.y = collectionView.contentSize.height - collectionView.bounds.height
            collectionView.layoutIfNeeded()
        }

        #expect(Self.mixedItemCountBand.contains(itemCount), "reader item count \(itemCount) left the oracle band")
        #expect(collectionView.contentSize.width.isFinite)
        #expect(collectionView.contentSize.height.isFinite)
        #expect(collectionView.contentSize.height > 844, "reader failed to lay out the mixed document")
        #expect(collectionView.contentSize.height < 100_000, "reader content height exploded")
        #expect(itemCount > collectionView.visibleCells.count, "fixture was not tall enough for virtualization")
        // Content, mermaid images, wiki/table links, and remote-image gating
        // live on the visible-cell tests so this hang check does not force
        // applying every off-screen view before first paint.
        let fetchedPaths = await imageProbe.paths
        #expect(fetchedPaths.allSatisfy { !$0.contains("example.invalid") })
        print("READER_METRIC item_count=\(itemCount)")
        print("READER_METRIC content_height=\(Int(collectionView.contentSize.height.rounded()))")
        #expect(
            ToolTimelineRowPresentationHelpers.debugNestedLayoutInvalidationCountForTesting < 50,
            "apply-time nested layout invalidations exploded"
        )
    }


    @Test(
        "visible wiki, table, latex, mermaid, and remote image keep interactive contracts",
        .timeLimit(.minutes(1))
    )
    func visibleInteractiveContractsStayOnRealRenderers() async throws {
        let content = try mixedStressFixture()
        let pngData = try #require(Self.tinyPNGData())
        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            resourceAccess: MarkdownResourceAccess(
                identity: .init(
                    workspaceID: "ws-markdown-stress",
                    serverBaseURL: testUnwrap(URL(string: "https://server.example.com"))
                ),
                fetchWorkspaceFile: served { _, _ in pngData }
            ),
            sourceFilePath: "docs/mixed-markdown-stress-corpus.md"
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        body.layoutIfNeeded()
        let collectionView = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collectionView.layoutIfNeeded()

        let segments = body.debugRenderedSegmentsForTesting
        func scrollToFirst(where match: (FlatSegment) -> Bool) {
            guard let item = segments.firstIndex(where: match) else { return }
            body.debugScrollItemIntoViewForTesting(item)
        }

        scrollToFirst { segment in
            if case .text(let attributed) = segment {
                return String(attributed.characters).contains("corpus note")
            }
            return false
        }
        let wikiViews = collectionView.visibleCells.flatMap { timelineAllTextViews(in: $0) }
        let wikiHasLink = wikiViews.contains { textView in
            let text = textView.attributedText ?? NSAttributedString()
            var found = false
            text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, stop in
                guard value != nil else { return }
                found = true
                stop.pointee = true
            }
            return found && timelineRenderedText(of: textView).contains("corpus note")
        }
        #expect(wikiHasLink, "visible wiki line has no tappable .link on corpus note")

        scrollToFirst { segment in
            if case .table = segment { return true }
            return false
        }
        let table = collectionView.visibleCells.compactMap {
            timelineFirstView(ofType: NativeTableBlockView.self, in: $0)
        }.first
        #expect(table != nil)
        let tableCells = table.map { timelineRenderedTableCells(in: $0) } ?? []
        let tableText = tableCells.map(\.string).joined(separator: "\n")
        #expect(tableText.contains("Alpha specimen") || tableText.contains("example.invalid"))
        let tableHasLink = tableCells.contains { text in
            var found = false
            text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, stop in
                guard value != nil else { return }
                found = true
                stop.pointee = true
            }
            return found
        }
        #expect(tableHasLink, "visible table has no tappable links")

        scrollToFirst { segment in
            if case .latexBlock = segment { return true }
            return false
        }
        let latex = collectionView.visibleCells.compactMap {
            timelineFirstView(ofType: NativeLatexBlockView.self, in: $0)
        }
        #expect(!latex.isEmpty)
        #expect(latex.contains { $0.debugIsShowingFormulaForTesting && $0.debugFormulaImageForTesting != nil
            || $0.accessibilityIdentifier == "latex.formula.open"
        })

        scrollToFirst { segment in
            if case .mermaidDiagram = segment { return true }
            return false
        }
        let mermaid = collectionView.visibleCells.compactMap {
            timelineFirstView(ofType: NativeMermaidBlockView.self, in: $0)
        }
        #expect(mermaid.contains { $0.debugIsShowingDiagramForTesting })

        scrollToFirst { segment in
            if case .image(_, let url, _) = segment {
                return url.host?.contains("example.invalid") == true
            }
            return false
        }
        let remotePromptVisible = collectionView.visibleCells.contains { cell in
            timelineAllViews(in: cell).contains { view in
                if let button = view as? UIButton, button.configuration?.title == "Load remote image" {
                    return !button.isHidden
                }
                return false
            }
        }
        #expect(remotePromptVisible, "remote image prompt is not on the visible image cell")
    }

    @Test(
        "reserved-height layout replace retries after interaction clears",
        .timeLimit(.minutes(1))
    )
    func reservedHeightLayoutReplaceRetriesAfterInteractionClears() async throws {
        let imagePath = "fixtures/deferred-\(UUID().uuidString).png"
        let content = "![deferred interaction height](\(imagePath))"
        let pngData = try #require(Self.tallPNGData())
        let fetchGate = WorkspaceImageFetchGate(data: pngData)
        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            resourceAccess: MarkdownResourceAccess(
                identity: .init(
                    workspaceID: "ws-markdown-interaction",
                    serverBaseURL: testUnwrap(URL(string: "https://server.example.com"))
                ),
                fetchWorkspaceFile: served { _, _ in
                    await fetchGate.wait()
                }
            ),
            sourceFilePath: "docs/deferred-interaction.md"
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer {
            body.debugSetCollectionUserInteractingForTesting(nil)
            window.isHidden = true
        }

        body.layoutIfNeeded()
        let collectionView = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collectionView.layoutIfNeeded()
        await settleReservedHeights(body)

        let imageItem = 0
        let initialAppliedHeight = try #require(
            collectionView.layoutAttributesForItem(
                at: IndexPath(item: imageItem, section: 0)
            )?.frame.height
        )
        #expect(!body.debugHasFinalGeometryForTesting(imageItem))
        #expect(!body.debugIsItemPresentedForTesting(imageItem))

        body.debugSetCollectionUserInteractingForTesting(true)
        await fetchGate.release()
        let reservedFromPixels = await waitForTimelineCondition(timeoutMs: 3_000) { @MainActor in
            pixelReservedImageView(in: body) != nil
        }
        #expect(reservedFromPixels, "workspace image never published its pixel-derived height")
        await settleReservedHeights(body)

        let deferredFittingHeight = try #require(body.debugFittingHeightForTesting(imageItem))
        let deferredAppliedHeight = try #require(
            collectionView.layoutAttributesForItem(
                at: IndexPath(item: imageItem, section: 0)
            )?.frame.height
        )
        #expect(deferredFittingHeight > initialAppliedHeight + 1)
        #expect(
            abs(deferredAppliedHeight - initialAppliedHeight) < 1,
            "interaction must defer applied geometry changes"
        )
        #expect(body.debugNeedsLayoutReplaceAfterInteractionForTesting)

        body.debugSetCollectionUserInteractingForTesting(false)
        body.setNeedsLayout()
        body.layoutIfNeeded()
        await settleReservedHeights(body)

        let appliedAfterInteraction = try #require(
            collectionView.layoutAttributesForItem(
                at: IndexPath(item: imageItem, section: 0)
            )?.frame.height
        )
        let fittingAfterInteraction = try #require(body.debugFittingHeightForTesting(imageItem))
        #expect(
            abs(appliedAfterInteraction - fittingAfterInteraction) < 1,
            "deferred applied height \(appliedAfterInteraction) != fitting height \(fittingAfterInteraction)"
        )
        #expect(!body.debugNeedsLayoutReplaceAfterInteractionForTesting)
    }

    @Test(
        "reserved heights match fitting heights and the visible anchor stays put",
        .timeLimit(.minutes(1))
    )
    func reservedHeightsMatchFittingAndVisibleAnchorStaysPut() async throws {
        let content = try mixedStressFixture().replacingOccurrences(
            of: "fixtures/synthetic-diagram.png",
            with: "fixtures/deferred-\(UUID().uuidString).png"
        )
        let pngData = try #require(Self.tallPNGData())
        let fetchGate = WorkspaceImageFetchGate(data: pngData)
        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            resourceAccess: MarkdownResourceAccess(
                identity: .init(
                    workspaceID: "ws-markdown-stress",
                    serverBaseURL: testUnwrap(URL(string: "https://server.example.com"))
                ),
                fetchWorkspaceFile: served { _, _ in
                    await fetchGate.wait()
                }
            ),
            sourceFilePath: "docs/mixed-markdown-stress-corpus.md"
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        body.layoutIfNeeded()
        let collectionView = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collectionView.layoutIfNeeded()
        let provisionalAnchor = try #require(
            body.debugVisibleAnchorForTesting(),
            "missing provisional first-paint anchor"
        )
        await settleReservedHeights(body)
        let settledAnchor = try #require(
            body.debugVisibleAnchorForTesting(),
            "missing settled first-paint anchor"
        )
        let settledDiagnostics = body.debugFirstPaintDiagnosticsForTesting
        #expect(settledDiagnostics.deferredFitUs > 0)
        print("READER_DEFERRED_METRIC fit_us=\(settledDiagnostics.deferredFitUs)")
        #expect(
            settledAnchor.item == provisionalAnchor.item,
            "first paint settle visible anchor item moved \(provisionalAnchor.item) -> \(settledAnchor.item); \(readerState(body))"
        )
        #expect(
            abs(settledAnchor.screenY - provisionalAnchor.screenY) < 1,
            "first paint settle visible anchor screen Y jumped \(provisionalAnchor.screenY) -> \(settledAnchor.screenY); \(readerState(body))"
        )

        #expect(body.debugAppliedItemCountForTesting > 0)
        #expect(
            body.debugAppliedItemCountForTesting < body.debugRenderedSegmentCountForTesting,
            "first paint applied the whole document (\(body.debugAppliedItemCountForTesting)/\(body.debugRenderedSegmentCountForTesting))"
        )

        try assertReservedHeightsMatchFitting(
            in: body,
            items: collectionView.indexPathsForVisibleItems.map(\.item),
            stage: "first paint"
        )
        let replacementCountAfterSettlement = body.debugLayoutReplaceCountForTesting
        let settledIndexPath = try #require(collectionView.indexPathsForVisibleItems.min())
        let settledCell = try #require(collectionView.cellForItem(at: settledIndexPath))
        body.collectionView(collectionView, willDisplay: settledCell, forItemAt: settledIndexPath)
        #expect(
            body.debugLayoutReplaceCountForTesting == replacementCountAfterSettlement,
            "an unchanged visible cell must not synchronously replace the collection layout"
        )
        await settleReservedHeights(body)
        var anchor = try #require(body.debugVisibleAnchorForTesting(), "missing first-paint visible anchor")
        try await assertVisibleAnchorStaysPut(in: body, expected: anchor, stage: "first paint apply")

        let segments = body.debugRenderedSegmentsForTesting
        let mermaidItem = try #require(segments.firstIndex {
            if case .mermaidDiagram = $0 { return true }
            return false
        })
        let latexItem = try #require(segments.firstIndex {
            if case .latexBlock = $0 { return true }
            return false
        })
        let tableItem = try #require(segments.firstIndex {
            if case .table = $0 { return true }
            return false
        })
        let imageItem = try #require(segments.firstIndex { segment in
            if case .image(_, let url, _) = segment {
                return url.host?.contains("example.invalid") != true
            }
            return false
        })

        for (item, stage) in [
            (tableItem, "table apply"),
            (latexItem, "latex apply"),
            (mermaidItem, "mermaid apply"),
        ] {
            body.debugScrollItemIntoViewForTesting(item)
            await settleReservedHeights(body)
            try assertReservedHeightsMatchFitting(in: body, items: [item], stage: stage)
            anchor = try #require(body.debugVisibleAnchorForTesting(), "missing visible anchor after \(stage)")
            try await assertVisibleAnchorStaysPut(in: body, expected: anchor, stage: stage)
        }

        body.debugScrollItemIntoViewForTesting(imageItem)
        await settleReservedHeights(body)
        #expect(!body.debugHasFinalGeometryForTesting(imageItem))
        #expect(!body.debugIsItemPresentedForTesting(imageItem))
        let imageFrame = try #require(
            collectionView.layoutAttributesForItem(at: IndexPath(item: imageItem, section: 0))?.frame,
            "missing image frame before growth"
        )
        let maximumY = max(
            -collectionView.adjustedContentInset.top,
            collectionView.contentSize.height
                - collectionView.bounds.height
                + collectionView.adjustedContentInset.bottom
        )
        collectionView.setContentOffset(
            CGPoint(
                x: collectionView.contentOffset.x,
                y: min(imageFrame.maxY + 8, maximumY)
            ),
            animated: false
        )
        collectionView.layoutIfNeeded()
        let growthAnchor = try #require(
            body.debugVisibleAnchorForTesting(),
            "missing visible anchor before image growth"
        )
        #expect(
            growthAnchor.item > imageItem,
            "growing image must sit above the visible anchor (image \(imageItem), anchor \(growthAnchor.item))"
        )

        let placeholderHeight = try #require(body.debugReservedHeightForTesting(imageItem))
        await fetchGate.release()
        let reservedFromPixels = await waitForMainActorCondition(timeout: .seconds(3)) {
            (body.debugReservedHeightForTesting(imageItem) ?? 0) > placeholderHeight + 1
        }
        #expect(reservedFromPixels, "workspace image never committed prepared pixel geometry")
        let reservedDuringDecode = try #require(body.debugReservedHeightForTesting(imageItem))
        #expect(reservedDuringDecode > placeholderHeight)
        try await assertVisibleAnchorStaysPut(
            in: body,
            expected: growthAnchor,
            stage: "image growth above anchor"
        )

        let imageLoaded = await waitForMainActorCondition(timeout: .seconds(3)) {
            timelineAllImageViews(in: body).contains { !$0.isHidden && $0.image != nil }
        }
        #expect(imageLoaded, "workspace image never settled after first layout")
        body.debugScrollItemIntoViewForTesting(imageItem)
        await settleReservedHeights(body)
        try assertReservedHeightsMatchFitting(in: body, items: [imageItem], stage: "image settlement")

        collectionView.contentOffset.y = max(
            -collectionView.adjustedContentInset.top,
            collectionView.contentSize.height
                - collectionView.bounds.height
                + collectionView.adjustedContentInset.bottom
        )
        collectionView.layoutIfNeeded()
        // The bottom jump re-displays cells and queues the reader's own
        // settlement for it; finish that before reusing the image cell.
        await settleDeferredReaderWork(in: body, stage: "image reuse scroll")
        body.debugScrollItemIntoViewForTesting(imageItem)
        await settleReservedHeights(body)
        try assertReservedHeightsMatchFitting(in: body, items: [imageItem], stage: "image reuse")
        anchor = try #require(body.debugVisibleAnchorForTesting(), "missing visible anchor after image reuse")
        try await assertVisibleAnchorStaysPut(in: body, expected: anchor, stage: "image reuse")
        #expect(
            collectionView.indexPathsForVisibleItems.allSatisfy {
                body.debugHasFinalGeometryForTesting($0.item)
            },
            "every visible item must retain final geometry after settlement/reuse"
        )
    }

    @Test(
        "document reader lays out the crashed host report without hanging",
        .timeLimit(.minutes(1))
    )
    func documentReaderLaysOutCrashedHostReportWithoutHanging() throws {
        ToolTimelineRowPresentationHelpers.debugResetNestedLayoutInvalidationCountForTesting()
        let url = try fixtureURL("2026-08-22-anthropic-s1-report.md")
        let content = try String(contentsOf: url, encoding: .utf8)
        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            sourceFilePath: "report.md"
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        body.layoutIfNeeded()
        let collectionView = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collectionView.layoutIfNeeded()
        let itemCount = collectionView.numberOfItems(inSection: 0)
        #expect(itemCount > 0)
        for item in 0..<itemCount {
            let frame = try #require(
                collectionView.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame
            )
            #expect(frame.height.isFinite && frame.height > 0)
        }
        collectionView.collectionViewLayout.invalidateLayout()
        collectionView.layoutIfNeeded()
        #expect(collectionView.contentSize.height > 844)
        #expect(collectionView.contentSize.height < 100_000)
        body.debugScrollItemIntoViewForTesting(0)
        let visibleText = collectionView.visibleCells
            .flatMap { timelineAllTextViews(in: $0) }
            .map { timelineRenderedText(of: $0) }
            .joined(separator: "\n")
        #expect(visibleText.contains("Anthropic S-1"))
        #expect(!visibleText.contains("# Anthropic S-1"))
        #expect(ToolTimelineRowPresentationHelpers.debugNestedLayoutInvalidationCountForTesting < 50)
    }

    @Test("crashed host report fixture is byte-identical and parses into a finite document")
    func crashedHostReportFixtureParsesIntoFiniteDocument() throws {
        let url = try fixtureURL("2026-08-22-anthropic-s1-report.md")
        let data = try Data(contentsOf: url)
        #expect(
            data.count == Self.crashedReportByteCount,
            "fixture must stay byte-identical to the crashed report (\(data.count) bytes)"
        )
        let content = try #require(String(data: data, encoding: .utf8))
        let blocks = parseCommonMark(content)
        let segments = FlatSegment.build(from: blocks, themeID: .dark)
        #expect(!blocks.isEmpty)
        #expect(!segments.isEmpty)
        #expect(segments.count < 400)
    }

    private func mixedStressFixture() throws -> String {
        try String(contentsOf: fixtureURL("mixed-markdown-stress-corpus.md"), encoding: .utf8)
    }

    private func fixtureURL(_ fileName: String) throws -> URL {
        try TestFixtures.url(fileName)
    }

    private static func tinyPNGData() -> Data? {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        let image = renderer.image { context in
            UIColor.systemGreen.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        return image.pngData()
    }

    private static func tallPNGData() -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 96), format: format)
        let image = renderer.image { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 96))
        }
        return image.pngData()
    }

    private func settleReservedHeights(_ body: NativeFullScreenMarkdownBody) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        body.debugLayoutVisibleMarkdownCellsForTesting()
    }

    private func pixelReservedImageView(in body: NativeFullScreenMarkdownBody) -> NativeMarkdownImageView? {
        timelineAllViews(in: body).compactMap { $0 as? NativeMarkdownImageView }.first {
            $0.debugPixelReservedHeightForTesting != nil
        }
    }

    private func assertReservedHeightsMatchFitting(
        in body: NativeFullScreenMarkdownBody,
        items: [Int],
        stage: String
    ) throws {
        let uniqueItems = Set(items).sorted()
        #expect(!uniqueItems.isEmpty, "\(stage) had no items to compare")
        for item in uniqueItems {
            let reserved = try #require(
                body.debugReservedHeightForTesting(item),
                "\(stage) missing reserved height for item \(item)"
            )
            let fitting = try #require(
                body.debugFittingHeightForTesting(item),
                "\(stage) missing fitting height for item \(item)"
            )
            #expect(
                abs(reserved - fitting) < 1,
                "\(stage) reserved height \(reserved) != fitting height \(fitting) for item \(item); \(readerState(body))"
            )
        }
    }

    /// Prove a deferred reader pass keeps the visible anchor put.
    ///
    /// The anchor is captured before the wait, so this proves the passes the
    /// reader still owes at that moment (a render-ahead slice, a queued
    /// visible-height flush, a forced remeasure, including one an image's
    /// geometry commit schedules)
    /// leave the visible item and its screen Y alone. The wait is the reader's
    /// own "no deferred work left" state, not a delay: a fixed sleep either
    /// reads mid-pass under load or silently checks nothing.
    private func assertVisibleAnchorStaysPut(
        in body: NativeFullScreenMarkdownBody,
        expected: (item: Int, screenY: CGFloat),
        stage: String
    ) async throws {
        await settleDeferredReaderWork(in: body, stage: stage)
        try assertCurrentVisibleAnchor(in: body, equals: expected, stage: stage)
    }

    /// Wait until the reader has no queued or running deferred pass left, then
    /// take the layout turn UIKit would run next.
    ///
    /// The condition is the body's own work state, so this cannot paper over a
    /// moved anchor: the assertion still runs once, against settled geometry.
    /// The budget is main-actor turns (`waitForMainActorCondition`), not seconds:
    /// a wall-clock 5 s ran out while a gate's other shards starved this process.
    private func settleDeferredReaderWork(
        in body: NativeFullScreenMarkdownBody,
        stage: String
    ) async {
        var settled = false
        for _ in 0 ..< 10 where !settled {
            // Taking the layout pass can display cells and queue a height
            // flush of its own, so the work must be gone after the pass too.
            guard await waitForMainActorCondition(timeout: .seconds(5), {
                guard !body.debugHasDeferredReaderWorkForTesting else { return false }
                body.debugLayoutVisibleMarkdownCellsForTesting()
                return !body.debugHasDeferredReaderWorkForTesting
            }) else { break }
            // The reader queues closures on the main queue that no task handle
            // covers: settled once they have drained and queued nothing more.
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
            settled = !body.debugHasDeferredReaderWorkForTesting
        }
        #expect(settled, "\(stage) still had deferred reader work; \(readerState(body))")
    }

    /// The reader's pending-work state at the moment an assertion fires. A gate
    /// log keeps only the failing assertion's message, so each one carries this:
    /// it separates "the reader still owed a pass" from "a settled pass moved
    /// the anchor".
    private func readerState(_ body: NativeFullScreenMarkdownBody) -> String {
        "deferredReaderWork=\(body.debugHasDeferredReaderWorkForTesting) "
            + "renderAheadActive=\(body.debugIsRenderAheadActiveForTesting) "
            + "layoutReplaces=\(body.debugLayoutReplaceCountForTesting) "
            + "replaceAfterInteraction=\(body.debugNeedsLayoutReplaceAfterInteractionForTesting) "
            + "applied=\(body.debugAppliedItemCountForTesting)/\(body.debugRenderedSegmentCountForTesting)"
    }

    private func assertCurrentVisibleAnchor(
        in body: NativeFullScreenMarkdownBody,
        equals expected: (item: Int, screenY: CGFloat),
        stage: String
    ) throws {
        let current = try #require(
            body.debugVisibleAnchorForTesting(),
            "\(stage) lost the visible anchor"
        )
        #expect(
            current.item == expected.item,
            "\(stage) visible anchor item moved \(expected.item) -> \(current.item); \(readerState(body))"
        )
        #expect(
            abs(current.screenY - expected.screenY) < 1,
            "\(stage) visible anchor screen Y jumped \(expected.screenY) -> \(current.screenY); \(readerState(body))"
        )
    }
}

private actor WorkspaceImageFetchGate {
    private let data: Data
    private var released = false
    private var waiters: [CheckedContinuation<Data, Never>] = []

    init(data: Data) {
        self.data = data
    }

    func wait() async -> Data {
        if released { return data }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume(returning: data)
        }
    }
}

private actor WorkspaceImageFetchProbe {
    private(set) var records: [(workspaceID: String, path: String)] = []

    var paths: [String] { records.map(\.path) }

    func record(workspaceID: String, path: String) {
        records.append((workspaceID, path))
    }
}
