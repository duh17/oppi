import Foundation
import Testing
import UIKit
@testable import Oppi

/// One sample file per format the app renders from its text
/// (`protocol/fixtures/formats/<id>/`), drawn on every surface its family has:
/// resolved from its file name, read by its family's adapter (tables and maps),
/// then a tool row's write of it, the full-screen reader, Share, and for a
/// map a document's fence of it as an export draws it. (A document's table
/// block reads its rows through the charts' table reader, not an adapter.)
///
/// Serialized: an export's map stills are process-wide. Time-limited: a map
/// still waits on MapKit's snapshotter, which can stall in a simulator.
@MainActor
@Suite("Format fixtures render", .serialized, .timeLimit(.minutes(1)))
struct FormatFixtureRenderTests {
    /// The rows a fixture must stand for: every row the viewer reads as text
    /// and renders natively or in the reader. Rows with a file renderer
    /// (images, audio, video, 3D, PDF, EPUB, binary) are left out: their pages
    /// decode downloaded bytes with the system's frameworks, with no adapter in
    /// between, and the `FileViewer*` suites drive those pages.
    static var renderedRows: [FileKindTable.Row] {
        FileKindTable.rows.filter { row in
            let format = ContentFormat(row: row)
            return format.family != .text && RendererRegistry.fileRenderer(for: format) == nil
        }
    }

    @Test func everyRenderedRowAndEveryAdapterHasAFixture() throws {
        let sampled = Set(try FormatFixture.all().map(\.format))
        for row in Self.renderedRows {
            #expect(sampled.contains(row.id), "protocol/fixtures/formats/\(row.id.rawValue)/ has no sample")
        }
        for adapter in FormatAdapters.all {
            #expect(sampled.contains(adapter.format), "\(adapter) reads \(adapter.format), which has no sample")
        }
    }

    /// One fixture per family, plus both geo paths (binary adapter and text
    /// parse): every surface and branch is still drawn, without rasterizing a
    /// map still and PDF for all six geographic samples.
    nonisolated static var renderCases: [FormatFixture] {
        get throws {
            let all = try FormatFixture.all()
            let grouped = Dictionary(grouping: all) { FileKindTable.row(for: $0.format).family }
            var chosen: [FormatFixture] = []
            for family in FormatFamily.allCases {
                guard let samples = grouped[family], let first = samples.first else { continue }
                chosen.append(first)
                if family == .geo, let other = samples.first(where: { $0.isBinary != first.isBinary }) {
                    chosen.append(other)
                }
            }
            return chosen
        }
    }

    @Test(arguments: try FormatFixtureRenderTests.renderCases)
    func fixtureRendersOnEverySurface(_ fixture: FormatFixture) async throws {
        let path = "samples/\(fixture.fileName)"

        if fixture.isBinary {
            try await expectBinaryGeoFixtureRendersOnEverySurface(fixture, path: path)
            return
        }

        let text = try #require(fixture.text, "\(fixture) is not valid UTF-8")

        // Resolve: the file's name picks its row.
        let format = ContentFormat(path: path, content: text)
        try #require(format.id == fixture.format, "\(path) resolves to \(String(describing: format.id))")
        try expectAdapts(fixture, family: format.family)

        // Inline: the expanded tool row of a write of the file.
        let row = ToolTimelineRowContentView(configuration: writeRow(path: path, text: text))
        let rowSize = fittedTimelineSize(for: row, width: 360)
        #expect(rowSize.width > 0 && rowSize.height > 0, "The tool row of \(path) has no size")
        try expectDrawsModel(in: row, fixture, family: format.family, surface: "The tool row")

        // Full screen: the reader's rendered body, never the plain-text fallback.
        let content = FullScreenCodeContent.fromText(text, filePath: path)
        if case .plainText = content { Issue.record("\(path) reads as plain text") }
        let reader = FullScreenCodeViewController(content: content)
        reader.loadViewIfNeeded()
        reader.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        reader.view.layoutIfNeeded()
        let body = try #require(reader.installedBodyViewForTesting, "The reader installed no body for \(path)")
        #expect(body.bounds.width > 0 && body.bounds.height > 0, "The reader's body for \(path) has no size")
        try expectDrawsModel(in: body, fixture, family: format.family, surface: "The reader")

        // Share: the file as Share sends it by default.
        let shareable = FileShareService.ShareableContent.fromText(text, filePath: path)
        let item = await FileShareService.render(shareable, as: FileShareService.defaultFormat(for: shareable))
        expectNotEmpty(item, path)

        // Still: a map's fence in a document, as an export draws it.
        if let kind = format.row.flatMap(MarkdownDataKind.init(row:)), case .map = kind.presentation {
            try await expectExportDrawsMap(fence: kind.rawValue, fixture)
        }
    }

    // MARK: - Binary geo fixture checks

