import Foundation

/// One `app.chart_draw` per distinct chart drawn: which renderer drew it, where, how
/// long the draw took, and how many rows and which marks it drew. What the engine's
/// run cost is its preparation's `app.chart_load`, counted once per run. It never
/// carries the spec, its data, a title, a field name, or a path: a block that fell
/// back is counted by a reason category (`VegaLiteFallbackReason`).
///
/// A draw is one apply of a chart on a surface, once per app run: the caller counts
/// only the first chart or card a fresh apply shows, and a chart counted here before
/// (a scroll back, a reused cell, a reopened page) is not counted again. A redraw of
/// what was applied (new data, a rewritten title, a selection, a width) is never a draw.
///
/// Temporary with `app.chart_draw`: evidence for whether the bundled Vega engine
/// (`Oppi/Resources/VegaEngine`) can go. It goes when that decision is made.
enum ChartDrawTelemetry {
    /// Where a chart block draws.
    enum Surface: String, Sendable {
        case chat, reader, plugin, fullscreen

        /// The surface a Markdown block draws on, from what its configuration
        /// says: a plugin page rewrites its rows in place, the chat timeline is
        /// the live surface, and every other document is a reader. An export
        /// draws for a file rather than a person, so it counts nothing.
        init?(_ config: AssistantMarkdownContentView.Configuration) {
            guard config.renderingMode != .export else { return nil }
            if config.holdsDrawnCharts {
                self = .plugin
                return
            }
            switch config.perfSurface {
            case .inlineAssistant, .toolExpanded: self = .chat
            default: self = .reader
            }
        }
    }

    /// A fresh apply drew `spec` as `document` on `surface`, reading through `scope`
    /// (`VegaLiteChartLoader.Source.cacheKey`; nil where only the document is to hand,
    /// full screen). Counted unless this app run counted it there before.
    @MainActor
    static func record(
        chart document: VegaLiteChartDocument, spec: String, scope: String?, surface: Surface, drawMs: Int
    ) {
        guard isFirstDraw(spec: spec, scope: scope, surface: surface) else { return }
        let chart = document.drawing.chart
        Telemetry.record(
            AppChartDraw(
                drawMs: Double(max(drawMs, 0)),
                drawPath: chart == nil ? .engine : .native,
                chartSource: document.syntax == .mermaid ? .mermaid : .vegaLite,
                surface: surface.rawValue,
                chartRows: (chart.map(chartRows) ?? document.engineRows).map { TelemetryTag.ChartRows(count: $0) },
                chartMarks: chart.map(chartMarks) ?? document.drawing.scene.flatMap(sceneMarks)
            )
        )
    }

    /// A fresh apply showed `spec`'s fallback card instead: why, in the protocol's terms.
    @MainActor
    static func record(
        card fallback: VegaLiteFallback, spec: String, scope: String?, syntax: VegaLiteChartSyntax,
        surface: Surface, drawMs: Int
    ) {
        guard isFirstDraw(spec: spec, scope: scope, surface: surface) else { return }
        Telemetry.record(
            AppChartDraw(
                drawMs: Double(max(drawMs, 0)),
                drawPath: .card,
                chartSource: syntax == .mermaid ? .mermaid : .vegaLite,
                surface: surface.rawValue,
                fallbackReason: VegaLiteFallbackReason.category(of: fallback.failure)
            )
        )
    }

    // MARK: - Once per app run

    /// How many draws the app run remembers; past it the oldest may count again.
    private static let rememberedDraws = 512

    /// The draws this app run counted, as hashes of (spec, scope, surface).
    @MainActor private static var counted = CountedDraws()

    private struct CountedDraws {
        private var keys: Set<Int> = []
        /// Oldest first, so the set forgets the draw it saw longest ago.
        private var order: [Int] = []

        /// False when `key` is counted already.
        mutating func insert(_ key: Int) -> Bool {
            guard keys.insert(key).inserted else { return false }
            order.append(key)
            if order.count > ChartDrawTelemetry.rememberedDraws { keys.remove(order.removeFirst()) }
            return true
        }
    }

