import Foundation
import PDFKit
import Testing
import UIKit
@testable import Oppi

/// Share → Image / PDF of a Markdown document, rendered from a synthetic
/// document in dark mode, with the artifacts and the screens a person sees them
/// on written out for review.
///
/// The document holds every block an export has to prepare: a chart with inline
/// data, a chart over a fixture CSV (a `data.url` file read through the
/// document's own access), a Mermaid diagram, an embedded table file
/// (`![[./runs.csv]]`) and a GeoJSON map.
///
/// `OPPI_TEST_ARTIFACTS` picks the folder; otherwise they go to the app's
/// Documents folder, and the log prints the path.
@Suite("Share export chart artifacts", .tags(.artifact))
@MainActor
struct ShareExportChartArtifactTests {
    /// Read from the fake provider below, which is not on the main actor.
    nonisolated private static let runsCSV = """
    lap,pace_sec,heart_rate
    1,312,142
    2,300,148
    3,288,153
    4,306,149
    5,324,144
    6,294,151
    """

    private static let document = """
    # Morning run

    Six laps around the lake. Pace stayed under the target except on lap five.

    ```vega-lite
    {"data":{"values":[{"lap":1,"pace":5.2},{"lap":2,"pace":5.0},{"lap":3,"pace":4.8},\
    {"lap":4,"pace":5.1},{"lap":5,"pace":5.4},{"lap":6,"pace":4.9}]},"title":"Pace by lap",\
    "mark":"bar","encoding":{"x":{"field":"lap","type":"ordinal"},\
    "y":{"field":"pace","type":"quantitative"}}}
    ```

    The same laps from `runs.csv`, with heart rate:

    ```vega-lite
    {"data":{"url":"runs.csv"},"title":"Heart rate","mark":"line",\
    "encoding":{"x":{"field":"lap","type":"ordinal"},\
    "y":{"field":"heart_rate","type":"quantitative"}}}
    ```

    ![[./runs.csv]]

    ```mermaid
    pie title Laps by effort
        "Easy" : 4
        "Steady" : 2
    ```

    ```geojson
    {"type":"FeatureCollection","features":[\
    {"type":"Feature","properties":{"name":"Lake loop","stroke":"#e4572e","stroke-width":4},\
    "geometry":{"type":"LineString","coordinates":[[-122.40,47.60],[-122.36,47.62],\
    [-122.31,47.61],[-122.27,47.63],[-122.22,47.60]]}},\
    {"type":"Feature","properties":{"name":"Start"},"geometry":{"type":"Point",\
    "coordinates":[-122.40,47.60]}}]}
    ```
    """

    private static let documentPath = "docs/run-report.md"

    @Test func writesTheExportedImageAndPDFWithDarkModeScreens() async throws {
        let previousTheme = ThemeRuntimeState.currentThemeID()
        ThemeRuntimeState.setThemeID(.dark)
        defer { ThemeRuntimeState.setThemeID(previousTheme) }

        let directory = try Self.artifactDirectory()
        let access = Self.access()
        let content = FileShareService.ShareableContent.markdown(
            Self.document,
            fileName: "run-report.md",
            sourceFilePath: Self.documentPath,
            resourceAccess: access
        )

        let imageItem = await FileShareService.render(content, as: .image)
        let pdfItem = await FileShareService.render(content, as: .pdf)
        guard let image = Self.exportedImage(imageItem), case .pdf(let pdf, _) = pdfItem else {
            Issue.record("Expected an image and a PDF from the export")
            return
        }
        try Self.write(image, named: "run-report-export.png", in: directory)
        try pdf.write(to: directory.appendingPathComponent("run-report-export.pdf"))

        // What the exported PNG looks like on a phone, dark mode.
        try Self.write(
            Self.screen(of: image, size: Self.phoneSize),
            named: "screen-export-png-dark.png",
            in: directory
        )
        // The PDF's first page, which is the whole document.
        let page = try #require(PDFDocument(data: pdf)?.page(at: 0), "The export's PDF has a page")
        let pageImage = page.thumbnail(of: Self.phoneSize, for: .mediaBox)
        try Self.write(
            Self.screen(of: pageImage, size: Self.phoneSize),
            named: "screen-export-pdf-dark.png",
            in: directory
        )
        // The document as its reader draws it at phone width, for comparison.
        try Self.write(
            Self.screen(of: await Self.readerPage(access: access), size: Self.phoneSize),
            named: "screen-reader-dark.png",
            in: directory
        )
        print("Artifacts: \(directory.path)")
        #expect(page.bounds(for: .mediaBox).height > 200)
        #expect(image.size.height > 400)
    }

    // MARK: Fixtures

