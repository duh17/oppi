import Foundation
import Testing
import UIKit
@testable import Oppi

/// Controllable clock for `LiveSourceClock` tests: advancing virtual time expires
/// cached answers and wakes `LiveSourceRefresh` waiters without sleeping wall clock.
private final class ManualLiveSourceClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: ContinuousClock.Instant = .now
    private var waiters: [(id: UUID, due: ContinuousClock.Instant, continuation: CheckedContinuation<Void, any Error>)] = []

    var now: ContinuousClock.Instant { lock.withLock { current } }
    var waiterCount: Int { lock.withLock { waiters.count } }

    var liveSourceClock: LiveSourceClock {
        LiveSourceClock(
            now: { [self] in self.now },
            sleepUntil: { [self] due in try await self.sleepUntil(due) }
        )
    }

    func advance(by duration: Duration) {
        let ready: [CheckedContinuation<Void, any Error>] = lock.withLock {
            current += duration
            var resumed: [CheckedContinuation<Void, any Error>] = []
            waiters.removeAll { waiter in
                guard waiter.due <= current else { return false }
                resumed.append(waiter.continuation)
                return true
            }
            return resumed
        }
        for continuation in ready {
            continuation.resume()
        }
    }

    private func sleepUntil(_ due: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action { case resume, cancel, parked }
                let action: Action = lock.withLock {
                    if Task.isCancelled { return .cancel }
                    if current >= due { return .resume }
                    waiters.append((id, due, continuation))
                    return .parked
                }
                switch action {
                case .resume: continuation.resume()
                case .cancel: continuation.resume(throwing: CancellationError())
                case .parked: break
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, any Error>? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: index).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }
}

/// A server's sources as a document's reads reach them: the paths and defaults asked, the
/// answer for each (rows, with a version and a freshness), and how many were asked.
private final class TestSources: @unchecked Sendable {
    struct Asked: Equatable {
        let path: String
        let defaults: [String: String]
        let held: Bool
    }

    private let lock = NSLock()
    private var asked: [Asked] = []
    private var answers: [String: Result<String, LiveDocumentSourceError>] = [:]
    private var freshFor: TimeInterval?

    /// What `name` (`metrics/series`) answers from now on.
    func answer(_ name: String, _ body: String) { lock.withLock { answers[name] = .success(body) } }
    func refuse(_ name: String, status: Int, _ message: String) {
        lock.withLock { answers[name] = .failure(LiveDocumentSourceError(status: status, code: "refused", message: message)) }
    }

    var maxAge: TimeInterval? {
        get { lock.withLock { freshFor } }
        set { lock.withLock { freshFor = newValue } }
    }

    var reads: [Asked] { lock.withLock { asked } }

    func read(
        _ path: LiveDocumentSourcePath, _ defaults: [String: String], _ held: FileVersion?
    ) throws -> LiveDocumentSourceRead {
        let (answer, maxAge) = lock.withLock {
            asked.append(Asked(path: path.displayName, defaults: defaults, held: held != nil))
            return (answers[path.name], freshFor)
        }
        guard let answer else { throw LiveDocumentSourceError(status: 404, code: "unknown_data_source", message: "no data source \"\(path.name)\" on this server") }
        let location = path.cacheKey(defaults: defaults)
        return LiveDocumentSourceRead(read: testFileRead(Data(try answer.get().utf8), at: location, holding: held), maxAge: maxAge)
    }

    /// A document's access on a server of its own (the loader's caches are process-wide),
    /// reading its live data as `reads`.
    func access(
        _ reads: LiveDocumentReads,
        server: String = UUID().uuidString,
        clock: LiveSourceClock = .live
    ) -> MarkdownResourceAccess {
        MarkdownResourceAccess(
            identity: .init(serverID: server),
            fetchSource: { [self] path, defaults, held in try self.read(path, defaults, held) },
            liveSourceClock: clock
        ).reading(reads)
    }
}

/// A `datasource:` path reads its document's server through the loader's versioned reads: only
/// once the document's live data is loaded, with its control values as defaults, once however
/// many blocks name it, and again as its answer ages.
@MainActor
@Suite("Live document reads")
struct LiveDocumentLoaderTests {
    private static let live = LiveDocumentReads.loaded(defaults: ["range": "24h"], refreshes: true)

