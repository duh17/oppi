#if DEBUG
import Foundation

/// The `markdown-math` preview's map pages: `SCREENSHOT_MATH_PAGE=maps` is a
/// map drawn from simplestyle-spec properties — a 2,000-segment loop coloured
/// by pace, a park with its own fill, and four markers with titles, symbols and
/// sizes — then the same kind of map with no style at all; `maps-plain` is the
/// unstyled one alone.
///
/// The track, the park and the place names are generated and invented; no real
/// route is in here.
enum GeoJSONMapsPreviewFixture {
    /// The centre the generated loop goes around.
    private static let center = (latitude: 47.6800, longitude: -122.3300)

    /// The pace ramp: easy slate through threshold pink, the chart fixture's
    /// colours, so the map and the charts read as one design.
    private static let paceRamp = ["#565f89", "#7aa2f7", "#9ece6a", "#e0af68", "#f7768e"]

    private static let segmentCount = 2_000

    static let styledMessage = #"""
    ## Green Lake loop · 21.1 km

    The track is split into segments, each with the `stroke` colour of its pace: slate for easy, blue for steady, green for tempo, amber and pink at threshold. The park is a polygon with its own fill, and the markers carry `marker-color`, `marker-symbol`, `marker-size`, `title` and `description`.

    ```geojson
    \#(styledGeoJSON)
    ```

    The same kind of document with no style properties at all draws the app's own look: the accent colour, one width, one wash.

    ```geojson
    \#(plainGeoJSON)
    ```
    """#

    static let plainMessage = #"""
    ## A map with no style at all

    Nothing here names a colour, a width or an opacity, so every feature draws the app's own look: the accent blue, a 3 pt track, a 2 pt park edge with its light wash, and plain blue markers.

    ```geojson
    \#(plainGeoJSON)
    ```
    """#

    /// One feature per segment, each with its own stroke colour, then the park
    /// and the markers.
    static let styledGeoJSON: String = {
        var features: [String] = []
        features.reserveCapacity(segmentCount + 5)
        var previous = point(at: 0)
        for index in 1 ... segmentCount {
            let t = Double(index) / Double(segmentCount)
            let next = point(at: t)
            let color = paceRamp[Int(pace(at: t) * 4.999)]
            features.append(
                #"{"type":"Feature","properties":{"stroke":"\#(color)","stroke-width":4},"geometry":{"type":"LineString","coordinates":[\#(coordinates(previous)),\#(coordinates(next))]}}"#
            )
            previous = next
        }
        features.append(park)
        features.append(contentsOf: markers)
        return #"{"type":"FeatureCollection","features":[\#(features.joined(separator: ",\n"))]}"#
    }()

    private static let park = #"""
    {"type":"Feature","properties":{"title":"Green Lake park","fill":"#9ece6a","fill-opacity":0.18,"stroke":"#9ece6a","stroke-width":2},"geometry":{"type":"Polygon","coordinates":[[[-122.3400,47.6858],[-122.3200,47.6858],[-122.3200,47.6762],[-122.3400,47.6762],[-122.3400,47.6858]]]}}
    """#

    /// A marker colour is `"#rrggbb"`, so these are multi-line raw strings:
    /// the closing delimiter of `#"…"#` would be the `"#` of the colour itself.
    private static let markers = [
        #"""
        {"type":"Feature","properties":{"title":"Start and finish","description":"9:12 AM · 21 °C · 68% humidity","marker-color":"#9ece6a","marker-symbol":"circle","marker-size":"small"},"geometry":{"type":"Point","coordinates":[-122.3300,47.6810]}}
        """#,
        #"""
        {"type":"Feature","properties":{"title":"Water fountain","description":"Mile 3.1 · 12 s stop","marker-color":"#7aa2f7","marker-symbol":"water","marker-size":"medium"},"geometry":{"type":"Point","coordinates":[-122.3425,47.6832]}}
        """#,
        #"""
        {"type":"Feature","properties":{"title":"Hill repeat turn","description":"Mile 6.4 · 8 × 60 s","marker-color":"#f7768e","marker-symbol":"mountain","marker-size":"large"},"geometry":{"type":"Point","coordinates":[-122.3220,47.6782]}}
        """#,
        #"""
        {"type":"Feature","properties":{"title":"Coffee after","description":"8 min walk from here","marker-color":"#e0af68","marker-symbol":"☕"},"geometry":{"type":"Point","coordinates":[-122.3150,47.6872]}}
        """#,
    ]

    /// A loop around the centre, lopsided so the track does not read as a circle.
    private static func point(at t: Double) -> (latitude: Double, longitude: Double) {
        let angle = 2 * Double.pi * t
        return (
            latitude: center.latitude + 0.0090 * sin(angle) + 0.0025 * sin(3 * angle),
            longitude: center.longitude + 0.0150 * cos(angle) + 0.0020 * cos(2 * angle)
        )
    }

    /// Where the run sat in its pace range at `t`: 0 is the fastest end.
    private static func pace(at t: Double) -> Double {
        0.5 + 0.5 * sin(2 * Double.pi * t * 3 + 0.4)
    }

    /// One GeoJSON position, `[lon,lat]`.
    private static func coordinates(_ point: (latitude: Double, longitude: Double)) -> String {
        String(format: "[%.5f,%.5f]", point.longitude, point.latitude)
    }

    static let plainGeoJSON: String = {
        let track = (0 ... 8).map { coordinates(point(at: Double($0) / 8)) }.joined(separator: ",")
        return #"""
        {"type":"FeatureCollection","features":[
          {"type":"Feature","properties":{"title":"Loop"},"geometry":{"type":"LineString","coordinates":[\#(track)]}},
          {"type":"Feature","properties":{"title":"Green Lake park"},"geometry":{"type":"Polygon","coordinates":[[[-122.3400,47.6858],[-122.3200,47.6858],[-122.3200,47.6762],[-122.3400,47.6762],[-122.3400,47.6858]]]}},
          {"type":"Feature","properties":{"title":"Water fountain"},"geometry":{"type":"Point","coordinates":[-122.3380,47.6830]}}
        ]}
        """#
    }()
}
#endif
