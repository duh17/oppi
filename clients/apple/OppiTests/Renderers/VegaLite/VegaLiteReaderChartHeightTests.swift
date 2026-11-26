import Testing
import UIKit
@testable import Oppi

/// A note of charts in the reader holds each chart's drawn height. A chart
/// whose frame the spec gives (a set height, axes, a legend domain) holds that
/// height while its data loads, so nothing moves when it draws; one whose
/// height depends on its rows grows once it draws, even when render-ahead
/// drew it parked off the list.
@MainActor
@Suite("Vega-Lite chart heights in the reader", .serialized)
struct VegaLiteReaderChartHeightTests {
    /// Holds every data read until the test opens it.
    private actor Gate {
        private var isOpen = false
        func open() { isOpen = true }
        func wait() async {
            while !isOpen { try? await Task.sleep(for: .milliseconds(10)) }
        }
    }

    private static let csv = Data("week,sport,load\n1,Run,225\n1,Ride,457\n2,Run,180\n2,Ride,390\n3,Swim,60\n".utf8)

    private static func note(_ spec: (Int) -> String) -> String {
        let sections = (1...6).map { index in
            """
            * Section \(index)
            Text about chart \(index), long enough to wrap onto a second line in a phone-width reader column.

            #+begin_src vega-lite
            \(spec(index))
            #+end_src
            """
        }
        return "#+TITLE: Charts\n\n" + sections.joined(separator: "\n\n") + "\n"
    }

