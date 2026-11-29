import Foundation
import Testing
import UIKit
@testable import Oppi

/// A document that rewrites its charts in place (a plugin page's `markdown` row, redrawn every
/// sampler interval) must never show a loading frame between two pictures: the drawn chart stays
/// until the new raster replaces it. The regression was a revalidation that cleared the block
/// before drawing again, so a changed file flashed "Drawing chart…" over a blank frame.
@MainActor
@Suite("Charts redrawn in place")
struct VegaLiteRedrawInPlaceTests {
    private static func spec(title: String) -> String {
        #"{"title": "\#(title)", "data": {"url": "./load.csv"}, "height": 100, "mark": "line", "encoding": {"x": {"field": "t", "type": "quantitative"}, "y": {"field": "v", "type": "quantitative"}}}"#
    }

    /// A host folder of its own per test: the loader's caches are process-wide.
    private func source(reading file: LiveFile) -> VegaLiteChartLoader.Source {
        let folder = "/tmp/screens/\(UUID().uuidString)"
        let access = MarkdownResourceAccess(
            identity: .init(serverID: "server-1"),
            fetchHostFile: { path, held in
                guard path == "\(folder)/load.csv", !file.missing else { throw APIError.server(status: 404, message: "File not found") }
                return testFileRead(file.bytes, at: path, holding: held)
            }
        )
        return VegaLiteChartLoader.Source(resourceAccess: access, sourceDirectory: folder)
    }

    private func mounted() -> (NativeVegaLiteBlockView, UIWindow) {
        let block = NativeVegaLiteBlockView()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        window.addSubview(block)
        // Pinned as a document's stack pins it: the block sets its own height.
        NSLayoutConstraint.activate([
            block.topAnchor.constraint(equalTo: window.topAnchor),
            block.leadingAnchor.constraint(equalTo: window.leadingAnchor),
            block.trailingAnchor.constraint(equalTo: window.trailingAnchor),
        ])
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return (block, window)
    }

    /// What the block shows: its raster, or why it shows none (a loading frame, no image).
    private func shown(_ block: NativeVegaLiteBlockView) -> Result<UIImage, Blank> {
        let status = timelineAllViews(in: block).compactMap { view -> String? in
            guard let label = view as? UILabel, !label.isHidden, label.superview?.isHidden == false,
                  label.text == "Loading chart…" || label.text == "Drawing chart…" else { return nil }
            return label.text
        }.first
        if let status { return .failure(Blank(reason: status)) }
        // The chart's raster: the one image laid out across the block (the hidden code block's
        // toolbar icons are image views too).
        let image = timelineAllViews(in: block).compactMap { view -> UIImage? in
            guard let image = view as? UIImageView, image.superview?.isHidden == false, image.frame.width > 200 else { return nil }
            return image.image
        }.first
        return image.map { .success($0) } ?? .failure(Blank(reason: "no raster"))
    }

    private struct Blank: Error { let reason: String }

    private func picture(_ block: NativeVegaLiteBlockView) -> UIImage? {
        try? shown(block).get()
    }

    /// Waits until `done`, keeping the first pass on the way that showed no picture.
    private func redraws(_ block: NativeVegaLiteBlockView, until done: @escaping () -> Bool) async -> (settled: Bool, blank: String?) {
        var blank: String?
        // Every main-actor turn: a gap lasts only as long as a raster.
        let settled = await waitForMainActorCondition(timeout: .seconds(10), poll: .milliseconds(1)) {
            block.layoutIfNeeded()
            if blank == nil, case .failure(let why) = shown(block) { blank = why.reason }
            return done()
        }
        return (settled, blank)
    }

    @Test func aChangedFileRedrawsOverTheDrawnChart() async throws {
        let file = LiveFile("t,v\n1,2\n2,3\n")
        let source = source(reading: file)
        let (block, window) = mounted()
        defer { hideTestWindow(window) }
        block.applyAsChart(code: Self.spec(title: "Load"), source: source, palette: ThemeID.dark.palette, availableWidth: 390)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { picture(block) != nil }, "the chart draws")
        let before = try #require(picture(block))

        // At once: a revalidation asks the host past the loader's moment-old shared answer.
        // Rows enough that the new raster takes many main-actor turns to draw.
        file.bytes = Data((["t,v"] + (0..<20_000).map { "\($0),\($0 % 97)" }).joined(separator: "\n").utf8)
        block.revalidateFiles()

