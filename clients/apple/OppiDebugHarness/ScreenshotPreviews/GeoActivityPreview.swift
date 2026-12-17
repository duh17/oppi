#if DEBUG
import Foundation
import UIKit

/// `SCREENSHOT_SCREEN=geo-activity`: a synthetic GPX or FIT activity on the real
/// surfaces. `SCREENSHOT_GEO_PAGE=inline` (default) draws `![[river-loop.gpx]]`
/// (or `![[river-loop.fit]]`) in a Markdown reply, and a tap on the map pushes
/// the chat reader over it, as chat does; `SCREENSHOT_GEO_PAGE=full`
/// opens the file in the file viewer: the activity's map, stats, charts, laps
/// and splits. `SCREENSHOT_GEO_FORMAT=fit` switches from GPX to FIT binary
/// bytes. `SCREENSHOT_GEO_FILE=<absolute path>` opens that local file instead
/// (a simulator reads the Mac's disk), so a real recording is shown without
/// being committed. `SCREENSHOT_COLOR_SCHEME=dark|light` selects the theme.
///
/// The loop, its times, climb and heart rate are generated; no real route is in
/// here.
final class GeoActivityPreviewController: PreviewRootController {
    private enum Format {
        case gpx
        case fit

        var fileName: String {
            switch self {
            case .gpx: "river-loop.gpx"
            case .fit: "river-loop.fit"
            }
        }
    }

