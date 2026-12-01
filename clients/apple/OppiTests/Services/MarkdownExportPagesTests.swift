import Foundation
import Testing
import UIKit
@testable import Oppi

/// A Markdown export drawn on a page: Share → Image's one image, and a render
/// preview's device-sized pages, each cut from the one laid-out view, with the
/// report of what each block drew and where (`RenderPreviewDeviceReport`).
///
/// Serialized: the chart and map caches an export prepares are process-wide.
@Suite("Markdown export pages", .serialized)
@MainActor
struct MarkdownExportPagesTests {
    /// A phone's chat column: 361 pt of content in a 393 pt page, at 2×.
    private static let phonePage = FileShareService.MarkdownExportPage(
        contentWidth: 361, scale: 2, horizontalPadding: 16, verticalPadding: 16, pageHeight: 750, maxPages: 8
    )

    nonisolated private static let runsCSV = """
    lap,pace,heart_rate
    1,5.2,142
    2,5.0,148
    3,4.8,153
    4,5.1,149
    5,5.4,144
    6,4.9,151
    """

    private static func paragraphs(_ count: Int) -> String {
        (1 ... count).map { index in
            "Paragraph \(index): the lap splits held steady through the middle of the session, "
                + "and the heart rate drifted up by a few beats in the last third, as it does on a warm day."
        }.joined(separator: "\n\n")
    }

    /// Reads `docs/runs.csv`; any other path is not there.
    private static func access() -> MarkdownResourceAccess {
        // A workspace of its own per test: the loader's cache is process-wide.
        let workspace = UUID().uuidString
        return MarkdownResourceAccess(
            identity: MarkdownResourceAccess.Identity(
                serverID: "server-1",
                workspaceID: workspace,
                serverBaseURL: URL(string: "http://127.0.0.1:8787")
            ),
            fetchWorkspaceFile: { workspaceID, path, held in
                guard path == "docs/runs.csv" else {
                    throw APIError.codedServer(status: 404, message: "File not found", code: "not_found")
                }
                return testFileRead(Data(Self.runsCSV.utf8), at: "\(workspaceID)/\(path)", holding: held)
            }
        )
    }

    private static func pages(
        _ document: String, page: FileShareService.MarkdownExportPage
    ) async -> FileShareService.MarkdownExportPages {
        await FileShareService.markdownExportPages(
            document: document,
            sourceFilePath: "docs/report.md",
            resourceAccess: access(),
            page: page,
            idiom: .phone,
            surface: .chat,
            window: 393
        )
    }

    // MARK: Pages

    @Test func aTallDocumentIsCutIntoPageSizedPNGsThatStopAtTheLimit() async throws {
        let document = "# Long run\n\n" + Self.paragraphs(40)
        var whole = Self.phonePage
        whole.pageHeight = 100_000
        whole.maxPages = 1
        let strip = try #require(await Self.pages(document, page: whole).report.pages.first).height
        let needed = Int((strip / 750).rounded(.up))
        #expect(needed >= 3, "The document should need several pages: \(strip) pt")

        let drawn = await Self.pages(document, page: Self.phonePage)
        #expect(drawn.neededPages == needed)
        #expect(drawn.pngs.count == needed)
        let heights = (0 ..< needed).map { $0 == needed - 1 ? strip - Double($0) * 750 : 750 }
        #expect(drawn.report.pages == heights.enumerated().map { .init(n: $0 + 1, width: 393, height: $1) })
        for (png, height) in zip(drawn.pngs, heights) {
            let image = try #require(UIImage(data: png)?.cgImage)
            #expect(image.width == 786)
            #expect(image.height == Int((height * 2).rounded(.up)))
        }

        // Each page is the same pixels as that stretch of the document drawn in one image.
        let reference = Self.wholeDocument(document, page: Self.phonePage)
        for (index, png) in drawn.pngs.enumerated() {
            let page = try #require(UIImage(data: png)?.cgImage)
            let differing = Self.differingShare(page, reference, rowOffset: index * 1500)
            #expect(differing < 0.001, "Page \(index + 1) differs from the document in \(differing) of its pixels")
        }

        var limited = Self.phonePage
        limited.maxPages = 2
        let stopped = await Self.pages(document, page: limited)
        #expect(stopped.pngs.count == 2)
        #expect(stopped.report.pages.map(\.n) == [1, 2])
        #expect(stopped.neededPages == needed, "It says how many pages the whole document needs")
    }