    private func spec(_ url: String, y: String = "host_cpu", usermeta: String = "{}") -> String {
        #"{"title": "CPU", "usermeta": \#(usermeta), "data": {"url": "\#(url)"}, "mark": "line", "encoding": {"x": {"field": "t", "type": "temporal"}, "y": {"field": "\#(y)", "type": "quantitative"}}}"#
    }

    private func rows(_ outcome: VegaLiteBlockOutcome?) -> Int? {
        guard case .chart(let document)? = outcome else { return nil }
        return document.drawing.chart?.layers.first?.table.count
    }

    private func reason(_ outcome: VegaLiteBlockOutcome) -> VegaLiteFailure? {
        guard case .fallback(let fallback) = outcome else { return nil }
        return fallback.failure
    }

    private func embed(_ path: String, kind: MarkdownDataKind = .csv) -> MarkdownDataEmbed {
        MarkdownDataEmbed(
            reference: ResourceReference(target: path, sourceServerID: nil, workspaceID: nil, sourceSessionID: nil, fileCandidatePath: path),
            kind: kind
        )
    }

    @Test func nothingReadsASourceBeforeTheDocumentsLiveDataIsLoaded() async {
        let sources = TestSources()
        sources.answer("metrics/series", "t,host_cpu\n2026-11-28T00:00:00Z,12\n")
        let gated = sources.access(.notLoaded)
        let chart = await VegaLiteChartLoader.load(code: spec("datasource:metrics/series.csv"), source: .init(resourceAccess: gated, sourceDirectory: nil))
        #expect(reason(chart) == .unavailable(VegaLiteChartLoader.notLoadedReason, isFinal: true))
        let table = await VegaLiteChartLoader.loadTable(embed("datasource:metrics/series.csv"), access: gated)
        #expect(table == .failure(.unavailable(VegaLiteChartLoader.notLoadedReason, isFinal: true)))
        let map = await VegaLiteChartLoader.loadMap(embed("datasource:metrics/series.geojson", kind: .geojson), access: gated)
        #expect(map == .failure(.unavailable(VegaLiteChartLoader.notLoadedReason, isFinal: true)))
        await VegaLiteChartLoader.prefetch(
            blocks: [.vegaLiteChart(code: spec("datasource:metrics/series.csv"), sourceDirectory: nil), .dataTable(.file(embed("datasource:metrics/series.csv")))],
            access: gated
        )
        #expect(sources.reads.isEmpty)
    }

