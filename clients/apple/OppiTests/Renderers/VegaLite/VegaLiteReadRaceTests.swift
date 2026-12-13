import Foundation
import Testing
import UIKit
@testable import Oppi

/// A data file an agent or a script rewrites in place is empty or half written
/// for the moment the write takes. A host serving that read answers with no
/// bytes, with a body shorter than the one it announced, or not at all — and
/// the block reading it showed `could not be read` for good, because nothing
/// read the file again until the note was opened again.
///
/// `VegaLiteChartLoader.fetch` asks a read that may pass once more
/// (`retryDelays`), and a block whose card a failed read left asks once more
/// after `settleDelay`: the regression is a note whose `![[data/x.csv]]` tables
/// and `data.url` charts said "could not be read" while a job rewrote that
/// folder.
@MainActor
@Suite("Data files read while they are rewritten")
struct VegaLiteReadRaceTests {
    private let spec = #"{"data": {"url": "training/weekly.csv"}, "mark": "bar", "encoding": {"x": {"field": "week", "type": "ordinal"}, "y": {"field": "km", "type": "quantitative"}}}"#

    /// A note of the reader's shape: one chart of the file, and the file embedded.
    private var note: String { "# Week\n\n```vega-lite\n\(spec)\n```\n\n![[./training/weekly.csv]]\n" }

    /// The retry waits (250 ms, 1 s) and the settle wait (2 s) pass at once: what the loader asks
    /// again is what these tests read, never how long the wait takes.
    private static let waitsPassAtOnce = LiveSourceClock(now: { .now }, sleepUntil: { _ in })

    /// `waitsPassAtOnce`, counting the waits it was asked for: a block that never asks again asks for none.
    private final class CountingClock: @unchecked Sendable {
        private let lock = NSLock()
        private var asked = 0
        var waits: Int { lock.withLock { asked } }
        var liveSourceClock: LiveSourceClock {
            LiveSourceClock(now: { .now }, sleepUntil: { [self] _ in lock.withLock { asked += 1 } })
        }
    }

    /// Passes the two waits a failed read makes before it gives up with a card (250 ms, then 1 s),
    /// each as the loader starts it.
    private func passRetryWaits(_ clock: ManualLiveSourceClock) async {
        for retry in VegaLiteChartLoader.retryDelays {
            #expect(await waitForMainActorCondition(timeout: .seconds(10)) { clock.waiterCount == 1 }, "the loader waits to read again")
            clock.advance(by: retry)
        }
    }

    /// A workspace of its own per test: the loader's caches are process-wide.
    private func source(reading file: RewrittenFile, clock: LiveSourceClock = Self.waitsPassAtOnce) -> VegaLiteChartLoader.Source {
        let access = MarkdownResourceAccess(
            identity: .init(serverID: "server-1", workspaceID: UUID().uuidString),
            fetchWorkspaceFile: { _, path, held in
                guard path == RewrittenFile.path else { throw URLError(.fileDoesNotExist) }
                return try file.read(at: path, holding: held)
            },
            liveSourceClock: clock
        )
        return VegaLiteChartLoader.Source(resourceAccess: access, sourceDirectory: "dashboards")
    }

    /// The file's embed in `note`, as the reader builds it, or nil when the note
    /// no longer embeds a table file.
    private func tableEmbed(_ source: VegaLiteChartLoader.Source) -> MarkdownDataEmbed? {
        let segments = FlatSegment.build(
            from: parseCommonMark(note),
            themeID: .dark,
            workspaceID: source.resourceAccess.identity.workspaceID,
            sourceDirectory: source.sourceDirectory
        )
        guard let last = VegaLiteChartLoader.prefetchBlocks(in: segments).last,
              case .dataTable(.file(let embed)) = last else { return nil }
        return embed
    }

    /// What the block of `embed` shows once its load settles: its grid, and the
    /// card that says the file could not be read.
    private func shown(
        _ embed: MarkdownDataEmbed,
        access: MarkdownResourceAccess
    ) async -> (grid: Bool, card: Bool) {
        let table = mounted(embed, access: access)
        defer { hideTestWindow(table.window) }
        _ = await waitForMainActorCondition(timeout: .seconds(10)) {
            !grids(table.block).isEmpty || !cards(table.block).isEmpty
        }
        return (grid: !grids(table.block).isEmpty, card: !cards(table.block).isEmpty)
    }

