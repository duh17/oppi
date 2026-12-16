import Testing
import UIKit
@testable import Oppi

/// Behavior of the CSV/TSV and GeoJSON/TopoJSON document families through the
/// one factory: classification, the full-screen source toggle, export, and inline
/// view reuse. Per-kind parsing and rendering have their own suites.
@MainActor
@Suite("DocumentFamily")
struct DocumentFamilyTests {
    private static let csv = "date,route\n2026-09-01,Lake\n"
    private static let point = """
    {"type":"FeatureCollection","features":[{"type":"Feature","properties":{"name":"Mount Rainier"},"geometry":{"type":"Point","coordinates":[-121.7603,46.8523]}}]}
    """

    /// Every table and map row draws natively, through its family's renderer;
    /// no other row does.
    @Test func onlyTableAndMapFormatsAreDocuments() {
        for row in FileKindTable.rows {
            let path = "file.\(row.extensions[0])"
            let document = DocumentFamily(text: "a", filePath: path, format: ContentFormat(path: path))
            switch row.family {
            case .table:
                #expect(document?.renderer == TableContentRenderer.self, "\(path)")
                #expect(document?.format == row.id, "\(path)")
            case .geo:
                #expect(document?.renderer == GeoContentRenderer.self, "\(path)")
                #expect(document?.format == row.id, "\(path)")
            default:
                #expect(document == nil, "\(path)")
            }
        }
        #expect(DocumentFamily(text: "{}", filePath: "a.json", format: ContentFormat(path: "a.json", content: "{}")) == nil)
        #expect(DocumentFamily(text: "a,b", filePath: "a.txt", format: ContentFormat(path: "a.txt")) == nil)
        #expect(
            DocumentFamily(text: Self.point, filePath: nil, format: ContentFormat(kind: .geojson, path: nil))
                == .geoJSON(text: Self.point, filePath: nil, kind: .geojson)
        )
    }

    // MARK: - Full-screen reader

    @Test func tableReaderTogglesBetweenTableAndPlainSource() throws {
        let family = DocumentFamily.delimitedTable(text: Self.csv, filePath: "rides.csv")
        let controller = makeController(family)

        #expect(controller.installedBodyViewForTesting is DelimitedTableRenderView)
        #expect(controller.installedBodyViewForTesting?.accessibilityIdentifier == "full-screen.delimited-table.body")
        #expect(controller.presentationCopyTextForTesting == Self.csv)

        controller.toggleSourceForTesting()
        controller.view.layoutIfNeeded()
        guard case .plainText(let source, let path) = controller.presentationBodyContentForTesting else {
            Issue.record("Source mode should show the table text as plain text")
            return
        }
        #expect(source == Self.csv)
        #expect(path == "rides.csv")
        #expect(!(controller.installedBodyViewForTesting is DelimitedTableRenderView))

        controller.toggleSourceForTesting()
        controller.view.layoutIfNeeded()
        #expect(controller.installedBodyViewForTesting is DelimitedTableRenderView)
    }

    @Test func mapReaderTogglesBetweenMapAndJSONSource() throws {
        let family = DocumentFamily.geoJSON(text: Self.point, filePath: "rainier.geojson", kind: .geojson)
        let controller = makeController(family)

        #expect(controller.installedBodyViewForTesting is GeoJSONMapView)
        #expect(controller.installedBodyViewForTesting?.accessibilityIdentifier == "full-screen.geojson.body")

        controller.toggleSourceForTesting()
        controller.view.layoutIfNeeded()
        guard case .code(let source, let language, let path, _) = controller.presentationBodyContentForTesting else {
            Issue.record("Source mode should show the map text as JSON code")
            return
        }
        #expect(source == Self.point)
        #expect(language == "json")
        #expect(path == "rainier.geojson")
        #expect(!(controller.installedBodyViewForTesting is GeoJSONMapView))

        controller.toggleSourceForTesting()
        controller.view.layoutIfNeeded()
        #expect(controller.installedBodyViewForTesting is GeoJSONMapView)
    }

    /// A fence has no path to tell TopoJSON from GeoJSON, so the reader must
    /// take the kind the block drew with.
    @Test func topoJSONFenceOpensFullScreenAsTopoJSON() async throws {
        let topology = """
        {"type":"Topology","objects":{"peak":{"type":"Point","coordinates":[-121.7603,46.8523]}},"arcs":[]}
        """
        let host = UIViewController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let block = NativeGeoJSONBlockView()
        host.view.addSubview(block)
        block.applyAsMap(code: topology, format: .topojson, palette: ThemeRuntimeState.currentPalette())
        host.view.layoutIfNeeded()

        #expect(block.accessibilityActivate())
        let opened = await waitForTimelineCondition(timeoutMs: 1_400) { @MainActor in
            host.presentedViewController is FullScreenCodeViewController
        }
        #expect(opened)
        let reader = try #require(host.presentedViewController as? FullScreenCodeViewController)
        reader.loadViewIfNeeded()
        reader.view.layoutIfNeeded()
        let map = try #require(reader.installedBodyViewForTesting as? GeoJSONMapView)
        let plan = GeoJSONViewerPlan.parsing(topology, as: .topojson)
        #expect(plan.format == .topojson)
        #expect(plan.geoJSONData != nil)
        #expect(map.displays(plan))
        #expect(!map.isUnavailable)
    }

    @Test func toggleTitlesNameTheRenderedSide() {
        let table = DocumentFamily.delimitedTable(text: Self.csv, filePath: "rides.csv")
        let map = DocumentFamily.geoJSON(text: Self.point, filePath: nil, kind: .geojson)
        #expect(table.sourceToggleTitle(showingSource: false) == String(localized: "Source"))
        #expect(table.sourceToggleTitle(showingSource: true) == String(localized: "Table"))
        #expect(map.sourceToggleTitle(showingSource: false) == String(localized: "Source"))
        #expect(map.sourceToggleTitle(showingSource: true) == String(localized: "Rendered"))
    }

    // MARK: - Export

    @Test func readerExportsTableAsPlainTextAndMapAsJSON() throws {
        let table = makeController(.delimitedTable(text: Self.csv, filePath: "rides.csv"))
        guard case .plainText(let csvText, let csvName)? = table.shareableContentForTesting else {
            Issue.record("A table should export as plain text")
            return
        }
        #expect(csvText == Self.csv)
        #expect(csvName == "rides.csv")

        let map = makeController(.geoJSON(text: Self.point, filePath: "rainier.geojson", kind: .geojson))
        guard case .json(let mapText, let mapName)? = map.shareableContentForTesting else {
            Issue.record("A map should export as JSON")
            return
        }
        #expect(mapText == Self.point)
        #expect(mapName == "rainier.geojson")
    }

    @Test func fileExportMatchesTheReaderKindAndUsesTheFileName() throws {
        guard case .plainText(_, let csvName) = FileShareService.ShareableContent.fromText(Self.csv, filePath: "exports/rides.csv") else {
            Issue.record("CSV files should share as plain text")
            return
        }
        #expect(csvName == "rides.csv")

        for path in ["exports/park.geojson", "exports/pair.topojson"] {
            guard case .json(_, let name) = FileShareService.ShareableContent.fromText(Self.point, filePath: path) else {
                Issue.record("\(path) should share as JSON")
                continue
            }
            #expect(name == (path as NSString).lastPathComponent)
        }
    }

    // MARK: - Tool row

    @Test func toolRowMountsEachFamilyInTheRowViewportWithTheRowScrollViewOff() throws {
        let csv = "date,route\n2026-09-01,Lake\n2026-09-02,Ship\n"
        let rows: [(family: DocumentFamily, mounted: (UIView) -> UIView?)] = [
            (.delimitedTable(text: csv, filePath: "rides.csv"), { timelineFirstView(ofType: DelimitedTableRenderView.self, in: $0) }),
            (.geoJSON(text: Self.point, filePath: "rainier.geojson", kind: .geojson), { timelineFirstView(ofType: GeoJSONMapView.self, in: $0) }),
        ]
        for item in rows {
            let row = ToolTimelineRowContentView(configuration: makeTimelineToolConfiguration(
                expandedContent: .document(item.family),
                copyOutputText: item.family.text,
                toolNamePrefix: "read",
                isExpanded: true,
                isDone: true
            ))
            _ = fittedTimelineSize(for: row, width: 360)

            let viewport = try #require(expandedViewportConstraint(in: row))
            #expect(viewport.isActive, "\(item.family.kindName) needs an active viewport pin")
            #expect(viewport.priority == .required)
            #expect(item.mounted(row) != nil, "\(item.family.kindName) should mount its view")
            #expect(!row.expandedScrollView.isScrollEnabled, "\(item.family.kindName) scrolls itself; the row's scroll view stays off")
            #expect(row.expandedTapCopyGestureEnabledForTesting, "\(item.family.kindName) keeps tap interception for full-screen activation")
        }
    }

    private func expandedViewportConstraint(in row: ToolTimelineRowContentView) -> NSLayoutConstraint? {
        Mirror(reflecting: row).children.first { $0.label == "expandedViewportHeightConstraint" }?.value as? NSLayoutConstraint
    }

    private func makeController(_ family: DocumentFamily) -> FullScreenCodeViewController {
        let controller = FullScreenCodeViewController(content: .document(family))
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        return controller
    }
}