    /// A workspace provider over the fixture CSV, with the version a real read
    /// names, so the export reads it exactly as the reader would.
    private static func access() -> MarkdownResourceAccess {
        MarkdownResourceAccess(
            identity: MarkdownResourceAccess.Identity(
                serverID: "server-1",
                workspaceID: "review-share-export",
                serverBaseURL: URL(string: "http://127.0.0.1:8787")
            ),
            fetchWorkspaceFile: { workspaceID, path, held in
                guard path == "docs/runs.csv" else { throw CocoaError(.fileNoSuchFile) }
                return fixtureRead(Data(runsCSV.utf8), at: "\(workspaceID)/\(path)", holding: held)
            }
        )
    }

    /// The read a real server answers: the bytes with a version, or `304` to a
    /// reader holding that version.
    private static func fixtureRead(_ data: Data, at location: String, holding held: FileVersion?) -> FileRead {
        let version = FileVersion(location: location, etag: "\"fixture-\(data.count)\"")
        return held == version ? .notModified(version) : .modified(data, version: version)
    }

    // MARK: Rendering

    private static let phoneSize = CGSize(width: 393, height: 852)

    /// `image` on a dark phone screen, as a viewer shows it: full width, from
    /// its top, clipped by the screen. A screenshot of the artifact, not a
    /// diagram drawn for the review.
    private static func screen(of image: UIImage, size: CGSize) -> UIImage {
        let controller = UIViewController()
        controller.view.backgroundColor = ThemeRuntimeState.currentPalette().ui.bgDark
        controller.view.clipsToBounds = true
        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleToFill
        let scale = size.width / max(image.size.width, 1)
        imageView.frame = CGRect(x: 0, y: 0, width: size.width, height: image.size.height * scale)
        controller.view.addSubview(imageView)
        return host(controller, size: size)
    }

    /// The document in the reader's own view at phone width, in export mode so
    /// it draws the same blocks an export captures, with them prepared first.
    private static func readerPage(access: MarkdownResourceAccess) async -> UIImage {
        let width = phoneSize.width
        await MarkdownExportPreparation.prepare(
            document: document,
            resourceAccess: FileShareService.exportReads(access),
            sourceFilePath: documentPath,
            width: width,
            scale: 3,
            background: ThemeRuntimeState.currentPalette().ui.bgDark
        )
        let view = AssistantMarkdownContentView()
        view.backgroundColor = ThemeRuntimeState.currentPalette().bgDark
        view.bounds = CGRect(x: 0, y: 0, width: width, height: 1)
        view.apply(configuration: .make(
            content: document,
            isStreaming: false,
            themeID: ThemeRuntimeState.currentThemeID(),
            textSelectionEnabled: false,
            resourceAccess: FileShareService.exportReads(access),
            sourceFilePath: documentPath,
            renderingMode: .export
        ))
        let hostView = UIView(frame: CGRect(x: 0, y: 0, width: width, height: 10_000))
        view.translatesAutoresizingMaskIntoConstraints = false
        hostView.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: hostView.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: hostView.trailingAnchor),
            view.topAnchor.constraint(equalTo: hostView.topAnchor),
        ])
        hostView.layoutIfNeeded()
        let height = max(view.bounds.height, 1)
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height)).image { ctx in
            ThemeRuntimeState.currentPalette().ui.bgDark.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            view.layer.render(in: ctx.cgContext)
        }
    }

    /// `controller`'s view on a dark window of `size`, as the simulator draws it.
    private static func host(_ controller: UIViewController, size: CGSize) -> UIImage {
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        return UIGraphicsImageRenderer(size: size).image { ctx in
            window.layer.render(in: ctx.cgContext)
        }
    }

    /// The PNG an image export shares: the image itself, or the temporary file a
    /// document named `run-report.md` arrives as (`run-report.png`).
    private static func exportedImage(_ item: FileShareService.ShareItem?) -> UIImage? {
        switch item {
        case .image(let image):
            return image
        case .file(let url):
            defer { FileShareService.cleanupTempFiles() }
            return (try? Data(contentsOf: url)).flatMap(UIImage.init(data:))
        case .pdf, nil:
            return nil
        }
    }

    // MARK: Artifacts

    /// Where a run wants the review images: `OPPI_TEST_ARTIFACTS` (the run passes
    /// a folder in the checkout the app is shared with), else the app's own
    /// Documents folder. The log line names whichever it used.
    private static func artifactDirectory() throws -> URL {
        let directory = ProcessInfo.processInfo.environment["OPPI_TEST_ARTIFACTS"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appending(path: "Documents/share-export-charts", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func write(_ image: UIImage, named name: String, in directory: URL) throws {
        try image.pngData()?.write(to: directory.appendingPathComponent(name))
    }
}