    /// True the first time this app run draws `spec` read through `scope` on `surface`.
    /// A hash, so a 64 KB spec is never copied to remember it.
    @MainActor
    private static func isFirstDraw(spec: String, scope: String?, surface: Surface) -> Bool {
        var hasher = Hasher()
        hasher.combine(spec)
        hasher.combine(scope)
        hasher.combine(surface)
        return counted.insert(hasher.finalize())
    }

    // MARK: - What was drawn

    /// The rows a native chart draws: its largest layer's table, since the layers
    /// of one chart draw the same rows.
    private static func chartRows(_ chart: VegaLiteChart) -> Int {
        chart.layers.map(\.table.count).max() ?? 0
    }

    /// The mark kinds a native chart draws, in the subset's own names.
    private static func chartMarks(_ chart: VegaLiteChart) -> String? {
        joined(Set(chart.layers.map(\.mark.type.rawValue)))
    }

    /// The mark kinds a scene drew in the engine's own names: the marks Vega made
    /// for data (`role: "mark"`), not its axes, legends, or titles.
    private static func sceneMarks(_ scene: VegaScene) -> String? {
        var kinds: Set<String> = []
        func visit(_ mark: VegaScene.Mark) {
            if mark.role == "mark" { kinds.insert(engineMarks[mark.type] ?? "other") }
            for group in mark.groups { for child in group.marks { visit(child) } }
        }
        visit(scene.root)
        return joined(kinds)
    }

    private static func joined(_ kinds: Set<String>) -> String? {
        kinds.isEmpty ? nil : kinds.sorted().joined(separator: "/")
    }

    /// Vega's mark types, so a type outside them is `other` rather than whatever
    /// the scene said.
    private static let engineMarks: [String: String] = [
        "arc": "arc", "area": "area", "image": "image", "line": "line", "path": "path",
        "rect": "rect", "rule": "rule", "shape": "shape", "symbol": "symbol", "text": "text", "trail": "trail",
    ]
}

/// Why a chart block did not draw natively, as a category `app.chart_draw` can
/// carry: one of `VegaLiteReason`'s kinds, or the part of the subset the spec went
/// outside. The category is the whole value; a reason's own text names files,
/// URLs, and field names, and never leaves the device.
enum VegaLiteFallbackReason {
    /// The category a card's failure is counted by.
    static func category(of failure: VegaLiteFailure) -> String {
        if let kind = VegaLiteReason.kind(of: failure.reason) { return category(of: kind) }
        switch failure {
        case .invalid(let text): return invalid(text)
        case .outside(let text): return outside(text)
        case .tooLarge(let text): return tooLarge(text)
        case .unavailable: return "file_unreadable"
        case .busy: return "engine_busy"
        }
    }

    // MARK: - The app's own reasons

    private static func category(of reason: VegaLiteReason) -> String {
        switch reason {
        case .invalidJSON: "invalid_json"
        case .notLocalFile: "not_local_file"
        case .dataNeedsSource: "data_needs_source"
        case .inlineTooManyRows: "inline_rows"
        case .fileUnreadable: "file_unreadable"
        case .fileTooLarge: "file_too_large"
        case .fileTooManyRows: "file_rows"
        case .engineTooManyRows: "engine_rows"
        }
    }

    /// A spec broken for every renderer, an engine that refused to draw it, a
    /// Mermaid diagram that is not a chart, or a spec over its byte cap. Only the
    /// app's own fixed phrases are matched, never what they quote.
    private static func invalid(_ text: String) -> String {
        if text.hasPrefix("Vega-Lite can't compile it") || text.hasPrefix("the chart engine") { return "engine_failed" }
        if text == "the diagram is not a chart" { return "not_a_chart" }
        if text.hasSuffix(" KB (cap \(VegaLiteSpec.maxSourceBytes / 1024) KB)") { return "spec_too_large" }
        return "invalid_spec"
    }

    /// Over a time or size budget: the engine's run, the native preparation, a
    /// scene too large to decode, or a chart too large to draw at this width.
    private static func tooLarge(_ text: String) -> String {
        if text.hasPrefix("took longer than") { return text.hasSuffix("to draw") ? "engine_timeout" : "prepare_timeout" }
        if text == "cancelled" { return "prepare_timeout" }
        return "over_budget"
    }

