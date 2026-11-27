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

    /// A spec that points its data at a credential (a reply steered into reading
    /// `~/.aws`) shows the card with the server's reason, and draws no rows.
    @Test func aCredentialDataFileShowsTheRefusalCard() async throws {
        let access = MarkdownResourceAccess(
            identity: .init(serverID: "server-1", workspaceID: UUID().uuidString),
            fetchHostFile: { _, _ in
                throw APIError.codedServer(
                    status: 403, message: "Oppi doesn't show credential files", code: "credential_file"
                )
            }
        )
        let source = VegaLiteChartLoader.Source(resourceAccess: access, sourceDirectory: "dashboards")
        let spec = #"{"data": {"url": "~/.aws/usage.csv"}, "mark": "bar", "encoding": {"x": {"field": "week", "type": "ordinal"}, "y": {"field": "km", "type": "quantitative"}}}"#
        let outcome = await VegaLiteChartLoader.load(code: spec, source: source)
        guard case .fallback(let fallback) = outcome else {
            Issue.record("expected the refusal card, got \(String(describing: outcome))")
            return
        }
        #expect(fallback.failure == .unavailable("Oppi doesn't show credential files"))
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
