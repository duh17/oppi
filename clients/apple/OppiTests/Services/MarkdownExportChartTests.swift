import Foundation
import Testing
import UIKit
@testable import Oppi

/// An image or PDF export of a Markdown document draws its charts, its embedded
/// table files and its maps: the export loads every one of them through the
/// document's own reads before it captures, so a block shows its chart (or its
/// card) rather than "Loading chart…", and a map is a still instead of an empty
/// box an offscreen `MKMapView` captures as.
///
/// Serialized: the chart and map caches these prepare are process-wide.
@Suite("Markdown export charts", .serialized)
@MainActor
struct MarkdownExportChartTests {
    /// What the document's `data.url` chart reads: a fixture CSV, not real data.
    /// Read from the fake provider below, which is not on the main actor.
    nonisolated private static let runsCSV = """
    lap,pace,heart_rate
    1,5.2,142
    2,5.0,148
    3,4.8,153
    4,5.1,149
    5,5.4,144
    6,4.9,151
    """

    private static let inlineSpec = """
    {"data":{"values":[{"lap":1,"pace":5.2},{"lap":2,"pace":5.0},{"lap":3,"pace":4.8},\
    {"lap":4,"pace":5.1},{"lap":5,"pace":5.4},{"lap":6,"pace":4.9}]},"mark":"bar",\
    "encoding":{"x":{"field":"lap","type":"ordinal"},"y":{"field":"pace","type":"quantitative"}}}
    """

    private static let fileSpec = """
    {"data":{"url":"runs.csv"},"mark":"line",\
    "encoding":{"x":{"field":"lap","type":"ordinal"},"y":{"field":"pace","type":"quantitative"}}}
    """

    private static let mapFence = """
    {"type":"FeatureCollection","features":[\
    {"type":"Feature","properties":{"name":"Lake loop"},"geometry":{"type":"LineString",\
    "coordinates":[[-122.40,47.60],[-122.35,47.62],[-122.30,47.60],[-122.25,47.63]]}},\
    {"type":"Feature","properties":{"name":"Start"},"geometry":{"type":"Point","coordinates":[-122.40,47.60]}}]}
    """

    private static let mermaidFence = """
    pie title Laps
        "Fast" : 4
        "Steady" : 2
    """

    /// A document with every block an export has to prepare.
    private static var document: String {
        """
        # Run report

        Pace by lap:

        ```vega-lite
        \(inlineSpec)
        ```

        The same pace from `runs.csv`:

        ```vega-lite
        \(fileSpec)
        ```

        ```mermaid
        \(mermaidFence)
        ```

        The loop:

        ```geojson
        \(mapFence)
        ```
        """
    }

    private static let documentPath = "docs/report.md"

    /// The chart scope the export resolves for this document: the export's reads
    /// of its own directory.
    private static func source(_ access: MarkdownResourceAccess) -> VegaLiteChartLoader.Source {
        VegaLiteChartLoader.Source(resourceAccess: FileShareService.exportReads(access), sourceDirectory: "docs")
    }

    private static var mapPlan: GeoJSONViewerPlan {
        GeoJSONViewerPlan.resolved(path: "inline.geojson", text: mapFence)
    }

    /// The size an export prepares a map for: its content width, and the height a
    /// closed map block stands at.
    private static var mapSize: CGSize {
        CGSize(width: FileShareService.markdownExportContentWidth, height: NativeGeoJSONBlockView.inlineHeight)
    }

    /// Reads `runs.csv` through a fake workspace provider, recording every read.
    private final class WorkspaceReads: @unchecked Sendable {
        /// A workspace of its own per test: the loader's cache is process-wide.
        private let workspaceID = UUID().uuidString
        private let lock = NSLock()
        private var readPaths: [String] = []
        private var readsTransferringBytes = 0
        /// A read that names no version is never cached; an export still draws it.
        let withoutVersions: Bool
        /// `runs.csv` is a credential: its owner reads it, and the server refuses
        /// it to an export's read (`APIClient.excludesCredentialFiles`).
        let isCredential: Bool

        init(withoutVersions: Bool = false, isCredential: Bool = false) {
            self.withoutVersions = withoutVersions
            self.isCredential = isCredential
        }

        /// Every read's path, a revalidation's `304` included.
        var paths: [String] { lock.withLock { readPaths } }
        /// Reads answered with bytes: the first read of each file, not the
        /// `304` a chart shown again asks for.
        var bodyReads: Int { lock.withLock { readsTransferringBytes } }

        var access: MarkdownResourceAccess {
            let reads = self
            return MarkdownResourceAccess(
                identity: MarkdownResourceAccess.Identity(
                    serverID: "server-1",
                    workspaceID: workspaceID,
                    serverBaseURL: URL(string: "http://127.0.0.1:8787")
                ),
                fetchWorkspaceFile: { workspaceID, path, held in
                    guard path == "docs/runs.csv" else { throw CocoaError(.fileNoSuchFile) }
                    if reads.isCredential, APIClient.excludesCredentialFiles {
                        throw APIError.codedServer(
                            status: 403, message: "Credential file not included", code: "credential_file"
                        )
                    }
                    let data = Data(MarkdownExportChartTests.runsCSV.utf8)
                    let read = reads.withoutVersions
                        ? FileRead.modified(data, version: nil)
                        : testFileRead(data, at: "\(workspaceID)/\(path)", holding: held)
                    reads.lock.withLock {
                        reads.readPaths.append(path)
                        if case .modified = read { reads.readsTransferringBytes += 1 }
                    }
                    return read
                }
            )
        }
    }