        let redraw = await redraws(block) { picture(block).map { $0 !== before } ?? false }
        #expect(redraw.settled, "the changed file draws a new picture")
        #expect(redraw.blank == nil, "the old picture stays until the new one is ready, not \(redraw.blank ?? "")")
    }

    /// A page's chart whose file did not exist yet shows its card; the page's next `rev`, once
    /// the file is written, draws the chart instead of leaving the card for good.
    @Test func aCardForAMissingFileGivesWayToTheChartOnRevalidate() async throws {
        let file = LiveFile("t,v\n1,2\n2,3\n")
        file.missing = true
        let source = source(reading: file)
        let (block, window) = mounted()
        defer { hideTestWindow(window) }
        block.applyAsChart(code: Self.spec(title: "Load"), source: source, palette: ThemeID.dark.palette, availableWidth: 390)
        let card = await waitForMainActorCondition(timeout: .seconds(10)) {
            timelineAllViews(in: block).contains { $0 is VegaLiteFallbackCardView }
        }
        #expect(card, "a missing file shows the card")

        file.missing = false
        block.revalidateFiles()

        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            block.layoutIfNeeded()
            return picture(block) != nil
        }, "the chart draws once its file exists")
        #expect(!timelineAllViews(in: block).contains { $0 is VegaLiteFallbackCardView }, "the card is gone")
    }

    @Test func aNewSpecDrawsOverTheOldPictureWhereTheHostHoldsIt() async throws {
        let file = LiveFile("t,v\n1,2\n2,3\n")
        let source = source(reading: file)
        let (block, window) = mounted()
        defer { hideTestWindow(window) }
        let palette = ThemeID.dark.palette
        block.applyAsChart(code: Self.spec(title: "CPU · 8%"), source: source, palette: palette, availableWidth: 390, holdsDrawnChart: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { picture(block) != nil }, "the chart draws")

        block.applyAsChart(code: Self.spec(title: "CPU · 9%"), source: source, palette: palette, availableWidth: 390, holdsDrawnChart: true)

        let redraw = await redraws(block) { block.accessibilityLabel == "Chart: CPU · 9%" }
        #expect(redraw.settled, "the new spec draws")
        #expect(redraw.blank == nil, "the old picture stays until the new spec's is ready, not \(redraw.blank ?? "")")
    }

    /// A page's chart is one draw (`app.chart_draw`) however often the page redraws it in place:
    /// new rows, a title rewritten with a live value, and a selection that filters it each draw a
    /// new picture and count nothing. The regression counted every one, a page's sampler tick each.
    @Test func aChartRedrawnInPlaceCountsOneDraw() async throws {
        let file = LiveFile("t,v\n1,4\n2,4\n3,4\n")
        let source = source(reading: file)
        let (block, window) = mounted()
        defer { hideTestWindow(window) }
        let palette = ThemeID.dark.palette
        func spec(title: String) -> String {
            #"{"title": "\#(title)", "data": {"url": "./load.csv"}, "height": 100, "params": [{"name": "pick", "select": {"type": "point", "fields": ["t"]}}], "transform": [{"filter": {"param": "pick", "empty": true}}], "mark": "bar", "encoding": {"x": {"field": "t", "type": "ordinal"}, "y": {"field": "v", "type": "quantitative"}}}"#
        }
        let capture = TelemetryCapture()
        try await capture.run {
            block.applyAsChart(code: spec(title: "CPU"), source: source, palette: palette, availableWidth: 390, holdsDrawnChart: true, surface: .plugin)
            #expect(await waitForMainActorCondition(timeout: .seconds(10)) { picture(block) != nil }, "the chart draws")
            for step in 1 ... 2 {
                let before = try #require(picture(block))
                file.bytes = Data("t,v\n1,\(4 + step)\n2,4\n3,4\n".utf8)
                block.revalidateFiles()
                #expect(await redraws(block) { picture(block).map { $0 !== before } ?? false }.settled, "new rows draw")
            }
            for step in 1 ... 2 {
                block.applyAsChart(
                    code: spec(title: "CPU · \(step)%"), source: source, palette: palette, availableWidth: 390,
                    holdsDrawnChart: true, surface: .plugin
                )
                #expect(await redraws(block) { block.accessibilityLabel == "Chart: CPU · \(step)%" }.settled, "the new title draws")
            }
            let before = try #require(picture(block))
            let view = try #require(timelineAllViews(in: block).compactMap { $0 as? VegaLiteChartInteractionView }.first)
            let chart = try #require(view.layout?.interaction)
            let bar = try #require(chart.indexes[0]?.nearest(to: CGPoint(x: chart.plot.midX, y: chart.plot.midY)))
            view.tap(at: bar.point)
            #expect(view.selections["pick"] != nil, "the tap selects a bar")
            #expect(await redraws(block) { picture(block).map { $0 !== before } ?? false }.settled, "the selection filters the chart")
        }
        let draws = capture.events(named: AppChartDraw.name)
        #expect(draws.count == 1, "one draw, not one per redraw: \(draws.map { $0.tags ?? [:] })")
    }
}

/// A host file a test rewrites between reads, versioned by its bytes; `missing` answers 404.
private final class LiveFile: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Data
    private var absent = false

    init(_ text: String) { current = Data(text.utf8) }

    var bytes: Data {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    var missing: Bool {
        get { lock.withLock { absent } }
        set { lock.withLock { absent = newValue } }
    }
}