    /// Which part of the subset a spec went outside, with the subset's own word
    /// when the message quotes one: `mark:geoshape`, `channel:xOffset`,
    /// `key:projection`. A word the subset does not hold is dropped, so a field
    /// name a message quotes never leaves the device.
    private static func outside(_ text: String) -> String {
        for word in quotedWords(text) {
            if let part = part(naming: word) { return "\(part):\(word)" }
        }
        for (phrase, part) in outsidePartPhrases where text.contains(phrase) { return part }
        for (phrase, category) in outsidePhrases where text.contains(phrase) { return category }
        return "outside"
    }

    /// The messages that name their part in words of their own, for a key the
    /// subset does not hold: the app's own phrase, and the part it names. The
    /// key itself is not quoted, since nothing says it is a protocol word.
    private static let outsidePartPhrases: [(String, String)] = [
        ("` mark", "mark"),
        ("` transform", "transform"),
        ("` channel", "channel"),
        ("` encoding", "channel"),
        ("` scale", "scale"),
        ("` regression", "regression"),
        ("time unit `", "time_unit"),
        ("window op `", "window_op"),
        ("interpolate `", "interpolation"),
        ("uses aggregate `", "aggregate"),
        ("in a composed view", "composition"),
        ("in a facet", "facet"),
        ("inside a layer", "key"),
        ("resolves `", "resolve"),
        ("bins with `", "bin"),
        ("continuously", "channel"),
        ("per panel", "channel"),
        ("uses type `", "encoding_type"),
        ("uses `", "key"),
    ]

    /// The messages with no subset word in them, by the app's own phrase.
    private static let outsidePhrases: [(String, String)] = [
        ("combines filter predicates", "filter"),
        ("uses a filter predicate", "filter"),
        ("selects on an event", "selection"),
        ("brushes an interval", "selection"),
        ("binds a param", "param"),
        ("uses a variable param", "param"),
        ("outputs regression parameters", "regression"),
        ("reads bins", "bin"),
        ("bins over an extent", "bin"),
        ("bins a discrete field", "bin"),
        ("uses a data generator", "data"),
        ("uses a non-text field", "data"),
        ("uses an object format", "data"),
        ("uses an aggregate", "aggregate"),
        ("uses a condition", "condition"),
        ("stacks with", "stack"),
    ]

    /// Which part of the subset holds `word`, from the subset's own vocabularies.
    private static func part(naming word: String) -> String? {
        if VegaLiteSubset.laterMarks.contains(word) || VegaLiteSubset.marks.contains(word) { return "mark" }
        if VegaLiteSubset.transforms.contains(word) { return "transform" }
        if VegaLiteSubset.channels.contains(word) { return "channel" }
        if VegaLiteSubset.aggregates.contains(word) { return "aggregate" }
        if VegaLiteSubset.timeUnits.contains(word) { return "time_unit" }
        if VegaLiteSubset.interpolations.contains(word) { return "interpolation" }
        if VegaLiteSubset.windowOps.contains(word) { return "window_op" }
        if VegaLiteSubset.regressionMethods.contains(word) { return "regression" }
        if VegaLiteSubset.scaleTypes.contains(word) { return "scale" }
        if VegaLiteSubset.types.contains(word) { return "encoding_type" }
        if VegaLiteSubset.binKeys.contains(word) { return "bin" }
        if VegaLiteSubset.facetFieldKeys.contains(word) { return "facet" }
        if VegaLiteSubset.scaleKeys.contains(word) || VegaLiteSubset.axisKeys.contains(word)
            || VegaLiteSubset.legendKeys.contains(word) { return "resolve" }
        if VegaLiteSubset.topLevelKeys.contains(word) || VegaLiteSubset.ignoredTopLevelKeys.contains(word)
            || VegaLiteSubset.compositionKeys.contains(word) || outsideKeys.contains(word) { return "key" }
        return nil
    }

    /// Top-level keys the subset refuses by name.
    private static let outsideKeys: Set<String> = ["projection", "datasets", "selection"]

    /// The words a message quotes, in order: backticks are how the protocol's
    /// reasons name a spec key (`resolves \`axis\``).
    private static func quotedWords(_ text: String) -> [String] {
        text.split(separator: "`").enumerated().compactMap { index, part in
            index.isMultiple(of: 2) ? nil : String(part)
        }
    }
}