    @Test func theSharePageIsOneImageOfTheWholeDocumentUpToItsCap() async throws {
        let document = "# Run report\n\n" + Self.paragraphs(4)
        let image = await FileShareService.markdownExportImage(
            document: document, sourceFilePath: "docs/report.md", resourceAccess: Self.access()
        )
        let reference = Self.wholeDocument(document, page: .share)
        let drawn = try #require(image.cgImage)
        #expect(image.size.width == 800)
        #expect(drawn.width == reference.width && drawn.height == reference.height)
        #expect(Self.differingShare(drawn, reference, rowOffset: 0) == 0, "The Share image is the document drawn whole")

        // Past `maxImageHeight` it is cut there, padding below as above.
        let tall = await FileShareService.markdownExportImage(
            document: "# Long run\n\n" + Self.paragraphs(300), sourceFilePath: nil, resourceAccess: .empty
        )
        #expect(tall.size == CGSize(width: 800, height: FileShareService.maxImageHeight + 80))
        #expect(tall.scale == 3)
    }

    // MARK: Report

    @Test func theReportNamesEachBlocksKindOutcomeReasonRowsAndPage() async throws {
        let blocks: [String] = [
            """
            ```vega-lite
            {"data":{"values":[{"lap":1,"pace":5.2},{"lap":2,"pace":5.0},{"lap":3,"pace":4.8}]},"mark":"bar",\
            "encoding":{"x":{"field":"lap","type":"ordinal"},"y":{"field":"pace","type":"quantitative"}}}
            ```
            """,
            """
            ```vega-lite
            {"data":{"url":"runs.csv"},"transform":[{"sample":1000}],"mark":"point",\
            "encoding":{"x":{"field":"lap","type":"quantitative"},"y":{"field":"pace","type":"quantitative"}}}
            ```
            """,
            """
            ```vega-lite
            {"data":{"url":"missing.csv"},"mark":"line",\
            "encoding":{"x":{"field":"lap","type":"ordinal"},"y":{"field":"pace","type":"quantitative"}}}
            ```
            """,
            "![[docs/runs.csv]]",
            """
            ```latex
            \\sum_{i=1}^{n} \\frac{d_i}{t_i}
            ```
            """,
            """
            ```mermaid
            flowchart LR
              Warmup --> Intervals --> Cooldown
            ```
            """,
            // A Mermaid chart kind draws through the chart path, and is still a diagram.
            """
            ```mermaid
            pie title Sessions
              "Easy" : 4
              "Tempo" : 2
            ```
            """,
        ]
        // Text between the blocks, so the later ones fall on later pages.
        let document = "# Week report\n\n" + blocks.enumerated().map { index, block in
            index == 3 ? Self.paragraphs(12) + "\n\n" + block : block
        }.joined(separator: "\n\nBetween the blocks.\n\n")

        let drawn = await Self.pages(document, page: Self.phonePage)
        let report = drawn.report
        try #require(report.blocks.count == 7, "One report block per block: \(report.blocks)")
        let native = report.blocks[0], engine = report.blocks[1], card = report.blocks[2]
        let table = report.blocks[3], math = report.blocks[4], diagram = report.blocks[5], pie = report.blocks[6]

        #expect(report.blocks.map(\.kind) == [.chart, .chart, .chart, .table, .math, .diagram, .diagram])
        #expect(report.blocks.map(\.outcome) == [.native, .engine, .card, .drawn, .drawn, .drawn, .drawn])
        #expect(pie.reason == nil && pie.rows == nil, "A Mermaid chart reports as a drawn diagram: \(pie)")
        #expect(native.rows == 3 && native.reason == nil)
        #expect(engine.reason?.contains("sample") == true, "The engine chart says why it is not native: \(engine)")
        #expect(engine.rows == 6)
        #expect(card.reason?.localizedCaseInsensitiveContains("missing.csv") == true, "The card's own text: \(card)")
        #expect(table.rows == 6, "The embedded table read its six rows")
        #expect(math.reason == nil && diagram.reason == nil)

        // Where each is: the page its top falls on, and its frame in that page.
        #expect(native.page == 1)
        #expect(diagram.page > 1, "The text pushes the last blocks past the first page: \(report.blocks)")
        #expect(report.blocks.map(\.page) == report.blocks.map(\.page).sorted())
        for block in report.blocks {
            #expect(block.frame[0] == 16 && block.frame[2] == 361, "A block spans the content width: \(block)")
            #expect((0 ..< 750).contains(block.frame[1]), "A frame's top is in its page: \(block)")
            #expect(block.page <= report.pages.count)
        }
    }

