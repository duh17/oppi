import Foundation
import Testing
import UIKit
@testable import Oppi

/// The reader as a live document's host: a note or file's `controls` front matter is a bar
/// pinned over the page, never text of it, and the note reads its sources only after
/// "Load live data". A chat reply opened in the reader has no front matter to read.
@MainActor
@Suite("Live documents in the reader", .serialized)
struct LiveDocumentReaderTests {
    private static let note = """
        ---
        controls:
          range: {type: range, default: 24h, options: [1h, 24h, 7d]}
        ---

        # Server load

        ```vega-lite
        {"name": "cpu", "data": {"url": "datasource:metrics/series.csv"}, "height": 100, "mark": "line", "encoding": {"x": {"field": "t", "type": "temporal"}, "y": {"field": "host_cpu", "type": "quantitative"}}}
        ```
        """

    /// What the server was asked: each read's `default.range`.
    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var ranges: [String?] = []
        func record(_ range: String?) { lock.withLock { ranges.append(range) } }
        var all: [String?] { lock.withLock { ranges } }
    }

    private func reader(_ content: String, path: String?, reads: Reads) -> (NativeFullScreenMarkdownBody, UIWindow) {
        let access = MarkdownResourceAccess(
            // A server of its own per test: the loader's caches are process-wide.
            identity: .init(serverID: UUID().uuidString),
            fetchSource: { path, defaults, held in
                reads.record(defaults["range"])
                let rows = "t,host_cpu\n2026-11-28T00:00:00Z,12\n2026-11-28T00:05:00Z,14\n"
                return LiveDocumentSourceRead(
                    read: testFileRead(Data(rows.utf8), at: path.cacheKey(defaults: defaults), holding: held), maxAge: nil
                )
            }
        )
        let body = NativeFullScreenMarkdownBody(
            content: content,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            resourceAccess: access,
            sourceFilePath: path,
            centersReadingColumn: true
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        return (body, window)
    }

    private func views(in root: UIView, _ identifier: String) -> [UIView] {
        timelineAllViews(in: root).filter { $0.accessibilityIdentifier == identifier }
    }

    private func settle(_ body: NativeFullScreenMarkdownBody, until condition: @escaping @MainActor () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10)) {
            body.layoutIfNeeded()
            return condition()
        }
    }

    @Test func aNotesControlsPinABarAndItsSourcesWaitForLoadLiveData() async throws {
        let reads = Reads()
        let (body, window) = reader(Self.note, path: "notes/\(UUID().uuidString)/load.md", reads: reads)
        defer { hideTestWindow(window) }
        await body.debugWaitForDocumentPreparationForTesting()
        #expect(await settle(body) { !self.views(in: body, "liveData.gate").isEmpty }, "the chart shows what it would read")
        let load = try #require(views(in: body, "document.loadLiveData").first as? UIButton)
        let range = try #require(views(in: body, "document.control.range").first as? UIButton)
        #expect(range.accessibilityValue == "24h")
        // The bar sits over the page, which starts under it; the front matter is not drawn.
        let bar = try #require(views(in: body, "document.controls").first)
        #expect(body.collectionView.frame.minY >= bar.frame.maxY - 0.5)
        #expect(!timelineAllViews(in: body).contains { ($0 as? UITextView)?.text.contains("controls") == true })
        #expect(reads.all.isEmpty)

        load.sendActions(for: .primaryActionTriggered)
        #expect(await settle(body) { !self.views(in: body, "vegaLite.chart.open.cpu").isEmpty }, "the chart draws once loaded")
        #expect(views(in: body, "document.loadLiveData").isEmpty)
        #expect(reads.all == ["24h"])

        // A control's new value asks again; the drawn chart stays until the new rows arrive.
        let week = try #require(range.menu?.children.compactMap { $0 as? UIAction }.first { $0.title == "7d" })
        week.performWithSender(nil, target: nil)
        #expect(await settle(body) { reads.all == ["24h", "7d"] })
        #expect(await settle(body) { !self.views(in: body, "vegaLite.chart.open.cpu").isEmpty })
        #expect(range.accessibilityValue == "7d")
    }

    @Test func aChatReplyInTheReaderHasNoBarAndAsksOnItsBlock() async throws {
        let reads = Reads()
        // No file path: a message, whose leading `---` block is its own text.
        let (body, window) = reader(Self.note, path: nil, reads: reads)
        defer { hideTestWindow(window) }
        await body.debugWaitForDocumentPreparationForTesting()
        #expect(await settle(body) { !self.views(in: body, "liveData.gate").isEmpty })
        #expect(views(in: body, "document.controls").isEmpty)
        #expect(body.collectionView.frame.minY == 0)
        let load = try #require(views(in: body, "liveData.gate.load").first as? UIButton)
        load.sendActions(for: .primaryActionTriggered)
        #expect(await settle(body) { !self.views(in: body, "vegaLite.chart.open.cpu").isEmpty })
        // No control feeds it: the source's own default applies.
        #expect(reads.all == [nil])
    }
}
