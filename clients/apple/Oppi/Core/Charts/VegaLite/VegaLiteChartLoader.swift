import CryptoKit
import Foundation

/// A chart with its data read and prepared: what the inline card, the
/// full-screen reader, and export draw. `identity` stands for the spec and
/// every byte it read, so the render pipeline's caches never mix two charts.
/// A spec in the native subset is a `VegaLiteChart`; one outside it is the
/// scene the Vega engine drew (`VegaEngine`).
struct VegaLiteChartDocument: Sendable {
    let source: String
    let drawing: VegaLiteDrawing
    let identity: String
    /// What a chart with a `filter {param}` prepares again from when one of
    /// those selections changes; nil for every other chart, so only those
    /// keep their files' rows.
    let inputs: Inputs?

    struct Inputs: Sendable {
        let spec: VegaLiteSpec
        /// Each file's rows as read (`VegaLiteChart.readTable`).
        let tables: [String: VegaLiteTable]
        let named: VegaLiteNamedData
        /// The identity of the chart prepared with nothing selected.
        let baseIdentity: String
    }

    var title: String? {
        switch drawing {
        case .native(let chart): chart.title
        case .scene(let scene): scene.title
        }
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
        return Self(source: source, drawing: drawing, identity: identity + suffix, inputs: inputs)
    }

    /// This chart with the document's colour per category
    /// (`VegaLiteChart.categoryColors`). A chart the engine drew keeps its own.
    func coloring(_ colors: [VegaLiteValue: Int]) -> Self {
        guard case .native(var chart) = drawing, colors != chart.categoryColors else { return self }
        chart.categoryColors = colors
        let suffix = colors.isEmpty ? "" : "|colors:" + colors.sorted { $0.value < $1.value }.map { "\($0.key.string)=\($0.value)" }.joined(separator: ",")
        return Self(source: source, drawing: .native(chart), identity: identity + suffix, inputs: inputs)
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
        return Self(source: source, drawing: .native(chart), identity: identity + suffix, inputs: inputs)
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
                inputs.spec, files: [:], tables: inputs.tables, named: inputs.named, deadline: VegaLiteDeadline(), selections: used
            )
            let suffix = used.sorted { $0.key < $1.key }.map { "|\($0.key):\($0.value.signature)" }.joined()
            return Self(source: source, drawing: .native(chart), identity: inputs.baseIdentity + suffix, inputs: inputs)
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
/// thread and under the client budgets (view grammar §7.7).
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
@MainActor
enum VegaLiteChartLoader {
    struct Source {
        let resourceAccess: MarkdownResourceAccess
        let sourceDirectory: String?
        /// The message's named inline data: what a block reads with `"data": {"name": ...}`.
        let namedData: VegaLiteNamedData
        let syntax: VegaLiteChartSyntax

        init(
            resourceAccess: MarkdownResourceAccess,
            sourceDirectory: String?,
            namedData: VegaLiteNamedData = VegaLiteNamedData(),
            syntax: VegaLiteChartSyntax = .vegaLite
        ) {
            self.resourceAccess = resourceAccess
            self.sourceDirectory = sourceDirectory
            self.namedData = namedData
            self.syntax = syntax
        }

