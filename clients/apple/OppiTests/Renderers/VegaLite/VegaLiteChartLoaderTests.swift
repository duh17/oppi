import Foundation
import Testing
@testable import Oppi

/// A chart over a data file that changes after it was drawn (a note a
/// schedule refreshes every night) draws the new rows when it is shown again.
/// It asks for the file holding the version it drew: the same version answers
/// `304` and nothing is read or drawn again; a file that cannot be reached
/// keeps the chart, and one the server says is gone shows the card that says so.
@MainActor
@Suite("Vega-Lite chart loader freshness")
struct VegaLiteChartLoaderTests {
    private let spec = #"{"data": {"url": "training/weekly.csv"}, "mark": "bar", "encoding": {"x": {"field": "week", "type": "ordinal"}, "y": {"field": "km", "type": "quantitative"}}}"#

    /// A workspace of its own per test: the loader's cache is process-wide.
    private func source(reading file: TestServedFile) -> VegaLiteChartLoader.Source {
        let access = MarkdownResourceAccess(
            identity: .init(serverID: "server-1", workspaceID: UUID().uuidString),
            fetchWorkspaceFile: { _, path, held in
                guard path == "dashboards/training/weekly.csv" else { throw URLError(.fileDoesNotExist) }
                return try file.read(at: path, holding: held)
            }
        )
        return VegaLiteChartLoader.Source(resourceAccess: access, sourceDirectory: "dashboards")
    }

    /// A note's blocks as the reader builds them, from the note's folder.
    private func segments(_ note: String, _ source: VegaLiteChartLoader.Source) -> [FlatSegment] {
        FlatSegment.build(
            from: parseCommonMark(note),
            themeID: .dark,
            workspaceID: source.resourceAccess.identity.workspaceID,
            sourceDirectory: source.sourceDirectory
        )
    }

    private func chart(_ outcome: VegaLiteBlockOutcome?) -> VegaLiteChartDocument? {
        guard case .chart(let document)? = outcome else { return nil }
        return document
    }

    private func rows(_ outcome: VegaLiteBlockOutcome?) -> Int? {
        chart(outcome)?.drawing.chart?.layers.first?.table.count
    }

    @Test func anEditedDataFileDrawsItsNewRowsWhenShownAgain() async throws {
        let file = TestServedFile(Data("week,km\n1,40\n2,52\n".utf8))
        let source = source(reading: file)
        let first = try #require(chart(await VegaLiteChartLoader.load(code: spec, source: source)))
        #expect(first.drawing.chart?.layers.first?.table.count == 2)

        file.data = Data("week,km\n1,40\n2,52\n3,61\n".utf8)
        // First paint still shows the chart it has; revalidation reads the new version.
        #expect(rows(VegaLiteChartLoader.cached(code: spec, source: source)) == 2)
        let fresh = try #require(chart(await VegaLiteChartLoader.revalidated(code: spec, source: source)))
        #expect(fresh.drawing.chart?.layers.first?.table.count == 3)
        #expect(fresh.identity != first.identity, "a new identity, so no render cache shows the old raster")
        #expect(rows(VegaLiteChartLoader.cached(code: spec, source: source)) == 3)
    }

    @Test func aNotesPrefetchPreparesEveryBlockAndCountsThem() async throws {
        let file = TestServedFile(Data("week,km\n1,40\n2,52\n".utf8))
        let source = source(reading: file)
        let line = #"{"data": {"url": "training/weekly.csv"}, "mark": "line", "encoding": {"x": {"field": "week", "type": "ordinal"}, "y": {"field": "km", "type": "quantitative"}}}"#
        // The table embeds the file the charts read, from the note's folder.
        let note = "# Week\n\n```vega-lite\n\(spec)\n```\n\nProse.\n\n```vega-lite\n\(line)\n```\n\n![[./training/weekly.csv]]\n"
        let blocks = VegaLiteChartLoader.prefetchBlocks(in: segments(note, source))
        var heard: [[Int]] = []
        await VegaLiteChartLoader.prefetch(blocks: blocks, access: source.resourceAccess) { ready, total in heard.append([ready, total]) }

        #expect(heard.first == [0, 3], "two charts and a table, none ready yet")
        #expect(heard.last == [3, 3])
        #expect(heard.map { $0[0] } == heard.map { $0[0] }.sorted(), "the count only grows")
        #expect(rows(VegaLiteChartLoader.cached(code: spec, source: source)) == 2, "a block reached later draws from the cache")
        #expect(rows(VegaLiteChartLoader.cached(code: line, source: source)) == 2)
        guard case .dataTable(.file(let table))? = blocks.last else {
            Issue.record("the embedded table is a block to read ahead: \(blocks)")
            return
        }
        #expect(VegaLiteChartLoader.cachedTable(table, access: source.resourceAccess)?.count == 2)
    }

