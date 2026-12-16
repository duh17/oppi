#if DEBUG
import Foundation
import UIKit

/// `SCREENSHOT_SCREEN=geo-activity`: a synthetic GPX activity on the real
/// surfaces. `SCREENSHOT_GEO_PAGE=inline` (default) draws `![[river-loop.gpx]]`
/// in a Markdown reply; `SCREENSHOT_GEO_PAGE=full` opens the file in the file
/// viewer, where the map carries the activity stats card.
///
/// The loop, its times, climb and heart rate are generated; no real route is in
/// here.
final class GeoActivityPreviewController: PreviewRootController {
    private static let fileName = "river-loop.gpx"

    init(root: AppRootEnvironment) {
        let data = Data(Self.gpx.utf8)
        let content: UIViewController = if ProcessInfo.processInfo.environment["SCREENSHOT_GEO_PAGE"] == "full" {
            Self.fullScreenViewer(root: root, data: data)
        } else {
            Self.inlineContent(data: data)
        }
        super.init(root: root, themeStore: root.themeStore, content: content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private static func inlineContent(data: Data) -> UIViewController {
        let message = """
        ## Riverside 5-mile loop

        A synthetic 5-mile run with mile splits and a rolling climb. The track
        file is embedded in this reply:

        ![[\(fileName)]]

        The same file opens full screen from its embed.
        """
        let access = MarkdownResourceAccess(
            identity: .init(serverID: "preview", workspaceID: "ws", serverBaseURL: URL(string: "https://oppi.invalid")),
            fetchWorkspaceFile: { _, path, _ in
                guard path == fileName || path.hasSuffix("/\(fileName)") else {
                    throw CocoaError(.fileNoSuchFile)
                }
                return .modified(data, version: nil)
            }
        )
        return MarkdownMessageContentController(
            message: message,
            scrollIdentifier: "geoActivity.scroll",
            resourceAccess: access
        )
    }

    private static func fullScreenViewer(root: AppRootEnvironment, data: Data) -> UIViewController {
        ReaderTaskEditFixture.directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("geo-activity-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: ReaderTaskEditFixture.directory, withIntermediateDirectories: true)
        try? data.write(to: ReaderTaskEditFixture.url(for: fileName), options: .atomic)
        let client = ReaderTaskEditFixture.makeClient()
        return PreviewLoadingController(
            prepare: { _ = try? await client.serverInfo() },
            content: {
                let configuration = FileViewerViewController.Configuration(
                    workspaceId: ReaderTaskEditFixture.workspaceId,
                    serverId: "preview-server",
                    filePath: fileName,
                    fileName: fileName,
                    chromeMode: .pushed
                )
                let controller = FileViewerViewController(configuration: configuration, services: .init(apiClient: client))
                return PreviewHost.screenStack(root: root) { controller }
            }
        )
    }

    /// A 60-sided loop around a circle of five miles' circumference, so it
    /// closes a few metres short of 5 mi, as a recorded loop does: the last
    /// split is still mile 5. Pace swings around 8:30/mi, the ground rolls
    /// twice per lap, and heart rate drifts up.
    private static let gpx: String = {
        let center = (latitude: 45.5100, longitude: -122.6700)
        let pointCount = 60
        let radius = 5 * 1_609.344 / (2 * Double.pi)
        let metersPerDegreeLatitude = 6_371_000 * Double.pi / 180
        let metersPerDegreeLongitude = metersPerDegreeLatitude * cos(center.latitude * .pi / 180)
        let start = Date(timeIntervalSince1970: 1_791_815_400) // 2026-10-12T14:30:00Z
        let segmentMeters = 2 * radius * sin(Double.pi / Double(pointCount))
        let formatter = ISO8601DateFormatter()

        var seconds = 0.0
        var points: [String] = []
        points.reserveCapacity(pointCount + 1)
        for index in 0 ... pointCount {
            let angle = 2 * Double.pi * Double(index) / Double(pointCount)
            let latitude = center.latitude + radius * sin(angle) / metersPerDegreeLatitude
            let longitude = center.longitude + radius * cos(angle) / metersPerDegreeLongitude
            let elevation = 30 + 18 * sin(2 * angle) + 6 * sin(5 * angle)
            if index > 0 {
                let secondsPerMile = 510 + 14 * sin(3 * angle + 1)
                seconds += segmentMeters / 1_609.344 * secondsPerMile
            }
            let heartRate = 146 + Int((14 * Double(index) / Double(pointCount)).rounded())
            let time = formatter.string(from: start.addingTimeInterval(seconds.rounded()))
            points.append(
                #"<trkpt lat="\#(String(format: "%.6f", latitude))" lon="\#(String(format: "%.6f", longitude))"><ele>\#(String(format: "%.1f", elevation))</ele><time>\#(time)</time><extensions><gpxtpx:TrackPointExtension><gpxtpx:hr>\#(heartRate)</gpxtpx:hr></gpxtpx:TrackPointExtension></extensions></trkpt>"#
            )
        }
        let startLatitude = String(format: "%.6f", center.latitude)
        let startLongitude = String(format: "%.6f", center.longitude + radius / metersPerDegreeLongitude)
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="Oppi Preview" xmlns="http://www.topografix.com/GPX/1/1" xmlns:gpxtpx="http://www.garmin.com/xmlschemas/TrackPointExtension/v1">
        <wpt lat="\(startLatitude)" lon="\(startLongitude)"><name>Riverfront Start</name></wpt>
        <trk><name>Riverside 5-Mile Loop</name><type>running</type><trkseg>
        \(points.joined(separator: "\n"))
        </trkseg></trk>
        </gpx>
        """
    }()
}
#endif