        /// The named data is part of the scope: two messages can draw the same spec from
        /// different fences.
        fileprivate var cacheKey: String {
            let identity = resourceAccess.identity
            let scope = [identity.serverID, identity.workspaceID, identity.worktreeId, identity.sessionID, sourceDirectory]
            let named = namedData.isEmpty ? "-" : VegaLiteChartLoader.digest(namedData)
            return (scope.map { $0 ?? "-" } + [named, syntax.language]).joined(separator: "|")
        }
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
        "\(source.cacheKey)\u{1}\(code)" as NSString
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
        guard let spec = try? VegaLiteSpec.parse(code),
              let chart = try? VegaLiteChart.prepare(
                  spec, files: [:], named: source.namedData, deadline: VegaLiteDeadline(), missingFilesAreEmpty: true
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

    /// Reads and prepares every chart and ` ```csv src= ` table of a note in
    /// the background, a few at a time in document order, so a block the
    /// reader reaches later draws from the cache at once instead of showing
    /// its loading frame. Files are read once each (`readFile`). A block the
    /// reader reaches first loads at once (`load`), not behind this queue, and
    /// the queue's turn for it then joins that load. `progress` hears how many
    /// blocks are ready of how many, first with none. Returns when every block
    /// is ready or the task is cancelled.
    static func prefetch(
        document: String,
        source: Source,
        progress: @escaping @MainActor (_ ready: Int, _ total: Int) -> Void = { _, _ in }
    ) async {
        let named = namedData(in: document)
        let chartSource = Source(
            resourceAccess: source.resourceAccess, sourceDirectory: source.sourceDirectory, namedData: named
        )
        let queue = PrefetchQueue()
        for fence in closedFences(in: document) {
            let language = fence.info.language
            if language == "vega-lite" {
                let code = fence.body
                queue.jobs.append { _ = await load(code: code, source: chartSource) }
            } else if VegaLiteSubset.namedDataFenceLanguages.contains(language), let url = fence.info["src"] {
                queue.jobs.append { _ = await loadTable(url, language: language, source: source) }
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

    /// One block's outcome, or one table's rows, kept for the export that asked
    /// for it. The cache holds neither when a read named no version (bytes that
    /// could change unseen) or could not be read at all, and an export cannot
    /// wait for a load: it draws the document in the same turn as its
    /// preparation, so a block it cannot read must show its card, never
    /// "Loading chart…".
    private enum Prepared {
        case block(VegaLiteBlockOutcome)
        case table(Result<VegaLiteTable, VegaLiteFailure>)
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

    private static func tableKey(_ url: String, language: String, source: Source) -> NSString? {
        guard let reference = MarkdownWikiLinkRewriter.resolveFileReference(url, sourceDirectory: source.sourceDirectory) else {
            return nil
        }
        return "prepared-table\u{1}\(fileKey(reference, source: source))|\(language)" as NSString
    }

    /// The block as an image or PDF export draws it, which is in the same turn
    /// as the read: the outcome this document's reader already cached, else one
    /// read and prepared now. Whatever comes back is kept for
    /// `preparedLifetime`, because the export's draw cannot load anything.
    static func prepareForExport(code: String, source: Source) async -> VegaLiteBlockOutcome {
        let outcome = await load(code: code, source: source)
        remember(.block(outcome), for: key(code: code, source: source))
        return outcome
    }

    /// A ` ```csv src=FILE ` table's rows as an image or PDF export draws it:
    /// `prepareForExport`'s table twin, kept the same way.
    static func prepareTableForExport(url: String, language: String, source: Source) async -> Result<VegaLiteTable, VegaLiteFailure> {
        let result = await loadTable(url, language: language, source: source)
        if let key = tableKey(url, language: language, source: source) { remember(.table(result), for: key) }
        return result
    }

    /// Why a prepared table has no rows, for the block to show that card
    /// instead of "Loading table…".
    static func preparedTableFailure(url: String, language: String, source: Source) -> VegaLiteFailure? {
        guard let key = tableKey(url, language: language, source: source),
              case .table(.failure(let failure)) = preparedValue(key) else { return nil }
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
            let identity = "mermaid-chart:" + code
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
    static func revalidated(code: String, source: Source) async -> VegaLiteBlockOutcome? {
        let key = key(code: code, source: source)
        guard let entry = cache.store.object(forKey: key), !entry.files.isEmpty else { return nil }
        for (request, held) in entry.files {
            switch await readFile(request, source: source, holding: held) {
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
    /// is not there (or not readable from here) rather than failing to answer.
    private struct FetchFailure: Error {
        let failure: VegaLiteFailure
        var isGone = false
    }

    private static func prepareAndStore(code: String, source: Source) async -> VegaLiteBlockOutcome {
        let (outcome, files) = await prepare(code: code, source: source)
        // A cancelled native preparation stopped early; an engine scene ran to
        // its end, so it is kept for when the block shows again.
        let isEngineScene = if case .chart(let document) = outcome, case .scene = document.drawing { true } else { false }
        guard !Task.isCancelled || isEngineScene else { return outcome }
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

    private static func cost(_ outcome: VegaLiteBlockOutcome) -> Int {
        guard case .chart(let document) = outcome else { return 1024 }
        switch document.drawing {
        case .native(let chart):
            return max(1024, chart.layers.reduce(0) { $0 + $1.table.count * max($1.table.fields.count, 1) * 24 })
        case .scene(let scene):
            return max(1024, scene.itemCount * 160)
        }
    }

    /// The outcome, and the version of each file it read: nil when a read
    /// named none.
    private static func prepare(code: String, source: Source) async -> (VegaLiteBlockOutcome, [VegaLiteChart.DataRequest: FileVersion]?) {
        let parsed: Result<VegaLiteSpec, VegaLiteSpec.Issue> = await Task.detached(priority: .userInitiated) {
            do throws(VegaLiteSpec.Issue) { return .success(try VegaLiteSpec.parse(code)) } catch { return .failure(error) }
        }.value
        let spec: VegaLiteSpec
        switch parsed {
        case .success(let value):
            spec = value
        case .failure(.invalid(let reason)):
            return (.fallback(VegaLiteFallback(title: VegaLiteSpec.previewTitle(code), failure: .invalid(reason), source: code)), [:])
        case .failure(.outside):
            return await prepareWithEngine(code: code, source: source)
        }

        let files = await readFiles(VegaLiteChart.dataRequests(spec), source: source)
        if let failure = files.failure {
            return (.fallback(VegaLiteFallback(title: spec.title, failure: failure, source: code)), files.versions)
        }
        let versions = files.versions, tables = files.tables, tokens = files.tokens

        let named = source.namedData
        let preparation = Task.detached(priority: .userInitiated) { () -> Result<VegaLiteChartDocument, VegaLiteFailure> in
            let deadline = VegaLiteDeadline(isCancelled: { Task.isCancelled })
            do throws(VegaLiteFailure) {
                let chart = try VegaLiteChart.prepare(spec, files: [:], tables: tables, named: named, deadline: deadline)
                let identity = identity(code: code, files: tokens, named: named)
                let inputs = chart.filterParams.isEmpty
                    ? nil : VegaLiteChartDocument.Inputs(spec: spec, tables: tables, named: named, baseIdentity: identity)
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
        case .success(let document): return (.chart(document), versions)
        // Valid Vega-Lite the native renderer does not draw (an expression or data type).
        case .failure(.outside): return await prepareWithEngine(code: code, source: source)
        case .failure(let failure): return (.fallback(VegaLiteFallback(title: spec.title, failure: failure, source: code)), versions)
        }
    }

    /// A spec outside the native subset, drawn by the Vega engine: its files
    /// read as a native chart's are, inlined (`VegaEngineInput`), and drawn
    /// off the main thread. The engine starts loading while the files are read.
    /// A failure that may pass (over the time budget, the engine busy) comes
    /// back with no versions, so it is never cached.
    private static func prepareWithEngine(
        code: String, source: Source
    ) async -> (VegaLiteBlockOutcome, [VegaLiteChart.DataRequest: FileVersion]?) {
        let title = VegaLiteSpec.previewTitle(code)
        let input: VegaEngineInput
        do throws(VegaLiteFailure) {
            input = try VegaEngineInput(code: code)
        } catch {
            return (.fallback(VegaLiteFallback(title: title, failure: error, source: code)), [:])
        }
        VegaEngine.shared.warmUp()
        let files = await readFiles(input.requests, source: source)
        if let failure = files.failure {
            return (.fallback(VegaLiteFallback(title: title, failure: failure, source: code)), files.versions)
        }
        let named = source.namedData
        let spec: Result<String, VegaLiteFailure> = await Task.detached(priority: .userInitiated) {
            do throws(VegaLiteFailure) { return .success(try input.spec(tables: files.tables, named: named)) } catch { return .failure(error) }
        }.value
        let result: Result<VegaScene, VegaEngine.Failure>
        switch spec {
        case .success(let json): result = await VegaEngine.shared.render(spec: json)
        case .failure(let failure): result = .failure(VegaEngine.Failure(failure: failure))
        }
        switch result {
        case .success(var scene):
            scene.title = title
            let document = VegaLiteChartDocument(
                source: code, drawing: .scene(scene), identity: identity(code: code, files: files.tokens, named: named), inputs: nil
            )
            return (.chart(document), files.versions)
        case .failure(let failure):
            let fallback = VegaLiteFallback(title: title, failure: failure.failure, source: code)
            return (.fallback(fallback), failure.isTransient ? nil : files.versions)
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
    nonisolated private static func identity(code: String, files: [String: String], named: VegaLiteNamedData) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(code.utf8))
        for url in files.keys.sorted() {
            hasher.update(data: Data(url.utf8))
            if let token = files[url] { hasher.update(data: Data(token.utf8)) }
        }
        if !named.isEmpty { hasher.update(data: Data(digest(named).utf8)) }
        return "vega-lite:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// A stable key for the message's named data, in name order.
    nonisolated static func digest(_ named: VegaLiteNamedData) -> String {
        var hasher = SHA256()
        for name in named.sources.keys.sorted() {
            guard let source = named.sources[name] else { continue }
            hasher.update(data: Data(name.utf8))
            hasher.update(data: Data(source.language.utf8))
            hasher.update(data: Data(source.text.utf8))
        }
        for name in named.duplicates.sorted() { hasher.update(data: Data(name.utf8)) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Named inline data

    /// The named inline data of a message: a ` ```csv id=NAME ` (or `tsv`) fence at the top level
    /// makes its text the data any block in the same message reads with `"data": {"name": "NAME"}`.
    /// A fence still streaming is not data yet, one indented into a list is not read, and a name two
    /// fences share is ambiguous, so neither is read.
    nonisolated static func namedData(in document: String) -> VegaLiteNamedData {
        var data = VegaLiteNamedData()
        for fence in closedFences(in: document) {
            guard VegaLiteSubset.namedDataFenceLanguages.contains(fence.info.language), let name = fence.info["id"] else { continue }
            data.add(VegaLiteNamedSource(language: fence.info.language, text: fence.body), name: name)
        }
        return data
    }

    /// The fields a document's ` ```vega-lite ` blocks link on
    /// (`VegaLiteLinking.Columns`): what a table row or map feature tap
    /// shares. The last document's answer is kept, since every linked block
    /// of one document asks for it.
    static func linkedColumns(in document: String) -> VegaLiteLinking.Columns {
        if let linkedColumnsCache, linkedColumnsCache.document == document { return linkedColumnsCache.columns }
        let columns = VegaLiteLinking.Columns(specs: closedFences(in: document).filter { $0.info.language == "vega-lite" }.map(\.body))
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
    nonisolated private static func closedFences(in document: String) -> [(info: MarkdownFenceInfo, body: String)] {
        var fences: [(info: MarkdownFenceInfo, body: String)] = []
        let lines = document.components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            guard let opener = FenceOpener(line: line) else { continue }
            let bodyStart = index
            while index < lines.count, !opener.closes(lines[index]) { index += 1 }
            guard index < lines.count else { break }
            fences.append((opener.info, lines[bodyStart ..< index].joined(separator: "\n")))
            index += 1
        }
        return fences
    }

    /// An opening code fence of a Markdown document, as the app's parser reads one.
    private struct FenceOpener {
        let character: Character
        let count: Int
        let info: MarkdownFenceInfo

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
            self.info = MarkdownFenceInfo(info)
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
    /// so an unchanged file answers `304` and is not parsed again.
    private static func readFile(
        _ request: VegaLiteChart.DataRequest,
        source: Source,
        holding explicit: FileVersion?
    ) async -> Result<DataFile, FetchFailure> {
        guard let reference = MarkdownWikiLinkRewriter.resolveFileReference(request.url, sourceDirectory: source.sourceDirectory) else {
            return .failure(FetchFailure(failure: .outside("reads `\(request.url)`; data must be a file in the workspace")))
        }
        let file = fileKey(reference, source: source)
        func cachedFile(_ version: FileVersion) -> DataFile? { cachedTable(version, request) }
        if let answer = answers[file], ContinuousClock.now - answer.at < answerLifetime, let cached = cachedFile(answer.version) {
            // A newer version than the one held, or this version just confirmed.
            if explicit == nil || explicit != answer.version || answer.confirmedHeld { return .success(cached) }
        }
        let held = explicit ?? answers[file].flatMap { cachedFile($0.version) != nil ? $0.version : nil }
        let key = ReadKey(file: file, held: held, request: request)
        if let running = inFlight[key] { return await running.task.value }
        let id = UUID()
        let task = Task { await fetchFile(request, reference: reference, source: source, holding: held) }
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

    /// Names one file on one host for `answers`.
    private static func fileKey(_ reference: (kind: ResourceReferenceKind, path: String), source: Source) -> String {
        let identity = source.resourceAccess.identity
        return ([identity.serverID, identity.workspaceID, identity.worktreeId, identity.sessionID].map { $0 ?? "-" }
            + ["\(reference.kind)", reference.path]).joined(separator: "|")
    }

    // MARK: Table files

    /// What a ` ```csv src=FILE ` (or `tsv`) table reads: the file as the
    /// fence's language, the same read a chart of that file makes.
    private static func tableRequest(_ url: String, language: String) -> VegaLiteChart.DataRequest {
        VegaLiteChart.DataRequest(url: url, type: language, format: VegaLiteSpec.DataFormat(type: language))
    }

    /// A ` ```csv src=FILE ` table's rows, every cell as text: through the
    /// same shared read and parse as the charts beside it (`readFile`), so a
    /// table and a chart of one file read it once per version, and a file
    /// already read is asked for holding that version (`304`). The failure is
    /// the reason a chart's card would give.
    static func loadTable(_ url: String, language: String, source: Source) async -> Result<VegaLiteTable, VegaLiteFailure> {
        switch await readFile(tableRequest(url, language: language), source: source, holding: nil) {
        case .success(let file): .success(file.table)
        case .failure(let failure): .failure(failure.failure)
        }
    }

    /// The table's rows at the version last read, if they are cached: what a
    /// static reader shows at once, before it asks for the file again. An
    /// export's prepared rows answer when no version is cached yet.
    static func cachedTable(_ url: String, language: String, source: Source) -> VegaLiteTable? {
        if let reference = MarkdownWikiLinkRewriter.resolveFileReference(url, sourceDirectory: source.sourceDirectory),
           let answer = answers[fileKey(reference, source: source)],
           let table = cachedTable(answer.version, tableRequest(url, language: language))?.table {
            return table
        }
        guard let key = tableKey(url, language: language, source: source),
              case .table(.success(let table)) = preparedValue(key) else { return nil }
        return table
    }

    private static func cachedTable(_ version: FileVersion, _ request: VegaLiteChart.DataRequest) -> DataFile? {
        tables.store.object(forKey: tableKey(version, request)).map {
            DataFile(table: $0.table, size: $0.size, version: version, token: version.cacheKey)
        }
    }

    /// Asks for the file holding `held`, and parses new bytes off the main thread.
    private static func fetchFile(
        _ request: VegaLiteChart.DataRequest,
        reference: (kind: ResourceReferenceKind, path: String),
        source: Source,
        holding held: FileVersion?
    ) async -> Result<DataFile, FetchFailure> {
        let read: FileRead
        switch await fetch(request.url, reference: reference, source: source, holding: held) {
        case .success(let value): read = value
        case .failure(let failure): return .failure(failure)
        }
        let data: Data
        let version: FileVersion?
        switch read {
        case .notModified(let current):
            if let file = cachedTable(current, request) { return .success(file) }
            // Its rows were evicted while the request ran: read the bytes.
            return await fetchFile(request, reference: reference, source: source, holding: nil)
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

    private static func fetch(
        _ url: String,
        reference: (kind: ResourceReferenceKind, path: String),
        source: Source,
        holding held: FileVersion?
    ) async -> Result<FileRead, FetchFailure> {
        let name = VegaLiteTable.fileName(url)
        let access = source.resourceAccess
        do {
            switch reference.kind {
            case .workspaceFile:
                guard let fetch = access.fetchWorkspaceFile, let workspaceID = access.identity.workspaceID else {
                    return .failure(FetchFailure(failure: .unavailable("\(name) is not reachable from here")))
                }
                return .success(try await fetch(workspaceID, reference.path, held))
            case .hostFile:
                guard let fetch = access.fetchHostFile else {
                    return .failure(FetchFailure(failure: .unavailable("\(name) is not reachable from here")))
                }
                return .success(try await fetch(reference.path, held))
            }
        } catch is CancellationError {
            return .failure(FetchFailure(failure: .unavailable("cancelled")))
        } catch {
            // A key, token, or env file: the card says why instead of "could not be read".
            if let refusal = APIError.credentialFileRefusal(error) {
                return .failure(FetchFailure(failure: .unavailable(refusal), isGone: true))
            }
            return .failure(FetchFailure(
                failure: .unavailable(VegaLiteReason.fileUnreadable.text(["file": name])),
                isGone: WorkspaceWikiLinkFileLookupPolicy.isDeterministicAbsence(error)
            ))
        }
    }
}
