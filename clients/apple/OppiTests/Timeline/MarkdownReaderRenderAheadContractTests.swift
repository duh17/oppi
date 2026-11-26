import Foundation
import Testing
import UIKit
@testable import Oppi

@Suite("Markdown reader render-ahead contract", .serialized)
struct MarkdownReaderRenderAheadContractTests {
    @Test("same-kind segments from one top-level block receive unique stable IDs")
    func sameKindOccurrenceOrdinalsAreUniqueAndAppendStable() throws {
        let baseURL = testUnwrap(URL(string: "https://server.example.com"))
        let initial = """
        ![first](images/first.png) ![second](images/second.png)

        - nested blocks

          ```swift
          let first = 1
          ```

          ```swift
          let second = 2
          ```
        """
        let appended = initial + "\n\nA trailing paragraph grows."

        let first = build(initial, baseURL: baseURL)
        let second = build(appended, baseURL: baseURL)

        let imageIDs = zip(first.segments, first.identities).compactMap { segment, id in
            if case .image = segment { return id }
            return nil
        }
        #expect(imageIDs.count == 2)
        #expect(Set(imageIDs).count == 2)
        #expect(imageIDs.map(\.occurrenceOrdinal) == [0, 1])
        #expect(imageIDs.map(\.sourceStartLine) == [1, 1])

        let nestedCodeIDs = zip(first.segments, first.identities).compactMap { segment, id in
            if case .codeBlock = segment { return id }
            return nil
        }
        #expect(nestedCodeIDs.count == 2)
        #expect(Set(nestedCodeIDs).count == 2)
        #expect(nestedCodeIDs.map(\.occurrenceOrdinal) == [0, 1])
        #expect(Set(nestedCodeIDs.map(\.sourceStartLine)).count == 1)

        #expect(Array(second.identities.prefix(first.identities.count)) == first.identities)
    }

    @MainActor
    @Test("nested lists keep chat text and export standalone blocks")
    func nestedListChatAndExportRegression() {
        let content = """
        1. Parent service
           - Child A
           - Child B

           ```swift
           let first = 1
           ```

           ```swift
           let second = 2
           ```
        """
        let segments = FlatSegment.build(
            from: parseCommonMark(content),
            themeID: .dark
        )
        let renderedText = segments.compactMap { segment -> String? in
            guard case .text(let attributed) = segment else { return nil }
            return String(attributed.characters)
        }.joined(separator: "\n")
        let codeCount = segments.reduce(into: 0) { count, segment in
            if case .codeBlock = segment { count += 1 }
        }
        #expect(renderedText.contains("1. Parent service"))
        #expect(renderedText.contains("• Child A"))
        #expect(renderedText.contains("• Child B"))
        #expect(codeCount == 2)

        let delegate = ReaderContractTextViewDelegate()
        let stack = UIStackView()
        let applier = AssistantMarkdownSegmentApplier(
            stackView: stack,
            textViewDelegate: delegate
        )
        applier.apply(
            segments: segments,
            config: .make(
                content: content,
                isStreaming: false,
                themeID: .dark,
                renderingMode: .export
            )
        )
        #expect(timelineAllTextRenderViews(in: stack).map(timelineRenderedText).joined().contains("Child B"))
        #expect(timelineAllViews(in: stack).compactMap { $0 as? NativeCodeBlockView }.count == 2)
    }

