import Foundation
import Testing
import UIKit
@testable import Oppi

/// `app.chart_draw` counts each distinct chart drawn, once per surface per app run:
/// which renderer drew it, where, how long, its rows and marks. An engine run is
/// counted once, by the `app.chart_load` of the preparation that ran it. Nothing of
/// the spec, its data, a title, a field name, or a path is in either.
@MainActor
@Suite("Chart draw telemetry")
struct ChartDrawTelemetryTests {
    // MARK: - Drawing

    private static func source(serving files: [String: String] = [:]) -> VegaLiteChartLoader.Source {
        let folder = "/Users/someone/draw-\(UUID().uuidString)"
        let access = MarkdownResourceAccess(fetchHostFile: { path, held in
            guard let name = path.split(separator: "/").last.map(String.init), let text = files[name] else {
                throw URLError(.fileDoesNotExist)
            }
            return testFileRead(Data(text.utf8), at: path, holding: held)
        })
        return VegaLiteChartLoader.Source(resourceAccess: access, sourceDirectory: folder)
    }

    private static func isDrawn(_ block: NativeVegaLiteBlockView) -> Bool {
        block.accessibilityIdentifier == "vegaLite.chart.open"
    }

    /// The chart's raster (the hidden code block's toolbar icons are image views too).
    private static func raster(_ block: NativeVegaLiteBlockView) -> UIImage? {
        timelineAllViews(in: block).compactMap { ($0 as? UIImageView)?.image }.first { $0.size.width > 200 }
    }

    private static func draws(_ capture: TelemetryCapture) -> [[String: String]] {
        capture.events(named: AppChartDraw.name).map { $0.tags ?? [:] }
    }

    private static let nativeSpec = #"{"title": "Pace", "data": {"url": "laps.csv"}, "mark": "bar", "encoding": {"x": {"field": "lap", "type": "ordinal"}, "y": {"field": "seconds", "type": "quantitative"}}}"#
    private static let lapsCSV = "lap,seconds\n1,225\n2,240\n"

    /// A chart the reader draws from its cache records one draw, tagged with where
    /// it drew, its fence, its rows, and its marks.
    @Test(.timeLimit(.minutes(1)))
    func aNativeChartCountsOneDraw() async throws {
        let source = Self.source(serving: ["laps.csv": Self.lapsCSV])
        // A first draw fills the raster cache, so the block under test draws on the spot.
        let warm = NativeVegaLiteBlockView()
        warm.applyAsChart(code: Self.nativeSpec, source: source, palette: ThemeID.dark.palette, availableWidth: 350, drawsSynchronously: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { Self.isDrawn(warm) })

        let block = NativeVegaLiteBlockView()
        let capture = TelemetryCapture()
        capture.runSync {
            block.applyAsChart(
                code: Self.nativeSpec, source: source, palette: ThemeID.dark.palette,
                availableWidth: 350, drawsSynchronously: true, surface: .chat
            )
        }
        #expect(Self.isDrawn(block), "the cached chart drew on the spot")
        let events = capture.events(named: AppChartDraw.name)
        try #require(events.count == 1)
        #expect(events[0].tags?["draw_path"] == "native")
        #expect(events[0].tags?["surface"] == "chat")
        #expect(events[0].tags?["chart_source"] == "vega_lite")
        #expect(events[0].tags?["chart_rows"] == "under_10")
        #expect(events[0].tags?["chart_marks"] == "bar")
        #expect(events[0].tags?["fallback_reason"] == nil)
        #expect(events[0].fields["draw_ms"] != nil)
    }

    /// A Mermaid chart kind drawn as a chart counts too, and says it came from a
    /// Mermaid fence.
    @Test(.timeLimit(.minutes(1)))
    func aMermaidChartSaysWhichFenceItCameFrom() async throws {
        let files = Self.source()
        // A folder of its own, so no other test has counted this chart here this run.
        let source = VegaLiteChartLoader.Source(
            resourceAccess: files.resourceAccess, sourceDirectory: files.sourceDirectory, syntax: .mermaid
        )
        let mermaid = "pie title Pets\n    \"Dogs\": 40\n    \"Cats\": 60\n"
        let warm = NativeVegaLiteBlockView()
        warm.applyAsChart(code: mermaid, source: source, palette: ThemeID.dark.palette, availableWidth: 350, drawsSynchronously: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { Self.isDrawn(warm) })

        let block = NativeVegaLiteBlockView()
        let capture = TelemetryCapture()
        capture.runSync {
            block.applyAsChart(
                code: mermaid, source: source, palette: ThemeID.dark.palette,
                availableWidth: 350, drawsSynchronously: true, surface: .reader
            )
        }
        let events = capture.events(named: AppChartDraw.name)
        try #require(events.count == 1)
        #expect(events[0].tags?["chart_source"] == "mermaid")
        #expect(events[0].tags?["surface"] == "reader")
        // A pie draws its arcs and their labels: both are marks it drew.
        #expect(events[0].tags?["chart_marks"]?.contains("arc") == true)
    }

