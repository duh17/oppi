import Foundation
import Testing
@testable import Oppi

/// Charts outside the native subset draw through the official Vega engine:
/// the routing between the two, the five shapes the device trial measured
/// (facet, `bin`, `boxplot`, `regression`, `hconcat`) each taken outside the
/// subset (a nested view, an engine-only `sample`), the touch a drawn scene
/// answers, and the cards that remain: a spec Vega-Lite rejects, data off the
/// device, too many rows, and a chart over its time budget.
@MainActor
@Suite("Vega engine charts", .serialized)
struct VegaEngineChartTests {
    /// Twelve weeks of three sports, as a training export writes them.
    nonisolated private static let weeklyCSV: String = {
        let sports = ["Run", "Ride", "Swim"]
        var rows = ["week,sport,hours,km,load"]
        for week in 0 ..< 12 {
            let date = Date(timeIntervalSince1970: 1_767_571_200 + Double(week) * 7 * 86_400)
            let day = ISO8601DateFormatter.string(from: date, timeZone: .gmt, formatOptions: [.withFullDate])
            for (index, sport) in sports.enumerated() {
                let hours = Double(2 + index) + Double((week * 7 + index * 3) % 5) * 0.4
                rows.append(String(format: "%@,%@,%.1f,%.1f,%.0f", day, sport, hours, hours * [10, 28, 3][index], hours * 55))
            }
        }
        return rows.joined(separator: "\n")
    }()

    /// Sixty activities: sport, distance and average heart rate.
    nonisolated private static let activities: String = {
        let sports = ["Run", "Ride", "Swim"]
        let rows = (0 ..< 60).map { i -> String in
            let sport = sports[i % 3]
            let km = [8.0, 40.0, 2.0][i % 3] + Double((i * 37) % 23) * [0.5, 2.5, 0.1][i % 3]
            return "{\"sport\": \"\(sport)\", \"km\": \(km), \"avg_hr\": \(120 + (i * 13) % 40)}"
        }
        return "[" + rows.joined(separator: ", ") + "]"
    }()

    /// Ride distances, for the histogram.
    nonisolated private static let ridesCSV = "km\n" + (0 ..< 40).map { "\(20 + ($0 * 17) % 60).5" }.joined(separator: "\n")

    private static func source() -> VegaLiteChartLoader.Source {
        let access = MarkdownResourceAccess(
            identity: .init(serverID: "tests", workspaceID: "ws", serverBaseURL: URL(string: "https://oppi.invalid")),
            fetchWorkspaceFile: { _, path, _ in
                switch path {
                case "training/weekly.csv": return .modified(Data(weeklyCSV.utf8), version: nil)
                case "training/days.csv": return .modified(Data("day,km\n2025-09-01,10\n2025-10-01,12\n2025-11-01,9\n".utf8), version: nil)
                case "training/rides.csv": return .modified(Data(ridesCSV.utf8), version: nil)
                default: throw CocoaError(.fileNoSuchFile)
                }
            }
        )
        return VegaLiteChartLoader.Source(resourceAccess: access, sourceDirectory: nil)
    }

    private static func load(_ spec: String) async -> VegaLiteBlockOutcome {
        await VegaLiteChartLoader.load(code: spec, source: source())
    }

    private static func scene(_ outcome: VegaLiteBlockOutcome) -> VegaScene? {
        guard case .chart(let document) = outcome, case .scene(let scene) = document.drawing else { return nil }
        return scene
    }

    private static func failure(_ outcome: VegaLiteBlockOutcome) -> VegaLiteFailure? {
        guard case .fallback(let fallback) = outcome else { return nil }
        return fallback.failure
    }

    private static func layout(_ scene: VegaScene) -> VegaLiteLayout {
        VegaLiteRenderer().layout(.scene(scene), configuration: RenderConfiguration(
            fontSize: 14, maxWidth: 360, theme: .fallback, displayMode: .document
        ))
    }

    enum TrialChart: String, CaseIterable, CustomTestStringConvertible {
        case facet, histogram, boxplot, regression, concat

        var testDescription: String { rawValue }