    @Test("height ledger resets immutable generations and rejects stale or wrong-width results")
    func heightLedgerTransitionsAndInvalidation() throws {
        let first = MarkdownReaderSegmentID(kind: .text, sourceStartLine: 1, occurrenceOrdinal: 0)
        let second = MarkdownReaderSegmentID(kind: .image, sourceStartLine: 3, occurrenceOrdinal: 0)
        let third = MarkdownReaderSegmentID(kind: .text, sourceStartLine: 5, occurrenceOrdinal: 0)
        var ledger = MarkdownReaderHeightLedger()

        ledger.applyDocument(
            ids: [first, second],
            estimates: [40, 180],
            canonicalWidth: 351
        )
        let generation = ledger.generation
        let firstToken = try #require(ledger.workToken(for: first, canonicalWidth: 351))
        #expect(ledger.commitFinal(
            token: firstToken,
            height: 61,
            anchorID: second
        ) == .init(accepted: true, deltaBeforeAnchor: 21))
        #expect(ledger.finalHeight(for: first, canonicalWidth: 351) == 61)

        ledger.applyDocument(
            ids: [first, second, third],
            estimates: [45, 180, 50],
            canonicalWidth: 351
        )
        #expect(ledger.generation != generation)
        #expect(ledger.finalHeight(for: first, canonicalWidth: 351) == nil)

        ledger.invalidateWidth(369)
        #expect(ledger.generation != generation)
        #expect(ledger.finalHeight(for: first, canonicalWidth: 369) == nil)
        #expect(!ledger.commitFinal(
            token: .init(
                id: second,
                canonicalWidth: 351,
                generation: generation
            ),
            height: 200,
            anchorID: third
        ).accepted)
    }

    @Test("viewport policy gives interaction priority over tail and focus")
    func viewportPolicyDecisions() {
        var policy = MarkdownReaderViewportPolicy(followsTail: true)
        #expect(policy.handle(.requestFollowTail) == .followTail)
        #expect(policy.handle(.requestPreserveAnchor) == .preserveAnchor)

        #expect(policy.handle(.interactionBegan) == .none)
        #expect(policy.handle(.requestFollowTail) == .none)
        #expect(policy.handle(.requestExplicitFocus) == .none)
        #expect(policy.handle(.requestPreserveAnchor) == .none)

        #expect(policy.handle(.interactionEnded(isNearBottom: true, isStreaming: true)) == .followTail)
        #expect(policy.handle(.streamCompleted) == .none)
        #expect(policy.handle(.requestFollowTail) == .none)
        #expect(policy.handle(.requestExplicitFocus) == .explicitFocus)
    }

    @MainActor
    @Test("canonical width and initial visible geometry are final at first display")
    func initialVisibleGeometryUsesCanonicalWidth() throws {
        let content = (0..<30).map {
            "Paragraph \($0) with inline math $x_\($0)^2$ and enough prose to wrap on a phone."
        }.joined(separator: "\n\n")

        for width: CGFloat in [375, 393, 430] {
            let body = NativeFullScreenMarkdownBody(
                content: content,
                palette: ThemeID.dark.palette,
                reviewCommentSelectionRouter: nil,
                reviewCommentSourceContext: nil
            )
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: 844))
            window.addSubview(body)
            body.frame = window.bounds
            window.makeKeyAndVisible()
            defer { window.isHidden = true }

            body.layoutIfNeeded()
            let collection = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
            collection.layoutIfNeeded()

            #expect(abs((body.debugCanonicalContentWidthForTesting ?? 0) - (width - 24)) < 0.5)
            for item in collection.indexPathsForVisibleItems.map(\.item) {
                #expect(body.debugHasFinalGeometryForTesting(item))
                let reserved = try #require(body.debugReservedHeightForTesting(item))
                let fitting = try #require(body.debugFittingHeightForTesting(item))
                #expect(abs(reserved - fitting) < 1)
            }
            #expect(body.debugWillDisplayRenderAheadMissCountForTesting == 0)
        }
    }

    @MainActor
    @Test("reader preferences defer during interaction and preserve a mid-document anchor")
    func readerPreferencesDeferAndPreserveAnchor() async throws {
        let content = (0..<42).map { index in
            "Paragraph \(index) " + String(repeating: "reader preference text ", count: 9)
                + "\n\n---"
        }.joined(separator: "\n\n")
        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer {
            body.debugSetCollectionUserInteractingForTesting(nil)
            window.isHidden = true
        }

        body.layoutIfNeeded()
        let collection = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collection.layoutIfNeeded()
        body.debugScrollItemIntoViewForTesting(max(0, body.debugRenderedSegmentCountForTesting / 2))
        body.scrollViewWillBeginDragging(collection)
        body.debugSetCollectionUserInteractingForTesting(true)
        let anchorBefore = try #require(body.debugVisibleAnchorForTesting())
        let replacementsBefore = body.debugLayoutReplaceCountForTesting

        body.applyReaderPreferences(.init(textScale: 1.3, spacing: .relaxed))
        await drainMainQueue()
        collection.layoutIfNeeded()

        #expect(body.debugLayoutReplaceCountForTesting == replacementsBefore)
        let anchorDuring = try #require(body.debugVisibleAnchorForTesting())
        #expect(anchorDuring.item == anchorBefore.item)
        #expect(abs(anchorDuring.screenY - anchorBefore.screenY) < 1)

        body.debugSetCollectionUserInteractingForTesting(false)
        body.scrollViewDidEndDragging(collection, willDecelerate: false)
        let applied = await waitForTimelineCondition(timeoutMs: 2_000) { @MainActor in
            body.debugLayoutReplacementReasonsForTesting.contains(.readerPreferences)
        }
        #expect(applied)
        body.layoutIfNeeded()
        collection.layoutIfNeeded()
        let anchorAfter = try #require(body.debugVisibleAnchorForTesting())
        #expect(anchorAfter.item == anchorBefore.item)
        #expect(abs(anchorAfter.screenY - anchorBefore.screenY) < 1)
    }

    @MainActor
    @Test("a will-display height miss replaces the layout after the display pass")
    func willDisplayMissReplacesLayoutAfterTheDisplayPass() async throws {
        let content = (0..<30).map { index in
            "```swift\nlet value\(index) = \"\(String(repeating: "wide ", count: 30))\"\n```"
        }.joined(separator: "\n\n")
        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        body.layoutIfNeeded()
        let collection = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collection.layoutIfNeeded()
        let item = body.debugRenderedSegmentCountForTesting - 3
        body.debugForceRenderAheadMissForTesting(item: item, estimate: 44)
        let replacementsBeforeMiss = body.debugLayoutReplaceCountForTesting

        scrollProduction(body: body, collection: collection, item: item)
        #expect(body.debugHasFinalGeometryForTesting(item))
        #expect(body.debugWillDisplayRenderAheadMissCountForTesting > 0)
        // The miss committed a height, but the swap belongs to a later turn:
        // replacing the layout inside the pass that prepared these cells left
        // them in the hierarchy with no index path, drawing at the old size.
        #expect(
            body.debugLayoutReplaceCountForTesting == replacementsBeforeMiss,
            "the display pass replaced the layout it was still preparing cells for"
        )
        #expect(body.debugNeedsLayoutReplaceAfterInteractionForTesting)

        await drainMainQueue()
        body.debugLayoutVisibleMarkdownCellsForTesting()

        // The synchronous layout replacement can recycle the original cell;
        // center the now-final item once more before comparing live fitting.
        body.debugScrollItemIntoViewForTesting(item)
        body.debugScrollItemIntoViewForTesting(item)
        let activeHeight = try #require(collection.collectionViewLayout.layoutAttributesForItem(
            at: IndexPath(item: item, section: 0)
        )?.frame.height)
        let fittingHeight = try #require(body.debugFittingHeightForTesting(item))

        #expect(abs(activeHeight - fittingHeight) < 1)
        #expect(body.debugLayoutReplaceCountForTesting > replacementsBeforeMiss)
        #expect(body.debugLayoutReplacementReasonsForTesting.contains(.visibleReconciliation))
    }

    /// A text-size change re-flows the shared reader body in place. Any cell
    /// that appears before its new height is settled must leave the pass that
    /// displayed it with an index path, or it keeps drawing at the old size.
    @MainActor
    @Test("a text-size change strands no cell and overlaps no paragraph")
    func textSizeChangeStrandsNoCell() async throws {
        let content = (0..<40).map { index in
            "Paragraph \(index) says the same calm thing a chapter says, long enough to wrap on a phone.\n\n---"
        }.joined(separator: "\n\n")
        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            readerPreferences: .init(textScale: FullScreenReaderPreferences.standardTextScale)
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let collection = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        await settle(body: body, collection: collection)
        let standard = drawnParagraphRows(in: body, window: window)
        #expect(standard.count >= 4, "the body drew no paragraphs: \(standard.count)")
        assertRowsAreOrderedAndDisjoint(standard, stage: "standard text size", collection: collection)

        body.applyReaderPreferences(
            .init(textScale: FullScreenReaderPreferences.maximumTextScale)
        )
        await settle(body: body, collection: collection)

        let larger = drawnParagraphRows(in: body, window: window)
        #expect(larger.count >= 4, "the body drew almost nothing after the change")
        assertRowsAreOrderedAndDisjoint(
            larger,
            stage: "after the live text-size change",
            collection: collection
        )
        #expect(
            larger.map(\.frame) != standard.map(\.frame),
            "the body did not re-flow, so this is not the live text-size path"
        )
    }

    @MainActor
    @Test("continuous flick presents viewport cells before lift")
    func continuousFlickPresentsViewportCellsBeforeLift() throws {
        let content = (0..<80).map { index in
            "```text\nrunway block \(index) \(String(repeating: "word ", count: 16))\n```"
        }.joined(separator: "\n\n")
        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer {
            body.debugSetCollectionUserInteractingForTesting(nil)
            window.isHidden = true
        }

        body.layoutIfNeeded()
        let collection = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collection.layoutIfNeeded()
        #expect(body.debugRenderedSegmentCountForTesting == 80)

        body.scrollViewWillBeginDragging(collection)
        body.debugSetCollectionUserInteractingForTesting(true)
        body.debugResetOffsetWriteReasonsForTesting()
        let replacementsBeforeFlick = body.debugLayoutReplaceCountForTesting
        let deepItem = body.debugRenderedSegmentCountForTesting - 8
        scrollProduction(body: body, collection: collection, item: deepItem)

        let visibleItems = collection.indexPathsForVisibleItems.map(\.item).sorted()
        #expect(!visibleItems.isEmpty)
        #expect(visibleItems.contains(where: { $0 >= deepItem - 2 }))
        for item in visibleItems {
            if case .image = body.debugRenderedSegmentsForTesting[item] {
                continue
            }
            #expect(
                body.debugIsItemPresentedForTesting(item),
                "item \(item) stayed blank during the in-progress flick"
            )
        }
        #expect(body.debugOffsetWriteReasonsForTesting.isEmpty)
        #expect(body.debugVisibleHeightCorrectionDuringInteractionCountForTesting == 0)
        #expect(body.debugLayoutReplaceCountForTesting == replacementsBeforeFlick)
        #expect(body.debugNeedsLayoutReplaceAfterInteractionForTesting)
    }

    @MainActor
    @Test("multi-stop ride presents every viewport before lift")
    func multiStopRidePresentsEveryViewportBeforeLift() throws {
        let content = (0..<80).map { index in
            "```text\nride block \(index) \(String(repeating: "word ", count: 16))\n```"
        }.joined(separator: "\n\n")
        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer {
            body.debugSetCollectionUserInteractingForTesting(nil)
            window.isHidden = true
        }

        body.layoutIfNeeded()
        let collection = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collection.layoutIfNeeded()

        body.scrollViewWillBeginDragging(collection)
        body.debugSetCollectionUserInteractingForTesting(true)
        body.debugResetOffsetWriteReasonsForTesting()
        let replacementsBeforeRide = body.debugLayoutReplaceCountForTesting
        let stops = [0, 20, 40, 60, 72]

        for stop in stops {
            scrollProduction(body: body, collection: collection, item: stop)
            let visibleItems = collection.indexPathsForVisibleItems.map(\.item).sorted()
            #expect(!visibleItems.isEmpty, "stop \(stop) had no visible cells")
            #expect(visibleItems.contains(where: { abs($0 - stop) <= 3 }), "stop \(stop) did not land near the target")
            for item in visibleItems {
                #expect(
                    body.debugIsItemPresentedForTesting(item),
                    "item \(item) stayed blank at ride stop \(stop)"
                )
            }
        }

        #expect(body.debugOffsetWriteReasonsForTesting.isEmpty)
        #expect(body.debugVisibleHeightCorrectionDuringInteractionCountForTesting == 0)
        #expect(body.debugLayoutReplaceCountForTesting == replacementsBeforeRide)

        let anchorBeforeLift = try #require(body.debugVisibleAnchorForTesting())
        body.debugSetCollectionUserInteractingForTesting(false)
        body.scrollViewDidEndDragging(collection, willDecelerate: false)
        collection.layoutIfNeeded()

        let visibleAfterLift = collection.indexPathsForVisibleItems.map(\.item).sorted()
        #expect(!visibleAfterLift.isEmpty)
        for item in visibleAfterLift {
            #expect(body.debugIsItemPresentedForTesting(item))
        }
        let anchorAfterLift = try #require(body.debugVisibleAnchorForTesting())
        #expect(anchorAfterLift.item == anchorBeforeLift.item)
        #expect(abs(anchorAfterLift.screenY - anchorBeforeLift.screenY) < 1)
    }

    /// A file reader opens a segment at every heading. On the first pass down a
    /// long file each section used to arrive at its character-count estimate,
    /// leaving a tall gap above the next heading (or its last lines clipped)
    /// until the finger lifted.
    @MainActor
    @Test(
        "sections arrive at their measured height on the first scroll down a file",
        arguments: [CGSize(width: 744, height: 1133), CGSize(width: 393, height: 852)]
    )
    func firstScrollShowsSectionsAtMeasuredHeight(screen: CGSize) async throws {
        let content = (0..<48).map { index in
            let paragraphs = (0..<(1 + index % 4)).map { paragraph in
                "Section \(index) paragraph \(paragraph) "
                    + String(repeating: "reads like ordinary prose ", count: 3 + (index + paragraph) % 9)
            }
            let heading = index % 3 == 2 ? "### Detail \(index)" : "## Section \(index)"
            return ([heading] + paragraphs).joined(separator: "\n\n")
        }.joined(separator: "\n\n")
        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            sourceFilePath: "/Users/alex/notes/guide.md",
            centersReadingColumn: true
        )
        let window = makeTestWindow(frame: CGRect(origin: .zero, size: screen))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer {
            body.debugSetCollectionUserInteractingForTesting(nil)
            window.isHidden = true
        }

        body.layoutIfNeeded()
        let collection = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collection.layoutIfNeeded()
        #expect(body.debugRenderedSegmentCountForTesting == 48, "each heading opens its own segment")

        body.scrollViewWillBeginDragging(collection)
        body.debugSetCollectionUserInteractingForTesting(true)
        body.debugResetOffsetWriteReasonsForTesting()
        let replacementsBeforeRide = body.debugLayoutReplaceCountForTesting

        var mismatches: [String] = []
        var seen = Set<Int>()
        func inspectNewlyVisibleItems() throws {
            for item in collection.indexPathsForVisibleItems.map(\.item).sorted() where seen.insert(item).inserted {
                let shown = try #require(collection.layoutAttributesForItem(at: IndexPath(item: item, section: 0))).frame.height
                let measured = try #require(body.debugFittingHeightForTesting(item))
                if abs(shown - measured) >= 1 {
                    mismatches.append("item \(item) first shown \(shown) pt, measures \(measured) pt")
                }
            }
        }
        while true {
            // Render-ahead runs between the frames of a real drag; a height it
            // settles can shorten the content and bring the last items in.
            await body.debugWaitForDocumentPreparationForTesting()
            collection.layoutIfNeeded()
            try inspectNewlyVisibleItems()
            let maximumY = collection.contentSize.height - collection.bounds.height
                + collection.adjustedContentInset.bottom
            guard collection.contentOffset.y < maximumY - 1 else { break }
            collection.setContentOffset(
                CGPoint(x: 0, y: min(maximumY, collection.contentOffset.y + collection.bounds.height * 0.8)),
                animated: false
            )
            body.scrollViewDidScroll(collection)
            collection.layoutIfNeeded()
            try inspectNewlyVisibleItems()
        }

        #expect(
            seen.count == 48,
            "the ride showed every section; never shown: \((0..<48).filter { !seen.contains($0) })"
        )
        #expect(mismatches.isEmpty, "\(mismatches)")
        #expect(body.debugOffsetWriteReasonsForTesting.isEmpty)
        #expect(body.debugLayoutReplaceCountForTesting == replacementsBeforeRide)
    }

    @MainActor
    @Test("cold raster and SVG misses stay hidden until prepared geometry is active")
    func coldInternalImageMissesWaitForPreparedGeometry() async throws {
        let raster = try #require(Self.pngData(size: CGSize(width: 80, height: 240)))
        let fixtures: [(name: String, data: Data)] = [
            ("cold.png", raster),
            ("cold.svg", Self.svgData),
        ]

        for fixture in fixtures {
            NativeMarkdownImageView.debugResetPreparedArtifactsForTesting()
            let gate = ReaderImageGate(dataBySuffix: [fixture.name: fixture.data])
            let prefix = (0..<30).map { index in
                "```text\nrunway block \(index) \(String(repeating: "word ", count: 12))\n```"
            }.joined(separator: "\n\n")
            // A tail long enough that the viewport can sit past the image
            // without being clamped to the document's end: growth above a
            // viewport pinned at the end can only be absorbed by a jump.
            let tail = (0..<12).map { index in
                "```text\ntail block \(index) \(String(repeating: "word ", count: 12))\n```"
            }.joined(separator: "\n\n")
            let content = prefix + "\n\n![cold](\(fixture.name))\n\n" + tail
            let body = NativeFullScreenMarkdownBody(
                content: content,
                palette: ThemeID.dark.palette,
                reviewCommentSelectionRouter: nil,
                reviewCommentSourceContext: nil,
                resourceAccess: MarkdownResourceAccess(
                    identity: .init(
                        workspaceID: "cold-\(fixture.name)",
                        serverBaseURL: testUnwrap(URL(string: "https://server.example.com"))
                    ),
                    fetchWorkspaceFile: served { _, path in try await gate.fetch(path: path) }
                ),
                sourceFilePath: "docs/cold.md"
            )
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
            window.addSubview(body)
            body.frame = window.bounds
            window.makeKeyAndVisible()
            defer { window.isHidden = true }

            body.layoutIfNeeded()
            let collection = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
            collection.layoutIfNeeded()
            let imageItem = try #require(body.debugRenderedSegmentsForTesting.firstIndex {
                if case .image(_, let url, _) = $0 { return url.path.hasSuffix(fixture.name) }
                return false
            })

            scrollProduction(body: body, collection: collection, item: imageItem)
            collection.layoutIfNeeded()
            #expect(!body.debugHasFinalGeometryForTesting(imageItem))
            #expect(!body.debugIsItemPresentedForTesting(imageItem))
            #expect(body.debugWillDisplayRenderAheadMissCountForTesting > 0)

            let imageFrame = try #require(collection.collectionViewLayout.layoutAttributesForItem(
                at: IndexPath(item: imageItem, section: 0)
            )?.frame)
            let maximumY = max(
                -collection.adjustedContentInset.top,
                collection.contentSize.height - collection.bounds.height
                    + collection.adjustedContentInset.bottom
            )
            collection.contentOffset.y = min(imageFrame.maxY + 8, maximumY)
            collection.layoutIfNeeded()
            // The display pass commits heights and leaves the replacement to the
            // height flush, which also re-fits the cells it can see. Let that
            // settle before measuring the baseline: this test is about what the
            // image's own commit does to the viewport.
            for _ in 0..<3 {
                await drainMainQueue()
                collection.layoutIfNeeded()
            }
            let anchorBefore = try #require(body.debugVisibleAnchorForTesting())
            let commitsBefore = body.debugGeometryCommitCountForTesting
            let replacementsBefore = body.debugLayoutReplaceCountForTesting

            await gate.release()
            let committed = await waitForTimelineCondition(timeoutMs: 3_000) { @MainActor in
                body.debugHasFinalGeometryForTesting(imageItem)
            }
            #expect(committed)
            collection.layoutIfNeeded()
            let anchorAfter = try #require(body.debugVisibleAnchorForTesting())
            #expect(anchorAfter.item == anchorBefore.item)
            #expect(abs(anchorAfter.screenY - anchorBefore.screenY) < 1)
            #expect(body.debugGeometryCommitCountForTesting > commitsBefore)
            #expect(body.debugLayoutReplaceCountForTesting > replacementsBefore)
            #expect(body.debugVisibleHeightCorrectionDuringInteractionCountForTesting == 0)
            #expect(NativeMarkdownImageView.debugPreparedOperationCountForTesting == 1)

            scrollProduction(body: body, collection: collection, item: imageItem)
            let presented = await waitForTimelineCondition(timeoutMs: 3_000) { @MainActor in
                body.debugIsItemPresentedForTesting(imageItem)
            }
            #expect(presented)
            let activeHeight = try #require(collection.collectionViewLayout.layoutAttributesForItem(
                at: IndexPath(item: imageItem, section: 0)
            )?.frame.height)
            let fittingHeight = try #require(body.debugFittingHeightForTesting(imageItem))
            #expect(abs(activeHeight - fittingHeight) < 1)
            #expect(abs((body.debugReservedHeightForTesting(imageItem) ?? 0) - fittingHeight) < 1)
        }
    }

    @MainActor
    @Test("synchronous opening runway has an item budget")
    func initialRunwayIsBounded() throws {
        let content = (0..<80).map { index in
            "```text\nsmall block \(index)\n```"
        }.joined(separator: "\n\n")
        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        body.layoutIfNeeded()

        #expect(body.debugInitialSynchronousPreparationItemCountForTesting <= 8)
        #expect(body.debugRenderedSegmentCountForTesting == 80)
    }

    @MainActor
    @Test("a non-scrolling inline reader lays out one viewport of a long text segment, a scrolling reader all of it")
    func inlineReaderTrimsLongTextToViewport() throws {
        // One merged text segment, still under `textSegmentCharacterLimit`.
        let content = (1...60).map { index in
            "## Section \(index)\n\n- first point \(index)\n- second point \(index)\n\nParagraph \(index) explains the section at some length so that it wraps."
        }.joined(separator: "\n\n")

        func reservedTextHeight(
            allowsVerticalScrolling: Bool,
            handOff intent: FullScreenMarkdownViewportIntent? = nil
        ) throws -> CGFloat {
            let body = NativeFullScreenMarkdownBody(
                content: content,
                palette: ThemeID.dark.palette,
                reviewCommentSelectionRouter: nil,
                reviewCommentSourceContext: nil,
                allowsVerticalBounce: false,
                allowsVerticalScrolling: allowsVerticalScrolling,
                visibleHeightCeiling: 400
            )
            if let intent { body.restoreViewportAfterMutableTransition(intent) }
            // The tool row sizes its viewport after the reader's first layout, so
            // the reader first lays out far shorter than the ceiling.
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 84))
            window.addSubview(body)
            body.frame = window.bounds
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            body.layoutIfNeeded()
            #expect(body.debugRenderedSegmentCountForTesting == 1)
            return try #require(body.debugReservedHeightForTesting(0))
        }

        let inline = try reservedTextHeight(allowsVerticalScrolling: false)
        let scrolling = try reservedTextHeight(allowsVerticalScrolling: true)
        #expect(inline >= 400, "the trimmed text must still fill the tallest viewport the owner can give it")
        #expect(inline < scrolling / 4)

        // A stream that finished at the tail hands the reader a tail position,
        // which only the whole text can show.
        let handedOffTail = try reservedTextHeight(allowsVerticalScrolling: false, handOff: .tail)
        #expect(abs(handedOffTail - scrolling) < 1)
        let handedOffTop = try reservedTextHeight(allowsVerticalScrolling: false, handOff: .top)
        #expect(abs(handedOffTop - inline) < 1)
    }

    @MainActor
    @Test("items that start in the visible viewport settle before first layout once the runway budget is spent")
    func visibleItemsSettleUpFrontPastTheRunwayBudget() {
        // The table costs far more than the 8 ms opening budget, so the code
        // blocks after it can only be settled by the visible-viewport rule.
        let rows = (1...8).map {
            "| 01:4\($0):42 | row \($0) evidence long enough to wrap in a narrow column so the table takes real layout time |"
        }
        let content = (["| Time | Evidence |", "| --- | --- |"] + rows).joined(separator: "\n")
            + "\n\n"
            + (1...3).map { "```text\nblock \($0)\n```" }.joined(separator: "\n\n")
        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        body.layoutIfNeeded()

        #expect(body.debugRenderedSegmentCountForTesting == 4)
        #expect(body.debugWillDisplayRenderAheadMissCountForTesting == 0)
    }

    @MainActor
    @Test("production runway prepares every kind at canonical widths in both scroll directions")
    func productionPathAllKindsWidthMatrix() async throws {
        NativeMarkdownImageView.debugResetPreparedArtifactsForTesting()
        let raster = try #require(Self.pngData(size: CGSize(width: 80, height: 160)))
        let svg = Self.svgData
        let content = Self.allKindsDocument
        let baseURL = testUnwrap(URL(string: "https://server.example.com"))

        for width: CGFloat in [375, 393, 430] {
            let body = NativeFullScreenMarkdownBody(
                content: content,
                palette: ThemeID.dark.palette,
                reviewCommentSelectionRouter: nil,
                reviewCommentSourceContext: nil,
                resourceAccess: MarkdownResourceAccess(
                    identity: .init(
                        workspaceID: "reader-width-matrix-\(Int(width))",
                        serverBaseURL: baseURL
                    ),
                    fetchWorkspaceFile: served { _, path in
                        path.hasSuffix("diagram.svg") ? svg : raster
                    }
                ),
                sourceFilePath: "docs/matrix.md"
            )
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: 844))
            window.addSubview(body)
            body.frame = window.bounds
            window.makeKeyAndVisible()
            defer { window.isHidden = true }

            body.layoutIfNeeded()
            let collection = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
            collection.layoutIfNeeded()
            let items = Array(body.debugRenderedSegmentsForTesting.indices)
            for item in items + items.reversed() {
                scrollProduction(body: body, collection: collection, item: item)
                let ready = await waitForTimelineCondition(timeoutMs: 3_000) { @MainActor in
                    body.debugHasFinalGeometryForTesting(item)
                }
                #expect(ready, "item \(item) did not become ready at width \(width)")
                if collection.indexPathsForVisibleItems.contains(IndexPath(item: item, section: 0)) {
                    let reserved = try #require(body.debugReservedHeightForTesting(item))
                    let fitting = try #require(body.debugFittingHeightForTesting(item))
                    #expect(abs(reserved - fitting) < 1)
                }
            }

            let canonicalWidth = width - 24
            #expect(abs((body.debugCanonicalContentWidthForTesting ?? 0) - canonicalWidth) < 0.5)
            let allViews = timelineAllViews(in: body)
            let mermaidViews = allViews.compactMap { $0 as? NativeMermaidBlockView }
            let latexViews = allViews.compactMap { $0 as? NativeLatexBlockView }
            let imageViews = allViews.compactMap { $0 as? NativeMarkdownImageView }
            #expect(!mermaidViews.isEmpty)
            #expect(!latexViews.isEmpty)
            #expect(imageViews.count >= 2)
            #expect(mermaidViews.allSatisfy { abs(($0.debugRasterWidthForTesting ?? 0) - canonicalWidth) < 0.5 })
            #expect(latexViews.allSatisfy { abs(($0.debugRenderWidthForTesting ?? 0) - canonicalWidth) < 0.5 })
            #expect(imageViews.allSatisfy { abs(($0.debugPreparedDisplayWidthForTesting ?? 0) - canonicalWidth) < 0.5 })
            #expect(mermaidViews.allSatisfy { $0.debugRenderCountForTesting == 1 })
            #expect(latexViews.allSatisfy { $0.debugRenderCountForTesting == 1 })
            #expect(imageViews.allSatisfy { $0.debugHasPreparedArtifactForTesting })
            #expect(body.debugSynchronousScrollSettlementCountForTesting == 0)
            #expect(body.debugMaxRenderAheadItemsPerSliceForTesting <= 2)
        }
    }

    @MainActor
    @Test("line-anchor gutter overlays canonical graphical content width")
    func lineAnchorUsesCanonicalGraphicalWidthWithoutRerender() async throws {
        NativeMarkdownImageView.debugResetPreparedArtifactsForTesting()
        let raster = try #require(Self.pngData(size: CGSize(width: 80, height: 160)))
        let anchor = try #require(SourceLineAnchor(startLine: 1, endLine: 1))
        let width: CGFloat = 393
        let body = NativeFullScreenMarkdownBody(
            content: Self.allKindsDocument,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            resourceAccess: MarkdownResourceAccess(
                identity: .init(
                    workspaceID: "line-anchor-width",
                    serverBaseURL: testUnwrap(URL(string: "https://server.example.com"))
                ),
                fetchWorkspaceFile: served { _, path in
                    path.hasSuffix("diagram.svg") ? Self.svgData : raster
                }
            ),
            sourceFilePath: "docs/anchored.md",
            lineAnchor: anchor,
            focusLineAnchor: false
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        body.layoutIfNeeded()
        let collection = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collection.layoutIfNeeded()
        for item in body.debugRenderedSegmentsForTesting.indices {
            scrollProduction(body: body, collection: collection, item: item)
            _ = await waitForTimelineCondition(timeoutMs: 3_000) { @MainActor in
                body.debugHasFinalGeometryForTesting(item)
            }
        }
        await drainMainQueue()
        body.debugLayoutVisibleMarkdownCellsForTesting()

        let canonicalWidth = width - 24
        let allViews = timelineAllViews(in: body)
        let mermaid = allViews.compactMap { $0 as? NativeMermaidBlockView }
        let latex = allViews.compactMap { $0 as? NativeLatexBlockView }
        let images = allViews.compactMap { $0 as? NativeMarkdownImageView }
        #expect(!mermaid.isEmpty)
        #expect(!latex.isEmpty)
        #expect(images.count >= 2)
        let laidOutMermaid = mermaid.filter { $0.bounds.width > 0 }
        let laidOutLatex = latex.filter { $0.bounds.width > 0 }
        let laidOutImages = images.filter { $0.bounds.width > 0 }
        #expect(!laidOutMermaid.isEmpty)
        #expect(!laidOutLatex.isEmpty)
        #expect(laidOutImages.count >= 2)
        #expect(
            laidOutMermaid.allSatisfy { abs($0.bounds.width - canonicalWidth) < 0.5 },
            "mermaid bounds=\(laidOutMermaid.map { $0.bounds.width }) canonical=\(canonicalWidth)"
        )
        #expect(
            laidOutLatex.allSatisfy { abs($0.bounds.width - canonicalWidth) < 0.5 },
            "latex bounds=\(laidOutLatex.map { $0.bounds.width }) canonical=\(canonicalWidth)"
        )
        #expect(
            laidOutImages.allSatisfy { abs($0.bounds.width - canonicalWidth) < 0.5 },
            "image bounds=\(laidOutImages.map { $0.bounds.width }) canonical=\(canonicalWidth)"
        )
        #expect(mermaid.allSatisfy { abs(($0.debugRasterWidthForTesting ?? 0) - canonicalWidth) < 0.5 })
        #expect(latex.allSatisfy { abs(($0.debugRenderWidthForTesting ?? 0) - canonicalWidth) < 0.5 })
        #expect(images.allSatisfy { abs(($0.debugPreparedDisplayWidthForTesting ?? 0) - canonicalWidth) < 0.5 })
        #expect(
            laidOutMermaid.allSatisfy { $0.debugRenderCountForTesting == 1 },
            "mermaid render counts=\(laidOutMermaid.map { $0.debugRenderCountForTesting })"
        )
        #expect(laidOutLatex.allSatisfy { $0.debugRenderCountForTesting == 1 })
    }

    @MainActor
    @Test(
        "a line anchor deeper than the opening runway opens scrolled and highlighted",
        arguments: [45, 160]
    )
    func deepLineAnchorOpensFocused(targetParagraph: Int) async throws {
        // Every fifth block is a code fence, whose real height is far from its
        // estimate. The reader settles about 1.5 viewports when it opens; the target
        // is far past that, so its place on first open is an estimate unless the
        // reader measures what lies above it.
        var lines: [String] = []
        var targetLine = 1
        for n in 0..<(targetParagraph + 40) {
            if n == targetParagraph { targetLine = lines.count + 1 }
            if n % 5 == 4 {
                lines += ["```swift", "let value\(n) = \(n)", "let other\(n) = value\(n) + 1", "```", ""]
            } else {
                lines += ["Paragraph \(n) has enough prose to wrap onto a second line on a phone screen, and then some.", ""]
            }
        }
        let anchor = try #require(SourceLineAnchor(startLine: targetLine, endLine: targetLine))
        let body = NativeFullScreenMarkdownBody(
            content: lines.joined(separator: "\n"),
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            sourceFilePath: "docs/deep.md",
            lineAnchor: anchor
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        body.layoutIfNeeded()
        let collection = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        let opened = await waitForTimelineCondition(timeoutMs: 3_000) { @MainActor in
            body.layoutIfNeeded()
            collection.layoutIfNeeded()
            return collection.contentOffset.y > 0
        }
        await settle(body: body, collection: collection)

        let viewport = body.debugLineAnchorViewportHeightForTesting
        let frame = try #require(body.debugLineAnchorFirstTargetFrameForTesting)
        let focusY = try #require(body.debugLineAnchorFirstVisibleTargetMidYForTesting)
        #expect(frame.minY > viewport * 4 / 3, "the fixture is not deeper than the opening runway: \(frame.minY)")
        #expect(opened, "offset stayed at \(collection.contentOffset.y)")
        #expect(body.debugLineAnchorVisibleHighlightGeometryCountForTesting == 1)
        #expect(
            abs(focusY - viewport / 3) <= viewport * 0.18,
            "target midY \(focusY) of a \(viewport) pt viewport"
        )
    }

    @MainActor
    @Test("chat publishes raster metadata geometry before joined decode completes")
    func chatPublishesRasterMetadataBeforeDecode() async throws {
        NativeMarkdownImageView.debugResetPreparedArtifactsForTesting()
        let decodeGate = ReaderDecodeGate()
        NativeMarkdownImageView.debugRasterDecodeGateForTesting = {
            await decodeGate.wait()
        }
        defer {
            NativeMarkdownImageView.debugRasterDecodeGateForTesting = nil
        }

        let data = try #require(Self.pngData(size: CGSize(width: 80, height: 240)))
        let markdown = AssistantMarkdownContentView()
        markdown.frame = CGRect(x: 0, y: 0, width: 320, height: 500)
        let window = makeTestWindow(frame: markdown.frame)
        window.addSubview(markdown)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        markdown.apply(configuration: .make(
            content: "![chat raster](chat.png)",
            isStreaming: false,
            themeID: .dark,
            resourceAccess: MarkdownResourceAccess(
                identity: .init(
                    workspaceID: "chat-metadata",
                    serverBaseURL: testUnwrap(URL(string: "https://server.example.com"))
                ),
                fetchWorkspaceFile: served { _, _ in data }
            ),
            sourceFilePath: "docs/chat.md",
            renderingMode: .live
        ))
        markdown.layoutIfNeeded()

        let metadataPublished = await waitForTimelineCondition(timeoutMs: 2_000) { @MainActor in
            guard let imageView = timelineFirstView(ofType: NativeMarkdownImageView.self, in: markdown) else {
                return false
            }
            return (imageView.debugPixelReservedHeightForTesting ?? 0) > 180
                && !imageView.debugHasPreparedArtifactForTesting
        }
        let imageView = timelineFirstView(ofType: NativeMarkdownImageView.self, in: markdown)
        let decodeIsWaiting = await decodeGate.isWaiting
        #expect(
            metadataPublished,
            "metadata height=\(String(describing: imageView?.debugPixelReservedHeightForTesting)) decodeWaiting=\(decodeIsWaiting) imageView=\(imageView != nil)"
        )

        await decodeGate.release()
        let decoded = await waitForTimelineCondition(timeoutMs: 2_000) { @MainActor in
            guard let imageView = timelineFirstView(ofType: NativeMarkdownImageView.self, in: markdown) else {
                return false
            }
            return timelineAllImageViews(in: imageView).contains { $0.image != nil }
        }
        #expect(decoded)
    }

    @MainActor
    @Test("SVG runway commits metadata without constructing WebKit until display")
    func svgRunwayUsesMetadataOnlyUntilDisplay() async throws {
        NativeMarkdownImageView.debugResetPreparedArtifactsForTesting()
        let gate = ReaderImageGate(dataBySuffix: ["diagram.svg": Self.svgData])
        let prefix = (0..<35).map { "Tall prefix paragraph \($0) " + String(repeating: "word ", count: 18) }
            .joined(separator: "\n\n")
        let content = prefix + "\n\n![vector](diagram.svg)\n\nTrailing text."
        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            resourceAccess: MarkdownResourceAccess(
                identity: .init(
                    workspaceID: "svg-gate",
                    serverBaseURL: testUnwrap(URL(string: "https://server.example.com"))
                ),
                fetchWorkspaceFile: served { _, path in try await gate.fetch(path: path) }
            ),
            sourceFilePath: "docs/svg.md"
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        body.layoutIfNeeded()
        let collection = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collection.layoutIfNeeded()
        let svgItem = try #require(body.debugRenderedSegmentsForTesting.firstIndex {
            if case .image(_, let url, _) = $0 { return url.path.hasSuffix("diagram.svg") }
            return false
        })

        // Ask the production prefetch callback for the offscreen item, then
        // release metadata while it remains outside the viewport.
        body.collectionView(collection, prefetchItemsAt: [IndexPath(item: svgItem, section: 0)])
        await gate.release()
        let preparedOffscreen = await waitForTimelineCondition(timeoutMs: 3_000) { @MainActor in
            timelineAllViews(in: body)
                .compactMap { $0 as? NativeMarkdownImageView }
                .contains { $0.debugIsSVGArtifactForTesting }
        }
        #expect(preparedOffscreen)
        let offscreenSVGViews = timelineAllViews(in: body)
            .compactMap { $0 as? NativeMarkdownImageView }
            .filter(\.debugIsSVGArtifactForTesting)
        #expect(!offscreenSVGViews.isEmpty)
        #expect(offscreenSVGViews.allSatisfy { !$0.debugHasSVGWebViewForTesting })

        scrollProduction(body: body, collection: collection, item: svgItem)
        let activated = await waitForTimelineCondition(timeoutMs: 3_000) { @MainActor in
            timelineAllViews(in: collection)
                .compactMap { $0 as? NativeMarkdownImageView }
                .contains { $0.debugHasSVGWebViewForTesting }
        }
        #expect(activated)
    }

    @MainActor
    @Test("runway and display waiters join one prepared raster operation")
    func imageWaitersJoinPreparedArtifactWork() async throws {
        NativeMarkdownImageView.debugResetPreparedArtifactsForTesting()
        let data = try #require(Self.pngData(size: CGSize(width: 80, height: 160)))
        let gate = ReaderImageGate(dataBySuffix: ["joined.png": data])
        let url = testUnwrap(URL(string: "https://server.example.com/workspaces/join/raw/joined.png"))
        let runway = NativeMarkdownImageView()
        let display = NativeMarkdownImageView()
        for (view, preparesForDisplay) in [(runway, false), (display, true)] {
            view.apply(
                url: url,
                alt: "joined",
                fetchWorkspaceFile: served { _, path in try await gate.fetch(path: path) },
                fetchSessionFile: nil,
                renderingMode: .staticReader,
                preferredDisplayWidth: 369,
                preparesForDisplay: preparesForDisplay
            )
        }

        await gate.release()
        let bothReady = await waitForTimelineCondition(timeoutMs: 3_000) { @MainActor in
            runway.debugHasPreparedArtifactForTesting
                && display.debugHasPreparedArtifactForTesting
        }
        #expect(bothReady)
        let fetchCount = await gate.fetchCount
        #expect(fetchCount == 1)
        #expect(NativeMarkdownImageView.debugPreparedOperationCountForTesting == 1)
    }

    @MainActor
    @Test("graphical eviction keeps committed geometry and anchor on production redisplay")
    func graphicalEvictionRetainsGeometry() async throws {
        let body = NativeFullScreenMarkdownBody(
            content: Self.allKindsDocument,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        body.layoutIfNeeded()
        let collection = try #require(timelineFirstView(ofType: UICollectionView.self, in: body))
        collection.layoutIfNeeded()
        let item = try #require(body.debugRenderedSegmentsForTesting.firstIndex {
            if case .mermaidDiagram = $0 { return true }
            return false
        })
        scrollProduction(body: body, collection: collection, item: item)
        let height = try #require(body.debugReservedHeightForTesting(item))
        let replacementsBeforeEviction = body.debugLayoutReplaceCountForTesting
        let commitsBeforeEviction = body.debugGeometryCommitCountForTesting
        let anchorBeforeEviction = try #require(body.debugVisibleAnchorForTesting())
        scrollProduction(body: body, collection: collection, item: body.debugRenderedSegmentCountForTesting - 1)
        body.debugEvictGraphicalArtifactForTesting(item)
        scrollProduction(body: body, collection: collection, item: item)
        let anchorAfterRedisplay = try #require(body.debugVisibleAnchorForTesting())
        await drainMainQueue()
        let afterDrain = try #require(body.debugVisibleAnchorForTesting())
        #expect(body.debugReservedHeightForTesting(item) == height)
        #expect(anchorAfterRedisplay.item == anchorBeforeEviction.item)
        #expect(abs(anchorAfterRedisplay.screenY - anchorBeforeEviction.screenY) < 1)
        #expect(afterDrain.item == anchorAfterRedisplay.item)
        #expect(abs(afterDrain.screenY - anchorAfterRedisplay.screenY) < 1)
        #expect(body.debugLayoutReplaceCountForTesting == replacementsBeforeEviction)
        #expect(body.debugGeometryCommitCountForTesting == commitsBeforeEviction)
    }

    /// Every paragraph the body draws right now, in the window's space. Parked
    /// segment views live under a hidden host and are not drawn.
    @MainActor
    private func drawnParagraphRows(
        in body: NativeFullScreenMarkdownBody,
        window: UIWindow
    ) -> [(text: String, frame: CGRect)] {
        timelineAllTextViews(in: body).compactMap { textView in
            guard textView.window === window, timelineViewIsVisible(textView) else { return nil }
            let text = timelineRenderedText(of: textView)
            guard !text.isEmpty else { return nil }
            let frame = textView.convert(textView.bounds, to: window)
            guard frame.height > 1 else { return nil }
            return (text, frame)
        }
    }

    /// The condition the reported ghost broke: one ordered stack of rows, none
    /// drawn twice, and nothing drawn over the page that the collection view no
    /// longer indexes. Cells just outside the viewport may live in the tree
    /// without an index path while UIKit holds them; only a drawn one counts.
    @MainActor
    private func assertRowsAreOrderedAndDisjoint(
        _ rows: [(text: String, frame: CGRect)],
        stage: String,
        collection: UICollectionView,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let ordered = rows.sorted { $0.frame.minY < $1.frame.minY }
        let overlaps = zip(ordered, ordered.dropFirst()).compactMap { above, below -> String? in
            guard above.frame.maxY > below.frame.minY + 0.5 else { return nil }
            return "\"\(above.text.prefix(24))\" ends at \(above.frame.maxY), "
                + "over \"\(below.text.prefix(24))\" starting at \(below.frame.minY)"
        }
        #expect(overlaps.isEmpty, "\(stage): \(overlaps)", sourceLocation: sourceLocation)
        let page = CGRect(origin: collection.contentOffset, size: collection.bounds.size)
        let stranded = collection.subviews
            .compactMap { $0 as? UICollectionViewCell }
            .filter { collection.indexPath(for: $0) == nil && $0.frame.intersects(page) }
            .map { cell in
                "\(cell.frame) "
                    + timelineAllTextViews(in: cell).map { "'\(timelineRenderedText(of: $0).prefix(16))'" }.joined()
            }
        #expect(
            stranded.isEmpty,
            "\(stage): cells with no index path are still drawn on the page: \(stranded)",
            sourceLocation: sourceLocation
        )
        let texts = ordered.map(\.text)
        #expect(
            Set(texts).count == texts.count,
            "\(stage): a paragraph is drawn twice",
            sourceLocation: sourceLocation
        )
    }

    /// Runs the passes a reader runs: its own layout, the collection's, and the
    /// main-queue work a re-flow defers.
    @MainActor
    private func settle(
        body: NativeFullScreenMarkdownBody,
        collection: UICollectionView,
        turns: Int = 10
    ) async {
        for _ in 0..<turns {
            body.layoutIfNeeded()
            collection.layoutIfNeeded()
            await drainMainQueue()
        }
        body.debugLayoutVisibleMarkdownCellsForTesting()
        // A cell UIKit removed lingers one run-loop turn; read the hierarchy
        // after the removals it made in the last pass have drained.
        await drainMainQueue()
        await drainMainQueue()
    }

    @MainActor
    private func scrollProduction(
        body: NativeFullScreenMarkdownBody,
        collection: UICollectionView,
        item: Int
    ) {
        guard let frame = collection.collectionViewLayout.layoutAttributesForItem(
            at: IndexPath(item: item, section: 0)
        )?.frame else { return }
        let minimumY = -collection.adjustedContentInset.top
        let maximumY = max(
            minimumY,
            collection.contentSize.height - collection.bounds.height
                + collection.adjustedContentInset.bottom
        )
        collection.setContentOffset(
            CGPoint(x: collection.contentOffset.x, y: min(max(frame.midY - collection.bounds.height / 2, minimumY), maximumY)),
            animated: false
        )
        body.scrollViewDidScroll(collection)
        collection.layoutIfNeeded()
    }

    private static let allKindsDocument = """
    # Reader matrix

    Introductory text with inline math $x^2 + y^2$.

    ```swift
    let value = 42
    ```

    | Kind | Ready |
    | --- | --- |
    | table | yes |

    ---

    ```mermaid
    graph TD
      A[Start] --> B[Ready]
    ```

    ```latex
    \\frac{a + b}{c}
    ```

    ![raster](raster.png)

    ![vector](diagram.svg)

    """ + (0..<30).map { "Trailing paragraph \($0) " + String(repeating: "word ", count: 16) }
        .joined(separator: "\n\n")

    private static let svgData = Data("""
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 100">
      <rect width="200" height="100" fill="#4a90e2"/>
    </svg>
    """.utf8)

    @MainActor
    private static func pngData(size: CGSize) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }.pngData()
    }

    @MainActor
    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func build(_ source: String, baseURL: URL) -> FlatSegment.BuildResult {
        FlatSegment.buildWithSourceLineRanges(
            from: parseCommonMarkLocated(source),
            themeID: .dark,
            workspaceID: "workspace",
            serverBaseURL: baseURL,
            sourceDirectory: "docs",
            mergeAdjacentTextSegments: false
        )
    }
}

@MainActor
private final class ReaderContractTextViewDelegate: NSObject, UITextViewDelegate {}

private actor ReaderDecodeGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isWaiting: Bool { !waiters.isEmpty }

    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private actor ReaderImageGate {
    enum Error: Swift.Error { case missingFixture(String) }

    private let dataBySuffix: [String: Data]
    private var released = false
    private(set) var fetchCount = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(dataBySuffix: [String: Data]) {
        self.dataBySuffix = dataBySuffix
    }

    func fetch(path: String) async throws -> Data {
        fetchCount += 1
        if !released {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
        guard let pair = dataBySuffix.first(where: { path.hasSuffix($0.key) }) else {
            throw Error.missingFixture(path)
        }
        return pair.value
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}
