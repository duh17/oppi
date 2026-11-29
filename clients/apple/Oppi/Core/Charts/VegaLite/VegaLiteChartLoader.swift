import CryptoKit
import Foundation

/// A chart with its data read and prepared: what the inline card, the
/// full-screen reader, and export draw. `identity` stands for the spec and
/// every byte it read, so the render pipeline's caches never mix two charts.
/// A spec in the native subset is a `VegaLiteChart`; one outside it is the
/// scene the Vega engine drew (`VegaEngine`).
struct VegaLiteChartDocument: Sendable {
    /// How a Mermaid chart's identity starts: it reads no file, so its own source
    /// names it (`mermaidOutcome`).
    static let mermaidIdentityPrefix = "mermaid-chart:"

    let source: String
    let drawing: VegaLiteDrawing
    let identity: String
    /// What a chart with a `filter {param}` prepares again from when one of
    /// those selections changes; nil for every other chart, so only those
    /// keep their files' rows.
    let inputs: Inputs?
    /// The rows an engine chart inlined (`VegaEngineInput`), which `ChartDrawTelemetry`
    /// counts for it; nil for a chart the native renderer draws. What the engine's run
    /// cost is its preparation's `app.chart_load`, never replayed from here.
    var engineRows: Int? = nil

    struct Inputs: Sendable {
        let spec: VegaLiteSpec
        /// Each file's rows as read (`VegaLiteChart.readTable`).
        let tables: [String: VegaLiteTable]
        /// The identity of the chart prepared with nothing selected.
        let baseIdentity: String
    }

    var title: String? {
        switch drawing {
        case .native(let chart): chart.title
        case .scene(let scene): scene.title
        }
    }

    /// The fence the chart came from. A Mermaid chart reads no file and names
    /// itself in its identity, so a document with no source to hand still knows
    /// which kind it is.
    var syntax: VegaLiteChartSyntax {
        identity.hasPrefix(Self.mermaidIdentityPrefix) ? .mermaid : .vegaLite
    }

    /// Params a `filter {param}` reads: a change prepares the chart again.
    var filterParams: Set<String> { drawing.chart?.filterParams ?? [] }

    /// This chart with `hidden` series left out by its legend. Scales still
    /// span them (`VegaLiteChart.hiddenSeries`, `VegaScene.hidden`), so only
    /// marks come and go.
    func hiding(_ hidden: Set<VegaLiteValue>) -> Self {
        let drawing: VegaLiteDrawing
        switch self.drawing {
        case .native(var chart):
            guard hidden != chart.hiddenSeries else { return self }
            chart.hiddenSeries = hidden
            drawing = .native(chart)
        case .scene(var scene):
            guard hidden != scene.hidden else { return self }
            scene.hidden = hidden
            drawing = .scene(scene)
        }
        let suffix = hidden.isEmpty ? "" : "|hide:" + hidden.map(\.string).sorted().joined(separator: ",")
        return Self(source: source, drawing: drawing, identity: identity + suffix, inputs: inputs, engineRows: engineRows)
    }

    /// This chart with the document's colour per category
    /// (`VegaLiteChart.categoryColors`). A chart the engine drew keeps its own.
    func coloring(_ colors: [VegaLiteValue: Int]) -> Self {
        guard case .native(var chart) = drawing, colors != chart.categoryColors else { return self }
        chart.categoryColors = colors
        let suffix = colors.isEmpty ? "" : "|colors:" + colors.sorted { $0.value < $1.value }.map { "\($0.key.string)=\($0.value)" }.joined(separator: ",")
        return Self(source: source, drawing: .native(chart), identity: identity + suffix, inputs: inputs, engineRows: engineRows)
    }

    /// This chart dimmed outside another block's `highlight`, when one of its
    /// layers has one of the fields; else as it is. A chart the engine drew
    /// keeps no rows to match, so it never dims.
    func highlighting(_ highlight: VegaLiteLinkFields?) -> Self {
        guard case .native(var chart) = drawing else { return self }
        let shown = highlight.flatMap { fields in
            chart.layers.contains { layer in fields.keys.contains { layer.table.column($0) != nil } } ? fields : nil
        }
        guard shown != chart.highlight else { return self }
        chart.highlight = shown
        let suffix = shown.map { fields in
            "|highlight:" + fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.text)" }.joined(separator: ",")
        } ?? ""
        return Self(source: source, drawing: .native(chart), identity: identity + suffix, inputs: inputs, engineRows: engineRows)
    }

    /// The selections among `selections` that decide this chart's rows.
    func filterSelections(_ selections: VegaLiteSelections) -> VegaLiteSelections {
        selections.filter { filterParams.contains($0.key) }
    }

    /// This chart prepared again for `selections`, off the main thread; nil
    /// when it has no `filter {param}` or the preparation fails.
    func refiltered(_ selections: VegaLiteSelections) -> Self? {
        guard let inputs else { return nil }
        let used = filterSelections(selections)
        do throws(VegaLiteFailure) {
            let chart = try VegaLiteChart.prepare(
                inputs.spec, files: [:], tables: inputs.tables, deadline: VegaLiteDeadline(), selections: used
            )
            let suffix = used.sorted { $0.key < $1.key }.map { "|\($0.key):\($0.value.signature)" }.joined()
            return Self(source: source, drawing: .native(chart), identity: inputs.baseIdentity + suffix, inputs: inputs, engineRows: engineRows)
        } catch {
            return nil
        }
    }
}

/// What a block shows when it does not draw: its title, why, and its spec.
struct VegaLiteFallback: Sendable {
    let title: String?
    let failure: VegaLiteFailure
    let source: String
}

enum VegaLiteBlockOutcome: Sendable {
    case chart(VegaLiteChartDocument)
    case fallback(VegaLiteFallback)
}

/// How a chart block's code reads.
enum VegaLiteChartSyntax: Sendable, Equatable {
    /// A ` ```vega-lite ` spec.
    case vegaLite
    /// A ` ```mermaid ` chart kind (`pie`, `xychart`, `quadrantChart`), drawn
    /// through its translation (`VegaLiteMermaidChart`).
    case mermaid

    /// The fence language, for code shown while it streams and on its card.
    var language: String {
        switch self {
        case .vegaLite: "vega-lite"
        case .mermaid: "mermaid"
        }
    }
}

/// Reads a ` ```vega-lite ` block's data and prepares its chart, off the main
/// thread and under the client budgets (view grammar §7.7). It also reads the
/// table and map files a document embeds (`![[laps.csv]]`), through the same
/// versioned reads, so a chart and a table of one file read it once.
///
/// `data.url` resolves like a Markdown file link in the same document: against
/// the document's folder when there is one, else the workspace root; `/`,
/// `~/`, and `file://` paths read the owner host's file. Bytes come from the
/// document's `MarkdownResourceAccess`, so a chart reads exactly what the
/// document's links and images may read. A file over its load cap is never
/// parsed, and preparation stops at the time budget.
///
/// A prepared outcome is cached with the `FileVersion` of every data file it
/// read, and only when each read named one. A cached chart shows at once;
/// `revalidated` then asks for each file holding its version, so unchanged
/// files answer `304` and a changed one prepares the chart again.
///
/// A data file is read and parsed once per version, however many charts read
/// it (`readFile`): concurrent reads of one file join, its rows are cached
/// under the version, and an answer about a file stands for the charts that
/// open with it (`answerLifetime`).
///
/// A read that a file being written got in the way of is asked again
/// (`retryDelays`): an agent or a script that rewrites a note's data in place
/// leaves it empty or half written, and the host answers such a read with no
/// bytes, a body shorter than it announced, or a refusal to send it. A block
/// draws the settled file instead of a card; a file the server says is not
/// there, a refused one, and bytes over a budget are answered at once.
///
/// A `datasource:` path reads a plugin's source on the document's server through
/// the same versioned reads ("Sources" below): only once the document's live
/// data is loaded, with its control values as defaults, and asked again as the
/// answer's `max-age` passes.
@MainActor
enum VegaLiteChartLoader {
    struct Source {
        let resourceAccess: MarkdownResourceAccess
        let sourceDirectory: String?
        let syntax: VegaLiteChartSyntax

