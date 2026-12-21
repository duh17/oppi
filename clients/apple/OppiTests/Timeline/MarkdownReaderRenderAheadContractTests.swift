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


    /// A text-size change re-flows the shared reader body in place. Any cell
    /// that appears before its new height is settled must leave the pass that
    /// displayed it with an index path, or it keeps drawing at the old size.



    /// A file reader opens a segment at every heading. On the first pass down a
    /// long file each section used to arrive at its character-count estimate,
    /// leaving a tall gap above the next heading (or its last lines clipped)
    /// until the finger lifted.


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
