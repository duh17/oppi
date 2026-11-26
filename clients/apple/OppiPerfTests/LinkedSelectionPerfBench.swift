import Foundation
import MapKit
import Testing
import UIKit
@testable import Oppi

/// A scrub's frame in a document whose charts, table and map share one
/// selection (view grammar §3), in a chat message: each frame sets the
/// selection in the message's store, as a scrub on a chart does, and lays the
/// message out. Every block then finds the rows the selection holds through
/// its sorted index (`VegaLiteLinkedRows`, built on the first frame): follower
/// charts redraw their cursor layers from those rows only, the table
/// highlights and reveals its row, the map moves its dot. So a frame costs
/// the same at row 10 and row 9,990.
///
/// Output format: METRIC name=number (microseconds)
@Suite("LinkedSelectionPerfBench", .tags(.perf), .serialized)
@MainActor
struct LinkedSelectionPerfBench {
    private static let width: CGFloat = 393
    private static let tableRows = 5_000
    private static let vertices = 10_000
    private static let chartRows = 10_000

    /// A ` ```csv select=scrub ` table: km, lap, hr.
    private static let table: String = {
        let rows = (0 ..< tableRows).map { row in
            String(format: "%.3f,%d,%d", Double(row) * 0.006, row / 170 + 1, 120 + row % 50)
        }.joined(separator: "\n")
        return "```csv select=scrub\nkm,lap,hr\n\(rows)\n```"
    }()

    /// A ` ```geojson select=scrub ` route with km per vertex.
    private static let route: String = {
        let coordinates = (0 ..< vertices).map { i in
            String(format: "[%.6f,%.6f]", -122.1 - Double(i) * 0.00002, 47.66 + sin(Double(i) / 400) * 0.01)
        }.joined(separator: ",")
        let km = (0 ..< vertices).map { String(format: "%.4f", Double($0) * 0.003) }.joined(separator: ",")
        return """
        ```geojson select=scrub
        {"type": "FeatureCollection", "features": [{"type": "Feature",
         "properties": {"coordinateProperties": {"km": [\(km)]}},
         "geometry": {"type": "LineString", "coordinates": [\(coordinates)]}}]}
        ```
        """
    }()

    /// A stream chart that defines `scrub` on km: a line, and a dot on it at
    /// the scrub (a point layer: up to 10,000 rows, where a rule caps at 5,000).
    /// `data` is a named fence, or a file the message's workspace serves.
    private static func streamChart(_ field: String, data: String) -> String {
        let source = data.hasSuffix(".csv") ? #"{"url": "\#(data)"}"# : #"{"name": "\#(data)"}"#
        return """
        ```vega-lite
        {"title": "\(field)", "data": \(source), "height": 110, "encoding": {"x": {"field": "km", "type": "quantitative"}},
         "layer": [{"mark": "line", "encoding": {"y": {"field": "\(field)", "type": "quantitative"}}},
          {"params": [{"name": "scrub", "select": {"type": "point", "encodings": ["x"], "on": "pointermove", "nearest": true}}],
           "mark": "point", "encoding": {"y": {"field": "\(field)", "type": "quantitative"}, "opacity": {"condition": {"param": "scrub", "empty": false, "value": 1}, "value": 0}}}]}
        ```
        """
    }

    private static func streamRows(_ rows: Int) -> String {
        "km,hr,pace,cadence\n" + (0 ..< rows).map { i in
            String(format: "%.4f,%d,%.2f,%d", Double(i) * 0.003, 120 + i % 50, 4 + sin(Double(i) / 300), 170 + i % 20)
        }.joined(separator: "\n") + "\n"
    }

    private static func streamData(_ name: String, rows: Int) -> String {
        "```csv id=\(name)\n\(streamRows(rows))```"
    }

    @Test
    func aScrubFrameOverAFiveThousandRowTableAndATenThousandVertexRoute() async throws {
        let document = [Self.streamData("laps", rows: 30), Self.streamChart("hr", data: "laps"), Self.table, Self.route]
            .joined(separator: "\n\n")
        let frame = try await Self.scrubFrame(document, files: [:], charts: 1, prefix: "linked")
        #expect(frame.map.accessibilityValue?.hasSuffix("1 points") == true, "The map marks the one vertex nearest the scrub")
        let grid = try #require(Self.first(DelimitedTableRenderView.self, in: frame.table))
        #expect(grid.highlightedRows.count == 1, "The table marks the one row nearest the scrub")
    }

