import Foundation
import SwiftUI
import Testing
import UIKit
import WebKit
@testable import Oppi

/// Layout regression tests for AssistantMarkdownContentView self-sizing.
///
/// Ensures dense markdown with interleaved prose and code blocks produces
/// correct cell heights in the collection view. Guards against regressions
/// if the text view implementation changes (e.g., UILabel ↔ UITextView).
@Suite("AssistantMarkdownContentView Layout")
@MainActor
struct AssistantMarkdownLayoutTests {

    @Test func denseMarkdownProducesCorrectCellHeight() throws {
        let markdown = """
        # Heading

        Some prose text here.

        ```text
        Explain this:
        ```

        More prose between code blocks.

        ```swift
        let x = 1
        ```

        Final paragraph.
        """

        let config = AssistantTimelineRowConfiguration(
            text: markdown,
            isStreaming: false,
            canFork: false,
            onFork: nil,
        )
        let cell = AssistantTimelineRowContentView(configuration: config)

        // Mirror the exact SafeSizingCell path — no container, no pre-layout.
        let fitted = cell.systemLayoutSizeFitting(
            CGSize(width: 370, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .defaultLow
        )

        // Heading + 2 prose + 2 code blocks + spacing ≈ 250pt minimum.
        #expect(fitted.height > 200, "Cell height \(fitted.height) too small — prose or code blocks likely collapsed")
    }

    @Test func collectionViewCellsDoNotOverlap() throws {
        let layout = ChatTimelineController.makeTestLayout()
        let collectionView = UICollectionView(
            frame: CGRect(x: 0, y: 0, width: 393, height: 852),
            collectionViewLayout: layout
        )

        let items: [(String, String)] = [
            ("msg-1", "Short first message."),
            ("msg-2", "# Doc\n\nProse.\n\n```text\nTemplate\n```\n\nMore prose.\n\n```swift\nlet x = 1\n```\n\nEnd."),
            ("msg-3", "Short after long."),
        ]

        let reg = UICollectionView.CellRegistration<UICollectionViewCell, String> { cell, _, itemID in
            guard let text = items.first(where: { $0.0 == itemID })?.1 else { return }
            cell.contentConfiguration = AssistantTimelineRowConfiguration(
                text: text, isStreaming: false, canFork: false, onFork: nil
            )
        }

        let ds = UICollectionViewDiffableDataSource<Int, String>(collectionView: collectionView) { cv, ip, id in
            cv.dequeueConfiguredReusableCell(using: reg, for: ip, item: id)
        }

        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(items.map(\.0))
        ds.apply(snapshot, animatingDifferences: false)
        collectionView.layoutIfNeeded()

        let sorted = collectionView.indexPathsForVisibleItems
            .sorted { $0.item < $1.item }
            .compactMap { collectionView.cellForItem(at: $0) }
            .map(\.frame)

        #expect(sorted.count >= 2)
        for i in 0 ..< sorted.count - 1 {
            let gap = sorted[i + 1].minY - sorted[i].maxY
            #expect(gap >= 0, "Cells \(i) and \(i + 1) overlap by \(-gap)pt")
        }
    }

    /// Regression: markdown images decode asynchronously. Soft layout invalidation
    /// is skipped while detached from bottom, so scroll-away/recycle can leave the
    /// image cut off until another interaction. Size changes must force-invalidate.
    @Test func asyncPNGImageGrowsWhileDetachedFromBottom() async throws {
        let hostSize = CGSize(width: 393, height: 852)
        let layout = ChatTimelineController.makeTestLayout()
        let collectionView = AnchoredCollectionView(
            frame: CGRect(origin: .zero, size: hostSize),
            collectionViewLayout: layout
        )
        let window = makeTestWindow(frame: CGRect(origin: .zero, size: hostSize))
        window.addSubview(collectionView)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let image = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 320)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 80, height: 320))
        }
        let imageData = try #require(image.pngData())

        let items: [(String, AssistantTimelineRowConfiguration)] = [
            (
                "msg-image",
                AssistantTimelineRowConfiguration(
                    text: """
                    Detached markdown image regression fixture.

                    ![Tall chart](fixtures/tall.png)

                    Tail prose under the image.
                    """,
                    isStreaming: false,
                    canFork: false,
                    onFork: nil,
                    resourceAccess: MarkdownResourceAccess(
                        identity: .init(
                            workspaceID: "ws-png",
                            serverBaseURL: URL(string: "https://server.example.com")!
                        ),
                        fetchWorkspaceFile: served { _, _ in
                            try await Task.sleep(for: .milliseconds(80))
                            return imageData
                        }
                    )
                )
            ),
            (
                "msg-after",
                AssistantTimelineRowConfiguration(
                    text: "This row must move down after detached image render.",
                    isStreaming: false,
                    canFork: false,
                    onFork: nil
                )
            ),
        ]

        let registration = UICollectionView.CellRegistration<SafeSizingCell, String> { cell, _, itemID in
            guard let config = items.first(where: { $0.0 == itemID })?.1 else { return }
            cell.contentConfiguration = config
        }
        let dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: collectionView) { cv, ip, id in
            cv.dequeueConfiguredReusableCell(using: registration, for: ip, item: id)
        }

        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(items.map(\.0))
        await dataSource.apply(snapshot, animatingDifferences: false)
        window.layoutIfNeeded()
        collectionView.layoutIfNeeded()

        let firstIP = IndexPath(item: 0, section: 0)
        let initialFirstHeight = try #require(
            collectionView.layoutAttributesForItem(at: firstIP)?.frame.height
        )

        collectionView.isDetachedFromBottom = true
        collectionView.captureDetachedAnchor()
        #expect(collectionView.detachedAnchorIsActive)

        let imageRendered = await waitForTimelineCondition(timeoutMs: 1_800) { @MainActor in
            window.layoutIfNeeded()
            collectionView.layoutIfNeeded()
            guard let firstCell = collectionView.cellForItem(at: firstIP),
                  let imageView = timelineFirstView(ofType: NativeMarkdownImageView.self, in: firstCell.contentView)
            else {
                return false
            }
            return timelineAllImageViews(in: imageView).contains { $0.image != nil && !$0.isHidden }
        }
        #expect(imageRendered, "Expected delayed markdown PNG to decode while detached")

        let reflowed = await waitForTimelineCondition(timeoutMs: 1_400) { @MainActor in
            window.layoutIfNeeded()
            collectionView.layoutIfNeeded()
            guard let firstFrame = collectionView.layoutAttributesForItem(at: firstIP)?.frame,
                  let firstCell = collectionView.cellForItem(at: firstIP),
                  let imageView = timelineFirstView(ofType: NativeMarkdownImageView.self, in: firstCell.contentView)
            else {
                return false
            }
            let expectedImageHeight = ImageViewportSizing.fittedHeight(
                forWidth: max(1, imageView.bounds.width),
                heightToWidthRatio: 320.0 / 80.0,
                surface: .inlineProse,
                screenHeight: window.windowScene?.screen.bounds.height ?? hostSize.height
            )
            let imageTallEnough = imageView.bounds.height >= expectedImageHeight - 8
            let rowGrew = firstFrame.height > initialFirstHeight + 40
            // The user-visible bug is the image row staying short while detached.
            return imageTallEnough && rowGrew
        }

        #expect(
            reflowed,
            "Detached markdown image stayed cut off after decode; initialRow=\(initialFirstHeight)"
        )
    }

    /// Regression: inline markdown images render asynchronously after the
    /// assistant row is first measured. If the enclosing collection view layout
    /// is not invalidated when the image appears, following rows can overlap it.
    @Test(.timeLimit(.minutes(1)))
    func asyncSVGImageRenderReflowsTimelineWithoutUserTouch() async throws {
        let layout = ChatTimelineController.makeTestLayout()
        let collectionView = UICollectionView(
            frame: CGRect(x: 0, y: 0, width: 393, height: 852),
            collectionViewLayout: layout
        )
        let window = makeTestWindow(frame: collectionView.frame)
        window.addSubview(collectionView)
        window.makeKeyAndVisible()

        let items: [(String, AssistantTimelineRowConfiguration)] = [
            (
                "msg-svg",
                AssistantTimelineRowConfiguration(
                    text: """
                    SVG async reflow regression fixture.

                    ![Donkey](fixtures/test.svg)

                    Tail prose under the image.
                    """,
                    isStreaming: false,
                    canFork: false,
                    onFork: nil,
                    resourceAccess: MarkdownResourceAccess(
                        identity: .init(
                            workspaceID: "ws-svg",
                            serverBaseURL: URL(string: "https://server.example.com")!
                        ),
                        fetchWorkspaceFile: served { _, _ in
                            try await Task.sleep(for: .milliseconds(50))
                            return Data("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 320 180\"><rect width=\"320\" height=\"180\" fill=\"red\"/></svg>".utf8)
                        }
                    )
                )
            ),
            (
                "msg-after",
                AssistantTimelineRowConfiguration(
                    text: "This row must move down after image render.",
                    isStreaming: false,
                    canFork: false,
                    onFork: nil
                )
            ),
        ]

        let reg = UICollectionView.CellRegistration<UICollectionViewCell, String> { cell, _, itemID in
            guard let config = items.first(where: { $0.0 == itemID })?.1 else { return }
            cell.contentConfiguration = config
        }

        let ds = UICollectionViewDiffableDataSource<Int, String>(collectionView: collectionView) { cv, ip, id in
            cv.dequeueConfiguredReusableCell(using: reg, for: ip, item: id)
        }

        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(items.map(\.0))
        await ds.apply(snapshot, animatingDifferences: false)
        window.layoutIfNeeded()
        collectionView.layoutIfNeeded()

        let firstIP = IndexPath(item: 0, section: 0)
        let secondIP = IndexPath(item: 1, section: 0)
        let initialSecondMinY = try #require(collectionView.layoutAttributesForItem(at: secondIP)?.frame.minY)

        var renderer: ReviewCommentWKWebView?
        let rendererCreated = await waitForMainActorCondition(timeout: .seconds(10)) {
            window.layoutIfNeeded()
            renderer = collectionView.cellForItem(at: firstIP)
                .flatMap { timelineFirstView(ofType: NativeMarkdownImageView.self, in: $0.contentView) }
                .flatMap { timelineFirstView(ofType: ReviewCommentWKWebView.self, in: $0) }
            return renderer != nil
        }
        try #require(rendererCreated, "SVG fixture never created its web renderer")

        let imageRendered = await svgRendererShows(try #require(renderer))
        #expect(imageRendered, "SVG fixture did not render before the time limit")

        let layoutReflowedWithoutTouch = await waitForMainActorCondition(timeout: .milliseconds(1_400)) {
            window.layoutIfNeeded()
            guard let firstFrame = collectionView.layoutAttributesForItem(at: firstIP)?.frame,
                  let secondFrame = collectionView.layoutAttributesForItem(at: secondIP)?.frame else {
                return false
            }

            let rowsSeparated = secondFrame.minY >= firstFrame.maxY - 0.5
            let secondRowMovedDown = secondFrame.minY > initialSecondMinY + 4
            let initialLayoutReservedUsefulSpace = initialSecondMinY >= firstFrame.maxY - 24
            return rowsSeparated && (secondRowMovedDown || initialLayoutReservedUsefulSpace)
        }

        #expect(layoutReflowedWithoutTouch, "Timeline did not keep SVG rows separated after async render")
        window.resignKey()
    }

    /// Closed display math reserves layout height before the delayed raster.
    /// Detached readers must keep the following row still while the image swaps
    /// into that already-sized box.
    @Test func asyncLatexSettlementPreservesDetachedTimelineAnchor() async throws {
        NativeLatexBlockView.renderDelayForTesting = .milliseconds(180)
        defer { NativeLatexBlockView.renderDelayForTesting = nil }

        let wh = makeWindowedTimelineHarness(
            sessionId: "assistant-latex-detached-settlement",
            useAnchoredCollectionView: true
        )
        let formula = #"""
        $$
        \begin{bmatrix}1\\2\\3\\4\\5\\6\\7\\8\end{bmatrix}
        $$
        """#
        let longAnchorRow = (0..<60).map { "Detached anchor line \($0)" }.joined(separator: "\n")

        wh.applyItems(
            [
                .assistantMessage(id: "formula", text: formula, timestamp: Date(timeIntervalSince1970: 0)),
                .assistantMessage(id: "anchor", text: longAnchorRow, timestamp: Date(timeIntervalSince1970: 1)),
            ],
            isBusy: false
        )

        wh.window.layoutIfNeeded()
        wh.collectionView.layoutIfNeeded()

        let formulaIP = IndexPath(item: 0, section: 0)
        let followingIP = IndexPath(item: 1, section: 0)
        let initialFormulaFrame = try #require(
            wh.collectionView.layoutAttributesForItem(at: formulaIP)?.frame
        )
        let initialFollowingFrame = try #require(
            wh.collectionView.layoutAttributesForItem(at: followingIP)?.frame
        )
        wh.collectionView.contentOffset.y = max(
            -wh.collectionView.adjustedContentInset.top,
            initialFollowingFrame.minY - 180
        )
        wh.collectionView.layoutIfNeeded()

        let anchoredCollection = try #require(wh.collectionView as? AnchoredCollectionView)
        anchoredCollection.isDetachedFromBottom = true
        anchoredCollection.captureDetachedAnchor()
        let initialFollowingScreenY = initialFollowingFrame.minY - anchoredCollection.contentOffset.y

        let formulaSettled = await waitForTimelineCondition(timeoutMs: 1_800) {
            await MainActor.run {
                wh.window.layoutIfNeeded()
                wh.collectionView.layoutIfNeeded()
                guard let settledFormulaFrame = wh.collectionView.layoutAttributesForItem(at: formulaIP)?.frame,
                      let settledFollowingFrame = wh.collectionView.layoutAttributesForItem(at: followingIP)?.frame,
                      let cell = wh.collectionView.cellForItem(at: formulaIP),
                      let latexView = timelineFirstView(ofType: NativeLatexBlockView.self, in: cell.contentView) else {
                    return false
                }
                let heightUnchanged = abs(settledFormulaFrame.height - initialFormulaFrame.height) <= 0.5
                let rowsDoNotOverlap = settledFollowingFrame.minY >= settledFormulaFrame.maxY - 0.5
                return heightUnchanged
                    && rowsDoNotOverlap
                    && latexView.isAccessibilityElement
                    && latexView.accessibilityTraits.contains(.button)
            }
        }
        #expect(formulaSettled, "LaTeX image swap moved the reserved formula height or overlapping rows")

        let finalFormulaFrame = try #require(
            wh.collectionView.layoutAttributesForItem(at: formulaIP)?.frame
        )
        let finalFollowingFrame = try #require(
            wh.collectionView.layoutAttributesForItem(at: followingIP)?.frame
        )
        let finalFollowingScreenY = finalFollowingFrame.minY - anchoredCollection.contentOffset.y
        #expect(initialFormulaFrame.height > 80, "closed formula must reserve layout height before raster")
        #expect(abs(finalFormulaFrame.height - initialFormulaFrame.height) <= 0.5)
        #expect(finalFollowingFrame.minY >= finalFormulaFrame.maxY - 0.5)
        #expect(abs(finalFollowingScreenY - initialFollowingScreenY) < 1)
        #expect(anchoredCollection.detachedAnchorIsActive)
    }

    /// Closed mermaid reserves layout height before the raster arrives, so the
    /// following row is already clear of the diagram box. The image swap must
    /// not require a second user-driven reflow.
    ///
    /// The live raster is held back until the initial layout has settled, then
    /// released, and the test waits for the view's own "diagram installed"
    /// signal. Without that ordering the baseline raced the raster: when the
    /// raster landed mid-way through the first layout, the baseline captured a
    /// transient row height and the test blamed the swap for it.
    @Test(.timeLimit(.minutes(1))) func asyncMermaidRenderReflowsTimelineWithoutUserTouch() async throws {
        // The label makes this source unique so the process-wide hooks never
        // hold or report another test's diagram.
        let isFixture: @Sendable (String) -> Bool = { $0.contains("N[Async reflow]") }
        let rasterGate = AsyncOneShotGate()
        let installed = AsyncOneShotGate()
        NativeMermaidBlockView.testHooks = .init(
            beforeAsyncRaster: { code in
                if isFixture(code) { await rasterGate.wait() }
            },
            didShowDiagram: { code in
                if isFixture(code) { installed.open() }
            }
        )
        defer {
            NativeMermaidBlockView.testHooks = .init()
            rasterGate.open()
        }

        let wh = makeWindowedTimelineHarness(
            sessionId: "assistant-mermaid-async-relayout",
            useAnchoredCollectionView: true
        )

        let mermaidMessage = """
        Mermaid async reflow regression fixture.

        ```mermaid
        flowchart TD
            A[Capture] --> B[Normalize]
            B --> C[Enrich]
            C --> D[Index]
            D --> E[Retrieve]
            E --> F[Summarize]
            F --> G[Share]
            B --> H[Deduplicate]
            H --> I[Merge]
            I --> J[Score]
            J --> K[Rank]
            K --> L[Answer]
            L --> M[Audit]
            M --> N[Async reflow]
        ```

        Tail prose under the diagram.
        """

        wh.applyItems(
            [
                .assistantMessage(id: "msg-mermaid", text: mermaidMessage, timestamp: Date(timeIntervalSince1970: 0)),
                .assistantMessage(id: "msg-after", text: "This row must stay below the reserved diagram box.", timestamp: Date(timeIntervalSince1970: 1)),
            ],
            isBusy: false
        )
        wh.window.layoutIfNeeded()
        wh.collectionView.layoutIfNeeded()

        let firstIP = IndexPath(item: 0, section: 0)
        let secondIP = IndexPath(item: 1, section: 0)

        let initialFirstHeight = try #require(wh.collectionView.layoutAttributesForItem(at: firstIP)?.frame.height)
        let initialSecondMinY = try #require(wh.collectionView.layoutAttributesForItem(at: secondIP)?.frame.minY)
        #expect(initialFirstHeight > 80, "closed mermaid must reserve layout height before raster")
        let firstCell = try #require(wh.collectionView.cellForItem(at: firstIP))
        let mermaidView = try #require(timelineFirstView(ofType: NativeMermaidBlockView.self, in: firstCell.contentView))
        #expect(!installed.isOpen, "raster must still be pending when the reserved layout is measured")

        rasterGate.open()
        await installed.wait()
        wh.window.layoutIfNeeded()
        wh.collectionView.layoutIfNeeded()

        #expect(
            timelineAllImageViews(in: mermaidView).contains { !$0.isHidden && $0.image != nil },
            "Mermaid fixture did not install its image"
        )
        let finalFrames = (
            wh.collectionView.layoutAttributesForItem(at: firstIP)?.frame,
            wh.collectionView.layoutAttributesForItem(at: secondIP)?.frame
        )
        let firstFrame = try #require(finalFrames.0)
        let secondFrame = try #require(finalFrames.1)
        #expect(
            secondFrame.minY >= firstFrame.maxY - 0.5 && abs(secondFrame.minY - initialSecondMinY) <= 1,
            "Timeline jumped or overlapped after mermaid image swap (initial second.minY=\(initialSecondMinY), final first=\(firstFrame), final second=\(secondFrame))"
        )
    }

    /// A new timeline cell is configured before it has bounds. The timeline
    /// hands the row its markdown width up front, so a diagram whose layout
    /// depends on width (this one runs left to right at tablet width and
    /// would turn top to bottom at phone width) reserves its height once, at
    /// the width it is shown at, and keeps it when the raster lands.
    @Test(.timeLimit(.minutes(1)), arguments: [820, 375] as [CGFloat])
    func newMermaidRowReservesItsHeightOnceAtTheTimelineWidth(windowWidth: CGFloat) async throws {
        let isFixture: @Sendable (String) -> Bool = { $0.contains("E[Timeline width \(Int(windowWidth))]") }
        let rasterGate = AsyncOneShotGate()
        let installed = AsyncOneShotGate()
        NativeMermaidBlockView.testHooks = .init(
            beforeAsyncRaster: { code in
                if isFixture(code) { await rasterGate.wait() }
            },
            didShowDiagram: { code in
                if isFixture(code) { installed.open() }
            }
        )
        defer {
            NativeMermaidBlockView.testHooks = .init()
            rasterGate.open()
        }

        let wh = makeWindowedTimelineHarness(
            sessionId: "assistant-mermaid-timeline-width-\(Int(windowWidth))",
            frame: CGRect(x: 0, y: 0, width: windowWidth, height: 1_000)
        )
        let message = """
        Diagram:

        ```mermaid
        flowchart LR
            A[Receive webhook] --> B[Validate signature] --> C[Enqueue job]
            C --> D[Worker picks up] --> E[Timeline width \(Int(windowWidth))]
        ```
        """
        wh.applyItems(
            [.assistantMessage(id: "msg-width", text: message, timestamp: Date(timeIntervalSince1970: 0))],
            isBusy: false
        )
        wh.window.layoutIfNeeded()
        wh.collectionView.layoutIfNeeded()

        let cell = try #require(wh.collectionView.cellForItem(at: IndexPath(item: 0, section: 0)))
        let mermaidView = try #require(timelineFirstView(ofType: NativeMermaidBlockView.self, in: cell.contentView))
        let reserved = try #require(mermaidView.debugDiagramHeightConstantForTesting)
        let rowHeight = cell.frame.height
        #expect(mermaidView.debugDiagramHeightConstraintIsActiveForTesting)
        #expect(mermaidView.debugRenderCountForTesting == 1)

        rasterGate.open()
        await installed.wait()
        wh.window.layoutIfNeeded()
        wh.collectionView.layoutIfNeeded()

        #expect(abs((mermaidView.debugRasterWidthForTesting ?? 0) - mermaidView.bounds.width) <= 0.5)
        #expect(abs((mermaidView.debugDiagramHeightConstantForTesting ?? 0) - reserved) <= 0.5)
        #expect(abs(cell.frame.height - rowHeight) <= 0.5, "row height changed after first display")
        #expect(mermaidView.debugRenderCountForTesting == 1, "one layout at the timeline width")
    }

    enum MermaidTimelineHost: String, CaseIterable, Sendable {
        case compactionDetail
        case readToolDone
        case readToolStreaming
    }

    /// Every other timeline row that shows markdown builds its diagram before
    /// the row has bounds, as the assistant row does. Each lays the diagram
    /// out once, at the width the row shows it at, before the row is first
    /// sized, so the row keeps that height when the raster lands.
    @Test(.timeLimit(.minutes(1)), arguments: MermaidTimelineHost.allCases)
    func mermaidInOtherTimelineRowsReservesItsHeightOnce(host: MermaidTimelineHost) async throws {
        let label = "Host \(host.rawValue)"
        let isFixture: @Sendable (String) -> Bool = { $0.contains(label) }
        let rasterGate = AsyncOneShotGate()
        let installed = AsyncOneShotGate()
        NativeMermaidBlockView.testHooks = .init(
            beforeAsyncRaster: { code in
                if isFixture(code) { await rasterGate.wait() }
            },
            didShowDiagram: { code in
                if isFixture(code) { installed.open() }
            }
        )
        defer {
            NativeMermaidBlockView.testHooks = .init()
            rasterGate.open()
        }

        let wh = makeWindowedTimelineHarness(
            sessionId: "mermaid-host-\(host.rawValue)",
            frame: CGRect(x: 0, y: 0, width: 820, height: 1_000)
        )
        defer { wh.window.isHidden = true }
        var forcedRemeasures = 0
        ToolTimelineRowPresentationHelpers.forcedEnclosingLayoutInvalidationHookForTesting = { target in
            if target === wh.collectionView { forcedRemeasures += 1 }
        }
        defer { ToolTimelineRowPresentationHelpers.forcedEnclosingLayoutInvalidationHookForTesting = nil }
        let markdown = """
        Diagram:

        ```mermaid
        flowchart LR
            A[Receive webhook] --> B[Validate signature] --> C[Enqueue job]
            C --> D[Worker picks up] --> E[\(label)]
        ```
        """
        switch host {
        case .compactionDetail:
            wh.reducer.expandedItemIDs.insert("host-item")
            wh.applyItems(
                [.systemEvent(id: "host-item", message: "Context compacted: \(markdown)")],
                isBusy: false
            )
        case .readToolDone, .readToolStreaming:
            let isDone = host == .readToolDone
            wh.toolArgsStore.set(["path": .string("docs/README.md")], for: "host-item")
            wh.toolArgsStore.setInputPresentation(ToolFileFactsFixture.readInput, for: "host-item")
            wh.toolArgsStore.setOutputPresentation(
                .init(kind: "fileContent", provenance: "result"), for: "host-item"
            )
            wh.reducer.expandedItemIDs.insert("host-item")
            wh.toolOutputStore.append(markdown, to: "host-item")
            wh.applyItems(
                [.toolCall(
                    id: "host-item", tool: "read", argsSummary: "path: docs/README.md",
                    outputPreview: "Diagram:", outputByteCount: markdown.utf8.count,
                    isError: false, isDone: isDone
                )],
                isBusy: !isDone
            )
        }
        // One pass, as a frame commit runs it.
        wh.window.layoutIfNeeded()

        let cell = try #require(wh.collectionView.cellForItem(at: IndexPath(item: 0, section: 0)))
        let mermaidView = try #require(timelineFirstView(ofType: NativeMermaidBlockView.self, in: cell.contentView))
        let reserved = try #require(mermaidView.debugDiagramHeightConstantForTesting)
        let rowHeight = cell.frame.height
        #expect(mermaidView.debugDiagramHeightConstraintIsActiveForTesting)
        #expect(mermaidView.debugRenderCountForTesting == 1)
        #expect(forcedRemeasures == 0, "the row was sized before its diagram had a height")

        rasterGate.open()
        await installed.wait()
        wh.window.layoutIfNeeded()
        wh.collectionView.layoutIfNeeded()

        #expect(abs(mermaidView.bounds.width - 360) > 8, "the row shows the diagram away from the old guess")
        #expect(abs((mermaidView.debugRasterWidthForTesting ?? 0) - mermaidView.bounds.width) <= 0.5)
        #expect(abs((mermaidView.debugDiagramHeightConstantForTesting ?? 0) - reserved) <= 0.5)
        #expect(abs(cell.frame.height - rowHeight) <= 0.5, "row height changed after first display")
        #expect(mermaidView.debugRenderCountForTesting == 1, "one layout at the row's width")
    }

    enum MermaidMarkdownHost: String, CaseIterable, Sendable {
        case toolInspectionSupplement
        case notebookOutput
        case extensionMarkdownBlock
    }

    /// Every other surface that shows Markdown builds its diagram before it
    /// is attached, then measures at the width it will show it at. The first
    /// measurement already holds the diagram's height, and attaching at that
    /// width lays it out no second time and keeps that height.
    @Test(.timeLimit(.minutes(1)), arguments: MermaidMarkdownHost.allCases)
    func mermaidInMarkdownHostKeepsItsFirstMeasuredHeight(host: MermaidMarkdownHost) async throws {
        let width: CGFloat = 700
        let label = "Surface \(host.rawValue)"
        let isFixture: @Sendable (String) -> Bool = { $0.contains(label) }
        let rasterGate = AsyncOneShotGate()
        // Every install, in order: a synchronous host shows a raster during
        // its first layout, and any relayout lands later.
        let (shows, showContinuation) = AsyncStream<Void>.makeStream()
        NativeMermaidBlockView.testHooks = .init(
            beforeAsyncRaster: { code in
                if isFixture(code) { await rasterGate.wait() }
            },
            didShowDiagram: { code in
                if isFixture(code) { showContinuation.yield() }
            }
        )
        defer {
            NativeMermaidBlockView.testHooks = .init()
            rasterGate.open()
            showContinuation.finish()
        }
        let markdown = """
        Diagram:

        ```mermaid
        flowchart LR
            A[Receive webhook] --> B[Validate signature] --> C[Enqueue job]
            C --> D[Worker picks up] --> E[\(label)]
        ```
        """

        let root: UIView
        /// The host's height for the surface, as a UIKit host measures it.
        var measure: () -> CGFloat
        func fitting(_ view: UIView) -> CGFloat {
            view.systemLayoutSizeFitting(
                CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            ).height
        }
        switch host {
        case .toolInspectionSupplement:
            var context = ToolPresentationBuilder.Context(
                args: ["command": .string("echo ok")], details: nil, expandedItemIDs: ["tool"],
                fullOutput: "ok", isLoadingOutput: false, callSegments: nil
            )
            context.inputPresentation = .init(fields: ["command": .init(role: "command", language: "shell")])
            context.outputPresentation = .init(kind: "terminal")
            var configuration = ToolPresentationBuilder.build(
                itemID: "tool", tool: "bash", argsSummary: "echo ok", outputPreview: "ok",
                isError: false, isDone: true, context: context
            )
            configuration.inspectionSupplement = markdown
            configuration.rowWidth = width
            let row = ToolTimelineRowContentView(configuration: configuration)
            root = row
            measure = { fitting(row) }
        case .notebookOutput:
            let cell = NotebookCellView()
            cell.hostLayoutWidth = width
            cell.apply(NotebookCellPlan(
                sources: [.init(label: nil, language: "yaml", code: "action: draw")],
                inputIsCode: false, metadata: [], calls: [], omittedCalls: 0, callsIncomplete: false,
                output: .rich(markdown), availabilityNote: nil, running: false, failed: false
            ))
            root = cell
            measure = { fitting(cell) }
        case .extensionMarkdownBlock:
            // The drawer adopts the width it will show before measuring
            // (`ExtensionSurfacePanel`).
            let viewport = ExtensionNativeBlockScrollView(frame: CGRect(x: 0, y: 0, width: width, height: 1_000))
            viewport.update(
                content: .blocks([.markdown(base: ExtensionUIBlockBase(id: "md", accessibility: nil), markdown: markdown)]),
                context: ExtensionNativeBlockContext(themeID: .dark),
                sizing: .capped(maxHeight: 2_000),
                contentInsets: NSDirectionalEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10),
                spacing: 10,
                accessibilityIdentifier: nil,
                onDoubleTap: nil
            )
            viewport.adoptLayoutWidth(width)
            root = viewport
            measure = { viewport.viewportHeight(for: width) }
        }

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: 1_000))
        defer { window.isHidden = true }
        let firstHeight = measure()
        window.frame.size.height = max(firstHeight, 1)
        root.translatesAutoresizingMaskIntoConstraints = true
        root.frame = window.bounds
        window.addSubview(root)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        let mermaidView = try #require(timelineFirstView(ofType: NativeMermaidBlockView.self, in: root))
        #expect(mermaidView.debugDiagramHeightConstraintIsActiveForTesting, "measured with the diagram's height")
        // A host measures once, at the width it shows.
        let layoutsBeforeDisplay = mermaidView.debugRenderCountForTesting
        #expect(layoutsBeforeDisplay == 1, "laid out once, at the width it is shown at")

        rasterGate.open()
        func showsItsWidth() -> Bool {
            mermaidView.debugRenderedImageForTesting != nil
                && abs((mermaidView.debugRasterWidthForTesting ?? 0) - mermaidView.bounds.width) <= 0.5
        }
        if !showsItsWidth() {
            for await _ in shows where showsItsWidth() { break }
        }
        window.layoutIfNeeded()
        #expect(abs(mermaidView.bounds.width - 360) > 8, "shown away from the old guess")
        #expect(
            abs((mermaidView.debugRasterWidthForTesting ?? 0) - mermaidView.bounds.width) <= 0.5,
            "raster \(mermaidView.debugRasterWidthForTesting ?? 0), shown \(mermaidView.bounds.width)"
        )
        #expect(abs(measure() - firstHeight) <= 0.5, "height changed after first display")
        #expect(
            mermaidView.debugRenderCountForTesting == layoutsBeforeDisplay,
            "no layout after first display"
        )
    }

    /// A closed fence during a busy turn still reserves graphical height. Open
    /// fences stay code; `isBusy` must not keep a completed fence on the
    /// placeholder path.
    @Test func busyClosedLatexFenceReservesLayoutHeightBeforeRaster() throws {
        NativeLatexBlockView.renderDelayForTesting = .milliseconds(180)
        defer { NativeLatexBlockView.renderDelayForTesting = nil }

        let wh = makeWindowedTimelineHarness(
            sessionId: "assistant-busy-closed-latex-reserve",
            useAnchoredCollectionView: true
        )
        let formula = #"""
        $$
        \begin{bmatrix}1\\2\\3\\4\\5\\6\\7\\8\end{bmatrix}
        $$

        Closed fence tail.
        """#

        wh.applyItems(
            [
                .assistantMessage(id: "formula", text: formula, timestamp: Date(timeIntervalSince1970: 0)),
            ],
            isBusy: true,
            streamingID: "formula"
        )
        wh.window.layoutIfNeeded()
        wh.collectionView.layoutIfNeeded()

        let formulaIP = IndexPath(item: 0, section: 0)
        let cell = try #require(wh.collectionView.cellForItem(at: formulaIP))
        let latexView = try #require(
            timelineFirstView(ofType: NativeLatexBlockView.self, in: cell.contentView)
        )
        let reservedHeight = try #require(
            wh.collectionView.layoutAttributesForItem(at: formulaIP)?.frame.height
        )

        #expect(latexView.debugFormulaHeightConstraintIsActiveForTesting)
        #expect(latexView.debugFormulaImageForTesting == nil)
        #expect(reservedHeight > 80, "busy closed latex fence must reserve layout height before raster")
    }

    @Test func streamingTextGrowthInvalidatesTextViewHeight() throws {
        let markdownView = AssistantMarkdownContentView()
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 350, height: 900))
        markdownView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(markdownView)
        NSLayoutConstraint.activate([
            markdownView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            markdownView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            markdownView.topAnchor.constraint(equalTo: container.topAnchor),
        ])

        let phase1 = "Streaming markdown should start with a short line."
        markdownView.apply(configuration: .make(
            content: phase1,
            isStreaming: true,
            themeID: .dark
        ))
        container.layoutIfNeeded()

        let initialTextView = try #require(timelineFirstTextView(in: markdownView))
        let initialFrameHeight = initialTextView.frame.height
        let initialFittedHeight = markdownView.systemLayoutSizeFitting(
            CGSize(width: 350, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height

        let phase2 = """
        Streaming markdown should start with a short line.

        Then the same text segment keeps growing with enough additional prose to wrap across several lines inside the same UITextView. Without intrinsic-size invalidation after textStorage.append(delta), UIKit keeps the old height and later lines paint over whatever follows.
        """
        markdownView.apply(configuration: .make(
            content: phase2,
            isStreaming: true,
            themeID: .dark
        ))
        container.setNeedsLayout()
        container.layoutIfNeeded()

        let grownTextView = try #require(timelineFirstTextView(in: markdownView))
        let grownFittedHeight = markdownView.systemLayoutSizeFitting(
            CGSize(width: 350, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height

        #expect(
            grownTextView.frame.height > initialFrameHeight + 20,
            "Streaming text view height should grow after append (before: \(initialFrameHeight), after: \(grownTextView.frame.height))"
        )
        #expect(
            grownFittedHeight > initialFittedHeight + 20,
            "Markdown view fitted height should grow after append (before: \(initialFittedHeight), after: \(grownFittedHeight))"
        )
    }

    /// Frozen text blocks keep their measured height between streaming ticks;
    /// a new width must still re-measure them, to the height a fresh view gets.
    @Test func frozenTextBlockRemeasuresWhenTheWidthChanges() throws {
        let paragraph = "Frozen prose that wraps across several lines at a narrow width, so its height depends on the width it is measured at."
        let content = "\(paragraph)\n\n\(paragraph) Second block.\n\nThe open tail"

        func host(width: CGFloat) -> (UIView, AssistantMarkdownContentView) {
            let markdownView = AssistantMarkdownContentView()
            let container = UIView(frame: CGRect(x: 0, y: 0, width: width, height: 900))
            markdownView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(markdownView)
            NSLayoutConstraint.activate([
                markdownView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                markdownView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                markdownView.topAnchor.constraint(equalTo: container.topAnchor),
            ])
            markdownView.apply(configuration: .make(content: content, isStreaming: true, themeID: .dark))
            container.layoutIfNeeded()
            return (container, markdownView)
        }
        func fittedHeight(_ view: UIView, width: CGFloat) -> CGFloat {
            view.systemLayoutSizeFitting(
                CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            ).height
        }

        let (container, markdownView) = host(width: 350)
        let frozen = try #require(timelineAllTextViews(in: markdownView).first)
        let wideHeight = frozen.frame.height
        _ = fittedHeight(markdownView, width: 350)

        container.frame.size.width = 200
        container.setNeedsLayout()
        container.layoutIfNeeded()
        let (_, fresh) = host(width: 200)
        let freshFrozen = try #require(timelineAllTextViews(in: fresh).first)

        #expect(frozen.frame.width == 200)
        #expect(frozen.frame.height > wideHeight + 10, "narrower frozen block kept its wide height \(wideHeight)")
        #expect(abs(frozen.frame.height - freshFrozen.frame.height) < 1)
        #expect(abs(fittedHeight(markdownView, width: 200) - fittedHeight(fresh, width: 200)) < 1)
    }

    @Test func streamingHeadingBelowThematicBreakStaysPinned() throws {
        let markdownView = AssistantMarkdownContentView()
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 350, height: 1_400))
        markdownView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(markdownView)
        NSLayoutConstraint.activate([
            markdownView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            markdownView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            markdownView.topAnchor.constraint(equalTo: container.topAnchor),
        ])

        var content = """
        Intro text.

        ---

        ## What to keep

        These notes start short.
        """
        markdownView.apply(configuration: .make(
            content: content,
            isStreaming: true,
            themeID: .dark
        ))
        container.setNeedsLayout()
        container.layoutIfNeeded()

        let initialTextView = try #require(timelineAllTextViews(in: markdownView).first {
            timelineRenderedText(of: $0).contains("What to keep")
        })
        let initialHeadingY = try #require(visibleTextMinY(of: "What to keep", in: initialTextView))

        let streamedChunks = Array(repeating:
            " More streamed prose arrives underneath the heading and keeps wrapping across many lines so the paragraph grows substantially while the heading itself should remain visually pinned in place above it.",
            count: 12
        )

        for chunk in streamedChunks {
            content += chunk
            markdownView.apply(configuration: .make(
                content: content,
                isStreaming: true,
                themeID: .dark
            ))
            container.setNeedsLayout()
            container.layoutIfNeeded()
        }

        let updatedTextView = try #require(timelineAllTextViews(in: markdownView).first {
            timelineRenderedText(of: $0).contains("What to keep")
        })
        let updatedHeadingY = try #require(visibleTextMinY(of: "What to keep", in: updatedTextView))

        #expect(
            abs(updatedHeadingY - initialHeadingY) < 1,
            "Heading shifted vertically during streaming (before: \(initialHeadingY), after: \(updatedHeadingY))"
        )
        #expect(
            abs(updatedTextView.contentOffset.y + updatedTextView.adjustedContentInset.top) < 0.5,
            "Non-scrollable markdown text view drifted to contentOffset.y=\(updatedTextView.contentOffset.y)"
        )
    }

    @Test func streamingHeadingDoesNotScrollWithinStaleFrameBetweenRelayouts() throws {
        let markdownView = AssistantMarkdownContentView()
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 350, height: 500))
        markdownView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(markdownView)
        NSLayoutConstraint.activate([
            markdownView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            markdownView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            markdownView.topAnchor.constraint(equalTo: container.topAnchor),
        ])

        var content = """
        Intro text.

        ---

        ## What to keep

        These notes start short.
        """
        markdownView.apply(configuration: .make(
            content: content,
            isStreaming: true,
            themeID: .dark
        ))
        container.setNeedsLayout()
        container.layoutIfNeeded()

        let textView = try #require(timelineAllTextViews(in: markdownView).first {
            timelineRenderedText(of: $0).contains("What to keep")
        })
        let initialHeadingY = try #require(visibleTextMinY(of: "What to keep", in: textView))
        let initialFrameHeight = textView.frame.height

        for _ in 0..<12 {
            content += " More streamed prose arrives underneath the heading and keeps wrapping across many lines so the paragraph grows substantially while the cell is still using the old measured height."
            markdownView.apply(configuration: .make(
                content: content,
                isStreaming: true,
                themeID: .dark
            ))
            // Intentionally skip layout to mirror streaming ticks between
            // collection-view self-sizing passes.
        }

        let updatedTextView = try #require(timelineAllTextViews(in: markdownView).first {
            timelineRenderedText(of: $0).contains("What to keep")
        })
        let updatedHeadingY = try #require(visibleTextMinY(of: "What to keep", in: updatedTextView))

        #expect(
            updatedTextView.frame.height == initialFrameHeight,
            "Fixture expects the text view frame to remain stale between relayouts"
        )
        #expect(
            abs(updatedHeadingY - initialHeadingY) < 1,
            "Heading shifted inside a stale text view frame (before: \(initialHeadingY), after: \(updatedHeadingY))"
        )
        #expect(
            abs(updatedTextView.contentOffset.y + updatedTextView.adjustedContentInset.top) < 0.5,
            "Non-scrollable markdown text view drifted to contentOffset.y=\(updatedTextView.contentOffset.y) before relayout"
        )
    }

    @Test func streamingStructuralMarkdownRebuildBustsCachedCollectionHeight() async throws {
        let wh = makeWindowedTimelineHarness(
            sessionId: "assistant-streaming-structural-cache",
            useAnchoredCollectionView: true
        )
        let itemID = "assistant-streaming-structural-cache"
        let timestamp = Date(timeIntervalSince1970: 0)
        let initialText = "Overlap repro fixture.\n\nShort intro before the rich markdown arrives."
        let updatedText = """
        Overlap repro fixture.

        This paragraph stays short at first, then the renderer suddenly has to fit multiple rich blocks in one assistant row.

        ```swift
        enum TimelineScrollIntent {
            case none
            case initialBottom(id: String)
            case jumpToBottom(id: String, animated: Bool)
            case navigateTo(id: String)
        }
        ```

        ```swift
        if explicitIntent {
            performExplicitScroll()
        } else if detached {
            preserveViewport()
        } else if isBusy {
            keepTailVisibleWithinComfortBand()
        } else {
            settleToExactBottomIfStillAttached()
        }
        ```

        The key simplification: streaming is not a scroll animation anymore. Streaming is content appearing, scrolling only nudges.
        """

        wh.applyItems(
            [
                .assistantMessage(id: itemID, text: initialText, timestamp: timestamp),
            ],
            isBusy: false,
            streamingID: itemID
        )

        let indexPath = IndexPath(item: 0, section: 0)
        let initialCell = try #require(try configuredTimelineCell(in: wh.collectionView, item: 0) as? SafeSizingCell)
        let initialHeight = initialCell.frame.height
        initialCell.cachedStreamingHeight = initialHeight
        initialCell.lastFullSizeComputeNs = DispatchTime.now().uptimeNanoseconds

        wh.applyItems(
            [
                .assistantMessage(id: itemID, text: updatedText, timestamp: timestamp),
            ],
            isBusy: false,
            streamingID: itemID
        )

        let reflowed = await waitForTimelineCondition(timeoutMs: 500) {
            await MainActor.run {
                wh.collectionView.layoutIfNeeded()
                guard let cell = wh.collectionView.cellForItem(at: indexPath) as? SafeSizingCell,
                      let row = timelineFirstView(ofType: AssistantTimelineRowContentView.self, in: cell.contentView) else {
                    return false
                }

                return cell.frame.height > initialHeight + 120
                    && row.debugMarkdownOverflowPoints < 1
                    && row.debugMarkdownRenderedOverlapPoints < 1
            }
        }

        let finalHeight = await MainActor.run {
            (wh.collectionView.cellForItem(at: indexPath) as? SafeSizingCell)?.frame.height ?? -1
        }

        #expect(
            reflowed,
            "Streaming structural markdown rebuild should invalidate cached assistant height (initial=\(initialHeight), final=\(finalHeight))"
        )
    }

    @Test func streamingOpenCodeBlockGrowthBustsCachedCollectionHeight() async throws {
        let wh = makeWindowedTimelineHarness(
            sessionId: "assistant-streaming-code-cache",
            useAnchoredCollectionView: true
        )
        let itemID = "assistant-streaming-code-cache"
        let timestamp = Date(timeIntervalSince1970: 0)
        let phase1 = """
        Streaming code-block growth fixture.

        ```swift
        let first = 1
        """
        let phase2 = """
        Streaming code-block growth fixture.

        ```swift
        let first = 1
        let second = 2
        let third = 3
        let fourth = 4
        let fifth = 5
        let sixth = 6
        let seventh = 7
        let eighth = 8
        let ninth = 9
        let tenth = 10
        """

        wh.applyItems(
            [
                .assistantMessage(id: itemID, text: phase1, timestamp: timestamp),
            ],
            isBusy: false,
            streamingID: itemID
        )

        let indexPath = IndexPath(item: 0, section: 0)
        let initialCell = try #require(try configuredTimelineCell(in: wh.collectionView, item: 0) as? SafeSizingCell)
        let initialHeight = initialCell.frame.height
        initialCell.cachedStreamingHeight = initialHeight
        initialCell.lastFullSizeComputeNs = DispatchTime.now().uptimeNanoseconds

        wh.applyItems(
            [
                .assistantMessage(id: itemID, text: phase2, timestamp: timestamp),
            ],
            isBusy: false,
            streamingID: itemID
        )

        let reflowed = await waitForTimelineCondition(timeoutMs: 500) {
            await MainActor.run {
                wh.collectionView.layoutIfNeeded()
                guard let cell = wh.collectionView.cellForItem(at: indexPath) as? SafeSizingCell,
                      let row = timelineFirstView(ofType: AssistantTimelineRowContentView.self, in: cell.contentView) else {
                    return false
                }

                return cell.frame.height > initialHeight + 80
                    && row.debugMarkdownOverflowPoints < 1
                    && row.debugMarkdownRenderedOverlapPoints < 1
            }
        }

        let finalHeight = await MainActor.run {
            (wh.collectionView.cellForItem(at: indexPath) as? SafeSizingCell)?.frame.height ?? -1
        }

        #expect(
            reflowed,
            "Streaming code block growth should invalidate cached assistant height (initial=\(initialHeight), final=\(finalHeight))"
        )
    }

    @Test func detachedStreamingAssistantHeadingStaysStableOnScreen() throws {
        let wh = makeWindowedTimelineHarness(
            sessionId: "assistant-md-stability",
            useAnchoredCollectionView: true
        )
        let streamingID = "assistant-stream"
        let timestamp = Date(timeIntervalSince1970: 0)

        var assistantText = """
        Preface paragraph one keeps the assistant row tall enough to scroll while reading.

        Preface paragraph two keeps the assistant row tall enough to scroll while reading.

        Preface paragraph three keeps the assistant row tall enough to scroll while reading.

        Preface paragraph four keeps the assistant row tall enough to scroll while reading.

        ---

        ## What to keep

        These notes start short.
        """

        func render() {
            wh.applyItems(
                [
                    .assistantMessage(id: streamingID, text: assistantText, timestamp: timestamp),
                ],
                isBusy: true,
                streamingID: streamingID
            )
        }

        render()

        let initialMaxOffsetY = max(
            -wh.collectionView.adjustedContentInset.top,
            wh.collectionView.contentSize.height - wh.collectionView.bounds.height + wh.collectionView.adjustedContentInset.bottom
        )
        wh.collectionView.contentOffset.y = initialMaxOffsetY
        wh.collectionView.layoutIfNeeded()

        let initialTextView = try #require(assistantMarkdownTextView(containing: "What to keep", in: wh.collectionView))
        let initialScreenY = try #require(screenY(of: "What to keep", in: initialTextView, relativeTo: wh.window))

        let desiredY: CGFloat = 220
        let delta = initialScreenY - desiredY
        let maxOffsetY = max(
            -wh.collectionView.adjustedContentInset.top,
            wh.collectionView.contentSize.height - wh.collectionView.bounds.height + wh.collectionView.adjustedContentInset.bottom
        )
        let targetOffsetY = min(
            max(wh.collectionView.contentOffset.y + delta, -wh.collectionView.adjustedContentInset.top),
            maxOffsetY
        )
        wh.collectionView.contentOffset.y = targetOffsetY
        wh.collectionView.layoutIfNeeded()

        let anchoredCV = try #require(wh.collectionView as? AnchoredCollectionView)
        anchoredCV.isDetachedFromBottom = true
        anchoredCV.captureDetachedAnchor()
        wh.scrollController.updateNearBottom(false)

        let pinnedTextView = try #require(assistantMarkdownTextView(containing: "What to keep", in: wh.collectionView))
        let pinnedScreenY = try #require(screenY(of: "What to keep", in: pinnedTextView, relativeTo: wh.window))

        for _ in 0..<6 {
            assistantText += " More streamed prose arrives underneath the heading and keeps wrapping across many lines so the paragraph grows substantially while the user is detached from bottom and reading this section."
            render()

            let textView = try #require(assistantMarkdownTextView(containing: "What to keep", in: wh.collectionView))
            let currentScreenY = try #require(screenY(of: "What to keep", in: textView, relativeTo: wh.window))
            #expect(
                abs(currentScreenY - pinnedScreenY) < 4,
                "Detached assistant heading drifted on screen (expected ~\(pinnedScreenY), got \(currentScreenY))"
            )
        }
    }

    @Test func baselineSafeTextViewPinsNonScrollableContentOffsetToTop() {
        let textView = BaselineSafeTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 140))
        textView.isScrollEnabled = false
        textView.font = AppFont.messageBody
        textView.text = Array(repeating: "A long wrapped line of text for streaming.", count: 40).joined(separator: " ")

        let container = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        textView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(textView)
        NSLayoutConstraint.activate([
            textView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            textView.topAnchor.constraint(equalTo: container.topAnchor),
            textView.heightAnchor.constraint(equalToConstant: 140),
        ])
        container.layoutIfNeeded()

        textView.contentOffset = CGPoint(x: 0, y: 42)
        textView.setNeedsLayout()
        textView.layoutIfNeeded()

        #expect(
            abs(textView.contentOffset.y + textView.adjustedContentInset.top) < 0.5,
            "BaselineSafeTextView should re-pin non-scrollable content to top, got y=\(textView.contentOffset.y)"
        )
    }

    @Test func veryLongAssistantMessageDoesNotClampBelowMarkdownHeight() {
        // Regression guard for the old 10k-point height cap that clipped tall
        // assistant rows (long review / write-up turns). The fixture only needs to
        // exceed that cap with margin (~26k pt rendered); the previous 1,100-section
        // version (~242k pt) added runtime and TextKit large-content measurement
        // noise without strengthening the guarantee.
        let sections = (1...120).map { index in
            """
            ## Section \(index)

            This is a long assistant paragraph intended to reproduce the tall-markdown bug. It wraps across multiple lines on iPhone-width layouts, includes **bold text**, `inline code`, and enough prose to force the rendered height far beyond ten thousand points.
            """
        }
        let markdown = sections.joined(separator: "\n\n")

        // Derive the row's internal markdown width from the row's own geometry so
        // this cannot silently rot if bubble padding changes.
        let rowWidth: CGFloat = 338
        let contentWidth = rowWidth
            - ChatTimelineChromeStyle.standard.assistantBubble.padding.leading
            - ChatTimelineChromeStyle.standard.assistantBubble.padding.trailing

        let row = AssistantTimelineRowContentView(configuration: .init(
            text: markdown,
            isStreaming: false,
            canFork: false,
            onFork: nil
        ))
        let rowSize = fittedTimelineSize(for: row, width: rowWidth)

        // The standalone markdown must replicate the row's internal markdown at
        // the same width, or the two measurements diverge and the comparison is
        // meaningless.
        let markdownView = AssistantMarkdownContentView()
        markdownView.apply(configuration: .make(
            content: markdown,
            isStreaming: false,
            themeID: .dark
        ))
        let markdownSize = fittedTimelineSize(for: markdownView, width: contentWidth)

        #expect(markdownSize.height > 10_000, "Fixture must exceed the old 10k height cap, got \(markdownSize.height)")
        #expect(
            rowSize.height >= markdownSize.height + 8,
            "Assistant row height \(rowSize.height) clipped markdown content needing \(markdownSize.height)pt"
        )
    }

    /// Regression: a recycled cell must not carry an old streaming height into
    /// the next assistant item. A stale compact estimate can let a wrapped table
    /// paint over the following heading before the next layout pass.
    @Test func reusableTimelineCellDropsStreamingHeightBeforeNewItem() {
        let cell = SafeSizingCell()
        cell.isStreamingAssistant = true
        cell.cachedStreamingHeight = 92
        cell.lastFullSizeComputeNs = DispatchTime.now().uptimeNanoseconds

        cell.prepareForReuse()

        #expect(!cell.isStreamingAssistant)
        #expect(cell.cachedStreamingHeight == nil)
        #expect(cell.lastFullSizeComputeNs == 0)
    }

    /// Regression: wrapped markdown tables remain inside the assistant row and
    /// below adjacent content after the initial self-sizing pass.
    @Test func wrappedMarkdownTablesReflowTheAssistantRowBeforeAdjacentContent() async throws {
        let wh = makeWindowedTimelineHarness(
            sessionId: "assistant-wrapped-table-reflow",
            useAnchoredCollectionView: true
        )
        let itemID = "assistant-wrapped-table-reflow"
        let markdown = """
        ## HN 1 — Kernel optimization

        Practical takeaway: the result is useful when the reader can scan every row.

        | Practical takeaway | The autonomous kernel optimization pattern is real and valuable — measurable speedups from AI-generated low-level code are a useful result. |
        | --- | --- |
        | Links | X analysis · OpenAI announcement |
        | Dive deeper | Compare with a deeper approach to speculative decoding. |

        ## HN 2 — JEP 401 Value Objects

        Why it matters: this is a second section after a wrapped table and must remain below it.

        | Source | Hacker News (top, #6; score 175, 96 comments) |
        | --- | --- |
        | Why it matters | Project Valhalla’s value objects are the biggest change to Java’s type model. |
        | What it says | JEP 401 introduces value objects to Java, objects without identity. |
        """

        wh.applyItems(
            [
                .assistantMessage(
                    id: itemID,
                    text: markdown,
                    timestamp: Date(timeIntervalSince1970: 0)
                )
            ],
            isBusy: false
        )

        let indexPath = IndexPath(item: 0, section: 0)
        let cell = try #require(try configuredTimelineCell(in: wh.collectionView, item: 0) as? SafeSizingCell)
        let row = try #require(timelineFirstView(ofType: AssistantTimelineRowContentView.self, in: cell.contentView))
        let markdownView = try #require(timelineFirstView(ofType: AssistantMarkdownContentView.self, in: row))
        let tables = timelineAllViews(in: markdownView).compactMap { $0 as? NativeTableBlockView }

        #expect(tables.count == 2)
        #expect(tables.allSatisfy { $0.bounds.width > 0 })
        #expect(
            row.debugMarkdownRenderedOverlapPoints < 1,
            "Wrapped table segments overlap adjacent markdown content by \(row.debugMarkdownRenderedOverlapPoints)pt"
        )
        #expect(
            row.debugMarkdownOverflowPoints < 1,
            "Wrapped markdown extends beyond its assistant row by \(row.debugMarkdownOverflowPoints)pt"
        )

        let rowFrame = try #require(wh.collectionView.layoutAttributesForItem(at: indexPath)?.frame)
        #expect(rowFrame.height > 200, "Wrapped table fixture should produce a fully sized assistant row")
    }

    /// Regression: UICollectionViewCell defaults to clipsToBounds=false.
    /// When the compositional layout uses estimated(100) heights and self-
    /// sizing hasn't resolved yet (e.g., during streaming when layoutIfNeeded
    /// is skipped), cell content overflows beyond the cell frame. Adjacent
    /// cells render their overflow on top of each other, producing the
    /// "scrambled text" visual artifact.
    ///
    /// Fix: SafeSizingCell must clip its contentView so overflow is hidden
    /// even when cells are briefly at estimated heights.
    @Test func timelineCellsClipContentBounds() throws {
        // Use the real production controller + data source so the test
        // exercises the actual SafeSizingCell (which is private to the
        // DataSource file). We set up the coordinator through the public
        // makeUIView → configureDataSource path.
        let layout = ChatTimelineController.makeTestLayout()
        let collectionView = UICollectionView(
            frame: CGRect(x: 0, y: 0, width: 393, height: 852),
            collectionViewLayout: layout
        )

        let controller = ChatTimelineController()
        controller.configureDataSource(collectionView: collectionView)

        let items: [ChatItem] = [
            .assistantMessage(id: "a1", text: "Test content.", timestamp: Date()),
        ]

        let (orderedIDs, itemByID) = ChatTimelineController.uniqueItemsKeepingLast(items)
        controller.currentIDs = orderedIDs
        controller.currentItemByID = itemByID

        TimelineSnapshotApplier.applySnapshot(
            dataSource: controller.dataSource,
            nextIDs: orderedIDs,
            previousIDs: [],
            nextItemByID: itemByID,
            previousItemByID: [:],
            streamingAssistantID: nil,
            previousStreamingAssistantID: nil,
        )
        collectionView.layoutIfNeeded()

        guard let cell = collectionView.cellForItem(at: IndexPath(item: 0, section: 0)) else {
            Issue.record("No cell at index 0")
            return
        }

        // The cell's contentView must clip so that when cells are at
        // estimated heights (pre-self-sizing), content doesn't overflow
        // into adjacent cells.
        #expect(cell.contentView.clipsToBounds == true,
                "Cell contentView.clipsToBounds must be true to prevent overflow during estimated-height layout")
    }

    /// Consecutive audio embeds once collapsed to 0pt cards drawn on top of
    /// each other: an autoresizing-mask label pinned the strip's center to y=0.
    @Test func streamedConsecutiveAudioEmbedsKeepFullCardHeight() async throws {
        let wh = makeWindowedTimelineHarness(sessionId: "audio-card-heights", useAnchoredCollectionView: true)
        let itemID = "audio-card-heights"
        let timestamp = Date(timeIntervalSince1970: 0)
        let full = """
        The model planned a key, tempo and form for each genre on its own. That's the speech recognizer, not the song.

        ![Copper Line — jazz-funk](~/workspace/yuwp/.pi/music/set2/funk/take1/audio.wav)
        ![Fica Comigo — bossa nova](~/workspace/yuwp/.pi/music/set2/bossa/take1/audio.wav)
        ![Plastic Moon — city pop](~/workspace/yuwp/.pi/music/set2/citypop/take1/audio.wav)
        ![Move Your Body — Afrobeat](~/workspace/yuwp/.pi/music/set2/afrobeat/take1/audio.wav)

        I added these results to the skill's notes (`e59bdbe`).

        Which ones should I try?
        """
        let chars = Array(full)
        var end = 0
        while end < chars.count {
            end = min(chars.count, end + 23)
            wh.applyItems(
                [.assistantMessage(id: itemID, text: String(chars[0 ..< end]), timestamp: timestamp)],
                isBusy: true,
                streamingID: itemID
            )
        }
        wh.applyItems([.assistantMessage(id: itemID, text: full, timestamp: timestamp)], isBusy: false)
        let cell = try configuredTimelineCell(in: wh.collectionView, item: 0)
        cell.layoutIfNeeded()

        func audioViews(in view: UIView) -> [NativeMarkdownAudioView] {
            ((view as? NativeMarkdownAudioView).map { [$0] } ?? []) + view.subviews.flatMap(audioViews)
        }
        let frames = audioViews(in: cell.contentView).map { $0.convert($0.bounds, to: cell.contentView) }
        #expect(frames.count == 4)
        #expect(
            frames.allSatisfy { abs($0.height - NativeAudioTrackCardView.height) < 0.5 },
            "every audio card keeps its full height: \(frames)"
        )
        for (upper, lower) in zip(frames, frames.dropFirst()) {
            #expect(upper.maxY <= lower.minY, "audio cards must not overlap: \(frames)")
        }
    }
}

@MainActor
private func visibleTextMinY(of needle: String, in textView: UITextView) -> CGFloat? {
    let fullText = timelineRenderedText(of: textView) as NSString
    let range = fullText.range(of: needle)
    guard range.location != NSNotFound else { return nil }

    textView.layoutManager.ensureLayout(for: textView.textContainer)
    let glyphRange = textView.layoutManager.glyphRange(
        forCharacterRange: range,
        actualCharacterRange: nil
    )
    let rect = textView.layoutManager.boundingRect(
        forGlyphRange: glyphRange,
        in: textView.textContainer
    )

    return rect.minY + textView.textContainerInset.top - textView.contentOffset.y
}

@MainActor
private func screenY(of needle: String, in textView: UITextView, relativeTo view: UIView) -> CGFloat? {
    guard let localY = visibleTextMinY(of: needle, in: textView) else { return nil }
    return textView.convert(CGPoint(x: 0, y: localY), to: view).y
}

@MainActor
private func assistantMarkdownTextView(containing needle: String, in root: UIView) -> UITextView? {
    if let collectionView = root as? UICollectionView {
        for cell in collectionView.visibleCells {
            if let textView = assistantMarkdownTextView(containing: needle, in: cell.contentView) {
                return textView
            }
        }
    }

    if let assistantView = root as? AssistantTimelineRowContentView {
        return timelineAllTextViews(in: assistantView).first {
            timelineRenderedText(of: $0).contains(needle)
        }
    }

    for child in root.subviews {
        if let textView = assistantMarkdownTextView(containing: needle, in: child) {
            return textView
        }
    }

    return nil
}

/// Waits until WebKit finishes the SVG page and the image view shows it. The
/// first page a test process loads launches WebKit's GPU, content and
/// networking processes, which took up to 10 s on a loaded gate machine, so
/// the wait follows the navigation, not a clock; the test's time limit bounds it.
@MainActor
private func svgRendererShows(_ renderer: ReviewCommentWKWebView) async -> Bool {
    let relay = NavigationFinishRelay(forwardingTo: renderer.navigationDelegate)
    renderer.navigationDelegate = relay
    defer { renderer.navigationDelegate = relay.forwardee }
    if !renderer.isHidden { return true }
    for await _ in relay.finished where !renderer.isHidden {
        return true
    }
    return false
}

/// Stands in as a WKWebView's navigation delegate: passes each callback to the
/// delegate it replaced, then reports a finished navigation.
@MainActor
private final class NavigationFinishRelay: NSObject, WKNavigationDelegate {
    let finished: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    weak var forwardee: (any WKNavigationDelegate)?

    init(forwardingTo forwardee: (any WKNavigationDelegate)?) {
        (finished, continuation) = AsyncStream.makeStream(of: Void.self)
        self.forwardee = forwardee
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        if forwardee?.webView?(webView, decidePolicyFor: navigationAction, decisionHandler: decisionHandler) == nil {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        forwardee?.webView?(webView, didFinish: navigation)
        continuation.yield()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        forwardee?.webView?(webView, didFailProvisionalNavigation: navigation, withError: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        forwardee?.webView?(webView, didFail: navigation, withError: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        forwardee?.webViewWebContentProcessDidTerminate?(webView)
    }
}

/// Opens once; every `wait()` before or after `open()` returns after it.
final class AsyncOneShotGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isOpen: Bool { lock.withLock { opened } }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if opened {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func open() {
        lock.lock()
        opened = true
        let pending = waiters
        waiters = []
        lock.unlock()
        pending.forEach { $0.resume() }
    }
}