    @Test func chartsAndATableOfOnePathReadItOnceWithTheDocumentsDefaults() async throws {
        let sources = TestSources()
        sources.answer("metrics/series", "t,host_cpu,gpu\n2026-11-28T00:00:00Z,12,3\n2026-11-28T00:05:00Z,14,4\n")
        let access = sources.access(Self.live)
        let source = VegaLiteChartLoader.Source(resourceAccess: access, sourceDirectory: "notes")
        // Both charts ask before either has an answer, and join one read; the table that
        // opens with them takes that answer.
        let cpu = Task { await VegaLiteChartLoader.load(code: spec("datasource:metrics/series.csv"), source: source) }
        let gpu = Task { await VegaLiteChartLoader.load(code: spec("datasource:metrics/series.csv", y: "gpu"), source: source) }
        #expect(rows(await cpu.value) == 2)
        #expect(rows(await gpu.value) == 2)
        #expect(try await VegaLiteChartLoader.loadTable(embed("datasource:metrics/series.csv"), access: access).get().count == 2)
        // One request: the control's value and the device's time zone travel as defaults.
        #expect(sources.reads == [
            .init(path: "metrics/series.csv", defaults: ["range": "24h", "tz": TimeZone.current.identifier], held: false),
        ])
    }

    @Test func aControlsNewValueIsAnotherReadAndTheOldAnswerIsKept() async {
        let sources = TestSources()
        sources.answer("metrics/series", "t,host_cpu\n2026-11-28T00:00:00Z,12\n")
        let server = UUID().uuidString
        let code = spec("datasource:metrics/series.csv")
        let day = VegaLiteChartLoader.Source(resourceAccess: sources.access(Self.live, server: server), sourceDirectory: nil)
        #expect(rows(await VegaLiteChartLoader.load(code: code, source: day)) == 1)

        sources.answer("metrics/series", "t,host_cpu\n2026-11-21T00:00:00Z,9\n2026-11-22T00:00:00Z,8\n")
        let week = VegaLiteChartLoader.Source(
            resourceAccess: sources.access(.loaded(defaults: ["range": "7d"], refreshes: true), server: server), sourceDirectory: nil
        )
        // Nothing drawn for these values yet, so the block loads; the day's chart is still cached.
        #expect(VegaLiteChartLoader.cached(code: code, source: week) == nil)
        #expect(rows(await VegaLiteChartLoader.load(code: code, source: week)) == 2)
        #expect(rows(VegaLiteChartLoader.cached(code: code, source: day)) == 1)
        #expect(sources.reads.map { $0.defaults["range"] } == ["24h", "7d"])
    }

    @Test func aLiveBlockAsksAgainOnlyOnceItsAnswerHasAged() async throws {
        let clock = ManualLiveSourceClock()
        let sources = TestSources()
        sources.answer("metrics/series", "t,host_cpu\n2026-11-28T00:00:00Z,12\n")
        sources.maxAge = 0.2
        let code = spec("datasource:metrics/series.csv")
        let source = VegaLiteChartLoader.Source(
            resourceAccess: sources.access(Self.live, clock: clock.liveSourceClock), sourceDirectory: nil
        )
        #expect(rows(await VegaLiteChartLoader.load(code: code, source: source)) == 1)
        let deadline = try #require(VegaLiteChartLoader.sourceRefreshDeadline(code: code, source: source))
        #expect(deadline > clock.now && deadline < clock.now + .seconds(1))

        // Still fresh: another block's ask, or this one's early, reads nothing.
        #expect(await VegaLiteChartLoader.revalidated(code: code, source: source) == nil)
        #expect(sources.reads.count == 1)

        // Aged, and unchanged: one conditional read, nothing to draw.
        clock.advance(by: .milliseconds(300))
        #expect(await VegaLiteChartLoader.revalidated(code: code, source: source) == nil)
        #expect(sources.reads.map(\.held) == [false, true])

        // Aged, and changed: the new rows. (Past the moment one answer stands for every block
        // of a document, `VegaLiteChartLoader.answerLifetime`.)
        sources.answer("metrics/series", "t,host_cpu\n2026-11-28T00:00:00Z,12\n2026-11-28T00:05:00Z,30\n")
        clock.advance(by: VegaLiteChartLoader.answerLifetime + .milliseconds(200))
        #expect(rows(await VegaLiteChartLoader.revalidated(code: code, source: source)) == 2)
        #expect(sources.reads.count == 3)
    }

    @Test func aChatReplysBlockKeepsWhatItFirstReadUnlessItIsMarkedLive() async throws {
        let clock = ManualLiveSourceClock()
        let sources = TestSources()
        sources.answer("metrics/series", "t,host_cpu\n2026-11-28T00:00:00Z,12\n")
        sources.maxAge = 0.1
        let snapshot = VegaLiteChartLoader.Source(
            resourceAccess: sources.access(.loaded(defaults: [:], refreshes: false), clock: clock.liveSourceClock),
            sourceDirectory: nil
        )
        let code = spec("datasource:metrics/series.csv?range=6h")
        let marked = spec("datasource:metrics/series.csv?range=6h", usermeta: #"{"live": true}"#)
        #expect(rows(await VegaLiteChartLoader.load(code: code, source: snapshot)) == 1)
        #expect(rows(await VegaLiteChartLoader.load(code: marked, source: snapshot)) == 1)
        // The same read, so the same rows; only the marked block has an answer to age.
        #expect(sources.reads.count == 1)
        #expect(VegaLiteChartLoader.sourceRefreshDeadline(code: code, source: snapshot) == nil)
        #expect(VegaLiteChartLoader.sourceRefreshDeadline(code: marked, source: snapshot) != nil)

        sources.answer("metrics/series", "t,host_cpu\n2026-11-28T00:00:00Z,12\n2026-11-28T00:05:00Z,30\n")
        clock.advance(by: .milliseconds(200))
        // Shown again, or asked afresh: the snapshot stands.
        #expect(await VegaLiteChartLoader.revalidated(code: code, source: snapshot, fresh: true) == nil)
        #expect(sources.reads.count == 1)
        #expect(rows(await VegaLiteChartLoader.revalidated(code: marked, source: snapshot)) == 2)
    }

    @Test func anEmbedInALiveDivAsksAgainInAChatReply() async throws {
        let clock = ManualLiveSourceClock()
        let sources = TestSources()
        sources.answer("metrics/now", "key,value\nCPU,12%\n")
        sources.maxAge = 0.1
        let snapshot = sources.access(.loaded(defaults: [:], refreshes: false), clock: clock.liveSourceClock)
        let plain = embed("datasource:metrics/now.csv")
        var live = plain
        live.isLive = true
        #expect(try await VegaLiteChartLoader.loadTable(live, access: snapshot).get().count == 1)
        #expect(VegaLiteChartLoader.sourceRefreshDeadline(plain, access: snapshot) == nil)
        #expect(VegaLiteChartLoader.sourceRefreshDeadline(live, access: snapshot) != nil)

        sources.answer("metrics/now", "key,value\nCPU,12%\nGPU,3%\n")
        clock.advance(by: VegaLiteChartLoader.answerLifetime + .milliseconds(200))
        // The plain embed keeps the rows first read; the live one asks once they have aged.
        #expect(try await VegaLiteChartLoader.loadTable(plain, access: snapshot, fresh: true).get().count == 1)
        #expect(sources.reads.count == 1)
        #expect(try await VegaLiteChartLoader.loadTable(live, access: snapshot).get().count == 2)
    }

    private func title(_ outcome: VegaLiteBlockOutcome?) -> [String?] {
        guard case .chart(let document)? = outcome, let chart = document.drawing.chart else { return [] }
        return [chart.title, chart.subtitle]
    }

    @Test func aHeadlineIsReadWithTheChartsDataAndFollowsItsRow() async throws {
        let clock = ManualLiveSourceClock()
        let sources = TestSources()
        sources.answer("metrics/series", "t,host_cpu\n2026-11-28T00:00:00Z,12\n")
        sources.answer("metrics/now", "key,value,detail\nCPU,12%,32 cores\nDisk,1.4 TB of 1.8 TB,378 GB free\n")
        sources.maxAge = 0.1
        let source = VegaLiteChartLoader.Source(
            resourceAccess: sources.access(Self.live, clock: clock.liveSourceClock), sourceDirectory: nil
        )
        let headline = { (key: String) in #"{"headline": {"url": "datasource:metrics/now.csv", "key": "\#(key)"}}"# }
        let cpu = spec("datasource:metrics/series.csv", usermeta: headline("CPU"))
        #expect(title(await VegaLiteChartLoader.load(code: cpu, source: source)) == ["12%", "CPU · 32 cores"])
        // A second chart of the same table reads nothing more; a key with no row shows a dash.
        let gone = spec("datasource:metrics/series.csv", usermeta: headline("GPU"))
        #expect(title(await VegaLiteChartLoader.load(code: gone, source: source)) == ["—", "CPU"])
        #expect(sources.reads.map(\.path) == ["metrics/series.csv", "metrics/now.csv"])

        // The row's new value is the chart's new title, with its history unchanged.
        sources.answer("metrics/now", "key,value,detail\nCPU,48%,32 cores\n")
        clock.advance(by: VegaLiteChartLoader.answerLifetime + .milliseconds(200))
        #expect(VegaLiteChartLoader.sourceRefreshDeadline(code: cpu, source: source) != nil)
        #expect(title(await VegaLiteChartLoader.revalidated(code: cpu, source: source)) == ["48%", "CPU · 32 cores"])

        // A headline the server refuses is the chart's card, like a refused data path.
        let refused = spec("datasource:metrics/series.csv", usermeta: #"{"headline": {"url": "datasource:kypu/now.csv", "key": "CPU"}}"#)
        #expect(reason(await VegaLiteChartLoader.load(code: refused, source: source)) == .unavailable("no data source \"kypu/now\" on this server", isFinal: true))
    }

    @Test func aRefusalIsTheSourcesOwnWordsAndIsNotAskedAgain() async {
        let sources = TestSources()
        sources.refuse("metrics/series", status: 422, "Sampling is off. Turn it on in Server Settings.")
        let access = sources.access(Self.live)
        let source = VegaLiteChartLoader.Source(resourceAccess: access, sourceDirectory: nil)
        let refused = await VegaLiteChartLoader.load(code: spec("datasource:metrics/series.csv"), source: source)
        #expect(reason(refused) == .unavailable("Sampling is off. Turn it on in Server Settings.", isFinal: true))
        let unknown = await VegaLiteChartLoader.loadTable(embed("datasource:kypu/weekly.csv"), access: access)
        #expect(unknown == .failure(.unavailable("no data source \"kypu/weekly\" on this server", isFinal: true)))
        // The server answered for the read itself: no retry, and no second reading beside a note.
        #expect(sources.reads.count == 2)
        // A path outside the grammar never reaches the server.
        let outside = await VegaLiteChartLoader.loadTable(embed("datasource:../../host/contents.csv"), access: access)
        guard case .failure(.invalid) = outside else {
            Issue.record("a path outside the grammar is invalid, got \(outside)")
            return
        }
        #expect(sources.reads.count == 2)
    }

    // MARK: The document's model

    @Test func loadLiveDataIsRememberedForTheRunByDocumentAndControlsStartAtTheirDefaults() throws {
        let frontMatter = try #require(LiveDocumentFrontMatter(
            "---\ncontrols:\n  range: {type: range, default: 24h, options: [1h, 24h, 7d]}\n  top: {type: pick, options: [5, 10], all: Every}\n---\n"
        ))
        let key = LiveDocumentModel.key(identity: .init(serverID: UUID().uuidString), sourceFilePath: "notes/cpu.md", document: "text")
        let model = LiveDocumentModel(frontMatter: frontMatter, refreshes: true, loadsOnOpen: false, key: key)
        var changes = 0
        model.onChange = { changes += 1 }
        #expect(model.reads == .notLoaded)
        model.loadLiveData()
        // `top` opens at "Every", which sends nothing.
        #expect(model.reads == .loaded(defaults: ["range": "24h"], refreshes: true))
        model.select("7d", for: frontMatter.controls[0])
        model.select("10", for: frontMatter.controls[1])
        model.select("10", for: frontMatter.controls[1])
        #expect(model.reads == .loaded(defaults: ["range": "7d", "top": "10"], refreshes: true))
        #expect(changes == 3)

        // The same document opened again: loaded already, and back at its defaults.
        let reopened = LiveDocumentModel(frontMatter: frontMatter, refreshes: true, loadsOnOpen: false, key: key)
        #expect(reopened.reads == .loaded(defaults: ["range": "24h"], refreshes: true))
        // Another document asks again; the server's own page never does.
        let other = LiveDocumentModel.key(identity: .init(serverID: "s"), sourceFilePath: "notes/cpu.md", document: "other text")
        #expect(LiveDocumentModel(frontMatter: nil, refreshes: false, loadsOnOpen: false, key: other).reads == .notLoaded)
        #expect(LiveDocumentModel(frontMatter: nil, refreshes: true, loadsOnOpen: true, key: nil).reads == .loaded(defaults: [:], refreshes: true))
    }

    @Test func aPickersOptionsFollowTheOtherControlsAndAValueNoLongerOfferedResets() async throws {
        let frontMatter = try #require(LiveDocumentFrontMatter("""
            ---
            controls:
              workspace: {type: pick, options: [oppi, kypu]}
              session: {type: pick, from: "datasource:usage/sessions.csv", value: id, title: name}
            ---
            """))
        let sources = TestSources()
        sources.answer("usage/sessions", "id,name\ns1,First\ns2,Second\n")
        let model = LiveDocumentModel(frontMatter: frontMatter, refreshes: true, loadsOnOpen: true, key: nil)
        let access = sources.access(.notLoaded)
        let session = frontMatter.controls[1]
        model.loadChoices(access: access.reading(model.reads))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { model.choices(of: session).count == 2 })
        // The picker's own value is not sent to its own source; the other control's is.
        #expect(sources.reads.last?.defaults["workspace"] == "oppi")
        #expect(sources.reads.last?.defaults["session"] == nil)
        // It had no value to keep, so it takes the first one offered.
        #expect(model.value(of: session) == "s1")

        // Another workspace offers other sessions: the chosen one is gone, so it resets.
        model.select("s2", for: session)
        sources.answer("usage/sessions", "id,name\ns9,Ninth\n")
        model.select("kypu", for: frontMatter.controls[0])
        model.loadChoices(access: access.reading(model.reads))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { model.value(of: session) == "s9" })
        #expect(sources.reads.last?.defaults["workspace"] == "kypu")
        #expect(model.choices(of: session) == [.init(value: "s9", title: "Ninth")])

        // Opened again at the values it first read with, it offers the source's rows now.
        sources.answer("usage/sessions", "id,name\ns3,Third\n")
        let reopened = LiveDocumentModel(frontMatter: frontMatter, refreshes: true, loadsOnOpen: true, key: nil)
        reopened.loadChoices(access: access.reading(reopened.reads))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { reopened.choices(of: session) == [.init(value: "s3", title: "Third")] })
    }

    // MARK: A document on screen

    private func row(_ markdown: String, loadsLiveData: Bool) throws -> PluginScreenRow {
        var fields: [String: JSONValue] = ["kind": .string("markdown"), "id": .string("doc"), "markdown": .string(markdown)]
        if loadsLiveData { fields["loadsLiveData"] = .bool(true) }
        return try JSONDecoder().decode(PluginScreenRow.self, from: JSONEncoder().encode(JSONValue.object(fields)))
    }

    private static let page = """
        ---
        controls:
          range: {type: range, default: 24h, options: [1h, 24h, 7d]}
        ---

        ::: {.stats}
        ![](datasource:metrics/now.csv)
        :::

        ```vega-lite
        {"name": "cpu", "data": {"url": "datasource:metrics/series.csv"}, "height": 100, "mark": "line", "encoding": {"x": {"field": "t", "type": "temporal"}, "y": {"field": "host_cpu", "type": "quantitative"}}}
        ```
        """

    private func mount(_ cell: PluginScreenMarkdownCell) -> UIWindow {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.addSubview(cell)
        window.makeKeyAndVisible()
        return window
    }

    private func views(in cell: UIView, _ identifier: String) -> [UIView] {
        timelineAllViews(in: cell).filter { $0.accessibilityIdentifier == identifier }
    }

    @Test func aDocumentReadsNothingUntilLoadLiveDataThenDrawsWithItsControlsValues() async throws {
        let sources = TestSources()
        sources.answer("metrics/series", "t,host_cpu\n2026-11-28T00:00:00Z,12\n2026-11-28T00:05:00Z,14\n")
        sources.answer("metrics/now", "key,value,detail,tone\nCPU,14%,16 cores,neutral\nDisk,950 GB,50 GB free,warning\n")
        let cell = PluginScreenMarkdownCell(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let window = mount(cell)
        defer { hideTestWindow(window) }
        cell.configure(
            try row(Self.page, loadsLiveData: false), identifier: "screen.test.doc",
            access: sources.access(.notLoaded), themeID: .dark
        )
        cell.layoutIfNeeded()

        // The bar leads with the button, each source block shows its own, and nothing is read.
        let load = try #require(views(in: cell, "document.loadLiveData").first as? UIButton)
        #expect(views(in: cell, "liveData.gate").count == 2)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(50)) { sources.reads.isEmpty })
        // The front matter is the bar, not text of the page.
        let range = try #require(views(in: cell, "document.control.range").first as? UIButton)
        #expect(range.accessibilityLabel == "Range")
        #expect(range.accessibilityValue == "24h")
        #expect(!timelineAllViews(in: cell).contains { ($0 as? UITextView)?.text.contains("controls") == true })

        load.sendActions(for: .primaryActionTriggered)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            cell.layoutIfNeeded()
            return !views(in: cell, "vegaLite.chart.open.cpu").isEmpty && !views(in: cell, "document.stats").isEmpty
        }, "the chart and the stats draw")
        #expect(views(in: cell, "liveData.gate").isEmpty)
        #expect(views(in: cell, "document.loadLiveData").isEmpty)
        #expect(Set(sources.reads.map(\.path)) == ["metrics/series.csv", "metrics/now.csv"])
        #expect(sources.reads.allSatisfy { $0.defaults["range"] == "24h" })
        let stats = try #require(views(in: cell, "document.stats").first)
        #expect(stats.subviews.map(\.accessibilityLabel) == ["CPU", "Disk"])
        #expect(stats.subviews.last?.accessibilityValue == "950 GB, warning, 50 GB free")

        // A control's new value asks every source again with it; the chart stays drawn meanwhile.
        let before = sources.reads.count
        let week = try #require(range.menu?.children.compactMap { $0 as? UIAction }.first { $0.title == "7d" })
        week.performWithSender(nil, target: nil)
        #expect(!views(in: cell, "vegaLite.chart.open.cpu").isEmpty)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { sources.reads.count >= before + 2 })
        #expect(sources.reads.suffix(2).allSatisfy { $0.defaults["range"] == "7d" })
        #expect(range.accessibilityValue == "7d")
    }

    @Test func theServersOwnPageReadsAsItOpensAndAsksAgainAsItsAnswersAge() async throws {
        let clock = ManualLiveSourceClock()
        let sources = TestSources()
        sources.answer("metrics/series", "t,host_cpu\n2026-11-28T00:00:00Z,12\n2026-11-28T00:05:00Z,14\n")
        sources.answer("metrics/now", "key,value\nCPU,14%\n")
        // Sooner than the app ever asks again, so the floor is what the test advances past.
        sources.maxAge = 1
        let cell = PluginScreenMarkdownCell(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let window = mount(cell)
        defer { hideTestWindow(window) }
        cell.configure(
            try row(Self.page, loadsLiveData: true), identifier: "screen.test.doc",
            access: sources.access(.notLoaded, clock: clock.liveSourceClock), themeID: .dark
        )
        cell.layoutIfNeeded()
        #expect(views(in: cell, "document.loadLiveData").isEmpty)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            cell.layoutIfNeeded()
            return !views(in: cell, "vegaLite.chart.open.cpu").isEmpty && clock.waiterCount == 2
        }, "the chart draws without a tap")
        let opened = sources.reads.count
        #expect(opened == 2)

        sources.answer("metrics/now", "key,value\nCPU,71%\n")
        // Before the refresh floor passes, nothing refreshes yet.
        clock.advance(by: LiveDocumentGrammar.refreshFloor - .milliseconds(100))
        await Task.yield()
        #expect(sources.reads.count == opened)

        clock.advance(by: .milliseconds(100))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            views(in: cell, "document.stats").first?.subviews.first?.accessibilityValue == "71%"
                && sources.reads.count >= opened + 2
        }, "the stats ask again once their answer has aged, and draw the new value")
        // Both blocks asked again, each holding the version it drew.
        let later = sources.reads.dropFirst(opened)
        #expect(later.allSatisfy { $0.held })
    }

    /// The chart's raster on the page (the hidden code block's toolbar icons are image views too).
    private func chartRaster(in cell: UIView) -> UIImage? {
        timelineAllViews(in: cell).compactMap { $0 as? NativeVegaLiteBlockView }.first.flatMap { block in
            timelineAllViews(in: block).compactMap { ($0 as? UIImageView)?.image }.first { $0.size.width > 200 }
        }
    }

    /// A live page's chart is one `app.chart_draw` however often its source's aged answer redraws
    /// it (`LiveSourceRefresh` → `revalidateFiles`): a page left open must not count its charts
    /// again on every refresh.
    @Test(.timeLimit(.minutes(1)))
    func aLivePagesChartCountsOneDrawAcrossItsRefreshes() async throws {
        let clock = ManualLiveSourceClock()
        let sources = TestSources()
        sources.answer("metrics/series", "t,host_cpu\n2026-11-28T00:00:00Z,12\n2026-11-28T00:05:00Z,14\n")
        sources.answer("metrics/now", "key,value\nCPU,14%\n")
        // Sooner than the app ever asks again, so the floor is what the test advances past.
        sources.maxAge = 1
        let cell = PluginScreenMarkdownCell(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let window = mount(cell)
        defer { hideTestWindow(window) }
        let page = try row(Self.page, loadsLiveData: true)
        let capture = TelemetryCapture()
        try await capture.run {
            cell.configure(
                page, identifier: "screen.test.doc",
                access: sources.access(.notLoaded, clock: clock.liveSourceClock), themeID: .dark
            )
            #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
                cell.layoutIfNeeded()
                return chartRaster(in: cell) != nil && clock.waiterCount == 2
            }, "the chart draws")
            for value in [40, 70] {
                let before = try #require(chartRaster(in: cell))
                sources.answer("metrics/series", "t,host_cpu\n2026-11-28T00:00:00Z,12\n2026-11-28T00:05:00Z,\(value)\n")
                clock.advance(by: LiveDocumentGrammar.refreshFloor)
                #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
                    cell.layoutIfNeeded()
                    return (chartRaster(in: cell).map { $0 !== before } ?? false) && clock.waiterCount == 2
                }, "the aged answer redraws the chart")
            }
        }
        let draws = capture.events(named: AppChartDraw.name).map { $0.tags ?? [:] }
        #expect(draws.map { $0["surface"] } == ["plugin"], "one draw, not one per refresh: \(draws)")
    }
}