    private static func makeReader(note: String, folder: String, gate: Gate) -> (NativeFullScreenMarkdownBody, UIWindow) {
        let body = NativeFullScreenMarkdownBody(
            content: note,
            sourceFormat: .orgMode,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            resourceAccess: MarkdownResourceAccess(fetchHostFile: served { _ in
                await gate.wait()
                return csv
            }),
            // A folder per test: the loader caches outcomes by where the note lives.
            sourceFilePath: "/Users/someone/\(folder)/charts.org",
            centersReadingColumn: true
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        return (body, window)
    }

    private static func chartItems(_ body: NativeFullScreenMarkdownBody) -> [Int] {
        body.debugRenderedSegmentIDsForTesting.indices.filter { body.debugRenderedSegmentIDsForTesting[$0].kind == .vegaLite }
    }

    private static func blocks(in view: UIView) -> [NativeVegaLiteBlockView] {
        if let block = view as? NativeVegaLiteBlockView { return [block] }
        return view.subviews.flatMap(blocks(in:))
    }

    private static func isDrawn(_ block: NativeVegaLiteBlockView) -> Bool {
        block.accessibilityIdentifier == "vegaLite.chart.open"
    }

    private static func neededHeight(_ block: NativeVegaLiteBlockView) -> CGFloat {
        block.systemLayoutSizeFitting(
            CGSize(width: block.bounds.width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
    }

    @Test("a chart the spec frames holds its drawn height while its data loads", .timeLimit(.minutes(1)))
    func framedChartHoldsItsHeight() async throws {
        let gate = Gate()
        let note = Self.note { index in
            """
            {"title": "Framed \(index)", "data": {"url": "load.csv"}, "height": 140, "mark": {"type": "bar", "width": 8},
             "encoding": {"x": {"field": "week", "type": "ordinal", "title": null},
              "y": {"field": "load", "type": "quantitative", "title": "load"},
              "color": {"field": "sport", "type": "nominal", "title": null, "scale": {"domain": ["Run", "Ride", "Swim"]}}}}
            """
        }
        let (body, window) = Self.makeReader(note: note, folder: "framed", gate: gate)
        defer { hideTestWindow(window) }
        await body.debugWaitForDocumentPreparationForTesting()
        let built = await waitForMainActorCondition(timeout: .seconds(10)) {
            body.layoutIfNeeded()
            return !Self.chartItems(body).isEmpty && !body.debugHasDeferredReaderWorkForTesting
        }
        try #require(built, "the reader built and measured the note")
        let items = Self.chartItems(body)
        let loading = items.map { body.debugReservedHeightForTesting($0) ?? 0 }

        await gate.open()
        let drawn = await waitForMainActorCondition(timeout: .seconds(10)) {
            body.layoutIfNeeded()
            let blocks = Self.blocks(in: body)
            return blocks.count == items.count && blocks.allSatisfy(Self.isDrawn)
        }
        try #require(drawn, "every chart drew")
        _ = await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { true }
        body.layoutIfNeeded()
        for (index, item) in items.enumerated() {
            let reserved = try #require(body.debugReservedHeightForTesting(item))
            #expect(abs(reserved - loading[index]) <= 0.5, "chart \(index + 1) held \(loading[index]) pt while loading and draws at \(reserved) pt")
        }
        let shown = Self.blocks(in: body).filter { $0.window != nil && !$0.isHidden && $0.superview is UIStackView }
        try #require(!shown.isEmpty)
        for block in shown {
            #expect(abs(block.bounds.height - Self.neededHeight(block)) <= 0.5, "a drawn chart fills its row")
        }
    }

    /// A reader draws a chart it has read before on the spot, then asks for its
    /// file holding the version drawn: an edit (here, more legend entries than
    /// one row holds) draws again at the new height.
    @Test("a chart the reader draws from the cache is still revalidated", .timeLimit(.minutes(1)))
    func cachedChartDrawnOnTheSpotRevalidates() async throws {
        let spec = #"{"title": "Load", "data": {"url": "load.csv"}, "height": 120, "mark": "bar", "encoding": {"x": {"field": "week", "type": "ordinal"}, "y": {"field": "load", "type": "quantitative"}, "color": {"field": "sport", "type": "nominal"}}}"#
        let file = TestServedFile(Data("week,sport,load\n1,Run,225\n".utf8))
        let source = VegaLiteChartLoader.Source(
            resourceAccess: MarkdownResourceAccess(fetchHostFile: { path, held in try file.read(at: path, holding: held) }),
            sourceDirectory: "/Users/someone/cached-\(UUID().uuidString)"
        )
        guard case .chart = await VegaLiteChartLoader.load(code: spec, source: source) else {
            Issue.record("the chart prepared")
            return
        }
        let block = NativeVegaLiteBlockView()
        block.applyAsChart(code: spec, source: source, palette: ThemeID.dark.palette, availableWidth: 350, drawsSynchronously: true)
        // Laid out before apply returns, rastered off the main thread.
        let heldHeight = block.systemLayoutSizeFitting(CGSize(width: 350, height: 0), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
        let drew = await waitForMainActorCondition(timeout: .seconds(5)) { Self.isDrawn(block) }
        #expect(drew, "the cached chart drew")
        let drawnHeight = block.systemLayoutSizeFitting(CGSize(width: 350, height: 0), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
        #expect(abs(drawnHeight - heldHeight) <= 0.5, "it held its drawn height before it drew")
        let revalidated = await waitForMainActorCondition(timeout: .seconds(5)) { file.notModifiedReads == 1 }
        #expect(revalidated, "the drawn version was asked for again")

        let sports = (1...12).map { "Sport number \($0)" }
        file.data = Data((["week,sport,load"] + sports.map { "1,\($0),100" }).joined(separator: "\n").utf8)
        // Shown again once the answer about the file no longer stands for an open.
        try await Task.sleep(for: VegaLiteChartLoader.answerLifetime)
        let again = NativeVegaLiteBlockView()
        again.applyAsChart(code: spec, source: source, palette: ThemeID.dark.palette, availableWidth: 350, drawsSynchronously: true)
        #expect(Self.isDrawn(again), "a chart drawn before shows on the spot")
        let redrawn = await waitForMainActorCondition(timeout: .seconds(5)) {
            again.systemLayoutSizeFitting(CGSize(width: 350, height: 0), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
                > drawnHeight + 20 && Self.isDrawn(again)
        }
        #expect(redrawn, "the edited file drew again, taller with its legend")
    }

    @Test("a chart drawn while parked off the list shows at its drawn height", .timeLimit(.minutes(1)))
    func chartDrawnWhileParkedKeepsItsHeight() async throws {
        let gate = Gate()
        // No legend domain: the legend comes from the rows, so the drawn chart is
        // taller than the frame it held while loading.
        let note = Self.note { index in
            """
            {"title": "Parked \(index)", "data": {"url": "load.csv"}, "height": 120, "mark": "bar",
             "encoding": {"x": {"field": "week", "type": "ordinal"}, "y": {"field": "load", "type": "quantitative"},
              "color": {"field": "sport", "type": "nominal"}}}
            """
        }
        let (body, window) = Self.makeReader(note: note, folder: "parked", gate: gate)
        defer { hideTestWindow(window) }
        await body.debugWaitForDocumentPreparationForTesting()
        let built = await waitForMainActorCondition(timeout: .seconds(10)) {
            body.layoutIfNeeded()
            return !Self.chartItems(body).isEmpty && !body.debugHasDeferredReaderWorkForTesting
        }
        try #require(built, "the reader built and measured the note")
        let collectionView = body.collectionView
        let item = try #require(Self.chartItems(body).last)
        try #require(collectionView.cellForItem(at: IndexPath(item: item, section: 0)) == nil, "the last chart starts below the screen")
        let parked = Self.blocks(in: body.debugParkedHostForTesting)
        try #require(!parked.isEmpty, "render-ahead parked the charts below the screen")

        await gate.open()
        let drew = await waitForMainActorCondition(timeout: .seconds(10)) {
            body.layoutIfNeeded()
            return parked.allSatisfy(Self.isDrawn) && !body.debugHasDeferredReaderWorkForTesting
        }
        try #require(drew, "the parked charts drew")
        _ = await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { true }

        // Scroll to it under a finger: the reader then makes no visible correction,
        // so the row shows what the reader held before it came on screen.
        body.debugSetCollectionUserInteractingForTesting(true)
        defer { body.debugSetCollectionUserInteractingForTesting(nil) }
        let frame = try #require(collectionView.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame)
        collectionView.contentOffset.y = min(frame.minY - 40, collectionView.contentSize.height - collectionView.bounds.height)
        collectionView.layoutIfNeeded()
        let cell = try #require(collectionView.cellForItem(at: IndexPath(item: item, section: 0)))
        let block = try #require(Self.blocks(in: cell).first)
        try #require(Self.isDrawn(block))
        let needed = Self.neededHeight(block)
        #expect(abs(cell.bounds.height - needed) <= 1, "the row is \(cell.bounds.height) pt, the drawn chart needs \(needed) pt")
        #expect(abs(block.bounds.height - needed) <= 1, "the chart is laid out at \(block.bounds.height) pt of its \(needed) pt")
    }
}
