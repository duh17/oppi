import Foundation
import Testing
@testable import Oppi

@Suite("GPX, KML, and TCX adapters")
struct GeoXMLAdapterTests {
    // MARK: - Format table resolution

    @Test func extensionsResolveToGeoFamilyAndXMLSource() throws {
        #expect(FileKind.detect(from: "morning.gpx") == .gpx)
        #expect(FileKind.detect(from: "TRAIL.GPX") == .gpx)
        #expect(FileKind.detect(from: "harbor.kml") == .kml)
        #expect(FileKind.detect(from: "workout.tcx") == .tcx)

        #expect(FileKind.gpx.displayLabel == "GPX")
        #expect(FileKind.kml.displayLabel == "KML")
        #expect(FileKind.tcx.displayLabel == "TCX")

        #expect(FileKind.gpx.syntaxLanguage == .xml)
        #expect(FileKind.kml.syntaxLanguage == .xml)
        #expect(FileKind.tcx.syntaxLanguage == .xml)

        for ext in ["gpx", "kml", "tcx"] {
            let format = ContentFormat(path: "runs/sample.\(ext)")
            #expect(format.family == .geo, "\(ext)")
            let id = try #require(format.id)
            let kind = MarkdownDataKind(fence: ext)
            #expect(kind != nil, "\(ext)")
            #expect(kind?.presentation == .map(id), "\(ext)")
        }
    }

    // MARK: - GPX

    @Test func gpxMultiSegmentWithTimesElevationAndHeartRate() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" xmlns="http://www.topografix.com/GPX/1/1"
             xmlns:gpxtpx="http://www.garmin.com/xmlschemas/TrackPointExtension/v1">
          <wpt lat="45.5200" lon="-122.6700">
            <ele>15.0</ele>
            <name>Start</name>
            <desc>Trailhead</desc>
          </wpt>
          <trk>
            <name>Two Segment Run</name>
            <trkseg>
              <trkpt lat="45.5200" lon="-122.6700"><ele>15.0</ele><time>2026-10-12T14:00:00Z</time><extensions><gpxtpx:TrackPointExtension><gpxtpx:hr>142</gpxtpx:hr></gpxtpx:TrackPointExtension></extensions></trkpt>
              <trkpt lat="45.5250" lon="-122.6700"><ele>25.0</ele><time>2026-10-12T14:03:00Z</time><extensions><gpxtpx:TrackPointExtension><gpxtpx:hr>150</gpxtpx:hr></gpxtpx:TrackPointExtension></extensions></trkpt>
            </trkseg>
            <trkseg>
              <trkpt lat="45.5260" lon="-122.6700"><ele>25.0</ele><time>2026-10-12T14:05:00Z</time><extensions><gpxtpx:TrackPointExtension><gpxtpx:hr>148</gpxtpx:hr></gpxtpx:TrackPointExtension></extensions></trkpt>
              <trkpt lat="45.5310" lon="-122.6700"><ele>35.0</ele><time>2026-10-12T14:08:00Z</time><extensions><gpxtpx:TrackPointExtension><gpxtpx:hr>156</gpxtpx:hr></gpxtpx:TrackPointExtension></extensions></trkpt>
            </trkseg>
          </trk>
        </gpx>
        """
        let data = try GPXAdapter.adapt(xml)
        let dataAgain = try GPXAdapter.adapt(xml)
        #expect(data == dataAgain, "GeoFormatAdapter output must be deterministic")

        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let features = try #require(root["features"] as? [[String: Any]])
        #expect(features.count == 2)

        let pointGeom = try #require(features[0]["geometry"] as? [String: Any])
        #expect(pointGeom["type"] as? String == "Point")

        let trackGeom = try #require(features[1]["geometry"] as? [String: Any])
        #expect(trackGeom["type"] as? String == "MultiLineString")
        let segs = try #require(trackGeom["coordinates"] as? [[[Double]]])
        #expect(segs.count == 2)
        #expect(segs[0].count == 2)
        #expect(segs[0][0] == [-122.67, 45.52, 15.0])

        let props = try #require(features[1]["properties"] as? [String: Any])
        let coordProps = try #require(props["coordinateProperties"] as? [String: Any])
        let times = try #require(coordProps["times"] as? [[String]])
        let hrs = try #require(coordProps["heartRates"] as? [[Double]])
        #expect(times.count == 2)
        #expect(times[0] == ["2026-10-12T14:00:00Z", "2026-10-12T14:03:00Z"])
        #expect(hrs[1] == [148, 156])

        let linked = try #require(GeoJSONLinkedFeatures.read(data))
        #expect(linked.coordinates.count == 5)
    }

    @Test func gpxWithoutTimesOrElevationProducesCleanLineString() throws {
        let xml = """
        <gpx version="1.1">
          <trk>
            <name>Simple Route</name>
            <trkseg>
              <trkpt lat="45.50" lon="-122.65"/>
              <trkpt lat="45.51" lon="-122.64"/>
            </trkseg>
          </trk>
        </gpx>
        """
        let data = try GPXAdapter.adapt(xml)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let features = try #require(root["features"] as? [[String: Any]])
        #expect(features.count == 1)
        let geom = try #require(features[0]["geometry"] as? [String: Any])
        #expect(geom["type"] as? String == "LineString")
        let coords = try #require(geom["coordinates"] as? [[Double]])
        #expect(coords == [[-122.65, 45.50], [-122.64, 45.51]])
        let props = try #require(features[0]["properties"] as? [String: Any])
        #expect(props["coordinateProperties"] == nil)
        #expect(GeoActivityStats.compute(from: data) == nil)
    }

    @Test func gpxRejectsInvalidXMLAndWrongRoot() {
        #expect(throws: FormatAdapterFailure.self) {
            try GPXAdapter.adapt("<gpx><unclosed>")
        }
        #expect(throws: FormatAdapterFailure.self) {
            try GPXAdapter.adapt("<kml><Document/></kml>")
        }
    }

    // MARK: - KML

    @Test func kmlDecodesGxMultiTrackPolygonsAndStyles() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <kml xmlns="http://www.opengis.net/kml/2.2" xmlns:gx="http://www.google.com/kml/ext/2.2">
          <Document>
            <Style id="route">
              <LineStyle><color>cc2266ee</color><width>4</width></LineStyle>
              <PolyStyle><color>4000aa55</color></PolyStyle>
            </Style>
            <Placemark>
              <name>Park Area</name>
              <styleUrl>#route</styleUrl>
              <Polygon>
                <outerBoundaryIs><LinearRing><coordinates>-122.68,45.52 -122.67,45.52 -122.67,45.53 -122.68,45.53</coordinates></LinearRing></outerBoundaryIs>
              </Polygon>
            </Placemark>
            <Placemark>
              <name>Split Run</name>
              <styleUrl>#route</styleUrl>
              <gx:MultiTrack>
                <gx:Track>
                  <when>2026-10-12T14:00:00Z</when>
                  <when>2026-10-12T14:02:00Z</when>
                  <gx:coord>-122.680 45.520 10</gx:coord>
                  <gx:coord>-122.675 45.520 18</gx:coord>
                </gx:Track>
                <gx:Track>
                  <when>2026-10-12T14:04:00Z</when>
                  <when>2026-10-12T14:06:00Z</when>
                  <gx:coord>-122.674 45.520 18</gx:coord>
                  <gx:coord>-122.669 45.520 26</gx:coord>
                </gx:Track>
              </gx:MultiTrack>
            </Placemark>
          </Document>
        </kml>
        """
        let data = try KMLAdapter.adapt(xml)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let features = try #require(root["features"] as? [[String: Any]])
        #expect(features.count == 2)