        init(
            resourceAccess: MarkdownResourceAccess,
            sourceDirectory: String?,
            syntax: VegaLiteChartSyntax = .vegaLite
        ) {
            self.resourceAccess = resourceAccess
            self.sourceDirectory = sourceDirectory
            self.syntax = syntax
        }

        /// Where a spec reads from: the server, workspace, checkout, session and folder,
        /// its fence, and whether an export reads it. The loader's caches key on it, and
        /// `app.chart_draw` counts a chart once per place it reads from.
        var cacheKey: String {
            let identity = resourceAccess.identity
            let scope = [identity.serverID, identity.workspaceID, identity.worktreeId, identity.sessionID, sourceDirectory]
            return (scope.map { $0 ?? "-" } + [syntax.language, VegaLiteChartLoader.readsScope(identity)])
                .joined(separator: "|")
        }
    }

    /// An export's reads leave credential files out, so neither side's outcome
    /// or file answers stand for the other's: a chart the reader drew from a key
    /// file is never what an export draws.
    nonisolated private static func readsScope(_ identity: MarkdownResourceAccess.Identity) -> String {
        identity.excludesCredentialFiles ? "export" : "reader"
    }

    /// A finished outcome and the versions of the data files it was prepared from.
    private final class Entry: @unchecked Sendable {
        let outcome: VegaLiteBlockOutcome
        /// Each data file the spec read, with the version read.
        let files: [VegaLiteChart.DataRequest: FileVersion]
        init(_ outcome: VegaLiteBlockOutcome, files: [VegaLiteChart.DataRequest: FileVersion]) {
            self.outcome = outcome
            self.files = files
        }
    }

    private final class Cache: @unchecked Sendable {
        let store: NSCache<NSString, Entry> = {
            let cache = NSCache<NSString, Entry>()
            cache.totalCostLimit = 64 * 1024 * 1024
            cache.name = "org.oppi.VegaLiteChartLoader"
            return cache
        }()
    }

    private static let cache = Cache()

    private static func key(code: String, source: Source) -> NSString {
        // A chart of a source is also the chart of its document's control values.
        let live = code.contains(LiveDocumentGrammar.scheme) ? liveKey(source.resourceAccess.identity) : ""
        return "\(source.cacheKey)\(live)\u{1}\(code)" as NSString
    }

    /// The outcome last prepared for this block from this source, if one is
    /// cached. It may predate an edit of its files: show it, then `revalidated`.
    /// A Mermaid chart reads no file, so it is always ready.
    static func cached(code: String, source: Source) -> VegaLiteBlockOutcome? {
        if source.syntax == .mermaid { return mermaidOutcome(code: code, source: source) }
        if let hit = cache.store.object(forKey: key(code: code, source: source)) { return hit.outcome }
        return preparedBlock(code: code, source: source)
    }

    /// The size the chart's still layout takes at `config` before its files
    /// are read: the spec laid out with no rows. That is the drawn size
    /// whenever the rows do not change the frame (a title, axes, a set height, a
    /// legend whose domain the spec names), so a block holds its final height
    /// while it loads. Nil for a spec that cannot draw. Main-thread cheap: no
    /// file is read and nothing is drawn.
    static func frameSize(code: String, source: Source, config: RenderConfiguration) -> CGSize? {
        guard var spec = try? VegaLiteSpec.parse(code) else { return nil }
        // The headline's lines stand in the frame before its row is read.
        if spec.headline != nil { spec.applyHeadline(nil) }
        guard let chart = try? VegaLiteChart.prepare(
                  spec, files: [:], deadline: VegaLiteDeadline(), missingFilesAreEmpty: true
              ) else { return nil }
        return DocumentRenderPipeline.layoutGraphical(
            renderer: VegaLiteRenderer(part: .still),
            document: .native(chart),
            identity: "vega-lite-frame|\(source.cacheKey)|\(code)",
            config: config
        ).size
    }

    /// The block's outcome: the cached one, else read and prepared. A block and
    /// a note's `prefetch` asking for the same chart while it is prepared share
    /// the one preparation.
    static func load(code: String, source: Source) async -> VegaLiteBlockOutcome {
        if source.syntax == .mermaid { return mermaidOutcome(code: code, source: source) }
        let source = marked(source, live: VegaLiteSpec.isMarkedLive(code))
        let key = key(code: code, source: source)
        if let hit = cache.store.object(forKey: key) { return hit.outcome }
        if let running = loading[key] { return await running.task.value }
        let id = UUID()
        // Unstructured, so one caller's cancellation does not stop the others' preparation.
        let task = Task { await prepareAndStore(code: code, source: source) }
        loading[key] = (id, task)
        let outcome = await task.value
        if loading[key]?.id == id { loading[key] = nil }
        return outcome
    }

    private static var loading: [NSString: (id: UUID, task: Task<VegaLiteBlockOutcome, Never>)] = [:]

    /// The blocks of `segments` a note reads ahead, in document order, layout
    /// cells included: its Vega-Lite charts, and the table and map files it
    /// embeds.
    static func prefetchBlocks(in segments: [FlatSegment]) -> [FlatSegment] {
        segments.flatMap { segment -> [FlatSegment] in
            switch segment {
            case .vegaLiteChart(_, _, .vegaLite), .dataTable(.file), .geoJSONMap(.file):
                [segment]
            case .layout(let layout):
                prefetchBlocks(in: layout.cells.flatMap(\.segments))
            default:
                []
            }
        }
    }

    /// Reads and prepares every chart, table file and map file of a note
    /// (`prefetchBlocks`) in the background, a few at a time in document order,
    /// so a block the reader reaches later draws from the cache at once instead
    /// of showing its loading frame. Files are read once each (`readFile`). A
    /// block the reader reaches first loads at once (`load`), not behind this
    /// queue, and the queue's turn for it then joins that load. `progress`
    /// hears how many blocks are ready of how many, first with none. Returns
    /// when every block is ready or the task is cancelled.
    static func prefetch(
        blocks: [FlatSegment],
        access: MarkdownResourceAccess,
        progress: @escaping @MainActor (_ ready: Int, _ total: Int) -> Void = { _, _ in }
    ) async {
        let queue = PrefetchQueue()
        for block in blocks {
            switch block {
            case .vegaLiteChart(let code, let sourceDirectory, .vegaLite):
                let source = Source(resourceAccess: access, sourceDirectory: sourceDirectory)
                queue.jobs.append { _ = await load(code: code, source: source) }
            case .dataTable(.file(let embed)):
                queue.jobs.append { _ = await loadTable(embed, access: access) }
            case .geoJSONMap(.file(let embed)):
                queue.jobs.append { _ = await loadMap(embed, access: access) }
            default:
                continue
            }
        }
        guard !queue.jobs.isEmpty else { return }
        let total = queue.jobs.count
        progress(0, total)
        let workers = (0 ..< min(prefetchWidth, total)).map { _ in
            Task { @MainActor in
                while !Task.isCancelled, let job = queue.next() {
                    await job()
                    queue.ready += 1
                    progress(queue.ready, total)
                }
            }
        }
        await withTaskCancellationHandler {
            for worker in workers { await worker.value }
        } onCancel: {
            for worker in workers { worker.cancel() }
        }
    }

    /// A note's blocks still to prefetch, in document order.
    @MainActor
    private final class PrefetchQueue {
        var jobs: [@MainActor () async -> Void] = []
        var ready = 0
        private var position = 0

        func next() -> (@MainActor () async -> Void)? {
            guard position < jobs.count else { return nil }
            defer { position += 1 }
            return jobs[position]
        }
    }

    /// Blocks a note's prefetch prepares at once: enough to keep the cores
    /// busy, few enough that the blocks on screen are not kept waiting.
    private static let prefetchWidth = 3

    // MARK: - Export preparation