    @Test func imageExportPreparesChartsTablesAndMapsBeforeItCaptures() async throws {
        let reads = WorkspaceReads()
        let access = reads.access
        let item = await FileShareService.render(
            .markdown(Self.document, fileName: "report.md", sourceFilePath: Self.documentPath, resourceAccess: access),
            as: .image
        )
        guard let image = Self.exportedImage(item) else {
            Issue.record("Expected an image export, got \(item)")
            return
        }
        #expect(image.size.height > 400, "The document's blocks should all draw: \(image.size)")

        // The prepared state: both charts are loaded, and the file-backed one
        // read the fixture once, through the document's own access.
        let source = Self.source(access)
        for spec in [Self.inlineSpec, Self.fileSpec] {
            guard case .chart(let chart)? = VegaLiteChartLoader.cached(code: spec, source: source) else {
                Issue.record("The export left a chart unprepared: \(spec.prefix(40))…")
                continue
            }
            let rows = chart.drawing.chart?.layers.flatMap(\.table.rows) ?? []
            #expect(!rows.isEmpty, "A prepared chart holds the rows it drew")
        }
        #expect(reads.bodyReads == 1, "The chart's file is read once, through the document's access")
        #expect(Set(reads.paths) == ["docs/runs.csv"], "And nothing else is read")
        #expect(
            GeoJSONMapSnapshot.cached(plan: Self.mapPlan, size: Self.mapSize) != nil,
            "The export prepares the map still it captures"
        )
    }

    @Test func exportViewDrawsChartsAndTheMapStillInsteadOfPlaceholders() async {
        let reads = WorkspaceReads()
        let view = await Self.preparedExportView(Self.document, access: reads.access)

        // Two `vega-lite` fences, and the Mermaid pie, which draws as a chart.
        let charts = Self.descendants(of: view, NativeVegaLiteBlockView.self)
        #expect(charts.count == 3, "One block per chart fence, got \(charts.count)")
        // A drawn chart is one element that opens full screen; a loading or failed
        // block is a status label or a card instead.
        for chart in charts {
            #expect(chart.accessibilityIdentifier == "vegaLite.chart.open", "A chart block should have drawn")
        }
        #expect(Self.descendants(of: view, VegaLiteFallbackCardView.self).isEmpty)

        let maps = Self.descendants(of: view, NativeGeoJSONBlockView.self)
        #expect(maps.count == 1)
        #expect(
            maps.first?.subviews.contains { $0.accessibilityIdentifier == "geojson.still" } == true,
            "The map block shows the still, not the live map an export cannot capture"
        )

        // Pixels: the first chart's own region is a drawing, not the block's
        // flat background with a line of status text on it.
        guard let first = charts.first, first.bounds.width > 100, first.bounds.height > 40 else {
            Issue.record("The first chart block should be laid out")
            return
        }
        let chartImage = UIGraphicsImageRenderer(size: first.bounds.size).image { ctx in
            first.layer.render(in: ctx.cgContext)
        }
        let inked = Self.inkRatio(in: chartImage, against: ThemeRuntimeState.currentPalette().ui.bgHighlight)
        #expect(inked > 0.02, "The chart region is blank: \(inked) of its pixels differ from the block's background")
    }

    @Test func fileChartWithoutAVersionStillDrawsInTheExport() async {
        // A read that names no version is never cached (its bytes could change
        // unseen), and the export cannot load it in the turn it draws: it draws
        // what preparation read.
        let reads = WorkspaceReads(withoutVersions: true)
        let access = reads.access
        await MarkdownExportPreparation.prepare(
            document: Self.document,
            resourceAccess: access,
            sourceFilePath: Self.documentPath,
            width: FileShareService.markdownExportContentWidth,
            scale: 3,
            background: .black
        )
        guard case .chart? = VegaLiteChartLoader.cached(code: Self.fileSpec, source: Self.source(access)) else {
            Issue.record("A chart read without a version should still draw in the export")
            return
        }
    }

    /// An HTML table the parser rewrites as a Markdown table, with a chart fence
    /// right below it: the export prepares the chart the export view draws, so
    /// the image shows it rather than "Loading chart…".
    @Test func chartFenceRightBelowAnHTMLTableDrawsInTheExport() async {
        let document = """
        <table><tr><th>lap</th><th>pace</th></tr><tr><td>1</td><td>5.2</td></tr></table>
        ```vega-lite
        \(Self.inlineSpec)
        ```
        """
        let view = await Self.preparedExportView(document, access: WorkspaceReads().access)
        let charts = Self.descendants(of: view, NativeVegaLiteBlockView.self)
        #expect(charts.count == 1, "The export view draws the fence as a chart")
        #expect(
            charts.allSatisfy { $0.accessibilityIdentifier == "vegaLite.chart.open" },
            "The chart preparation drew is the one the export view shows"
        )
    }

    /// A chart and a table of a credential (an agent's dashboard over a key or
    /// env file) draw for their reader, who may read any file, but an export
    /// leaves the file out: the server refuses the export's read, and each
    /// exported block is the card that says so, never the rows the reader drew.
    @Test func exportLeavesOutACredentialFileItsReaderShows() async {
        let reads = WorkspaceReads(isCredential: true)
        let access = reads.access
        let document = """
        ```vega-lite
        \(Self.fileSpec)
        ```

        ![[docs/runs.csv]]
        """
        let segments = AssistantMarkdownSegmentSource().buildSegments(.make(
            content: document,
            isStreaming: false,
            themeID: ThemeRuntimeState.currentThemeID(),
            textSelectionEnabled: false,
            resourceAccess: access,
            sourceFilePath: Self.documentPath,
            renderingMode: .staticReader
        ))
        await VegaLiteChartLoader.prefetch(blocks: VegaLiteChartLoader.prefetchBlocks(in: segments), access: access)
        let reader = VegaLiteChartLoader.Source(resourceAccess: access, sourceDirectory: "docs")
        guard case .chart? = VegaLiteChartLoader.cached(code: Self.fileSpec, source: reader) else {
            Issue.record("The reader should draw the credential's chart")
            return
        }

        let view = await Self.preparedExportView(document, access: access)
        let reasons = Self.descendants(of: view, UILabel.self)
            .filter { $0.accessibilityIdentifier == "vegaLite.card.reason" }
            .map(\.text)
        #expect(reasons == ["Credential file not included.", "Credential file not included."])
        #expect(
            !Self.descendants(of: view, NativeVegaLiteBlockView.self).contains { $0.accessibilityIdentifier == "vegaLite.chart.open" },
            "The export draws no chart from the file"
        )
        #expect(Self.descendants(of: view, DelimitedTableRenderView.self).isEmpty, "The export draws none of its rows")
        guard case .chart? = VegaLiteChartLoader.cached(code: Self.fileSpec, source: reader) else {
            Issue.record("The reader still shows the chart it drew")
            return
        }
    }

    // MARK: Helpers

    /// The view an image export of `document` captures, prepared and laid out at
    /// the export's width, in the page that holds it (returned, so it stays laid out).
    private static func preparedExportView(_ document: String, access: MarkdownResourceAccess) async -> UIView {
        await MarkdownExportPreparation.prepare(
            document: document,
            resourceAccess: access,
            sourceFilePath: documentPath,
            width: FileShareService.markdownExportContentWidth,
            scale: 3,
            background: .black
        )
        let view = FileShareService.makeMarkdownExportView(
            document,
            sourceFilePath: documentPath,
            resourceAccess: access
        )
        let host = UIView(frame: CGRect(x: 0, y: 0, width: FileShareService.markdownExportContentWidth, height: 10_000))
        view.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            view.topAnchor.constraint(equalTo: host.topAnchor),
        ])
        host.layoutIfNeeded()
        return host
    }

    /// The PNG an image export shares: the image itself, or the temporary file a
    /// document named `report.md` arrives as (`report.png`).
    private static func exportedImage(_ item: FileShareService.ShareItem) -> UIImage? {
        switch item {
        case .image(let image):
            return image
        case .file(let url):
            defer { FileShareService.cleanupTempFiles() }
            return (try? Data(contentsOf: url)).flatMap(UIImage.init(data:))
        case .pdf:
            return nil
        }
    }

    private static func descendants<T: UIView>(of view: UIView, _ type: T.Type) -> [T] {
        var found: [T] = []
        for subview in view.subviews {
            if let match = subview as? T { found.append(match) }
            found += descendants(of: subview, type)
        }
        return found
    }

    /// The share of sampled pixels that differ from `background`, which a block
    /// showing a status line on its own background barely has any of.
    private static func inkRatio(in image: UIImage, against background: UIColor) -> Double {
        guard let cgImage = image.cgImage else { return 0 }
        let width = cgImage.width, height = cgImage.height
        guard width > 4, height > 4 else { return 0 }
        let bytesPerPixel = 4
        var pixels = [UInt8](repeating: 0, count: width * height * bytesPerPixel)
        guard let context = CGContext(
            data: &pixels, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: bytesPerPixel * width,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return 0 }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard background.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return 0 }
        let tolerance: Int16 = 24
        var inked = 0, sampled = 0
        for y in stride(from: 0, to: height, by: 3) {
            for x in stride(from: 0, to: width, by: 3) {
                let offset = (y * width + x) * bytesPerPixel
                sampled += 1
                let differs = abs(Int16(pixels[offset]) - Int16(red * 255)) > tolerance
                    || abs(Int16(pixels[offset + 1]) - Int16(green * 255)) > tolerance
                    || abs(Int16(pixels[offset + 2]) - Int16(blue * 255)) > tolerance
                if differs { inked += 1 }
            }
        }
        return Double(inked) / Double(max(sampled, 1))
    }
}