        let polyGeom = try #require(features[0]["geometry"] as? [String: Any])
        #expect(polyGeom["type"] as? String == "Polygon")
        let polyProps = try #require(features[0]["properties"] as? [String: Any])
        // KML aabbggrr = cc2266ee → #ee6622
        #expect(polyProps["stroke"] as? String == "#ee6622")
        #expect(polyProps["stroke-width"] as? Double == 4)

        let trackGeom = try #require(features[1]["geometry"] as? [String: Any])
        #expect(trackGeom["type"] as? String == "MultiLineString")
        let stats = try #require(GeoActivityStats.compute(from: data))
        #expect(stats.distanceMeters > 700)
        #expect(abs((stats.totalClimbMeters ?? 0) - 16.0) < 0.01)
    }

    @Test func kmlWithoutTimesAndRejectsWrongRoot() throws {
        let xml = """
        <kml><Document><Placemark><name>Path</name><LineString><coordinates>-122.68,45.52 -122.67,45.53</coordinates></LineString></Placemark></Document></kml>
        """
        let data = try KMLAdapter.adapt(xml)
        #expect(GeoActivityStats.compute(from: data) == nil)
        let loaded = GeoJSONMapModel.load(GeoJSONViewerPlan.parsing(xml, as: .kml))
        #expect(loaded.failureReason == nil)
        #expect(loaded.overlays.count == 1)

        #expect(throws: FormatAdapterFailure.self) {
            try KMLAdapter.adapt("<gpx/>")
        }
    }

    // MARK: - TCX

    @Test func tcxSkipsPositionlessTrackpointsAndPreservesMultiLapSegments() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <TrainingCenterDatabase xmlns="http://www.garmin.com/xmlschemas/TrainingCenterDatabase/v2">
          <Activities>
            <Activity Sport="Running">
              <Id>2026-10-12T15:00:00Z</Id>
              <Lap StartTime="2026-10-12T15:00:00Z">
                <Track>
                  <Trackpoint>
                    <Time>2026-10-12T15:00:00Z</Time>
                    <HeartRateBpm><Value>130</Value></HeartRateBpm>
                  </Trackpoint>
                  <Trackpoint>
                    <Time>2026-10-12T15:00:10Z</Time>
                    <Position><LatitudeDegrees>39.7500</LatitudeDegrees><LongitudeDegrees>-104.9500</LongitudeDegrees></Position>
                    <HeartRateBpm><Value>145</Value></HeartRateBpm>
                  </Trackpoint>
                  <Trackpoint>
                    <Time>2026-10-12T15:02:10Z</Time>
                    <Position><LatitudeDegrees>39.7540</LatitudeDegrees><LongitudeDegrees>-104.9500</LongitudeDegrees></Position>
                    <HeartRateBpm><Value>155</Value></HeartRateBpm>
                  </Trackpoint>
                </Track>
              </Lap>
              <Lap StartTime="2026-10-12T15:02:10Z">
                <Track>
                  <Trackpoint>
                    <Time>2026-10-12T15:02:10Z</Time>
                    <Position><LatitudeDegrees>39.7540</LatitudeDegrees><LongitudeDegrees>-104.9500</LongitudeDegrees></Position>
                  </Trackpoint>
                  <Trackpoint>
                    <Time>2026-10-12T15:04:10Z</Time>
                    <Position><LatitudeDegrees>39.7580</LatitudeDegrees><LongitudeDegrees>-104.9500</LongitudeDegrees></Position>
                  </Trackpoint>
                </Track>
              </Lap>
            </Activity>
          </Activities>
        </TrainingCenterDatabase>
        """
        let data = try TCXAdapter.adapt(xml)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let features = try #require(root["features"] as? [[String: Any]])
        #expect(features.count == 1)

        let geom = try #require(features[0]["geometry"] as? [String: Any])
        #expect(geom["type"] as? String == "MultiLineString")
        let segs = try #require(geom["coordinates"] as? [[[Double]]])
        #expect(segs.count == 2)
        #expect(segs[0].count == 2)
        #expect(segs[1].count == 2)

        let stats = try #require(GeoActivityStats.compute(from: data))
        #expect(stats.totalClimbMeters == nil, "Missing elevation should keep climb nil")
        #expect(abs(stats.movingTimeSeconds - 240.0) < 1.0)
        #expect(abs((stats.averageHeartRate ?? 0) - 150.0) < 0.1)
    }

    @Test func tcxLapsCarryTheirTotalsAndEachTrackpointItsLap() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <TrainingCenterDatabase xmlns="http://www.garmin.com/xmlschemas/TrainingCenterDatabase/v2"
          xmlns:ns3="http://www.garmin.com/xmlschemas/ActivityExtension/v2">
          <Activities>
            <Activity Sport="Running">
              <Id>2026-10-12T15:00:00Z</Id>
              <Lap StartTime="2026-10-12T15:00:00Z">
                <TotalTimeSeconds>120</TotalTimeSeconds>
                <DistanceMeters>400</DistanceMeters>
                <AverageHeartRateBpm><Value>148</Value></AverageHeartRateBpm>
                <MaximumHeartRateBpm><Value>156</Value></MaximumHeartRateBpm>
                <Track>
                  <Trackpoint>
                    <Time>2026-10-12T15:00:00Z</Time>
                    <Position><LatitudeDegrees>39.7500</LatitudeDegrees><LongitudeDegrees>-104.9500</LongitudeDegrees></Position>
                    <DistanceMeters>0</DistanceMeters>
                    <HeartRateBpm><Value>140</Value></HeartRateBpm>
                    <Extensions><ns3:TPX><ns3:Speed>3.3</ns3:Speed><ns3:Watts>250</ns3:Watts></ns3:TPX></Extensions>
                  </Trackpoint>
                  <Trackpoint>
                    <Time>2026-10-12T15:02:00Z</Time>
                    <Position><LatitudeDegrees>39.7536</LatitudeDegrees><LongitudeDegrees>-104.9500</LongitudeDegrees></Position>
                    <DistanceMeters>400</DistanceMeters>
                    <HeartRateBpm><Value>156</Value></HeartRateBpm>
                    <Extensions><ns3:TPX><ns3:Speed>3.4</ns3:Speed><ns3:Watts>260</ns3:Watts></ns3:TPX></Extensions>
                  </Trackpoint>
                </Track>
              </Lap>
              <Lap StartTime="2026-10-12T15:02:00Z">
                <TotalTimeSeconds>60</TotalTimeSeconds>
                <Track>
                  <Trackpoint>
                    <Time>2026-10-12T15:02:30Z</Time>
                    <Position><LatitudeDegrees>39.7545</LatitudeDegrees><LongitudeDegrees>-104.9500</LongitudeDegrees></Position>
                    <DistanceMeters>500</DistanceMeters>
                    <HeartRateBpm><Value>158</Value></HeartRateBpm>
                  </Trackpoint>
                  <Trackpoint>
                    <Time>2026-10-12T15:03:00Z</Time>
                    <Position><LatitudeDegrees>39.7554</LatitudeDegrees><LongitudeDegrees>-104.9500</LongitudeDegrees></Position>
                    <DistanceMeters>600</DistanceMeters>
                    <HeartRateBpm><Value>162</Value></HeartRateBpm>
                  </Trackpoint>
                </Track>
              </Lap>
            </Activity>
          </Activities>
        </TrainingCenterDatabase>
        """
        let data = try TCXAdapter.adapt(xml)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let feature = try #require((root["features"] as? [[String: Any]])?.first)
        let props = try #require(feature["properties"] as? [String: Any])
        let laps = try #require(props["laps"] as? [[String: Any]])
        #expect(laps.count == 2)
        #expect(laps[0]["startTime"] as? String == "2026-10-12T15:00:00Z")
        #expect(laps[0]["timerSeconds"] as? Double == 120)
        #expect(laps[0]["distanceMeters"] as? Double == 400)
        #expect(laps[0]["averageHeartRate"] as? Double == 148)
        // The lap's totals, not a trackpoint's distance or heart rate.
        #expect(laps[1]["distanceMeters"] == nil)
        #expect(laps[1]["averageHeartRate"] == nil)

        let coordProps = try #require(props["coordinateProperties"] as? [String: Any])
        #expect(coordProps["lap"] as? [[Int]] == [[1, 1], [2, 2]])
        #expect(coordProps["distances"] as? [[Double]] == [[0, 400], [500, 600]])

        let activity = try #require(GeoActivity.read(data))
        #expect(activity.sport == "running")
        let resolved = activity.tableLaps
        #expect(resolved.count == 2)
        #expect(resolved[0].distanceMeters == 400)
        #expect(resolved[1].averageHeartRate == 160)
        #expect(resolved[1].durationSeconds == 60)
        #expect(activity.averagePower == 255)
    }

    @Test func tcxWithoutPositionsIsAnActivityWithoutGeometry() throws {
        let xml = """
        <TrainingCenterDatabase xmlns="http://www.garmin.com/xmlschemas/TrainingCenterDatabase/v2">
          <Activities>
            <Activity Sport="Running">
              <Id>2026-10-12T15:00:00Z</Id>
              <Lap StartTime="2026-10-12T15:00:00Z">
                <Track>
                  <Trackpoint><Time>2026-10-12T15:00:00Z</Time><DistanceMeters>0</DistanceMeters><HeartRateBpm><Value>120</Value></HeartRateBpm></Trackpoint>
                  <Trackpoint><Time>2026-10-12T15:05:00Z</Time><DistanceMeters>1000</DistanceMeters><HeartRateBpm><Value>150</Value></HeartRateBpm></Trackpoint>
                  <Trackpoint><Time>2026-10-12T15:10:00Z</Time><DistanceMeters>2000</DistanceMeters><HeartRateBpm><Value>160</Value></HeartRateBpm></Trackpoint>
                </Track>
              </Lap>
            </Activity>
          </Activities>
        </TrainingCenterDatabase>
        """
        let data = try TCXAdapter.adapt(xml)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let feature = try #require((root["features"] as? [[String: Any]])?.first)
        #expect(feature["geometry"] is NSNull)
        let activity = try #require(GeoActivity.read(data))
        #expect(!activity.hasPositions)
        #expect(abs((activity.stats?.distanceMeters ?? 0) - 2_000) < 0.01)
        #expect(activity.stats?.formatted(locale: Locale(identifier: "de_DE")).averagePace == "5:00/km")
    }

    @Test func tcxRejectsMalformedXMLAndWrongRoot() {
        #expect(throws: FormatAdapterFailure.self) {
            try TCXAdapter.adapt("<TrainingCenterDatabase><bad")
        }
        #expect(throws: FormatAdapterFailure.self) {
            try TCXAdapter.adapt("<gpx/>")
        }
    }
}