    /// One block's outcome, or one embedded table's rows or map's text, kept
    /// for the export that asked for it. The cache holds none of them when a
    /// read named no version (bytes that could change unseen) or could not be
    /// read at all, and an export cannot wait for a load: it draws the document
    /// in the same turn as its preparation, so a block it cannot read must show
    /// its card, never "Loading chart…".
    private enum Prepared {
        case block(VegaLiteBlockOutcome)
        case table(Result<VegaLiteTable, VegaLiteFailure>)
        case map(Result<String, VegaLiteFailure>)
    }

    /// How long a prepared outcome stands. An export draws its document once,
    /// right after preparing it; a live block that asks in that window gets the
    /// outcome the reader would have reached on its own.
    static let preparedLifetime: Duration = .seconds(20)

    private static var prepared: [NSString: (value: Prepared, at: ContinuousClock.Instant)] = [:]

    private static func remember(_ value: Prepared, for key: NSString) {
        let now = ContinuousClock.now
        prepared = prepared.filter { now - $0.value.at < preparedLifetime }
        prepared[key] = (value, now)
    }

    private static func preparedValue(_ key: NSString) -> Prepared? {
        guard let entry = prepared[key], ContinuousClock.now - entry.at < preparedLifetime else { return nil }
        return entry.value
    }

    private static func preparedBlock(code: String, source: Source) -> VegaLiteBlockOutcome? {
        guard case .block(let outcome) = preparedValue(key(code: code, source: source)) else { return nil }
        return outcome
    }

    private static func preparedKey(_ embed: MarkdownDataEmbed, access: MarkdownResourceAccess) -> NSString? {
        guard let location = fileLocation(embed) else { return nil }
        return "prepared-\(embed.kind.rawValue)\u{1}\(fileKey(location, source: fileSource(access, embed), noteFolder: embed.noteFolderPath))" as NSString
    }

    /// The block as an image or PDF export draws it, which is in the same turn
    /// as the read: the outcome the export's reads already cached, else one
    /// read and prepared now. Whatever comes back is kept for
    /// `preparedLifetime`, because the export's draw cannot load anything.
    static func prepareForExport(code: String, source: Source) async -> VegaLiteBlockOutcome {
        let outcome = await load(code: code, source: source)
        remember(.block(outcome), for: key(code: code, source: source))
        return outcome
    }

    /// An embedded table's rows as an image or PDF export draws it:
    /// `prepareForExport`'s table twin, kept the same way.
    static func prepareTableForExport(_ embed: MarkdownDataEmbed, access: MarkdownResourceAccess) async -> Result<VegaLiteTable, VegaLiteFailure> {
        let result = await loadTable(embed, access: access)
        if let key = preparedKey(embed, access: access) { remember(.table(result), for: key) }
        return result
    }

    /// Why a prepared table has no rows, for the block to show that card
    /// instead of "Loading table…".
    static func preparedTableFailure(_ embed: MarkdownDataEmbed, access: MarkdownResourceAccess) -> VegaLiteFailure? {
        guard let key = preparedKey(embed, access: access),
              case .table(.failure(let failure)) = preparedValue(key) else { return nil }
        return failure
    }

    /// An embedded map's text as an image or PDF export draws it, kept the
    /// same way.
    static func prepareMapForExport(_ embed: MarkdownDataEmbed, access: MarkdownResourceAccess) async -> Result<String, VegaLiteFailure> {
        let result = await loadMap(embed, access: access)
        if let key = preparedKey(embed, access: access) { remember(.map(result), for: key) }
        return result
    }

    /// Why a prepared map has no text, for the block to show that card.
    static func preparedMapFailure(_ embed: MarkdownDataEmbed, access: MarkdownResourceAccess) -> VegaLiteFailure? {
        guard let key = preparedKey(embed, access: access),
              case .map(.failure(let failure)) = preparedValue(key) else { return nil }
        return failure
    }

    private static func mermaidOutcome(code: String, source: Source) -> VegaLiteBlockOutcome {
        let key = key(code: code, source: source)
        if let hit = cache.store.object(forKey: key) { return hit.outcome }
        let outcome = mermaidChart(code)
        cache.store.setObject(Entry(outcome, files: [:]), forKey: key, cost: cost(outcome))
        return outcome
    }

    /// A ` ```mermaid ` chart kind as a chart: parsed, translated to a spec
    /// with its data inline (`VegaLiteMermaidChart`), and prepared. Its card
    /// says why a chart with nothing to draw does not. Main-thread cheap: no
    /// file is read.
    nonisolated static func mermaidChart(_ code: String) -> VegaLiteBlockOutcome {
        let diagram = MermaidParser().parse(code)
        let spec: VegaLiteSpec
        do throws(VegaLiteSpec.Issue) {
            guard let translated = try VegaLiteMermaidChart.spec(diagram) else {
                return .fallback(VegaLiteFallback(title: nil, failure: .invalid("the diagram is not a chart"), source: code))
            }
            spec = translated
        } catch {
            return .fallback(VegaLiteFallback(title: nil, failure: .invalid(error.message), source: code))
        }
        do throws(VegaLiteFailure) {
            let chart = try VegaLiteChart.prepare(spec, files: [:], deadline: VegaLiteDeadline())
            // The source is the chart: it reads no file, so it names the chart itself.
            let identity = VegaLiteChartDocument.mermaidIdentityPrefix + code
            return .chart(VegaLiteChartDocument(source: code, drawing: .native(chart), identity: identity, inputs: nil))
        } catch {
            return .fallback(VegaLiteFallback(title: spec.title, failure: error, source: code))
        }
    }

    /// A new outcome for a cached block whose data files changed since it was
    /// prepared. Each file is asked for holding the version read; nil when
    /// every one answers it is unchanged, when a file cannot be reached now (the
    /// chart stays), or when the new bytes draw the same chart. A file the
    /// server says is gone drops the chart for the card that says so.
    /// `fresh` asks the host even when another chart's answer about the file is a
    /// moment old: the caller knows the file changed since (a page's new `rev`).
    static func revalidated(code: String, source: Source, fresh: Bool = false) async -> VegaLiteBlockOutcome? {
        let source = marked(source, live: VegaLiteSpec.isMarkedLive(code))
        let key = key(code: code, source: source)
        guard let entry = cache.store.object(forKey: key), !entry.files.isEmpty else { return nil }
        for (request, held) in entry.files {
            switch await readFile(request, source: source, holding: held, fresh: fresh) {
            case .success(let file) where file.version == held:
                continue
            case .success:
                guard !Task.isCancelled else { return nil }
                let outcome = await prepareAndStore(code: code, source: source)
                if case .chart(let fresh) = outcome, case .chart(let shown) = entry.outcome, fresh.identity == shown.identity {
                    return nil
                }
                if case .fallback(let fallback) = outcome {
                    switch fallback.failure {
                    case .unavailable, .busy: return nil
                    case .invalid, .outside, .tooLarge: break
                    }
                }
                return outcome
            case .failure(let failure) where failure.isGone:
                cache.store.removeObject(forKey: key)
                return await prepareAndStore(code: code, source: source)
            case .failure:
                return nil
            }
        }
        return nil
    }

    /// Why a data file was not read; `isGone` when the server answered that it
    /// is not there (or not readable from here) rather than failing to answer,
    /// and `isAbsent` when that answer is the file's absence (`404`, `403`),
    /// which is the one a second reading may still find.
    private struct FetchFailure: Error {
        let failure: VegaLiteFailure
        var isGone = false
        var isAbsent = false

        /// Asking again would be answered the same way: only a read that
        /// failed without the server answering for the file may pass.
        var isFinal: Bool {
            if case .unavailable(_, isFinal: false) = failure { false } else { true }
        }
    }