    /// Four charts of 10,000 rows each follow the scrub with the table and the
    /// route: what a training dashboard's scrub costs a frame. The charts read
    /// one stream file, as a dashboard's do.
    @Test
    func aScrubFrameDrivingFourTenThousandRowChartsATableAndARoute() async throws {
        let charts = ["hr", "pace", "cadence", "km"].map { Self.streamChart($0, data: "stream.csv") }
        let document = (charts + [Self.table, Self.route]).joined(separator: "\n\n")
        let frame = try await Self.scrubFrame(
            document, files: ["stream.csv": Data(Self.streamRows(Self.chartRows).utf8)], charts: 4, prefix: "linked.four_charts"
        )
        print("METRIC linked.four_charts.chart_rows=\(Self.chartRows)")
        // Each follower draws its cursor at the row nearest the scrub, and only there.
        for chart in frame.charts { #expect(chart.summary?.hasPrefix("km ") == true, "\(chart.summary ?? "nil")") }
    }

    private struct Frame {
        let table: NativeDataTableBlockView
        let map: NativeGeoJSONBlockView
        let charts: [VegaLiteChartInteractionView]
    }

    /// Opens `document` in a chat message, waits for its `charts` to draw, and
    /// prints the median scrub frame over 240 frames from the route's start to its end.
    private static func scrubFrame(_ document: String, files: [String: Data], charts expected: Int, prefix: String) async throws -> Frame {
        let markdown = AssistantMarkdownContentView()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 2_400))
        markdown.translatesAutoresizingMaskIntoConstraints = false
        window.addSubview(markdown)
        NSLayoutConstraint.activate([
            markdown.leadingAnchor.constraint(equalTo: window.leadingAnchor),
            markdown.topAnchor.constraint(equalTo: window.topAnchor),
            markdown.widthAnchor.constraint(equalToConstant: width),
        ])
        markdown.hostLayoutWidth = width
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        // The workspace serves `files` at one version each, as a server answers.
        let access = MarkdownResourceAccess(
            identity: .init(serverID: "bench", workspaceID: "bench"),
            fetchWorkspaceFile: { _, path, held in
                let version = FileVersion(location: path, etag: "v1")
                if held == version { return .notModified(version) }
                guard let data = files[path] else { throw URLError(.fileDoesNotExist) }
                return .modified(data, version: version)
            }
        )
        markdown.apply(configuration: .make(
            content: document, isStreaming: false, themeID: .dark, resourceAccess: access, renderingMode: .staticReader
        ))
        window.layoutIfNeeded()
        // Charts prepare and raster off the main thread.
        var charts: [VegaLiteChartInteractionView] = []
        for _ in 0 ..< 600 {
            charts = all(VegaLiteChartInteractionView.self, in: markdown).filter { $0.layout != nil }
            if charts.count == expected { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let cards = all(UILabel.self, in: markdown).filter { $0.accessibilityIdentifier == "vegaLite.card.reason" }.compactMap(\.text)
        #expect(charts.count == expected, "Every chart drew before the scrub; cards: \(cards)")
        let table = try #require(first(NativeDataTableBlockView.self, in: markdown))
        let map = try #require(first(NativeGeoJSONBlockView.self, in: markdown))
        let store = markdown.vegaLiteSelections

        // The first frame builds each block's index for `km`.
        let firstFrame = RendererTestSupport.medianNs(iterations: 1, warmup: 0) {
            store.update(["scrub": .point(["km": .number(1)])])
            window.layoutIfNeeded()
        }
        print("METRIC \(prefix).first_frame_us=\(us(firstFrame))")
        var frame = 0
        let scrubFrame = RendererTestSupport.medianNs(iterations: 240, warmup: 10) {
            frame += 1
            store.update(["scrub": .point(["km": .number(Double(frame % 240) * 0.125 + 0.01)])])
            window.layoutIfNeeded()
        }
        print("METRIC \(prefix).scrub_frame_us=\(us(scrubFrame))")
        print("METRIC \(prefix).table_rows=\(tableRows)")
        print("METRIC \(prefix).route_vertices=\(vertices)")
        // A scrub never changes the blocks' size.
        let height = table.bounds.height
        store.update(["scrub": .point(["km": .number(29)])])
        window.layoutIfNeeded()
        #expect(table.bounds.height == height)
        return Frame(table: table, map: map, charts: charts)
    }

    private static func all<View: UIView>(_ type: View.Type, in view: UIView) -> [View] {
        let own: [View] = (view as? View).map { [$0] } ?? []
        return own + view.subviews.flatMap { all(type, in: $0) }
    }

    private static func first<View: UIView>(_ type: View.Type, in view: UIView) -> View? {
        all(type, in: view).first
    }

    private static func us(_ nanoseconds: Double) -> String {
        String(format: "%.1f", RendererTestSupport.nsToUs(nanoseconds))
    }
}