    /// The block of `embed` in a window, laid out and reading.
    private func mounted(
        _ embed: MarkdownDataEmbed,
        access: MarkdownResourceAccess
    ) -> (block: NativeDataTableBlockView, window: UIWindow) {
        let block = NativeDataTableBlockView()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        window.addSubview(block)
        block.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        window.makeKeyAndVisible()
        block.applyAsTable(.file(embed), access: access, categories: [], palette: ThemeID.dark.palette)
        return (block, window)
    }

    private func grids(_ block: UIView) -> [DelimitedTableRenderView] {
        timelineAllViews(in: block).compactMap { $0 as? DelimitedTableRenderView }
    }

    private func cards(_ block: UIView) -> [VegaLiteFallbackCardView] {
        timelineAllViews(in: block).compactMap { $0 as? VegaLiteFallbackCardView }
    }

    /// The regression: the read that lost the race to a rewrite is asked again,
    /// and the table draws the settled file.
    @Test func aTableReadWhileTheFileWasRewrittenDrawsTheSettledFile() async throws {
        let file = RewrittenFile(failingFirst: 1)
        let source = source(reading: file)
        let embed = try #require(tableEmbed(source), "the note embeds its table file")

        let drawn = await shown(embed, access: source.resourceAccess)
        #expect(drawn.grid, "the settled file draws its table")
        #expect(!drawn.card, "no card for a read that lost a race")
        #expect(file.reads == 2, "the read that failed was asked once more")
    }

    /// A file caught between truncate and write answers with no bytes. That is
    /// not a failure, so only the read itself can tell it is not the file.
    @Test func aTableReadWhileTheFileWasEmptyDrawsTheSettledFile() async throws {
        let file = RewrittenFile(emptyFirst: 1)
        let source = source(reading: file)
        let embed = try #require(tableEmbed(source), "the note embeds its table file")

        let drawn = await shown(embed, access: source.resourceAccess)
        #expect(drawn.grid)
        #expect(!drawn.card)
        #expect(file.reads == 2)
    }

    /// `data.url`: the chart of a file rewritten under its read draws the
    /// settled rows rather than the card.
    @Test func aChartReadWhileTheFileWasRewrittenDrawsTheSettledRows() async throws {
        let file = RewrittenFile(failingFirst: 1)
        let source = source(reading: file)

        let outcome = await VegaLiteChartLoader.load(code: spec, source: source)
        guard case .chart(let document) = outcome, let chart = document.drawing.chart else {
            Issue.record("expected the settled chart, got \(outcome)")
            return
        }
        #expect(chart.layers.first?.table.count == 2)
        #expect(file.reads == 2)
    }