    private static func prepareAndStore(code: String, source: Source) async -> VegaLiteBlockOutcome {
        let started = ContinuousClock.now
        let (outcome, files, engineRun) = await prepare(code: code, source: source)
        // A cancelled native preparation stopped early; an engine scene ran to
        // its end, so it is kept for when the block shows again.
        let isEngineScene = if case .chart(let document) = outcome, case .scene = document.drawing { true } else { false }
        guard !Task.isCancelled || isEngineScene else { return outcome }
        recordLoad(outcome, engineRun: engineRun, since: started)
        if case .fallback(let fallback) = outcome, case .unavailable = fallback.failure {
            // A file that could not be read may be there next time.
            return outcome
        }
        // Bytes without a version could change unseen, and a transient engine
        // failure may pass: never cache them.
        guard let files else { return outcome }
        cache.store.setObject(Entry(outcome, files: files), forKey: key(code: code, source: source), cost: cost(outcome))
        return outcome
    }

    /// One `app.chart_load` event: how a preparation drew, or why it fell back to its card,
    /// and what the engine's run cost when the engine drew it. A cached outcome never
    /// comes here, so each engine run is counted once.
    private static func recordLoad(
        _ outcome: VegaLiteBlockOutcome, engineRun: EngineRun?, since started: ContinuousClock.Instant
    ) {
        let result: AppChartLoad.Result
        var reason: AppChartLoad.Reason?
        switch outcome {
        case .chart(let document):
            switch document.drawing {
            case .native: result = .native
            case .scene: result = .engine
            }
        case .fallback(let fallback):
            result = .fallback
            reason = switch fallback.failure {
            case .invalid: .invalidContent
            case .outside: .unsupportedContent
            case .tooLarge: .overBudget
            case .unavailable: .fileUnavailable
            case .busy: .engineBusy
            }
        }
        Telemetry.record(AppChartLoad(
            durationMs: Double(started.elapsedMs()),
            engineMs: engineRun.map { Double($0.ms) },
            cold: engineRun?.cold,
            result: result,
            reason: reason
        ))
    }

    /// One run of the Vega engine for a preparation: its time on the engine's queue,
    /// whole milliseconds, and whether the preparation had to load the engine first.
    private struct EngineRun {
        let ms: Int
        let cold: Bool
    }

    /// A preparation's outcome, the version of each file it read (nil when a read named
    /// none), and the engine's run when the engine drew it.
    private typealias Preparation = (
        outcome: VegaLiteBlockOutcome, files: [VegaLiteChart.DataRequest: FileVersion]?, engineRun: EngineRun?
    )

    private static func cost(_ outcome: VegaLiteBlockOutcome) -> Int {
        guard case .chart(let document) = outcome else { return 1024 }
        switch document.drawing {
        case .native(let chart):
            return max(1024, chart.layers.reduce(0) { $0 + $1.table.count * max($1.table.fields.count, 1) * 24 })
        case .scene(let scene):
            return max(1024, scene.itemCount * 160)
        }
    }

    /// The outcome, the version of each file it read (nil when a read named
    /// none), and the engine's run when the engine drew it.
    private static func prepare(code: String, source: Source) async -> Preparation {
        let parsed: Result<VegaLiteSpec, VegaLiteSpec.Issue> = await Task.detached(priority: .userInitiated) {
            do throws(VegaLiteSpec.Issue) { return .success(try VegaLiteSpec.parse(code)) } catch { return .failure(error) }
        }.value
        var spec: VegaLiteSpec
        switch parsed {
        case .success(let value):
            spec = value
        case .failure(.invalid(let reason)):
            return (.fallback(VegaLiteFallback(title: VegaLiteSpec.previewTitle(code), failure: .invalid(reason), source: code)), [:], nil)
        case .failure(.outside):
            return await prepareWithEngine(code: code, source: source)
        }

        // A headline's stats table is one more file of the chart: read once for
        // every chart that names it, and asked again with the chart's own.
        var requests = VegaLiteChart.dataRequests(spec)
        let headline = spec.headline.map { headline in
            VegaLiteChart.DataRequest(
                url: headline.url, type: VegaLiteTable.formatType(path: headline.url, format: .init()), format: .init()
            )
        }
        if let headline, !requests.contains(headline) { requests.append(headline) }
        let files = await readFiles(requests, source: source)
        if let failure = files.failure {
            return (.fallback(VegaLiteFallback(title: spec.title, failure: failure, source: code)), files.versions, nil)
        }
        if let headline, let key = spec.headline?.key {
            let stats = files.tables[headline.url].map(LiveDocumentStats.init(table:))?.stats
            spec.applyHeadline(stats?.first { $0.key == key })
        }
        let versions = files.versions, tables = files.tables, tokens = files.tokens

        let preparation = Task.detached(priority: .userInitiated) { [spec] () -> Result<VegaLiteChartDocument, VegaLiteFailure> in
            let deadline = VegaLiteDeadline(isCancelled: { Task.isCancelled })
            do throws(VegaLiteFailure) {
                let chart = try VegaLiteChart.prepare(spec, files: [:], tables: tables, deadline: deadline)
                let identity = identity(code: code, files: tokens)
                let inputs = chart.filterParams.isEmpty
                    ? nil : VegaLiteChartDocument.Inputs(spec: spec, tables: tables, baseIdentity: identity)
                return .success(VegaLiteChartDocument(source: code, drawing: .native(chart), identity: identity, inputs: inputs))
            } catch {
                return .failure(error)
            }
        }
        let result = await withTaskCancellationHandler {
            await preparation.value
        } onCancel: {
            preparation.cancel()
        }
        switch result {
        case .success(let document): return (.chart(document), versions, nil)
        // Valid Vega-Lite the native renderer does not draw (an expression or data type).
        case .failure(.outside): return await prepareWithEngine(code: code, source: source)
        case .failure(let failure): return (.fallback(VegaLiteFallback(title: spec.title, failure: failure, source: code)), versions, nil)
        }
    }

    /// A spec outside the native subset, drawn by the Vega engine: its files
    /// read as a native chart's are, inlined (`VegaEngineInput`), and drawn
    /// off the main thread. The engine starts loading while the files are read.
    /// A failure that may pass (over the time budget, the engine busy) comes
    /// back with no versions, so it is never cached.
    private static func prepareWithEngine(code: String, source: Source) async -> Preparation {
        let title = VegaLiteSpec.previewTitle(code)
        let input: VegaEngineInput
        do throws(VegaLiteFailure) {
            input = try VegaEngineInput(code: code)
        } catch {
            return (.fallback(VegaLiteFallback(title: title, failure: error, source: code)), [:], nil)
        }
        // Asked before the warm-up this chart starts: the chart that pays for loading
        // the engine is the one that waited for it.
        let cold = VegaEngine.shared.isCold
        VegaEngine.shared.warmUp()
        let files = await readFiles(input.requests, source: source)
        if let failure = files.failure {
            return (.fallback(VegaLiteFallback(title: title, failure: failure, source: code)), files.versions, nil)
        }
        let spec: Result<VegaEngineInput.Inlined, VegaLiteFailure> = await Task.detached(priority: .userInitiated) {
            do throws(VegaLiteFailure) { return .success(try input.spec(tables: files.tables)) } catch { return .failure(error) }
        }.value
        let result: Result<VegaEngine.Rendered, VegaEngine.Failure>
        var rows = 0
        switch spec {
        case .success(let inlined):
            rows = inlined.rows
            result = await VegaEngine.shared.render(spec: inlined.spec)
        case .failure(let failure): result = .failure(VegaEngine.Failure(failure: failure))
        }
        switch result {
        case .success(let rendered):
            var scene = rendered.scene
            scene.title = title
            let document = VegaLiteChartDocument(
                source: code, drawing: .scene(scene), identity: identity(code: code, files: files.tokens), inputs: nil,
                engineRows: rows
            )
            return (.chart(document), files.versions, EngineRun(ms: rendered.ms, cold: cold || rendered.cold))
        case .failure(let failure):
            let fallback = VegaLiteFallback(title: title, failure: failure.failure, source: code)
            return (.fallback(fallback), failure.isTransient ? nil : files.versions, nil)
        }
    }