    init(root: AppRootEnvironment) {
        let environment = ProcessInfo.processInfo.environment
        ScreenshotVolatileDefaults.applyThemeScheme(environment["SCREENSHOT_COLOR_SCHEME"])
        let format: Format = environment["SCREENSHOT_GEO_FORMAT"] == "fit" ? .fit : .gpx
        var fileName = format.fileName
        var data = switch format {
        case .gpx: Data(Self.gpx.utf8)
        case .fit: Self.fitData
        }
        if let path = environment["SCREENSHOT_GEO_FILE"], let local = FileManager.default.contents(atPath: path) {
            fileName = (path as NSString).lastPathComponent
            data = local
        }
        let content: UIViewController = if environment["SCREENSHOT_GEO_PAGE"] == "full" {
            Self.fullScreenViewer(root: root, fileName: fileName, data: data)
        } else {
            PreviewHost.screenStack(root: root) {
                ChatReaderOpeningHost(content: Self.inlineContent(fileName: fileName, data: data))
            }
        }
        super.init(root: root, themeStore: root.themeStore, content: content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private static func inlineContent(fileName: String, data: Data) -> UIViewController {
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

    private static func fullScreenViewer(root: AppRootEnvironment, fileName: String, data: Data) -> UIViewController {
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

    /// Routes the reply's full-screen opens to the chat reader page, as the
    /// chat timeline does.
    private final class ChatReaderOpeningHost: UIViewController, NavigationBarHiding {
        var hidesNavigationBar: Bool { true }
        private let content: UIViewController
        private let payloadStore = ChatReaderPayloadStore()
        private let navigation = SceneNavigation()

        init(content: UIViewController) {
            self.content = content
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func viewDidLoad() {
            super.viewDidLoad()
            addChild(content)
            content.view.frame = view.bounds
            content.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(content.view)
            content.didMove(toParent: self)
            ChatReaderOpenLookup.install({ [weak self] payload in
                guard let self else { return }
                payloadStore.removeAll()
                let route = payloadStore.store(payload)
                Router.push(ChatReaderViewController(target: route, store: payloadStore, navigation: navigation), from: self)
            }, on: view)
        }
    }

    private struct LoopSample {
        let latitude: Double
        let longitude: Double
        let elevationMeters: Double
        let elapsedSeconds: TimeInterval
        let cumulativeMeters: Double
        let heartRate: Int
    }

    private static let loopStartUnix: TimeInterval = 1_791_815_400 // 2026-10-12T14:30:00Z

    /// A 60-sided loop around a circle of five miles' circumference, so it
    /// closes a few metres short of 5 mi, as a recorded loop does: the last
    /// split is still mile 5. Pace swings around 8:30/mi, the ground rolls
    /// twice per lap, and heart rate drifts up.
    private static let loopSamples: [LoopSample] = {
        let center = (latitude: 45.5100, longitude: -122.6700)
        let pointCount = 60
        let radius = 5 * 1_609.344 / (2 * Double.pi)
        let metersPerDegreeLatitude = 6_371_000 * Double.pi / 180
        let metersPerDegreeLongitude = metersPerDegreeLatitude * cos(center.latitude * .pi / 180)
        let segmentMeters = 2 * radius * sin(Double.pi / Double(pointCount))

        var elapsedSeconds = 0.0
        var cumulativeMeters = 0.0
        var samples: [LoopSample] = []
        samples.reserveCapacity(pointCount + 1)
        for index in 0 ... pointCount {
            let angle = 2 * Double.pi * Double(index) / Double(pointCount)
            let latitude = center.latitude + radius * sin(angle) / metersPerDegreeLatitude
            let longitude = center.longitude + radius * cos(angle) / metersPerDegreeLongitude
            let elevation = 30 + 18 * sin(2 * angle) + 6 * sin(5 * angle)
            if index > 0 {
                let secondsPerMile = 510 + 14 * sin(3 * angle + 1)
                elapsedSeconds += segmentMeters / 1_609.344 * secondsPerMile
                cumulativeMeters += segmentMeters
            }
            let heartRate = 146 + Int((14 * Double(index) / Double(pointCount)).rounded())
            samples.append(LoopSample(
                latitude: latitude,
                longitude: longitude,
                elevationMeters: elevation,
                elapsedSeconds: elapsedSeconds,
                cumulativeMeters: cumulativeMeters,
                heartRate: heartRate
            ))
        }
        return samples
    }()

    /// Same synthetic 5-mile loop encoded as a Garmin FIT binary file
    /// (14-byte header, `record` global 20 definition + 61 data messages).
    private static var fitData: Data {
        func appendU16LE(_ value: UInt16, to data: inout Data) {
            data.append(UInt8(value & 0xFF))
            data.append(UInt8((value >> 8) & 0xFF))
        }
        func appendU32LE(_ value: UInt32, to data: inout Data) {
            data.append(UInt8(value & 0xFF))
            data.append(UInt8((value >> 8) & 0xFF))
            data.append(UInt8((value >> 16) & 0xFF))
            data.append(UInt8((value >> 24) & 0xFF))
        }

        let startFit = UInt32(loopStartUnix - FITAdapter.fitEpochUnixSeconds)
        let degreesToSemicircles = 2_147_483_648.0 / 180.0

        var records = Data()
        // Definition: local 0 -> global 20 (record), little-endian, 6 fields.
        records.append(contentsOf: [0x40, 0x00, 0x00, 20, 0, 6])
        records.append(contentsOf: [
            253, 4, 0x86, // timestamp (uint32)
            0, 4, 0x85, // position_lat (sint32)
            1, 4, 0x85, // position_long (sint32)
            78, 4, 0x86, // enhanced_altitude (uint32)
            5, 4, 0x86, // distance (uint32)
            3, 1, 0x02, // heart_rate (uint8)
        ])

        for sample in loopSamples {
            records.append(0x00) // data, local 0
            appendU32LE(startFit + UInt32(sample.elapsedSeconds.rounded()), to: &records)
            appendU32LE(UInt32(bitPattern: Int32((sample.latitude * degreesToSemicircles).rounded())), to: &records)
            appendU32LE(UInt32(bitPattern: Int32((sample.longitude * degreesToSemicircles).rounded())), to: &records)
            appendU32LE(UInt32(((sample.elevationMeters + 500) * 5).rounded()), to: &records)
            appendU32LE(UInt32((sample.cumulativeMeters * 100).rounded()), to: &records)
            records.append(UInt8(sample.heartRate))
        }

        var file = Data()
        file.append(14) // header size
        file.append(0x20) // protocol v2.0
        appendU16LE(2110, to: &file) // profile version
        appendU32LE(UInt32(records.count), to: &file)
        file.append(contentsOf: [0x2E, 0x46, 0x49, 0x54]) // ".FIT"
        appendU16LE(0, to: &file) // header CRC (0 = omitted)
        file.append(records)
        appendU16LE(0, to: &file) // file CRC
        return file
    }

    private static var gpx: String {
        let start = Date(timeIntervalSince1970: loopStartUnix)
        let formatter = ISO8601DateFormatter()
        let points = loopSamples.map { sample in
            let time = formatter.string(from: start.addingTimeInterval(sample.elapsedSeconds.rounded()))
            return #"<trkpt lat="\#(String(format: "%.6f", sample.latitude))" lon="\#(String(format: "%.6f", sample.longitude))"><ele>\#(String(format: "%.1f", sample.elevationMeters))</ele><time>\#(time)</time><extensions><gpxtpx:TrackPointExtension><gpxtpx:hr>\#(sample.heartRate)</gpxtpx:hr></gpxtpx:TrackPointExtension></extensions></trkpt>"#
        }
        let startSample = loopSamples[0]
        let startLatitude = String(format: "%.6f", startSample.latitude)
        let startLongitude = String(format: "%.6f", startSample.longitude)
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="Oppi Preview" xmlns="http://www.topografix.com/GPX/1/1" xmlns:gpxtpx="http://www.garmin.com/xmlschemas/TrackPointExtension/v1">
        <wpt lat="\(startLatitude)" lon="\(startLongitude)"><name>Riverfront Start</name></wpt>
        <trk><name>Riverside 5-Mile Loop</name><type>running</type><trkseg>
        \(points.joined(separator: "\n"))
        </trkseg></trk>
        </gpx>
        """
    }
}
#endif