        var spec: String {
            switch self {
            case .facet:
                // A facet inside a concat is outside the subset.
                #"""
                {"title": "Weekly hours by sport", "data": {"url": "training/weekly.csv"}, "vconcat": [{"columns": 1,
                 "facet": {"field": "sport", "type": "nominal", "title": null},
                 "spec": {"width": 200, "height": 80, "mark": {"type": "bar", "width": 6},
                          "encoding": {"x": {"field": "week", "type": "temporal", "title": null, "axis": {"format": "%b %d"}},
                                       "y": {"field": "hours", "type": "quantitative", "title": "hours"}}}}]}
                """#
            case .histogram:
                // `sample` (every row here) is outside the subset.
                #"""
                {"title": "Ride distance", "data": {"url": "training/rides.csv"}, "transform": [{"sample": 1000}], "mark": "bar",
                 "encoding": {"x": {"bin": {"maxbins": 12}, "field": "km", "type": "quantitative", "title": "km"},
                              "y": {"aggregate": "count", "type": "quantitative", "title": "rides"}}}
                """#
            case .boxplot:
                #"{"title": "Distance by sport", "data": {"values": \#(VegaEngineChartTests.activities)}, "#
                    + #""mark": {"type": "boxplot", "extent": "min-max"}, "#
                    + #""encoding": {"x": {"field": "sport", "type": "nominal", "title": null}, "y": {"field": "km", "type": "quantitative"}, "#
                    + #""color": {"field": "sport", "type": "nominal", "legend": null}}}"#
            case .regression:
                #"{"title": "Distance against heart rate", "data": {"values": \#(VegaEngineChartTests.activities)}, "transform": [{"sample": 1000}], "layer": ["#
                    + #"{"mark": {"type": "point", "filled": true}, "encoding": {"x": {"field": "km", "type": "quantitative"}, "y": {"field": "avg_hr", "type": "quantitative", "scale": {"zero": false}}}}, "#
                    + #"{"transform": [{"regression": "avg_hr", "on": "km"}], "mark": {"type": "line", "color": "firebrick"}, "#
                    + #""encoding": {"x": {"field": "km", "type": "quantitative"}, "y": {"field": "avg_hr", "type": "quantitative"}}}]}"#
            case .concat:
                // A concat inside a concat is outside the subset.
                #"""
                {"data": {"url": "training/weekly.csv"}, "vconcat": [{"hconcat": [
                  {"title": "Weekly hours", "width": 140, "height": 100, "mark": "bar",
                   "encoding": {"x": {"field": "week", "type": "temporal", "title": null}, "y": {"field": "hours", "type": "quantitative"},
                                "color": {"field": "sport", "type": "nominal"}}},
                  {"title": "Weekly km", "width": 140, "height": 100, "mark": "line",
                   "encoding": {"x": {"field": "week", "type": "temporal", "title": null}, "y": {"field": "km", "type": "quantitative"},
                                "color": {"field": "sport", "type": "nominal"}}}]}]}
                """#
            }
        }
    }

    @Test("a chart outside the subset draws through Vega, never the card", arguments: TrialChart.allCases)
    func trialChartsDraw(_ chart: TrialChart) async throws {
        #expect(throws: VegaLiteSpec.Issue.self, "the native renderer does not draw it") { try VegaLiteSpec.parse(chart.spec) }
        let outcome = await Self.load(chart.spec)
        let scene = try #require(Self.scene(outcome), "drew \(outcome)")
        let laidOut = Self.layout(scene)
        #expect(laidOut.size.width > 100 && laidOut.size.height > 80)
        #expect(laidOut.markCount > 10)
        // Every data mark reads out on touch.
        let interaction = laidOut.interaction
        let layer = try #require(interaction.readoutLayer)
        let target = try #require(interaction.indexes[layer]?.targets.first)
        #expect(!interaction.readout(layer: layer, row: target.row, at: target.point).lines.isEmpty)
    }

    @Test func theFacetAndConcatReadTheirFileOnceThroughTheLoader() async throws {
        let scene = try #require(Self.scene(await Self.load(TrialChart.facet.spec)))
        // Three facet cells, one per sport, each a view the cursor stays inside.
        let interaction = Self.layout(scene).interaction
        let targets = try #require(interaction.indexes[0]?.targets)
        #expect(targets.count == 36)
        let cells = Set(targets.map { interaction.cursorSpan(layer: 0, row: $0.row).lowerBound })
        #expect(cells.count == 3)
    }

    @Test func aHistogramReadsItsBinAndCount() async throws {
        let chart = TrialChart.histogram
        let scene = try #require(Self.scene(await Self.load(chart.spec)))
        let interaction = Self.layout(scene).interaction
        let target = try #require(interaction.indexes[0]?.nearest(to: CGPoint(x: 0, y: 0)))
        let lines = interaction.readoutLines(layer: 0, row: target.row)
        #expect(lines.count == 2)
        #expect(lines.first?.hasPrefix("km") == true)
        #expect(lines.last?.hasPrefix("rides: ") == true)
    }

    /// Every line of the scene's text marks with `role`, in drawing order.
    private static func texts(_ mark: VegaScene.Mark, role: String) -> [String] {
        let own = mark.role == role ? mark.items.flatMap { $0.lines ?? [] } : []
        return own + mark.groups.flatMap { $0.marks.flatMap { texts($0, role: role) } }
    }

    @Test func dateOnlyValuesReadAsTheDayTheySayInAnyTimeZone() async throws {
        // JavaScript reads `2025-09-01` as UTC midnight, which local time west of
        // Greenwich labels Aug 31; both renderers read it as local midnight.
        // `sample` (every row here) keeps it on the engine.
        let spec = #"{"data": {"url": "training/days.csv"}, "transform": [{"sample": 1000}], "mark": "tick", "encoding": {"x": {"field": "day", "type": "ordinal", "timeUnit": "yearmonthdate", "title": "day"}, "y": {"field": "km", "type": "quantitative"}}}"#
        let scene = try #require(Self.scene(await Self.load(spec)))
        #expect(Self.texts(scene.root, role: "axis-label").prefix(3) == ["Sep 01, 2025", "Oct 01, 2025", "Nov 01, 2025"])
        let interaction = Self.layout(scene).interaction
        let first = try #require(interaction.indexes[0]?.targets.first)
        #expect(interaction.readoutLines(layer: 0, row: first.row) == ["day: Sep 01, 2025", "km: 10"])
        // The native parser reads the same text as the same local midnight.
        let native = try #require(VegaLiteDateParser.parse("2025-09-01"))
        let midnight = try #require(Calendar.current.date(from: DateComponents(year: 2025, month: 9, day: 1)))
        #expect(native == midnight.timeIntervalSince1970 * 1000)
    }

    @Test func aSpecInsideTheSubsetStaysNative() async throws {
        let spec = #"{"data": {"url": "training/weekly.csv"}, "mark": "bar", "encoding": {"x": {"field": "week", "type": "temporal"}, "y": {"field": "hours", "type": "quantitative"}, "color": {"field": "sport", "type": "nominal"}}}"#
        guard case .chart(let document) = await Self.load(spec) else {
            Issue.record("the chart did not draw")
            return
        }
        #expect(document.drawing.chart?.layers.first?.table.count == 36)
    }

    @Test func legendChipsHideAnEngineChartsSeries() async throws {
        let spec = TrialChart.concat.spec
        let document: VegaLiteChartDocument
        guard case .chart(let loaded) = await Self.load(spec) else {
            Issue.record("the chart did not draw")
            return
        }
        document = loaded
        guard case .scene(let scene) = document.drawing else {
            Issue.record("expected the engine's scene")
            return
        }
        let shown = Self.layout(scene).interaction
        #expect(shown.legendChips.map(\.label) == ["Ride", "Run", "Swim"])
        let run = try #require(shown.legendChips.first { $0.label == "Run" })
        let hidden = document.hiding(shown.toggling(run))
        #expect(hidden.identity != document.identity)
        guard case .scene(let hiddenScene) = hidden.drawing else { return }
        let after = Self.layout(hiddenScene).interaction
        let before = shown.indexes[0]?.targets.count ?? 0
        // Twelve bars and twelve line points of Run go.
        #expect(after.indexes[0]?.targets.count == before - 24)
        #expect(after.hiddenSeries == [.string("Run")])
    }

    @Test func specsNoRendererDrawsKeepTheirCard() async {
        // A boxplot (outside the subset) Vega-Lite itself rejects: it has no continuous axis.
        let rejected = await Self.load(#"{"data": {"values": [{"a": 1}]}, "mark": "boxplot", "encoding": {"x": {"field": "a", "type": "nominal"}}}"#)
        guard case .invalid(let reason)? = Self.failure(rejected) else {
            Issue.record("expected the card, got \(rejected)")
            return
        }
        #expect(reason.hasPrefix("Vega-Lite can't compile it: "))

        let remote = await Self.load(#"{"data": {"url": "https://example.com/a.csv"}, "mark": "bar", "encoding": {"x": {"bin": true, "field": "a"}}}"#)
        #expect(Self.failure(remote) == .outside(VegaLiteReason.notLocalFile.text(["url": "https://example.com/a.csv"])))

        // A name only the spec's own `datasets` could hold: there is no other data to read,
        // natively or through the engine (`datasets` itself is outside the subset).
        let named = await Self.load(#"{"data": {"name": "laps"}, "mark": "bar", "encoding": {"x": {"bin": true, "field": "a"}}}"#)
        #expect(Self.failure(named) == .invalid(VegaLiteReason.dataNeedsSource.text()))
        let elsewhere = await Self.load(
            #"{"datasets": {"rides": [{"a": 1}]}, "data": {"name": "laps"}, "mark": "bar", "encoding": {"x": {"bin": true, "field": "a"}}}"#
        )
        #expect(Self.failure(elsewhere) == .invalid(VegaLiteReason.dataNeedsSource.text()))
        let held = await Self.load(
            #"{"datasets": {"laps": [{"a": 1}, {"a": 4}]}, "data": {"name": "laps"}, "mark": "bar", "encoding": {"x": {"bin": true, "field": "a"}, "y": {"aggregate": "count"}}}"#
        )
        #expect(Self.scene(held) != nil, "a name its own datasets hold draws: \(held)")
    }

    @Test func moreRowsThanTheEngineTakesShowTheCard() async {
        let rows = (0 ... VegaEngine.maxRows).map { "{\"v\": \($0 % 97)}" }.joined(separator: ",")
        let spec = #"{"data": {"values": [\#(rows)]}, "mark": "bar", "encoding": {"x": {"bin": true, "field": "v"}, "y": {"aggregate": "count"}}}"#
        #expect(Self.failure(await Self.load(spec)) == .tooLarge("has 5,001 rows for the chart engine (cap 5,000)"))
    }

    @Test func rowsASpecGeneratesCountAgainstTheCap() async {
        // A `sequence` generator is counted before the engine runs.
        let generated = #"{"data": {"sequence": {"start": 0, "stop": 200000, "as": "a"}}, "mark": "tick", "encoding": {"x": {"field": "a", "type": "quantitative"}}}"#
        #expect(Self.failure(await Self.load(generated)) == .tooLarge("has 200,000 rows for the chart engine (cap 5,000)"))
        // `sequence()` with `flatten` makes rows inside the engine, which caps it there.
        let flattened = #"{"data": {"values": [{"a": 1}]}, "transform": [{"calculate": "sequence(0, 200000)", "as": "s"}, {"flatten": ["s"]}], "mark": "tick", "encoding": {"x": {"field": "s", "type": "quantitative"}}}"#
        let start = ContinuousClock.now
        #expect(Self.failure(await Self.load(flattened)) == .tooLarge("sequence() makes 200,000 values (cap 5,000)"))
        #expect(ContinuousClock.now - start < .seconds(2), "refused before it allocates the rows")
    }

    @Test func onlyAColourLegendOffersChipsAndAChipHidesOnlyItsSeries() async throws {
        func layout(_ spec: String, hiding value: String? = nil) async throws -> VegaLiteLayout {
            var scene = try #require(Self.scene(await Self.load(spec)), "\(spec) drew")
            if let value { scene.hidden = [.string(value)] }
            return Self.layout(scene)
        }
        let points = (0 ..< 18).map { #"{"x": \#($0), "y": \#($0 % 5), "c": "\#(["a", "b", "c", "d", "e", "f", "g", "h", "i"][$0 % 9])"}"# }
        let data = #"{"values": [\#(points.joined(separator: ","))]}"#

        // A shape legend draws every entry in one colour: no chips.
        // (`sample`, which keeps all 18 rows, sends both charts to the engine.)
        let shapes = #"{"data": \#(data), "transform": [{"sample": 1000}], "mark": "point", "encoding": {"x": {"field": "x", "type": "quantitative"}, "y": {"field": "y", "type": "quantitative"}, "shape": {"field": "c"}}}"#
        let shaped = try await layout(shapes)
        #expect(shaped.interaction.legendChips.isEmpty)
        #expect(shaped.interaction.indexes[0]?.targets.count == 18)

        // Nine colours cycle seven accents, so "a" and "h" share one; a chip
        // hides its own category only. The rule layer, with no colour, stays.
        let nine = #"{"data": \#(data), "transform": [{"sample": 1000}], "layer": [{"mark": "tick", "encoding": {"x": {"field": "x", "type": "quantitative"}, "y": {"field": "y", "type": "quantitative"}, "color": {"field": "c"}}}, {"mark": "rule", "encoding": {"y": {"datum": 2}, "tooltip": {"value": "goal"}}}]}"#
        let shown = try await layout(nine)
        #expect(shown.interaction.legendChips.count == 9)
        let all = try #require(shown.interaction.indexes[0]?.targets.count)
        let hidden = try await layout(nine, hiding: "a")
        #expect(hidden.interaction.indexes[0]?.targets.count == all - 2, "the two \"a\" ticks go, \"h\" and the rule stay")
        let lines = (hidden.interaction.indexes[0]?.targets ?? []).flatMap { hidden.interaction.readoutLines(layer: 0, row: $0.row) }
        #expect(lines.contains("c: h"))
        #expect(lines.contains("goal"))
        #expect(!lines.contains("c: a"))
    }

    /// A chart inside every cap that keeps the engine busy without
    /// allocating: each of `rows` rows tests 22 letters against `^(a+)+$`,
    /// whose backtracking takes about 15 ms in the regex engine (on the Mac;
    /// longer on a phone). Expression-heavy specs churn the heap instead.
    private static func busySpec(rows: Int) -> String {
        let values = (0 ..< rows).map { "{\"a\": \($0)}" }.joined(separator: ",")
        let letters = String(repeating: "a", count: 22)
        let test = "test(regexp('^(a+)+$'), '\(letters)!') ? datum.a : 0"
        return #"{"data": {"values": [\#(values)]}, "transform": [{"calculate": "\#(test)", "as": "n"}], "mark": "tick", "encoding": {"x": {"field": "n", "type": "quantitative"}}}"#
    }

    /// About 2.9 s on the Mac: past the 2 s budget, with the runaway run
    /// alive for most of a second after the abandon.
    private static let slowSpec = busySpec(rows: 190)

    private static let smallSpec = #"{"data": {"values": [{"a": "x", "b": 2}]}, "mark": "bar", "encoding": {"x": {"field": "a"}, "y": {"field": "b", "type": "quantitative"}}}"#

    @Test(.timeLimit(.minutes(2)))
    func aChartOverItsBudgetIsAbandonedAndTheChartsBehindItMoveOn() async throws {
        let engine = VegaEngine()
        let slow = Task { await engine.render(spec: Self.slowSpec) }
        try await Task.sleep(for: .milliseconds(150))
        // Two charts queue behind it: one is kept, one's requester goes away.
        let queued = Task { await engine.render(spec: Self.smallSpec) }
        let dropped = Task { await engine.render(spec: Self.smallSpec) }
        try await Task.sleep(for: .milliseconds(50))
        dropped.cancel()
        #expect(await dropped.value.failureValue?.isTransient == true, "a chart cancelled before it starts never runs")

        let over = await slow.value.failureValue
        #expect(over == VegaEngine.Failure(failure: .tooLarge("took longer than 2 s to draw"), isTransient: true))
        // While the runaway run goes on, a chart asked for gets the busy card...
        let busy = await engine.render(spec: Self.smallSpec).failureValue
        #expect(busy?.isTransient == true)
        if case .busy? = busy?.failure {} else { Issue.record("a chart asked for while it runs gets the busy card: \(String(describing: busy))") }
        // ...but the chart queued before the abandon moved to a fresh engine at once.
        #expect(await queued.value.failureValue == nil)

        // Once the runaway run returns, charts draw again.
        var drew = false
        for _ in 0 ..< 120 where !drew {
            try await Task.sleep(for: .milliseconds(250))
            drew = await engine.render(spec: Self.smallSpec).failureValue == nil
        }
        #expect(drew)
    }

    @Test(.timeLimit(.minutes(1)))
    func anEngineChartIsCachedEvenWhenItsBlockScrolledAway() async throws {
        // A loaded engine, so the chart starts as soon as it is asked for.
        _ = await Self.load(#"{"description": "\#(UUID())", "data": {"values": [{"a": 1}]}, "mark": "tick", "encoding": {"x": {"field": "a", "type": "quantitative"}}}"#)
        // About 0.7 s: still running when the block goes, inside the budget.
        let spec = Self.busySpec(rows: 45)
        let source = Self.source()
        let load = Task { await VegaLiteChartLoader.load(code: spec, source: source) }
        try await Task.sleep(for: .milliseconds(250))
        load.cancel()
        _ = await load.value
        guard case .chart(let document)? = VegaLiteChartLoader.cached(code: spec, source: source), case .scene = document.drawing else {
            Issue.record("the scene drawn for a cancelled block was not cached")
            return
        }
    }
}

private extension Result {
    var failureValue: Failure? {
        guard case .failure(let failure) = self else { return nil }
        return failure
    }
}