    /// The files a chart reads, each through `readFile`, under the view's byte budget.
    private struct ReadFiles: Sendable {
        var tables: [String: VegaLiteTable] = [:]
        /// What the chart's identity hashes per file (`DataFile.token`).
        var tokens: [String: String] = [:]
        /// Each file's version; nil when a read named none.
        var versions: [VegaLiteChart.DataRequest: FileVersion]? = [:]
        var failure: VegaLiteFailure?
    }

    private static func readFiles(_ requests: [VegaLiteChart.DataRequest], source: Source) async -> ReadFiles {
        var read = ReadFiles()
        var total = 0
        for request in requests {
            switch await readFile(request, source: source, holding: nil) {
            case .success(let file):
                if let version = file.version { read.versions?[request] = version } else { read.versions = nil }
                total += file.size
                guard total <= VegaLiteBudget.viewBytes else {
                    read.failure = .tooLarge("its files add up to more than \(VegaLiteBudget.describeBytes(VegaLiteBudget.viewBytes))")
                    return read
                }
                read.tables[request.url] = file.table
                read.tokens[request.url] = file.token
            case .failure(let fetchFailure):
                read.failure = fetchFailure.failure
                return read
            }
        }
        return read
    }

    /// `files` names what each `data.url` read: its version, or its bytes' digest.
    nonisolated private static func identity(code: String, files: [String: String]) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(code.utf8))
        for url in files.keys.sorted() {
            hasher.update(data: Data(url.utf8))
            if let token = files[url] { hasher.update(data: Data(token.utf8)) }
        }
        return "vega-lite:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Document scope

    /// The fields a document's ` ```vega-lite ` blocks link on
    /// (`VegaLiteLinking.Columns`): what a table row or map feature tap
    /// shares. The last document's answer is kept, since every linked block
    /// of one document asks for it.
    static func linkedColumns(in document: String) -> VegaLiteLinking.Columns {
        if let linkedColumnsCache, linkedColumnsCache.document == document { return linkedColumnsCache.columns }
        let columns = VegaLiteLinking.Columns(specs: closedFences(in: document).filter { $0.language == "vega-lite" }.map(\.body))
        linkedColumnsCache = (document, columns)
        return columns
    }

    private static var linkedColumnsCache: (document: String, columns: VegaLiteLinking.Columns)?

    /// The category colours a document's charts share. Kept by the document's
    /// text, so a block measured off screen and the same block on screen, or
    /// the message drawn again, get the same colours.
    static func categoryColors(in document: String) -> VegaLiteCategoryColors {
        if let colors = categoryColorsCache[document] { return colors }
        if categoryColorsCache.count >= 32 { categoryColorsCache.removeAll(keepingCapacity: true) }
        let colors = VegaLiteCategoryColors()
        categoryColorsCache[document] = colors
        return colors
    }

    private static var categoryColorsCache: [String: VegaLiteCategoryColors] = [:]

    /// The top-level fences of a Markdown document whose closing fence has
    /// arrived, with their bodies. A fence still streaming is not read yet.
    nonisolated private static func closedFences(in document: String) -> [(language: String, body: String)] {
        var fences: [(language: String, body: String)] = []
        let lines = document.components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            guard let opener = FenceOpener(line: line) else { continue }
            let bodyStart = index
            while index < lines.count, !opener.closes(lines[index]) { index += 1 }
            guard index < lines.count else { break }
            fences.append((opener.language, lines[bodyStart ..< index].joined(separator: "\n")))
            index += 1
        }
        return fences
    }

    /// An opening code fence of a Markdown document, as the app's parser reads one.
    private struct FenceOpener {
        let character: Character
        let count: Int
        let language: String

        init?(line: String) {
            var rest = Substring(line)
            var indent = 0
            while rest.first == " ", indent < 3 { rest = rest.dropFirst(); indent += 1 }
            guard let character = rest.first, character == "`" || character == "~" else { return nil }
            var count = 0
            while rest.first == character { rest = rest.dropFirst(); count += 1 }
            guard count >= 3 else { return nil }
            let info = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            // A backtick fence's info string cannot hold a backtick (CommonMark).
            guard character == "~" || !info.contains("`") else { return nil }
            self.character = character
            self.count = count
            language = MarkdownFence.language(info)
        }

        /// Whether `line` closes this fence: the same character, at least as many, and nothing else.
        func closes(_ line: String) -> Bool {
            var rest = Substring(line)
            var indent = 0
            while rest.first == " " { rest = rest.dropFirst(); indent += 1; if indent > 3 { return false } }
            var count = 0
            while rest.first == character { rest = rest.dropFirst(); count += 1 }
            guard count >= self.count else { return false }
            return rest.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" }
        }
    }

    // MARK: Data files

    /// A data file's rows as read (`VegaLiteChart.readTable`), shared by every
    /// chart that reads that version of the file.
    private struct DataFile: Sendable {
        let table: VegaLiteTable
        let size: Int
        /// Nil when the server named no version: the rows are used, never cached.
        let version: FileVersion?
        /// What the chart's identity hashes: the version, or the bytes' digest.
        let token: String
    }

    private final class TableEntry: @unchecked Sendable {
        let table: VegaLiteTable
        let size: Int
        init(table: VegaLiteTable, size: Int) {
            self.table = table
            self.size = size
        }
    }

    /// Parsed rows by file version and format, bounded by an estimate of their bytes.
    private final class TableCache: @unchecked Sendable {
        let store: NSCache<NSString, TableEntry> = {
            let cache = NSCache<NSString, TableEntry>()
            cache.totalCostLimit = 32 * 1024 * 1024
            cache.name = "org.oppi.VegaLiteChartLoader.tables"
            return cache
        }()
    }

    private static let tables = TableCache()

    private static func tableKey(_ version: FileVersion, _ request: VegaLiteChart.DataRequest) -> NSString {
        let format = request.format
        return "\(version.cacheKey)\u{1}\(request.type)|\(format.delimiter ?? "")|\(format.property ?? "")" as NSString
    }

    /// The last answer about a file: the version it named, when, and whether it
    /// was a `304` to a reader holding that version.
    private struct Answer {
        let version: FileVersion
        let at: ContinuousClock.Instant
        let confirmedHeld: Bool
    }

    /// How long an answer about a file stands for other charts. Charts of one
    /// document open within it (the first screen, then render-ahead's slices),
    /// so each file is asked once per open, not once per chart. A load trusts
    /// any recent answer; a revalidation trusts another revalidation's `304`,
    /// so a chart shown again still asks once its own read is not that answer.
    static let answerLifetime: Duration = .seconds(1)

    private static var answers: [String: Answer] = [:]

    /// A read of one file holding one version, in one format: charts asking
    /// the same while it runs join it.
    private struct ReadKey: Hashable {
        let file: String
        let held: FileVersion?
        let request: VegaLiteChart.DataRequest
    }

    private static var inFlight: [ReadKey: (id: UUID, task: Task<Result<DataFile, FetchFailure>, Never>)] = [:]

    /// One data file for a chart. `held` is the version a cached chart drew
    /// (revalidation); a load holds the newest version whose rows are cached,
    /// so an unchanged file answers `304` and is not parsed again. `noteFolder` is
    /// an embed's other reading (`MarkdownDataEmbed.noteFolderPath`), tried once by
    /// `fetch` when the workspace root has no such file.
    private static func readFile(
        _ request: VegaLiteChart.DataRequest,
        source: Source,
        holding explicit: FileVersion?,
        noteFolder: String? = nil,
        fresh: Bool = false
    ) async -> Result<DataFile, FetchFailure> {
        let location: Location
        switch Self.location(of: request.url, sourceDirectory: source.sourceDirectory) {
        case .success(let value): location = value
        case .failure(let failure): return .failure(failure)
        }
        let file = fileKey(location, source: source, noteFolder: noteFolder)
        func cachedFile(_ version: FileVersion) -> DataFile? { cachedTable(version, request) }
        switch sourceStanding(location, file: file, identity: source.resourceAccess.identity, fresh: fresh) {
        case .notLoaded: return .failure(notLoaded)
        case .stands(let version): if let cached = cachedFile(version) { return .success(cached) }
        case .ask, nil: break
        }
        if !fresh, let answer = answers[file], ContinuousClock.now - answer.at < answerLifetime, let cached = cachedFile(answer.version) {
            // A newer version than the one held, or this version just confirmed.
            if explicit == nil || explicit != answer.version || answer.confirmedHeld { return .success(cached) }
        }
        let held = explicit ?? answers[file].flatMap { cachedFile($0.version) != nil ? $0.version : nil }
        let key = ReadKey(file: file, held: held, request: request)
        if let running = inFlight[key] { return await running.task.value }
        let id = UUID()
        let task = Task {
            await fetchFile(
                request,
                location: location,
                source: source,
                holding: held,
                noteFolder: location.beside(noteFolder)
            )
        }
        inFlight[key] = (id, task)
        let result = await task.value
        if inFlight[key]?.id == id { inFlight[key] = nil }
        switch result {
        case .success(let read):
            if answers.count >= 256 { answers.removeAll(keepingCapacity: true) }
            answers[file] = read.version.map { Answer(version: $0, at: .now, confirmedHeld: $0 == held) }
        case .failure(let failure) where failure.isGone:
            answers[file] = nil
        case .failure:
            break
        }
        return result
    }

    /// Names one file on one host for `answers`: where it is read from, and, for an
    /// embed, the note's folder a miss reads next, so two notes' reads never answer
    /// each other. A source read is named by its server, its path, and the
    /// defaults it sends: another server, or another control value, is another read.
    private static func fileKey(_ location: Location, source: Source, noteFolder: String? = nil) -> String {
        let identity = source.resourceAccess.identity
        switch location {
        case .source(let path):
            return [identity.serverID ?? "-", readsScope(identity), path.cacheKey(defaults: sourceDefaults(identity))]
                .joined(separator: "|")
        case .file(let kind, let path):
            return ([identity.serverID, identity.workspaceID, identity.worktreeId, identity.sessionID].map { $0 ?? "-" }
                + [readsScope(identity), "\(kind)", path]
                + (noteFolder.map { ["->\($0)"] } ?? [])).joined(separator: "|")
        }
    }

    // MARK: Sources

    /// Where a data path reads from: a file of the workspace or the host, or a
    /// plugin's source on the document's server.
    private enum Location {
        case file(kind: ResourceReferenceKind, path: String)
        case source(LiveDocumentSourcePath)

        /// An embed's other reading, in the note's folder: a file's only.
        func beside(_ noteFolder: String?) -> Self? {
            guard case .file(let kind, _) = self, let noteFolder else { return nil }
            return .file(kind: kind, path: noteFolder)
        }
    }

    /// Where `url` reads from. A `datasource:` path is checked against the grammar
    /// here (`LiveDocumentSourcePath`), before any request is built from it; any
    /// other path is resolved like a Markdown file link.
    private static func location(of url: String, sourceDirectory: String?) -> Result<Location, FetchFailure> {
        if LiveDocumentSourcePath.isSource(url) {
            do throws(LiveDocumentSourcePath.Problem) {
                return .success(.source(try LiveDocumentSourcePath(url)))
            } catch {
                return .failure(FetchFailure(failure: .invalid(error.reason)))
            }
        }
        guard let reference = MarkdownWikiLinkRewriter.resolveFileReference(url, sourceDirectory: sourceDirectory) else {
            return .failure(FetchFailure(failure: .outside("reads `\(url)`; data must be a file in the workspace")))
        }
        return .success(.file(kind: reference.kind, path: reference.path))
    }

    /// What the card of a source block says before the document's live data is
    /// loaded. The block shows "Load live data" instead (`LiveDataGateView`); this
    /// stands behind it, so nothing reads a source the person did not ask for.
    static let notLoadedReason = "live data is not loaded"
    private static let notLoaded = FetchFailure(failure: .unavailable(notLoadedReason, isFinal: true))

    /// The defaults every source read of a document sends: its control values,
    /// and the device's time zone unless a control is named `tz`.
    /// `source` for a block marked live (`"usermeta": {"live": true}`, a `.live`
    /// div): where the document's reads are a snapshot, this block's ask again.
    /// No cache is keyed by it, so the block's outcome and answers are the same ones.
    private static func marked(_ source: Source, live: @autoclosure () -> Bool) -> Source {
        let reads = source.resourceAccess.identity.liveData
        guard case .loaded(_, false) = reads, live() else { return source }
        return Source(
            resourceAccess: source.resourceAccess.reading(reads.asking(live: true)),
            sourceDirectory: source.sourceDirectory,
            syntax: source.syntax
        )
    }

    private static func sourceDefaults(_ identity: MarkdownResourceAccess.Identity) -> [String: String] {
        var defaults = identity.liveData.defaults ?? [:]
        for name in LiveDocumentGrammar.deviceDefaults where defaults[name] == nil {
            defaults[name] = TimeZone.current.identifier
        }
        return defaults
    }

    /// What a chart's outcome is keyed by beside its spec, when it reads a source.
    private static func liveKey(_ identity: MarkdownResourceAccess.Identity) -> String {
        guard identity.liveData.defaults != nil else { return "|live:-" }
        return "|live:" + sourceDefaults(identity).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
    }

    /// When each source answer stops being fresh (its `max-age`), by `fileKey`.
    /// An answer without one has no entry: it is asked again on open or on a pull.
    private static var sourceExpiry: [String: ContinuousClock.Instant] = [:]

    /// What a read of a source path does before any request. Nil for a file.
    private enum SourceStanding {
        /// The document's live data is not loaded: nothing is read.
        case notLoaded
        /// The answer read before still stands: a snapshot's for good, a live
        /// block's until its `max-age` passes (`fresh` asks anyway).
        case stands(FileVersion)
        case ask
    }

    private static func sourceStanding(
        _ location: Location, file: String, identity: MarkdownResourceAccess.Identity, fresh: Bool
    ) -> SourceStanding? {
        guard case .source = location else { return nil }
        guard identity.liveData.defaults != nil else { return .notLoaded }
        guard let answer = answers[file] else { return .ask }
        if !identity.liveData.refreshes { return .stands(answer.version) }
        if !fresh, let expiry = sourceExpiry[file], expiry > .now { return .stands(answer.version) }
        return .ask
    }

    /// When the chart's source answers stop being fresh, the earliest: when a
    /// block on screen asks again (`LiveSourceRefresh`). Nil for a chart that
    /// reads no source, one whose answers named no `max-age`, and a snapshot.
    static func sourceRefreshDeadline(code: String, source: Source) -> ContinuousClock.Instant? {
        let source = marked(source, live: VegaLiteSpec.isMarkedLive(code))
        guard let entry = cache.store.object(forKey: key(code: code, source: source)) else { return nil }
        return entry.files.keys.compactMap { sourceRefreshDeadline(url: $0.url, source: source) }.min()
    }

    /// The same for an embedded table or map of a source.
    static func sourceRefreshDeadline(_ embed: MarkdownDataEmbed, access: MarkdownResourceAccess) -> ContinuousClock.Instant? {
        sourceRefreshDeadline(url: embed.filePath, source: fileSource(access, embed))
    }

    private static func sourceRefreshDeadline(url: String, source: Source) -> ContinuousClock.Instant? {
        guard case .success(.source(let path)) = location(of: url, sourceDirectory: nil),
              source.resourceAccess.identity.liveData.refreshes else { return nil }
        return sourceExpiry[fileKey(.source(path), source: source)]
    }

    /// One read of a source through the document's server. Its `max-age` is
    /// kept as the answer's expiry. A refusal is the server's own words; only a
    /// busy server (`503`) and a read that never reached it may pass on a retry.
    private static func readSource(
        _ path: LiveDocumentSourcePath, source: Source, holding held: FileVersion?
    ) async -> Result<FileRead, FetchFailure> {
        let identity = source.resourceAccess.identity
        guard identity.liveData.defaults != nil else { return .failure(notLoaded) }
        guard let fetch = source.resourceAccess.fetchSource else {
            return .failure(FetchFailure(failure: .unavailable("\(path.displayName) is not reachable from here", isFinal: true)))
        }
        let file = fileKey(.source(path), source: source)
        do {
            let answer = try await fetch(path, sourceDefaults(identity), held)
            if sourceExpiry.count >= 256 { sourceExpiry.removeAll(keepingCapacity: true) }
            sourceExpiry[file] = answer.maxAge.map { .now + .seconds($0) }
            return .success(answer.read)
        } catch is CancellationError {
            return .failure(FetchFailure(failure: .unavailable("cancelled", isFinal: true)))
        } catch let refusal as LiveDocumentSourceError {
            let words = refusal.message.isEmpty ? "\(path.name) did not answer" : refusal.message
            return .failure(FetchFailure(
                failure: .unavailable(words, isFinal: refusal.status != 503), isGone: refusal.status == 404
            ))
        } catch APIError.server(404, _), APIError.codedServer(404, _, _) {
            // A server from before sources has no such route.
            return .failure(FetchFailure(failure: .unavailable("this server has no data sources", isFinal: true), isGone: true))
        } catch {
            return .failure(FetchFailure(failure: .unavailable(
                VegaLiteReason.fileUnreadable.text(["file": path.displayName]), isFinal: isFinalStatus(error)
            )))
        }
    }

    // MARK: Embedded files

    /// The file or source an embed reads. A file's path was resolved when the
    /// document was read (`MarkdownWikiLinkRewriter`), so it is never joined to a
    /// folder again.
    private static func fileLocation(_ embed: MarkdownDataEmbed) -> Location? {
        try? location(of: embed.filePath, sourceDirectory: nil).get()
    }

    private static func fileSource(_ access: MarkdownResourceAccess, _ embed: MarkdownDataEmbed) -> Source {
        marked(Source(resourceAccess: access, sourceDirectory: nil), live: embed.isLive)
    }

    // MARK: Table files

    /// What an embedded table reads: the file as its kind (`csv`, `tsv`), the
    /// same read a chart of that file makes.
    private static func tableRequest(_ embed: MarkdownDataEmbed) -> VegaLiteChart.DataRequest {
        let type = embed.kind.rawValue
        return VegaLiteChart.DataRequest(url: embed.filePath, type: type, format: VegaLiteSpec.DataFormat(type: type))
    }

    /// An embedded table's rows (`![[laps.csv]]`), every cell as text: through
    /// the same shared read and parse as the charts beside it (`readFile`), so
    /// a table and a chart of one file read it once per version, and a file
    /// already read is asked for holding that version (`304`). The failure is
    /// the reason a chart's card would give.
    /// `fresh` asks the host past a moment-old answer, as `revalidated` does.
    static func loadTable(
        _ embed: MarkdownDataEmbed, access: MarkdownResourceAccess, fresh: Bool = false
    ) async -> Result<VegaLiteTable, VegaLiteFailure> {
        switch await readFile(
            tableRequest(embed), source: fileSource(access, embed), holding: nil, noteFolder: embed.noteFolderPath, fresh: fresh
        ) {
        case .success(let file): .success(file.table)
        case .failure(let failure): .failure(failure.failure)
        }
    }

    /// The table's rows at the version last read, if they are cached: what a
    /// static reader shows at once, before it asks for the file again. An
    /// export's prepared rows answer when no version is cached yet.
    static func cachedTable(_ embed: MarkdownDataEmbed, access: MarkdownResourceAccess) -> VegaLiteTable? {
        if let location = fileLocation(embed),
           let answer = answers[fileKey(location, source: fileSource(access, embed), noteFolder: embed.noteFolderPath)],
           let table = cachedTable(answer.version, tableRequest(embed))?.table {
            return table
        }
        guard let key = preparedKey(embed, access: access),
              case .table(.success(let table)) = preparedValue(key) else { return nil }
        return table
    }

    // MARK: Map files

    private final class MapEntry: @unchecked Sendable {
        let text: String
        init(_ text: String) {
            self.text = text
        }
    }

    /// Map files' text by version, bounded by their bytes.
    private final class MapCache: @unchecked Sendable {
        let store: NSCache<NSString, MapEntry> = {
            let cache = NSCache<NSString, MapEntry>()
            cache.totalCostLimit = 16 * 1024 * 1024
            cache.name = "org.oppi.VegaLiteChartLoader.maps"
            return cache
        }()
    }

    private static let maps = MapCache()

    private static var mapReads: [String: (id: UUID, task: Task<Result<(text: String, version: FileVersion?), FetchFailure>, Never>)] = [:]

    /// An embedded map's text (`![[route.geojson]]`): read like a chart's data
    /// file, holding the version last read so an unchanged file answers `304`,
    /// and refused over the JSON budget. Reads of one file join.
    static func loadMap(
        _ embed: MarkdownDataEmbed, access: MarkdownResourceAccess, fresh: Bool = false
    ) async -> Result<String, VegaLiteFailure> {
        let source = fileSource(access, embed)
        let reference: Location
        switch location(of: embed.filePath, sourceDirectory: nil) {
        case .success(let value): reference = value
        case .failure(let failure): return .failure(failure.failure)
        }
        let file = fileKey(reference, source: source, noteFolder: embed.noteFolderPath)
        switch sourceStanding(reference, file: file, identity: source.resourceAccess.identity, fresh: fresh) {
        case .notLoaded: return .failure(notLoaded.failure)
        case .stands(let version):
            if let entry = maps.store.object(forKey: version.cacheKey as NSString) { return .success(entry.text) }
        case .ask, nil: break
        }
        let held = answers[file].flatMap { maps.store.object(forKey: $0.version.cacheKey as NSString) != nil ? $0.version : nil }
        let result: Result<(text: String, version: FileVersion?), FetchFailure>
        if let running = mapReads[file] {
            result = await running.task.value
        } else {
            let id = UUID()
            let task = Task { await fetchMap(embed, reference: reference, source: source, holding: held) }
            mapReads[file] = (id, task)
            result = await task.value
            if mapReads[file]?.id == id { mapReads[file] = nil }
        }
        switch result {
        case .success(let read):
            if answers.count >= 256 { answers.removeAll(keepingCapacity: true) }
            answers[file] = read.version.map { Answer(version: $0, at: .now, confirmedHeld: $0 == held) }
            return .success(read.text)
        case .failure(let failure):
            if failure.isGone { answers[file] = nil }
            return .failure(failure.failure)
        }
    }

    /// The map's text at the version last read, if it is cached; else what an
    /// export prepared.
    static func cachedMap(_ embed: MarkdownDataEmbed, access: MarkdownResourceAccess) -> String? {
        if let location = fileLocation(embed),
           let answer = answers[fileKey(location, source: fileSource(access, embed), noteFolder: embed.noteFolderPath)],
           let entry = maps.store.object(forKey: answer.version.cacheKey as NSString) {
            return entry.text
        }
        guard let key = preparedKey(embed, access: access),
              case .map(.success(let text)) = preparedValue(key) else { return nil }
        return text
    }

    private static func fetchMap(
        _ embed: MarkdownDataEmbed,
        reference: Location,
        source: Source,
        holding held: FileVersion?
    ) async -> Result<(text: String, version: FileVersion?), FetchFailure> {
        switch await fetch(
            embed.filePath, kind: .map, location: reference, source: source, holding: held,
            noteFolder: reference.beside(embed.noteFolderPath)
        ) {
        case .failure(let failure):
            return .failure(failure)
        case .success(.notModified(let current)):
            if let entry = maps.store.object(forKey: current.cacheKey as NSString) { return .success((entry.text, current)) }
            // Its text was evicted while the request ran: read the bytes.
            return await fetchMap(embed, reference: reference, source: source, holding: nil)
        case .success(.modified(let data, let version)):
            guard data.count <= VegaLiteBudget.jsonBytes else {
                return .failure(FetchFailure(failure: .tooLarge(VegaLiteReason.fileTooLarge.text([
                    "file": embed.fileName,
                    "size": VegaLiteBudget.describeBytes(data.count),
                    "cap": VegaLiteBudget.describeBytes(VegaLiteBudget.jsonBytes),
                    "type": "JSON",
                ]))))
            }
            let text = String(decoding: data, as: UTF8.self)
            if let version { maps.store.setObject(MapEntry(text), forKey: version.cacheKey as NSString, cost: data.count) }
            return .success((text, version))
        }
    }

    private static func cachedTable(_ version: FileVersion, _ request: VegaLiteChart.DataRequest) -> DataFile? {
        tables.store.object(forKey: tableKey(version, request)).map {
            DataFile(table: $0.table, size: $0.size, version: version, token: version.cacheKey)
        }
    }

    /// Asks for the file holding `held`, and parses new bytes off the main thread.
    private static func fetchFile(
        _ request: VegaLiteChart.DataRequest,
        location: Location,
        source: Source,
        holding held: FileVersion?,
        noteFolder: Location? = nil
    ) async -> Result<DataFile, FetchFailure> {
        let read: FileRead
        switch await fetch(
            request.url, kind: .data, location: location, source: source, holding: held, noteFolder: noteFolder
        ) {
        case .success(let value): read = value
        case .failure(let failure): return .failure(failure)
        }
        let data: Data
        let version: FileVersion?
        switch read {
        case .notModified(let current):
            if let file = cachedTable(current, request) { return .success(file) }
            // Its rows were evicted while the request ran: read the bytes.
            return await fetchFile(
                request, location: location, source: source, holding: nil, noteFolder: noteFolder
            )
        case .modified(let body, let named):
            data = body
            version = named
        }
        guard data.count <= VegaLiteBudget.viewBytes else {
            return .failure(FetchFailure(failure: .tooLarge("its files add up to more than \(VegaLiteBudget.describeBytes(VegaLiteBudget.viewBytes))")))
        }
        let parsed = await Task.detached(priority: .userInitiated) { () -> Result<VegaLiteTable, VegaLiteFailure> in
            do throws(VegaLiteFailure) {
                return .success(try VegaLiteChart.readTable(data, for: request, deadline: VegaLiteDeadline()))
            } catch {
                return .failure(error)
            }
        }.value
        switch parsed {
        case .success(let table):
            let size = table.rows.count * max(table.fields.count, 1) * 24
            if let version {
                tables.store.setObject(TableEntry(table: table, size: data.count), forKey: tableKey(version, request), cost: size)
            }
            let token = version?.cacheKey ?? SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return .success(DataFile(table: table, size: data.count, version: version, token: token))
        case .failure(let failure):
            return .failure(FetchFailure(failure: failure))
        }
    }

    /// How long a read a write got in the way of waits before it asks again:
    /// the first rides out an agent's or a script's rewrite of the file, the
    /// second one that is still going. Two waits, no polling.
    static let retryDelays: [Duration] = [.milliseconds(250), .seconds(1)]

    /// How long a block that showed a card for a file it could not read waits
    /// before it asks once more. The card stands meanwhile, so a file that is
    /// really gone shows no loading state, and a writer that was still going has
    /// finished by then; the settled file then replaces the card where it is,
    /// without the note being opened again. One wait, never a loop, and none
    /// for a card whose failure is final (`VegaLiteFailure.unavailable`'s
    /// `isFinal`: a 404 or a refusal).
    static let settleDelay: Duration = .seconds(2)

    /// A data file's bytes. A read that a file being rewritten got in the way of
    /// is asked again (`retryDelays`), so the block draws the settled file
    /// instead of a card: a host serving a file that changed under it answers
    /// with a body that contradicts its own headers, and a file caught between
    /// truncate and write reads as no bytes at all. Everything else is answered
    /// once: a file the server says is not there, a refusal, bytes over a
    /// budget, or a cancelled read give the same answer again.
    ///
    /// `noteFolder` is read once more, only when the server says the workspace root
    /// has no such file: an agent writes a file beside a note the same way in an
    /// embed (`![[data/x.csv]]`, which reads from the root) and in a chart's
    /// `data.url` (which reads from the note), and both should draw it.
    ///
    /// Each fetch that was not cancelled is one `app.embed_file_read` event of `kind`.
    private static func fetch(
        _ url: String,
        kind: TelemetryTag.EmbedKind,
        location: Location,
        source: Source,
        holding held: FileVersion?,
        noteFolder: Location? = nil
    ) async -> Result<FileRead, FetchFailure> {
        let started = ContinuousClock.now
        var retries = 0
        var read = await readOnce(url, location: location, source: source, holding: held)
        for delay in retryDelays {
            guard !Task.isCancelled, mayPass(read) else { break }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { break }
            retries += 1
            read = await readOnce(url, location: location, source: source, holding: held)
        }
        var readNoteFolder = false
        if case .failure(let failure) = read, failure.isAbsent, let noteFolder, !Task.isCancelled {
            readNoteFolder = true
            read = await readOnce(url, location: noteFolder, source: source, holding: nil)
        }
        if !Task.isCancelled {
            let failure: FetchFailure? = if case .failure(let failure) = read { failure } else { nil }
            Telemetry.record(AppEmbedFileRead(
                durationMs: Double(started.elapsedMs()),
                retries: retries,
                noteFolder: readNoteFolder,
                embedKind: kind,
                status: failure == nil ? .ok : .error,
                reason: failure.map { $0.isAbsent ? .notFound : $0.isFinal ? .refused : .other }
            ))
        }
        return read
    }

    /// Whether the same read may answer with the file in a moment: it failed
    /// while the file or the host was changing, or it answered with no bytes
    /// (what a file caught between truncate and write hands over).
    private static func mayPass(_ read: Result<FileRead, FetchFailure>) -> Bool {
        switch read {
        case .success(.modified(let data, _)): data.isEmpty
        case .success: false
        case .failure(let failure): !failure.isFinal
        }
    }

    private static func readOnce(
        _ url: String,
        location: Location,
        source: Source,
        holding held: FileVersion?
    ) async -> Result<FileRead, FetchFailure> {
        let reference: (kind: ResourceReferenceKind, path: String)
        switch location {
        case .source(let path): return await readSource(path, source: source, holding: held)
        case .file(let kind, let path): reference = (kind, path)
        }
        let name = VegaLiteTable.fileName(url)
        let access = source.resourceAccess
        do {
            switch reference.kind {
            case .workspaceFile:
                guard let fetch = access.fetchWorkspaceFile, let workspaceID = access.identity.workspaceID else {
                    return .failure(FetchFailure(failure: .unavailable("\(name) is not reachable from here", isFinal: true)))
                }
                return .success(try await fetch(workspaceID, reference.path, held))
            case .hostFile:
                guard let fetch = access.fetchHostFile else {
                    return .failure(FetchFailure(failure: .unavailable("\(name) is not reachable from here", isFinal: true)))
                }
                return .success(try await fetch(reference.path, held))
            }
        } catch is CancellationError {
            return .failure(FetchFailure(failure: .unavailable("cancelled", isFinal: true)))
        } catch {
            // An export's read of a key, token, or env file: the card says the file
            // was left out instead of "could not be read".
            if let refusal = APIError.credentialFileRefusal(error) {
                return .failure(FetchFailure(failure: .unavailable(refusal, isFinal: true), isGone: true))
            }
            let absent = WorkspaceWikiLinkFileLookupPolicy.isDeterministicAbsence(error)
            return .failure(FetchFailure(
                failure: .unavailable(
                    VegaLiteReason.fileUnreadable.text(["file": name]),
                    isFinal: absent || isFinalStatus(error)
                ),
                isGone: absent,
                isAbsent: absent
            ))
        }
    }

    /// A status the server answers about the file itself (`404`, `403`, `413`)
    /// stands; `408`, `429`, and a `5xx` may read the file differently in a moment.
    private static func isFinalStatus(_ error: Error) -> Bool {
        let status: Int? = switch error {
        case APIError.server(let status, _), APIError.codedServer(let status, _, _): status
        default: nil
        }
        guard let status, (400 ..< 500).contains(status) else { return false }
        return status != 408 && status != 429
    }
}