    private func expectBinaryGeoFixtureRendersOnEverySurface(_ fixture: FormatFixture, path: String) async throws {
        // Resolve: the file's name picks its row and binary file renderer.
        let format = ContentFormat(path: path)
        try #require(format.id == fixture.format, "\(path) resolves to \(String(describing: format.id))")
        #expect(format.family == .geo)
        #expect(RendererRegistry.fileRenderer(for: format) == GeoFileRenderer.self)

        // Adapt: binary adapter decodes to drawable GeoJSON.
        let plan = GeoJSONViewerPlan.parsing(data: fixture.data, as: fixture.format)
        #expect(plan.failureReason == nil, "\(fixture): \(plan.failureReason ?? "")")
        let mapModel = GeoJSONMapModel.load(plan)
        #expect(mapModel.failureReason == nil, "\(fixture): \(mapModel.failureReason ?? "")")
        #expect(!mapModel.overlays.isEmpty || !mapModel.annotations.isEmpty, "\(fixture) has nothing to draw")

        let document = try #require(DocumentFamily(data: fixture.data, filePath: path, format: format))

        // Inline: embedded map block renders with non-empty size.
        let inlineView = try #require(document.makeInlineView(itemID: "fit-inline", reusing: nil))
        inlineView.frame = CGRect(x: 0, y: 0, width: 360, height: NativeGeoJSONBlockView.inlineHeight)
        inlineView.layoutIfNeeded()
        #expect(inlineView.bounds.width > 0 && inlineView.bounds.height > 0, "Inline view of \(path) has no size")
        let inlineMap = try #require(inlineView as? GeoJSONMapView)
        #expect(!inlineMap.isUnavailable, "Inline map of \(fixture) is unavailable")
        #expect(inlineMap.displays(plan), "Inline map shows another plan for \(fixture)")

        // Full screen: reader mounts the map without a Source toggle.
        let reader = FullScreenCodeViewController(content: .document(document))
        reader.loadViewIfNeeded()
        reader.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        reader.view.layoutIfNeeded()
        let body = try #require(reader.installedBodyViewForTesting, "The reader installed no body for \(path)")
        #expect(body.bounds.width > 0 && body.bounds.height > 0, "The reader's body for \(path) has no size")
        let fullMap = try #require(timelineFirstView(ofType: GeoJSONMapView.self, in: body))
        #expect(!fullMap.isUnavailable, "Full-screen map of \(fixture) is unavailable")
        #expect(fullMap.displays(plan), "Full-screen map shows another plan for \(fixture)")
        #expect(document.sourceContent == nil)

        // Share: raw binary file data is non-empty.
        let shareable = document.shareableContent(fileName: fixture.fileName)
        let item = await FileShareService.render(shareable, as: FileShareService.defaultFormat(for: shareable))
        expectNotEmpty(item, path)

        // Still: embedded `![[file.fit]]` draws a non-empty export still.
        try await expectExportDrawsEmbeddedMap(fixture)
    }