    /// `protocol/render-preview.json`'s `deviceReport`, as the server's fixture
    /// builder writes it: it decodes, and encodes back to the same JSON, so a
    /// field this side drops, renames or adds shows here.
    @Test func theFixturesDeviceReportDecodesAndEncodesBackUnchanged() throws {
        struct Fixture: Decodable { let deviceReport: RenderPreviewDeviceReport }
        let data = try ProtocolFixtures.data("render-preview.json")
        let decoded = try JSONDecoder().decode(Fixture.self, from: data).deviceReport
        #expect(decoded.blocks.map(\.outcome) == [.native, .engine, .card])
        #expect(decoded.blocks.map(\.reason) == [nil, "transform sample is not in the native subset", "the card's own text"])

        let fixture = try #require(try JSONSerialization.jsonObject(with: data) as? NSDictionary)
        let original = try #require(fixture["deviceReport"] as? NSDictionary)
        let reencoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? NSDictionary
        #expect(reencoded == original, "Absent fields stay absent; nothing is added")
    }

    // MARK: Helpers

    /// `document` laid out at `page`'s content width and drawn in one image of
    /// the whole strip, padding all round: the picture every page is cut from.
    private static func wholeDocument(_ document: String, page: FileShareService.MarkdownExportPage) -> CGImage {
        let view = FileShareService.makeMarkdownExportView(
            document, sourceFilePath: "docs/report.md", resourceAccess: .empty, width: page.contentWidth
        )
        let host = UIView(frame: CGRect(x: 0, y: 0, width: page.contentWidth, height: 10_000))
        view.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            view.topAnchor.constraint(equalTo: host.topAnchor),
        ])
        host.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = page.scale
        let size = CGSize(width: page.width, height: view.bounds.height + page.verticalPadding * 2)
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            FileShareService.currentBackgroundColor.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            context.cgContext.translateBy(x: page.horizontalPadding, y: page.verticalPadding)
            view.layer.render(in: context.cgContext)
        }.cgImage!
    }

    /// The share of `page`'s pixels that differ from `reference`'s, starting
    /// `rowOffset` rows down it.
    private static func differingShare(_ page: CGImage, _ reference: CGImage, rowOffset: Int) -> Double {
        let pagePixels = rgba(page), referencePixels = rgba(reference)
        let width = page.width
        guard reference.width == width, rowOffset + page.height <= reference.height else { return 1 }
        var differing = 0
        for row in 0 ..< page.height {
            let pageRow = row * width * 4, referenceRow = (row + rowOffset) * width * 4
            for byte in stride(from: 0, to: width * 4, by: 4)
            where (0 ..< 3).contains(where: { abs(Int(pagePixels[pageRow + byte + $0]) - Int(referencePixels[referenceRow + byte + $0])) > 2 }) {
                differing += 1
            }
        }
        return Double(differing) / Double(width * page.height)
    }

    private static func rgba(_ image: CGImage) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(
            data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return pixels
    }
}