    /// A file a write held open long enough to outlast the loader's few reads
    /// shows its card, and the card gives way to the settled file on its own.
    @Test func aCardForAFileThatSettlesLaterGivesWayToIt() async throws {
        let clock = ManualLiveSourceClock()
        let file = RewrittenFile(failingFirst: 3)
        let source = source(reading: file, clock: clock.liveSourceClock)
        let embed = try #require(tableEmbed(source), "the note embeds its table file")
        let table = mounted(embed, access: source.resourceAccess)
        defer { hideTestWindow(table.window) }

        await passRetryWaits(clock)
        let card = await waitForMainActorCondition(timeout: .seconds(10)) { !cards(table.block).isEmpty }
        #expect(card, "every read failed, so the block shows the card")
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { clock.waiterCount == 1 }, "the card waits to ask again")
        clock.advance(by: VegaLiteChartLoader.settleDelay)
        let drawn = await waitForMainActorCondition(timeout: .seconds(15)) { !grids(table.block).isEmpty }
        #expect(drawn, "the settled file replaces the card without the note being opened again")
        #expect(cards(table.block).isEmpty)
        #expect(file.reads == 4, "three reads and the one after the wait")
    }

    /// A file the server says is not there is not a race: its card shows at
    /// once, with no second read, then or after the wait.
    @Test func aMissingFileShowsItsCardWithoutAskingAgain() async throws {
        let clock = CountingClock()
        let file = RewrittenFile(missing: true)
        let source = source(reading: file, clock: clock.liveSourceClock)
        let embed = try #require(tableEmbed(source), "the note embeds its table file")
        let table = mounted(embed, access: source.resourceAccess)
        defer { hideTestWindow(table.window) }

        let card = await waitForMainActorCondition(timeout: .seconds(10)) { !cards(table.block).isEmpty }
        #expect(card, "the block shows the missing-file card")
        #expect(file.reads == 1, "a 404 is the answer, not a race")
        // A card that would ask again does so as soon as its wait passes, which is at once here.
        try await Task.sleep(for: .milliseconds(150))
        #expect(clock.waits == 0, "a final failure waits for nothing")
        #expect(file.reads == 1, "the card stands without another read")
    }

    /// A block reused for the same spec from another workspace while its card
    /// waits to ask again (a chat list's cell, a reader's segment) shows only
    /// that workspace's data: the first workspace's settled file never draws in
    /// it, and is not asked for again.
    @Test func aReusedChartBlockNeverDrawsTheWorkspaceItLeft() async throws {
        let clock = ManualLiveSourceClock()
        let left = RewrittenFile(failingFirst: 3)
        let other = RewrittenFile(missing: true)
        let block = NativeVegaLiteBlockView()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        defer { hideTestWindow(window) }
        window.addSubview(block)
        block.frame = CGRect(x: 0, y: 0, width: 390, height: 400)
        window.makeKeyAndVisible()

        block.applyAsChart(code: spec, source: source(reading: left, clock: clock.liveSourceClock), palette: ThemeID.dark.palette, availableWidth: 390)
        await passRetryWaits(clock)
        let card = await waitForMainActorCondition(timeout: .seconds(10)) { !cards(block).isEmpty }
        #expect(card, "every read of the first workspace's file failed, so the block shows its card")
        #expect(left.reads == 3)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { clock.waiterCount == 1 }, "the card waits to ask again")

        block.applyAsChart(code: spec, source: source(reading: other, clock: clock.liveSourceClock), palette: ThemeID.dark.palette, availableWidth: 390)
        let reused = await waitForMainActorCondition(timeout: .seconds(10)) { other.reads == 1 && !cards(block).isEmpty }
        #expect(reused, "the reused block shows the other workspace's missing-file card")
        #expect(clock.waiterCount == 0, "the reuse ended the first card's wait, so it cannot ask again")

        // Past the first card's wait, when it would have asked its file again.
        clock.advance(by: VegaLiteChartLoader.settleDelay)
        try await Task.sleep(for: .milliseconds(150))
        #expect(left.reads == 3, "the workspace the block left is not asked again")
        #expect(block.accessibilityIdentifier != "vegaLite.chart.open", "no chart of the first workspace's file")
        #expect(!cards(block).isEmpty)
    }
}

/// A data file a test rewrites in place. A read that loses the race answers the
/// way the host does while the file changes under it: a body it cannot send
/// whole (`URLError(.networkConnectionLost)`), or no bytes at all.
private final class RewrittenFile: @unchecked Sendable {
    static let path = "dashboards/training/weekly.csv"

    private let lock = NSLock()
    private var failuresLeft: Int
    private var emptiesLeft: Int
    private var readsSoFar = 0
    private let bytes = Data("week,km\n1,40\n2,52\n".utf8)
    let missing: Bool

    init(failingFirst failures: Int = 0, emptyFirst empties: Int = 0, missing: Bool = false) {
        failuresLeft = failures
        emptiesLeft = empties
        self.missing = missing
    }

    var reads: Int { lock.withLock { readsSoFar } }

    func read(at location: String, holding held: FileVersion?) throws -> FileRead {
        try lock.withLock {
            readsSoFar += 1
            if missing { throw APIError.server(status: 404, message: "File not found") }
            if failuresLeft > 0 {
                failuresLeft -= 1
                throw URLError(.networkConnectionLost)
            }
            let empty = emptiesLeft > 0
            if empty { emptiesLeft -= 1 }
            return testFileRead(empty ? Data() : bytes, at: location, holding: held)
        }
    }
}