    private func expectExportDrawsEmbeddedMap(_ fixture: FormatFixture) async throws {
        let document = "# Sample\n\n![[\(fixture.fileName)]]\n"
        let width = FileShareService.markdownExportContentWidth
        let data = fixture.data
        let fileName = fixture.fileName
        let access = MarkdownResourceAccess(
            identity: .init(serverID: "fixture", workspaceID: "ws", serverBaseURL: URL(string: "https://oppi.invalid")),
            fetchWorkspaceFile: { _, path, _ in
                guard path == fileName || path.hasSuffix("/\(fileName)") else {
                    throw CocoaError(.fileNoSuchFile)
                }
                return .modified(data, version: nil)
            }
        )
        await MarkdownExportPreparation.prepare(
            document: document, resourceAccess: access, sourceFilePath: nil, width: width, scale: 2, background: .black
        )
        let view = FileShareService.makeMarkdownExportView(document, resourceAccess: access)
        let host = UIView(frame: CGRect(x: 0, y: 0, width: width, height: 4_000))
        view.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            view.topAnchor.constraint(equalTo: host.topAnchor),
        ])
        host.layoutIfNeeded()
        let block = try #require(timelineFirstView(ofType: NativeGeoJSONBlockView.self, in: view), "The export draws no map for \(fixture)")
        let still = block.subviews.compactMap { $0 as? UIImageView }.first { $0.accessibilityIdentifier == "geojson.still" }
        let image = try #require(still?.image, "The export's map of \(fixture) has no still")
        #expect(image.size.width > 0 && image.size.height > 0)
    }

    // MARK: - Checks

    /// A table or a map reads the sample as its family's model, with content.
    private func expectAdapts(_ fixture: FormatFixture, family: FormatFamily) throws {
        switch family {
        case .table:
            let text = try #require(fixture.text)
            let adapter = try #require(FormatAdapters.table(for: fixture.format), "No grid reads \(fixture.format)")
            let table = adapter.adapt(text)
            #expect(!table.headers.isEmpty && !table.rows.isEmpty, "\(fixture) reads as no rows")
        case .geo:
            let plan = GeoJSONViewerPlan.parsing(data: fixture.data, as: fixture.format)
            #expect(plan.failureReason == nil, "\(fixture): \(plan.failureReason ?? "")")
            let map = GeoJSONMapModel.load(plan)
            #expect(map.failureReason == nil, "\(fixture): \(map.failureReason ?? "")")
            #expect(!map.overlays.isEmpty || !map.annotations.isEmpty, "\(fixture) has nothing to draw")
        case .document, .diagram, .html, .image, .audio, .video, .model3d, .text, .binary:
            break
        }
    }

    /// A table or a map surface shows the model its adapter reads, not an
    /// unavailable state; other families have no model to compare.
    private func expectDrawsModel(
        in root: UIView, _ fixture: FormatFixture, family: FormatFamily, surface: String
    ) throws {
        switch family {
        case .table:
            let text = try #require(fixture.text)
            let grid = try #require(timelineFirstView(ofType: DelimitedTableRenderView.self, in: root), "\(surface) shows no grid for \(fixture)")
            #expect(grid.displays(.parsing(text, as: fixture.format)), "\(surface) shows other rows for \(fixture)")
        case .geo:
            let map = try #require(timelineFirstView(ofType: GeoJSONMapView.self, in: root), "\(surface) shows no map for \(fixture)")
            #expect(!map.isUnavailable, "\(surface)'s map of \(fixture) is unavailable")
            #expect(map.displays(.parsing(data: fixture.data, as: fixture.format)), "\(surface) shows another map for \(fixture)")
        case .document, .diagram, .html, .image, .audio, .video, .model3d, .text, .binary:
            break
        }
    }

    private func expectNotEmpty(_ item: FileShareService.ShareItem?, _ path: String) {
        switch item {
        case nil:
            Issue.record("Share rendered nothing for \(path)")
        case .image(let image):
            #expect(image.size.width > 0 && image.size.height > 0, "Share drew an empty image of \(path)")
        case .pdf(let data, _):
            #expect(!data.isEmpty, "Share wrote an empty PDF of \(path)")
        case .file(let url):
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            #expect(size > 0, "Share wrote an empty file for \(path)")
        }
    }

    /// The fence draws in an export as the still the export prepared, which
    /// exists only when the map read its text.
    private func expectExportDrawsMap(fence: String, _ fixture: FormatFixture) async throws {
        let text = try #require(fixture.text)
        let document = "# Sample\n\n```\(fence)\n\(text)\n```\n"
        let width = FileShareService.markdownExportContentWidth
        await MarkdownExportPreparation.prepare(
            document: document, resourceAccess: .empty, sourceFilePath: nil, width: width, scale: 2, background: .black
        )
        let view = FileShareService.makeMarkdownExportView(document)
        let host = UIView(frame: CGRect(x: 0, y: 0, width: width, height: 4_000))
        view.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            view.topAnchor.constraint(equalTo: host.topAnchor),
        ])
        host.layoutIfNeeded()
        let block = try #require(timelineFirstView(ofType: NativeGeoJSONBlockView.self, in: view), "The export draws no map for \(fixture)")
        let still = block.subviews.compactMap { $0 as? UIImageView }.first { $0.accessibilityIdentifier == "geojson.still" }
        let image = try #require(still?.image, "The export's map of \(fixture) has no still")
        #expect(image.size.width > 0 && image.size.height > 0)
    }

    private func writeRow(path: String, text: String) -> ToolTimelineRowConfiguration {
        var context = ToolPresentationBuilder.Context(
            args: ["path": .string(path), "content": .string(text)],
            expandedItemIDs: ["write"],
            fullOutput: "ok",
            isLoadingOutput: false
        )
        context.inputPresentation = ToolFileFactsFixture.writeInput
        context.outputPresentation = ToolOutputPresentation(kind: "fileContent", provenance: "requested")
        return ToolPresentationBuilder.build(
            itemID: "write", tool: "write", argsSummary: "path: \(path)", outputPreview: "",
            isError: false, isDone: true, context: context
        )
    }
}

/// One sample under `protocol/fixtures/formats/<id>/`: its folder names its
/// row, and it holds one file.
struct FormatFixture: Sendable, CustomStringConvertible, CustomTestStringConvertible {
    let format: FormatID
    let fileName: String
    let data: Data

    var isBinary: Bool {
        FormatAdapters.geo(for: format)?.isBinary == true
    }

    var text: String? {
        isBinary ? nil : String(data: data, encoding: .utf8)
    }

    var description: String { "\(format.rawValue)/\(fileName)" }
    var testDescription: String { description }

    static func all() throws -> [Self] {
        let root = try ProtocolFixtures.url("fixtures/formats")
        let files = FileManager.default
        return try files.contentsOfDirectory(atPath: root.path).filter { !$0.hasPrefix(".") }.sorted().map { id in
            let format = try #require(FormatID(rawValue: id), "fixtures/formats/\(id)/ names no format")
            let folder = root.appending(path: id, directoryHint: .isDirectory)
            let samples = try files.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }
            let fileName = try #require(samples.count == 1 ? samples.first : nil, "fixtures/formats/\(id)/ holds \(samples), not one sample")
            let data = try Data(contentsOf: folder.appending(path: fileName))
            return Self(format: format, fileName: fileName, data: data)
        }
    }
}