    /// A spec outside the subset is an engine draw. The engine's time, and whether its
    /// context had to load, are counted once per run, by the preparation that ran it
    /// (`app.chart_load`): a block that draws the cached chart again counts a draw and
    /// no engine run, so the review's engine numbers are runs that happened.
    @Test(.timeLimit(.minutes(2)))
    func anEngineRunIsCountedOnceByThePreparationThatRanIt() async throws {
        let source = Self.source()
        // `trail` is a mark the native renderer does not draw; Vega does.
        func trail(_ b: Int) -> String {
            #"{"data": {"values": [{"a": 1, "b": \#(b)}, {"a": 2, "b": 4}]}, "mark": "trail", "encoding": {"x": {"field": "a", "type": "quantitative"}, "y": {"field": "b", "type": "quantitative"}}}"#
        }
        let capture = TelemetryCapture()
        func draw(_ spec: String, on surface: ChartDrawTelemetry.Surface) async {
            let block = NativeVegaLiteBlockView()
            await capture.run {
                block.applyAsChart(code: spec, source: source, palette: ThemeID.dark.palette, availableWidth: 350, surface: surface)
                #expect(await waitForMainActorCondition(timeout: .seconds(30)) { Self.isDrawn(block) }, "the engine drew it")
            }
        }

        await draw(trail(2), on: .chat)
        let loads = capture.events(named: AppChartLoad.name)
        try #require(loads.count == 1)
        #expect(loads[0].tags?["result"] == "engine")
        #expect(loads[0].fields["engine_ms"] != nil, "the engine's run is counted")
        #expect(loads[0].fields["cold"] != nil, "and whether its preparation loaded the engine")
        let draws = capture.events(named: AppChartDraw.name)
        try #require(draws.count == 1)
        #expect(draws[0].tags?["draw_path"] == "engine")
        #expect(draws[0].tags?["surface"] == "chat")
        #expect(draws[0].tags?["chart_rows"] == "under_10")
        #expect(draws[0].tags?["chart_marks"] != nil)
        #expect(Array(draws[0].fields.keys) == ["draw_ms"], "a draw carries no engine run: \(draws[0].fields)")

        // The cached chart drawn on another surface: a draw, and no engine run.
        await draw(trail(2), on: .reader)
        #expect(capture.events(named: AppChartDraw.name).map { $0.tags?["surface"] } == ["chat", "reader"])
        #expect(capture.events(named: AppChartLoad.name).count == 1, "the cached chart ran no engine")

        // The engine is loaded now: the next chart it runs did not wait for the load.
        await draw(trail(3), on: .chat)
        let warm = capture.events(named: AppChartLoad.name)
        try #require(warm.count == 2)
        #expect(warm[1].fields["engine_ms"] != nil)
        #expect(warm[1].fields["cold"] == 0, "a run on a loaded engine is warm")
    }