    /// Each preparation is one load event: how it drew, or why its card shows. A cached
    /// chart is not prepared again and records nothing.
    @Test func eachPreparationRecordsHowItDrewOrWhyItFellBack() async throws {
        let file = TestServedFile(Data("week,km\n1,40\n2,52\n".utf8))
        let drawn = source(reading: file)
        let missing = source(reading: TestServedFile(nil))
        let capture = TelemetryCapture()
        await capture.run {
            _ = await VegaLiteChartLoader.load(code: spec, source: drawn)
            _ = await VegaLiteChartLoader.load(code: spec, source: drawn)
            _ = await VegaLiteChartLoader.load(code: spec, source: missing)
            _ = await VegaLiteChartLoader.load(code: #"{"mark": "bar", "data": "#, source: drawn)
        }

        let loads = capture.events(named: AppChartLoad.name).map { $0.tags ?? [:] }
        #expect(loads == [
            ["result": "native"],
            ["result": "fallback", "reason": "file_unavailable"],
            ["result": "fallback", "reason": "invalid_content"],
        ])
    }

    @Test func theSameVersionAnswers304AndDrawsNothingAgain() async throws {
        let file = TestServedFile(Data("week,km\n1,40\n2,52\n".utf8))
        let source = source(reading: file)
        _ = try #require(chart(await VegaLiteChartLoader.load(code: spec, source: source)))
        #expect(file.bodyReads == 1)

        #expect(await VegaLiteChartLoader.revalidated(code: spec, source: source) == nil)
        #expect(file.notModifiedReads == 1, "asked holding the version it drew")
        #expect(file.bodyReads == 1, "nothing read again")
    }

    @Test func aDataFileThatCannotBeReachedNowKeepsTheChart() async throws {
        let file = TestServedFile(Data("week,km\n1,40\n2,52\n".utf8))
        let source = source(reading: file)
        _ = try #require(chart(await VegaLiteChartLoader.load(code: spec, source: source)))

        file.unreachable = true
        #expect(await VegaLiteChartLoader.revalidated(code: spec, source: source) == nil)
        #expect(rows(VegaLiteChartLoader.cached(code: spec, source: source)) == 2)
    }

    @Test func aDeletedDataFileShowsTheMissingFileCard() async throws {
        let file = TestServedFile(Data("week,km\n1,40\n2,52\n".utf8))
        let source = source(reading: file)
        _ = try #require(chart(await VegaLiteChartLoader.load(code: spec, source: source)))

        file.data = nil
        let outcome = await VegaLiteChartLoader.revalidated(code: spec, source: source)
        guard case .fallback(let fallback)? = outcome, case .unavailable = fallback.failure else {
            Issue.record("expected the missing-file card, got \(String(describing: outcome))")
            return
        }
        #expect(VegaLiteChartLoader.cached(code: spec, source: source) == nil, "the old rows are not shown again")
    }

    @Test func dataReadWithoutAVersionIsNeverCached() async throws {
        let access = MarkdownResourceAccess(
            identity: .init(serverID: "server-1", workspaceID: UUID().uuidString),
            fetchWorkspaceFile: { _, _, _ in .modified(Data("week,km\n1,40\n".utf8), version: nil) }
        )
        let source = VegaLiteChartLoader.Source(resourceAccess: access, sourceDirectory: "dashboards")
        _ = try #require(chart(await VegaLiteChartLoader.load(code: spec, source: source)))
        #expect(VegaLiteChartLoader.cached(code: spec, source: source) == nil)
    }

    /// A dashboard's charts share their files: three charts over one file opening
    /// together read it once, and showing them again asks about it once.
    @Test func chartsSharingAFileReadItOnce() async throws {
        let file = TestServedFile(Data("week,km,hours\n1,40,3\n2,52,4\n".utf8))
        let source = source(reading: file)
        let specs = ["km", "hours", "week"].map { field in
            #"{"data": {"url": "training/weekly.csv"}, "mark": "bar", "encoding": {"x": {"field": "week", "type": "ordinal"}, "y": {"field": "\#(field)", "type": "quantitative"}}}"#
        }
        // Main-actor tasks, as the blocks of one document start their loads.
        let loads = specs.map { spec in Task { await VegaLiteChartLoader.load(code: spec, source: source) } }
        for load in loads { #expect(rows(await load.value) == 2) }
        #expect(file.bodyReads == 1, "one read for three charts")
        #expect(file.notModifiedReads == 0)

        let checks = specs.map { spec in Task { await VegaLiteChartLoader.revalidated(code: spec, source: source) } }
        for check in checks { #expect(await check.value == nil, "nothing changed") }
        #expect(file.notModifiedReads == 1, "one 304 for three charts shown again")
        #expect(file.bodyReads == 1)
    }
}

/// A workspace note's bare wiki embed reads from the workspace root, as Obsidian reads a vault
/// link, while a `data.url` in the same note reads from the note's folder. The loader asks for
/// the note's folder once when the root has no such file, so the two forms an agent writes
/// alike draw the same file.
@MainActor
@Suite("Vega-Lite embed beside the note")
struct VegaLiteNoteFolderEmbedTests {
    /// The workspace paths one access was asked for, in order.
    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var served: [String] = []
        var paths: [String] { lock.withLock { served } }
        func note(_ path: String) { lock.withLock { served.append(path) } }
    }

    private func access(serving files: [String: Data], reads: Reads) -> MarkdownResourceAccess {
        MarkdownResourceAccess(
            identity: .init(serverID: "server-1", workspaceID: UUID().uuidString),
            fetchWorkspaceFile: { _, path, held in
                reads.note(path)
                guard let data = files[path] else { throw APIError.server(status: 404, message: "File not found") }
                return testFileRead(data, at: path, holding: held)
            }
        )
    }

    /// The file `note` embeds, as the reader builds it from `note`'s folder.
    private func embed(in note: String, sourceDirectory: String?) -> MarkdownDataEmbed? {
        let blocks = FlatSegment.build(
            from: parseCommonMark(note),
            themeID: .dark,
            workspaceID: "w1",
            sourceDirectory: sourceDirectory
        )
        for block in blocks {
            switch block {
            case .dataTable(.file(let embed)), .geoJSONMap(.file(let embed)): return embed
            default: continue
            }
        }
        return nil
    }

    @Test func aBareEmbedTheRootHasNoFileForDrawsTheFileBesideTheNote() async throws {
        let laps = Data("lap,pace\n1,4.9\n2,4.7\n".utf8)
        let embed = try #require(embed(in: "![[data/x.csv]]\n", sourceDirectory: "notes/sub"))
        #expect(embed.noteFolderPath == "notes/sub/data/x.csv", "the note's folder is the other reading")
        let reads = Reads()
        let access = access(serving: ["notes/sub/data/x.csv": laps], reads: reads)

        switch await VegaLiteChartLoader.loadTable(embed, access: access) {
        case .success(let table): #expect(table.count == 2)
        case .failure(let failure): Issue.record("expected rows, got \(failure)")
        }
        #expect(reads.paths == ["data/x.csv", "notes/sub/data/x.csv"], "the root first, then the note once")
    }

    @Test func aBareMapEmbedTheRootHasNoFileForDrawsTheFileBesideTheNote() async throws {
        let route = Data(#"{"type":"FeatureCollection","features":[]}"#.utf8)
        let embed = try #require(embed(in: "![[route.geojson]]\n", sourceDirectory: "notes/sub"))
        let reads = Reads()
        let access = access(serving: ["notes/sub/route.geojson": route], reads: reads)

        switch await VegaLiteChartLoader.loadMap(embed, access: access) {
        case .success(let data): #expect(String(decoding: data, as: UTF8.self).contains("FeatureCollection"))
        case .failure(let failure): Issue.record("expected the map's bytes, got \(failure)")
        }
        #expect(reads.paths == ["route.geojson", "notes/sub/route.geojson"])
    }

    @Test func aRootFileWinsWhenTheNoteHasACopyToo() async throws {
        let root = Data("lap,pace\n1,4.9\n2,4.7\n".utf8)
        let beside = Data("lap,pace\n1,4.9\n2,4.7\n3,4.5\n".utf8)
        let embed = try #require(embed(in: "![[data/x.csv]]\n", sourceDirectory: "notes/sub"))
        let reads = Reads()
        let access = access(serving: ["data/x.csv": root, "notes/sub/data/x.csv": beside], reads: reads)

        switch await VegaLiteChartLoader.loadTable(embed, access: access) {
        case .success(let table): #expect(table.count == 2, "the root's rows, not the note's three")
        case .failure(let failure): Issue.record("expected rows, got \(failure)")
        }
        #expect(reads.paths == ["data/x.csv"], "the note's copy is not read at all")
    }

    /// Each read is one file-read event of its kind: whether the note's folder was read after
    /// the root had none, and whether that found the file.
    @Test func eachReadRecordsItsKindOutcomeAndWhetherTheNotesFolderAnswered() async throws {
        let route = Data(#"{"type":"FeatureCollection","features":[]}"#.utf8)
        let map = try #require(embed(in: "![[route.geojson]]\n", sourceDirectory: "notes/sub"))
        let table = try #require(embed(in: "![[data/x.csv]]\n", sourceDirectory: "notes/sub"))
        let access = access(serving: ["notes/sub/route.geojson": route], reads: Reads())
        let capture = TelemetryCapture()
        await capture.run {
            _ = await VegaLiteChartLoader.loadMap(map, access: access)
            _ = await VegaLiteChartLoader.loadTable(table, access: access)
        }

        let reads = capture.events(named: AppEmbedFileRead.name)
        #expect(reads.map { $0.tags ?? [:] } == [
            ["embed_kind": "map", "status": "ok"],
            ["embed_kind": "data", "status": "error", "reason": "not_found"],
        ])
        #expect(reads.map { $0.fields["note_folder"] } == [1, 1])
        #expect(reads.map { $0.fields["retries"] } == [0, 0])
    }

    @Test func aFileInNeitherPlaceShowsTheCardAfterTwoReads() async throws {
        let embed = try #require(embed(in: "![[data/x.csv]]\n", sourceDirectory: "notes/sub"))
        let reads = Reads()
        let access = access(serving: [:], reads: reads)

        switch await VegaLiteChartLoader.loadTable(embed, access: access) {
        case .success: Issue.record("expected the card")
        case .failure(let failure): #expect(failure == .unavailable("x.csv could not be read", isFinal: true))
        }
        #expect(reads.paths == ["data/x.csv", "notes/sub/data/x.csv"], "the root, then the note once: no third read")
    }

    @Test func onlyABareWikiPathInAWorkspaceNoteHasASecondReading() throws {
        // `./` names the note's folder, so there is no second reading to try.
        #expect(try #require(embed(in: "![[./data/x.csv]]\n", sourceDirectory: "notes/sub")).noteFolderPath == nil)
        // A Markdown embed already reads from the note's folder.
        #expect(try #require(embed(in: "![](data/x.csv)\n", sourceDirectory: "notes/sub")).noteFolderPath == nil)
        // A host note reads every relative path from its own folder.
        #expect(try #require(embed(in: "![[data/x.csv]]\n", sourceDirectory: "~/notes")).noteFolderPath == nil)
        // A note at the workspace root has one reading.
        #expect(try #require(embed(in: "![[data/x.csv]]\n", sourceDirectory: nil)).noteFolderPath == nil)
    }
}