    /// A draw is a chart applied to a surface, once per app run: a block that shows A,
    /// then B, then A again has drawn two charts, and another block that shows A there
    /// (a reused cell, a scroll back) draws none. Laying a chart out again — a width
    /// settle — is not a draw either.
    @Test(.timeLimit(.minutes(1)))
    func aChartCountsOncePerSurfaceHoweverOftenItShows() async throws {
        let source = Self.source(serving: ["laps.csv": Self.lapsCSV])
        let lineSpec = #"{"title": "Pace line", "data": {"url": "laps.csv"}, "mark": "line", "encoding": {"x": {"field": "lap", "type": "ordinal"}, "y": {"field": "seconds", "type": "quantitative"}}}"#
        // Draw both once, so the block under test draws them from the raster cache.
        for code in [Self.nativeSpec, lineSpec] {
            let warm = NativeVegaLiteBlockView()
            warm.applyAsChart(code: code, source: source, palette: ThemeID.dark.palette, availableWidth: 350, drawsSynchronously: true)
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) { Self.isDrawn(warm) }, "a chart drew")
        }

        let block = NativeVegaLiteBlockView()
        let reused = NativeVegaLiteBlockView()
        let capture = TelemetryCapture()
        capture.runSync {
            for code in [Self.nativeSpec, lineSpec, Self.nativeSpec] {
                block.applyAsChart(
                    code: code, source: source, palette: ThemeID.dark.palette,
                    availableWidth: 350, drawsSynchronously: true, surface: .chat
                )
                #expect(Self.isDrawn(block), "the cached chart drew on the spot")
            }
            reused.applyAsChart(
                code: Self.nativeSpec, source: source, palette: ThemeID.dark.palette,
                availableWidth: 350, drawsSynchronously: true, surface: .chat
            )
            #expect(Self.isDrawn(reused))
        }
        #expect(Self.draws(capture).map { $0["chart_marks"] } == ["bar", "line"], "A, then B: \(Self.draws(capture))")

        // Laying the drawn chart out again at a new width is not another draw.
        let before = try #require(Self.raster(block))
        await capture.run {
            block.frame = CGRect(x: 0, y: 0, width: 300, height: 400)
            block.layoutIfNeeded()
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                Self.raster(block).map { $0 !== before } ?? false
            }, "the chart drew again at the new width")
        }
        #expect(Self.draws(capture).count == 2)
    }

    // MARK: - Cards

    /// A card is one draw with a reason category — and the block's spec, its
    /// title, its field names, and its file name stay off the event.
    @Test(.timeLimit(.minutes(1)))
    func aCardCountsItsReasonAndNothingOfTheSpec() async throws {
        let source = Self.source()
        // Broken JSON, with the title, fields, and file name a card could name.
        let spec = #"{"title": "Secret salary plan", "data": {"url": "salaries-2026.csv"}, "mark": "bar", "encoding": {"x": {"field": "person", "type": "nominal"}, "y": {"field": "bonus_usd""#
        let loaded = await VegaLiteChartLoader.load(code: spec, source: source)
        guard case .fallback = loaded else {
            Issue.record("a spec that is not JSON shows its card")
            return
        }
        let block = NativeVegaLiteBlockView()
        let capture = TelemetryCapture()
        capture.runSync {
            block.applyAsChart(
                code: spec, source: source, palette: ThemeID.dark.palette,
                availableWidth: 350, drawsSynchronously: true, surface: .plugin
            )
        }
        let events = capture.events(named: AppChartDraw.name)
        try #require(events.count == 1)
        #expect(events[0].tags?["draw_path"] == "card")
        #expect(events[0].tags?["surface"] == "plugin")
        #expect(events[0].tags?["fallback_reason"] == "invalid_json")
        #expect(events[0].tags?["chart_marks"] == nil)

        let values = (events[0].tags ?? [:]).values.map { String($0) } + Array(events[0].fields.keys)
        for secret in ["Secret", "salary", "salaries-2026", "person", "bonus_usd", "vega-lite", "{"] {
            #expect(!values.contains { $0.contains(secret) }, "the event carries no spec text: \(secret) in \(values)")
        }
    }

    /// One broken spec shown by block after block on one surface (a scroll back
    /// and forth) is one card drawn.
    @Test(.timeLimit(.minutes(1)))
    func theSameCardShownAgainIsOneDraw() async throws {
        let source = Self.source()
        // A spec no renderer takes is cached with its card, so the block shows it at once.
        let spec = #"{"mark": "bar", "data": {"url": "missing.csv""#
        _ = await VegaLiteChartLoader.load(code: spec, source: source)
        let capture = TelemetryCapture()
        capture.runSync {
            for _ in 0 ..< 3 {
                NativeVegaLiteBlockView().applyAsChart(
                    code: spec, source: source, palette: ThemeID.dark.palette,
                    availableWidth: 350, drawsSynchronously: true, surface: .reader
                )
            }
        }
        #expect(Self.draws(capture).filter { $0["draw_path"] == "card" }.count == 1)
    }

    /// Where a block draws comes from what its configuration says: the chat
    /// timeline, a document reader, a plugin page, and never an export.
    @Test func whereABlockDrawsComesFromItsConfiguration() {
        func surface(
            perf: MarkdownStreamingPerf.Surface? = nil,
            mode: ContentRenderingMode = .live,
            holdsDrawnCharts: Bool = false
        ) -> ChartDrawTelemetry.Surface? {
            ChartDrawTelemetry.Surface(.make(
                content: "```vega-lite\n{}\n```",
                isStreaming: false,
                themeID: .dark,
                perfSurface: perf,
                renderingMode: mode,
                holdsDrawnCharts: holdsDrawnCharts
            ))
        }
        #expect(surface(perf: .inlineAssistant) == .chat)
        #expect(surface(perf: .toolExpanded) == .chat)
        #expect(surface(perf: .fullScreenMarkdown) == .reader)
        #expect(surface(perf: .fullScreenThinking) == .reader)
        #expect(surface() == .reader, "a document with no streaming surface is a reader")
        #expect(surface(mode: .staticReader) == .reader)
        #expect(surface(mode: .staticReader, holdsDrawnCharts: true) == .plugin)
        #expect(surface(perf: .inlineAssistant, mode: .export) == nil, "an export draws no one's screen")
    }

    // MARK: - Reason categories

    /// Reasons are counted by a category from the protocol's own vocabulary: the
    /// app's reason kind, or the part of the subset the spec went outside.
    @Test func reasonsAreCountedByCategory() {
        let cases: [(VegaLiteFailure, String)] = [
            (.outside("uses the `geoshape` mark"), "mark:geoshape"),
            (.outside("uses `projection`; draw maps with a geojson block"), "key:projection"),
            (.outside("offsets `revenue` continuously; group by a nominal field"), "channel"),
            (.outside("uses the `lookup` transform"), "transform"),
            (.outside("selects on the `xOffset` encoding"), "channel:xOffset"),
            (.outside("combines filter predicates with and/or/not"), "filter"),
            (.outside("uses a data generator"), "data"),
            (.outside("bins a discrete field"), "bin"),
            (.outside("stacks with `normalize`"), "stack"),
            (.invalid("the spec is not valid JSON"), "invalid_json"),
            (.invalid("the spec is 70 KB (cap 64 KB)"), "spec_too_large"),
            (.invalid("the spec is not a JSON object"), "invalid_spec"),
            (.invalid("Vega-Lite can't compile it: invalid field"), "engine_failed"),
            (.invalid("the chart engine could not start: no render function"), "engine_failed"),
            (.invalid("the diagram is not a chart"), "not_a_chart"),
            (.tooLarge("took longer than 2 s to draw"), "engine_timeout"),
            (.tooLarge("took longer than 1.5 s to prepare"), "prepare_timeout"),
            (.tooLarge("cancelled"), "prepare_timeout"),
            (.tooLarge("its scene is over 4 MB"), "over_budget"),
            (.tooLarge("the chart is too large to draw at this size"), "over_budget"),
            (.tooLarge("has 6,000 rows for the chart engine (cap 5,000)"), "engine_rows"),
            (.tooLarge("laps.csv has 200,000 rows (cap 100,000)"), "file_rows"),
            (.tooLarge("laps.csv is 6 MB (cap 5 MB for CSV)"), "file_too_large"),
            (.unavailable("laps.csv could not be read"), "file_unreadable"),
            (.busy("the chart engine is still finishing a chart"), "engine_busy"),
            (
                .outside("reads `https://example.com/private/laps.csv`; data must be a local file"),
                "not_local_file"
            ),
            (.outside("has 300 inline rows (cap 200); put them in a file"), "inline_rows"),
            (.outside("data needs a `url` or `values`"), "data_needs_source"),
        ]
        for (failure, expected) in cases {
            #expect(VegaLiteFallbackReason.category(of: failure) == expected, "\(failure.reason) → \(expected)")
        }
    }

    /// A reason's category never quotes what its text quotes: no URL, file name,
    /// field name, or title leaves the device.
    @Test func reasonCategoriesCarryNoTextOfTheirOwn() {
        let secrets = ["salaries.csv", "https://example.com/x", "revenue", "Secret plan", "/Users/someone/notes"]
        let failures: [VegaLiteFailure] = [
            .outside("offsets `revenue` continuously; group by a nominal field"),
            .outside("reads `https://example.com/x`; data must be a local file"),
            .unavailable("salaries.csv could not be read"),
            .tooLarge("salaries.csv is 6 MB (cap 5 MB for CSV)"),
            .invalid("the spec is not valid JSON: Secret plan"),
            .invalid("unknown mark `Secret plan`"),
            .outside("uses `https://example.com/x`"),
            .tooLarge("has 3 rows for the chart engine (cap 2)"),
        ]
        for failure in failures {
            let category = VegaLiteFallbackReason.category(of: failure)
            for secret in secrets {
                #expect(!category.contains(secret), "\(category) carries \(secret)")
            }
            #expect(category.count < 32, "a category is short: \(category)")
        }
    }

    /// The reason kinds are recognized from their own templates, with a value in
    /// place, so a card's kind never needs the text kept.
    @Test func everyReasonKindIsRecognized() {
        let values = [
            "url": "https://example.com/x.csv", "file": "laps.csv", "size": "6 MB",
            "cap": "5 MB", "type": "CSV", "rows": "200,000",
        ]
        for reason in VegaLiteReason.allCases {
            #expect(VegaLiteReason.kind(of: reason.text(values)) == reason, "\(reason.rawValue)")
        }
        #expect(VegaLiteReason.kind(of: "the spec is not a JSON object") == nil)
        #expect(VegaLiteReason.kind(of: "uses the `geoshape` mark") == nil)
        #expect(VegaLiteReason.kind(of: "") == nil)
    }
}
