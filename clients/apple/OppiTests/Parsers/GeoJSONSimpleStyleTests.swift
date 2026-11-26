import Foundation
import MapKit
import Testing
import UIKit
@testable import Oppi

/// simplestyle-spec 1.1 on feature properties: the keys Oppi draws, the app's
/// own look for the keys a feature leaves out, and the map's refusal to draw a
/// value it cannot read.
@MainActor
@Suite("GeoJSON simplestyle")
struct GeoJSONSimpleStyleTests {
    private let palette = ThemePalettes.dark.ui

    private func style(_ properties: [String: Any]) -> GeoJSONSimpleStyle {
        GeoJSONSimpleStyle(properties: properties)
    }

    private func rgba(_ color: UIColor?) -> [CGFloat] {
        var red: CGFloat = -1
        var green: CGFloat = -1
        var blue: CGFloat = -1
        var alpha: CGFloat = -1
        color?.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return [red, green, blue, alpha]
    }

    @Test func hexColoursReadInBothShorthandAndFullForm() throws {
        #expect(style(["stroke": "#f00"]).stroke == VegaLiteColor(r: 1, g: 0, b: 0))
        let tomato = try #require(style(["stroke": "#e4572e"]).stroke)
        #expect(abs(tomato.r - 228.0 / 255) < 0.0001)
        #expect(abs(tomato.g - 87.0 / 255) < 0.0001)
        #expect(abs(tomato.b - 46.0 / 255) < 0.0001)
        #expect(tomato.a == 1)
        // Eight digits carry an alpha, and so does `rgba(...)`.
        let half = style(["fill": "#00ff0080"]).fill?.a ?? 0
        #expect(half > 0.5 && half < 0.51)
        let rgba = style(["fill": "rgba(0, 255, 0, 0.4)"]).fill?.a ?? 0
        #expect(abs(rgba - 0.4) < 0.001)
    }

    @Test func namedColoursRead() {
        #expect(style(["stroke": "tomato"]).stroke == VegaLiteColor(r: 1, g: 99.0 / 255, b: 71.0 / 255))
        #expect(style(["stroke": "Teal"]).stroke != nil)
    }

    @Test func valuesItCannotReadAreIgnoredRatherThanDrawn() {
        let unreadable = style([
            "stroke": "chartreuse-ish",
            "stroke-width": "wide",
            "fill": "#12345",
            "fill-opacity": "mostly",
            "marker-color": 42,
            "marker-size": "enormous",
        ])
        #expect(unreadable.stroke == nil)
        #expect(unreadable.strokeWidth == nil)
        #expect(unreadable.fill == nil)
        #expect(unreadable.fillOpacity == nil)
        #expect(unreadable.markerColor == nil)
        #expect(unreadable.markerSize == nil)
    }

    @Test func widthsAndOpacitiesAreNumbersInRangeAsNumbersOrText() {
        #expect(style(["stroke-width": 4]).strokeWidth == 4)
        #expect(style(["stroke-width": "2.5"]).strokeWidth == 2.5)
        #expect(style(["stroke-width": 0]).strokeWidth == 0)
        // A stroke that would cover the screen, and one with no width at all.
        #expect(style(["stroke-width": -1]).strokeWidth == nil)
        #expect(style(["stroke-width": 400]).strokeWidth == nil)

        #expect(style(["stroke-opacity": 0.35]).strokeOpacity == 0.35)
        #expect(style(["stroke-opacity": "0.35"]).strokeOpacity == 0.35)
        #expect(style(["fill-opacity": 1]).fillOpacity == 1)
        #expect(style(["fill-opacity": 1.5]).fillOpacity == nil)
        #expect(style(["fill-opacity": -0.2]).fillOpacity == nil)
    }

    @Test func markerSizeIsOneOfThreeAndItsScale() {
        #expect(style(["marker-size": "small"]).markerSize == .small)
        #expect(style(["marker-size": "Large"]).markerSize == .large)
        #expect(style(["marker-size": "medium"]).markerSize?.scale == 1)
        #expect((style(["marker-size": "large"]).markerSize?.scale ?? 0) > 1)
        #expect(style(["marker-size": "huge"]).markerSize == nil)
    }

    @Test func markerSymbolsMapToSFSymbolsOrDrawAsCharacters() {
        #expect(style(["marker-symbol": "park"]).glyph == .symbol("tree.fill"))
        #expect(style(["marker-symbol": "Star"]).glyph == .symbol("star.fill"))
        #expect(style(["marker-symbol": "🚀"]).glyph == .character("🚀"))
        #expect(style(["marker-symbol": "A"]).glyph == .character("A"))
        // A Maki name with no symbol here, and a word too long for a glyph,
        // both draw a plain marker.
        #expect(style(["marker-symbol": "zoo"]).glyph == nil)
        #expect(style(["marker-symbol": "helipad"]).glyph == nil)
        #expect(style([:]).glyph == nil)
    }

    @Test func theCalloutTitleComesFromTitleThenNameAndTheDescriptionFromDescription() {
        #expect(style(["title": "Start"]).title == "Start")
        #expect(style(["title": "Start", "name": "Ignored"]).title == "Start")
        #expect(style(["name": "Waypoint 4"]).title == "Waypoint 4")
        #expect(style(["NAME": "Summit"]).title == "Summit")
        #expect(style(["name": "   "]).title == nil)
        #expect(style(["description": "Mile 4 · 7:21"]).description == "Mile 4 · 7:21")
    }

    @Test func aFeatureWithNoStyleDrawsTodaysLook() {
        let resolved = GeoJSONMapStyle(.none, isArea: false, palette: palette)
        #expect(resolved.stroke == palette.blue)
        #expect(resolved.strokeWidth == 3)
        #expect(resolved.markerColor == palette.blue)
        #expect(resolved.markerScale == 1)
        #expect(resolved.glyph == nil)
        #expect(abs(rgba(resolved.fill)[3] - 0.22) < 0.01)

        let area = GeoJSONMapStyle(.none, isArea: true, palette: palette)
        #expect(area.strokeWidth == 2)
    }

    @Test func oneColourColoursTheWholeFeatureAndTwoAreDrawnAsSaid() {
        let red = style(["stroke": "#ff0000"])
        let strokeOnly = GeoJSONMapStyle(red, isArea: true, palette: palette)
        #expect(strokeOnly.stroke == UIColor(red: 1, green: 0, blue: 0, alpha: 1))
        // A stroke with no fill of its own washes in its own colour, not blue.
        #expect(abs(rgba(strokeOnly.fill)[0] - 1) < 0.01)
        #expect(abs(rgba(strokeOnly.fill)[3] - 0.22) < 0.01)

        let both = GeoJSONMapStyle(
            style(["stroke": "#ff0000", "fill": "#0000ff", "fill-opacity": 0.5]),
            isArea: true,
            palette: palette
        )
        #expect(both.stroke == UIColor(red: 1, green: 0, blue: 0, alpha: 1))
        #expect(abs(rgba(both.fill)[2] - 1) < 0.01)
        #expect(abs(rgba(both.fill)[3] - 0.5) < 0.01)
    }

    @Test func opacityMultipliesIntoTheColoursAlpha() {
        let resolved = GeoJSONMapStyle(
            style(["stroke": "#ff0000", "stroke-opacity": 0.5, "fill": "#ff0000", "fill-opacity": 0.25]),
            isArea: true,
            palette: palette
        )
        #expect(abs(rgba(resolved.stroke)[3] - 0.5) < 0.01)
        #expect(abs(rgba(resolved.fill)[3] - 0.25) < 0.01)
    }

    @Test func segmentsThatMeetAndMatchJoinIntoOneOverlay() throws {
        // A route a converter splits into segments: same colour, shared vertices.
        let contents = GeoJSONMapModel.load(
            GeoJSONViewerPlan.resolved(
                path: "split.geojson",
                text: """
                {"type":"FeatureCollection","features":[
                  {"type":"Feature","properties":{"stroke":"#ff0000","stroke-width":6},"geometry":{"type":"LineString","coordinates":[[0,0],[0,1]]}},
                  {"type":"Feature","properties":{"stroke":"#ff0000","stroke-width":6},"geometry":{"type":"LineString","coordinates":[[0,1],[0,2]]}},
                  {"type":"Feature","properties":{"stroke":"#ff0000","stroke-width":6},"geometry":{"type":"LineString","coordinates":[[0,2],[0,3]]}}
                ]}
                """
            )
        )
        #expect(contents.overlays.count == 1)
        let line = try #require(contents.overlays.first?.overlay as? MKPolyline)
        #expect(line.pointCount == 4)
        // The three segments in order, through MapKit's projection and back.
        let latitudes = (0 ..< line.pointCount).map { Double(line.points()[$0].coordinate.latitude) }
        #expect(zip(latitudes, [0.0, 1, 2, 3]).allSatisfy { abs($0 - $1) < 1e-6 })
    }

    @Test func segmentsOfDifferentColoursOrWidthsStayApart() throws {
        let contents = GeoJSONMapModel.load(
            GeoJSONViewerPlan.resolved(
                path: "split.geojson",
                text: """
                {"type":"FeatureCollection","features":[
                  {"type":"Feature","properties":{"stroke":"#ff0000"},"geometry":{"type":"LineString","coordinates":[[0,0],[0,1]]}},
                  {"type":"Feature","properties":{"stroke":"#00ff00"},"geometry":{"type":"LineString","coordinates":[[0,1],[0,2]]}},
                  {"type":"Feature","properties":{"stroke":"#00ff00","stroke-width":8},"geometry":{"type":"LineString","coordinates":[[0,2],[0,3]]}}
                ]}
                """
            )
        )
        #expect(contents.overlays.count == 3)
    }

    @Test func anAreaBetweenTwoLinesKeepsItsPlaceInDocumentOrder() throws {
        // The park is drawn after the track, so it is a layer above it; a line
        // after the park is above that.
        let contents = GeoJSONMapModel.load(
            GeoJSONViewerPlan.resolved(
                path: "layers.geojson",
                text: """
                {"type":"FeatureCollection","features":[
                  {"type":"Feature","properties":{"stroke":"#ff0000"},"geometry":{"type":"LineString","coordinates":[[0,0],[0,1]]}},
                  {"type":"Feature","properties":{"fill":"#00ff00"},"geometry":{"type":"Polygon","coordinates":[[[1,0],[1,1],[2,1],[2,0],[1,0]]]}},
                  {"type":"Feature","properties":{"stroke":"#ff0000"},"geometry":{"type":"LineString","coordinates":[[0,1],[0,2]]}}
                ]}
                """
            )
        )
        #expect(contents.overlays.count == 3)
        #expect(contents.overlays[0].overlay is MKPolyline)
        #expect(contents.overlays[1].overlay is MKPolygon)
        #expect(contents.overlays[2].overlay is MKPolyline)
    }

    @Test func segmentsThatDoNotMeetAreNotJoinedIntoOneLine() throws {
        // Joining these would draw a line across the map that the document never
        // named: a gap is a gap.
        let contents = GeoJSONMapModel.load(
            GeoJSONViewerPlan.resolved(
                path: "apart.geojson",
                text: """
                {"type":"FeatureCollection","features":[
                  {"type":"Feature","properties":{"stroke":"#ff0000"},"geometry":{"type":"LineString","coordinates":[[0,0],[0,1]]}},
                  {"type":"Feature","properties":{"stroke":"#ff0000"},"geometry":{"type":"LineString","coordinates":[[0,5],[0,6]]}}
                ]}
                """
            )
        )
        #expect(contents.overlays.count == 2)
    }

    @Test func aFeaturesPropertiesReachItsMarkerAndItsCallout() throws {
        let contents = GeoJSONMapModel.load(
            GeoJSONViewerPlan.resolved(
                path: "waypoints.geojson",
                text: """
                {"type":"FeatureCollection","features":[{"type":"Feature","properties":\
                {"title":"Aid station","description":"Water and gels","marker-color":"#ff8800",\
                "marker-symbol":"water","marker-size":"large"},"geometry":{"type":"Point","coordinates":[-121.7,46.8]}}]}
                """
            )
        )
        let annotation = try #require(contents.annotations.first as? GeoJSONMapAnnotation)
        #expect(annotation.title == "Aid station")
        #expect(annotation.subtitle == "Water and gels")
        #expect(annotation.style.glyph == .symbol("drop.fill"))
        #expect(annotation.style.markerSize == .large)
        #expect(annotation.style.markerColor != nil)
    }

    @Test func eachFeatureKeepsItsOwnStyleInDocumentOrder() throws {
        let contents = GeoJSONMapModel.load(
            GeoJSONViewerPlan.resolved(
                path: "route.geojson",
                text: """
                {"type":"FeatureCollection","features":[
                  {"type":"Feature","properties":{"stroke":"#ff0000","stroke-width":6},"geometry":{"type":"LineString","coordinates":[[0,0],[0,1]]}},
                  {"type":"Feature","properties":{"stroke":"#00ff00","stroke-width":2},"geometry":{"type":"LineString","coordinates":[[0,1],[1,1]]}}
                ]}
                """
            )
        )
        #expect(contents.overlays.count == 2)
        let first = try #require(contents.overlays.first?.overlay as? MKPolyline)
        let second = try #require(contents.overlays.last?.overlay as? MKPolyline)
        // The segments meet, which is what makes a split route one line.
        let end = first.coordinates.last
        let start = second.coordinates.first
        #expect(end?.latitude == start?.latitude && end?.longitude == start?.longitude)

        let redRenderer = try #require(
            GeoJSONMapView.renderer(for: first, style: contents.overlays[0].style, palette: palette) as? MKPolylineRenderer
        )
        let greenRenderer = try #require(
            GeoJSONMapView.renderer(for: second, style: contents.overlays[1].style, palette: palette) as? MKPolylineRenderer
        )
        #expect(redRenderer.strokeColor == UIColor(red: 1, green: 0, blue: 0, alpha: 1))
        #expect(redRenderer.lineWidth == 6)
        #expect(greenRenderer.strokeColor == UIColor(red: 0, green: 1, blue: 0, alpha: 1))
        #expect(greenRenderer.lineWidth == 2)
    }

    @Test func aPolygonFillsInItsOwnColourAndAnUnstyledOneInTheThemes() throws {
        let contents = GeoJSONMapModel.load(
            GeoJSONViewerPlan.resolved(
                path: "areas.geojson",
                text: """
                {"type":"FeatureCollection","features":[
                  {"type":"Feature","properties":{"fill":"#3366ff","fill-opacity":0.4},"geometry":{"type":"Polygon","coordinates":[[[0,0],[0,1],[1,1],[1,0],[0,0]]]}},
                  {"type":"Feature","properties":{},"geometry":{"type":"Polygon","coordinates":[[[2,2],[2,3],[3,3],[3,2],[2,2]]]}}
                ]}
                """
            )
        )
        #expect(contents.overlays.count == 2)
        let styled = try #require(
            GeoJSONMapView.renderer(
                for: contents.overlays[0].overlay,
                style: contents.overlays[0].style,
                palette: palette
            ) as? MKPolygonRenderer
        )
        #expect(abs(rgba(styled.fillColor)[0] - 0x33 / 255.0) < 0.01)
        #expect(abs(rgba(styled.fillColor)[3] - 0.4) < 0.01)
        #expect(styled.lineWidth == 2)

        let plain = try #require(
            GeoJSONMapView.renderer(
                for: contents.overlays[1].overlay,
                style: contents.overlays[1].style,
                palette: palette
            ) as? MKPolygonRenderer
        )
        #expect(plain.strokeColor == palette.blue)
        #expect(abs(rgba(plain.fillColor)[3] - 0.22) < 0.01)
    }

    @Test func propertiesThatArriveAsBytesAreReadOnce() {
        // A multi-line raw string: the `"#` of a hex colour would end `#"…"#`.
        let style = GeoJSONSimpleStyle(
            properties: Data(#"""
            {"stroke":"#123456","title":"Leg 2"}
            """#.utf8)
        )
        #expect(style.stroke != nil)
        #expect(style.title == "Leg 2")
        #expect(GeoJSONSimpleStyle(properties: Data("not json".utf8)).stroke == nil)
        #expect(GeoJSONSimpleStyle(properties: nil).title == nil)
    }
}

private extension MKPolyline {
    /// The line's coordinates, for a test that asks whether two lines meet.
    var coordinates: [CLLocationCoordinate2D] {
        let points = points()
        return (0 ..< pointCount).map { points[$0].coordinate }
    }
}

/// A marker's `marker-size` scales the marker, its colours and glyph are the
/// feature's, and a reused view never keeps the last marker's look.
///
/// MapKit centres an unscaled marker half its height above the coordinate, which
/// puts its tail on the coordinate (measured in the simulator: `centerOffset`
/// `(0, -bounds.height / 2)`). A scaled marker's tail is half the growth further
/// down, so the view moves up by that much again to stay on its place.
@MainActor
@Suite("GeoJSON map markers")
struct GeoJSONMapMarkerTests {
    private func marker(_ properties: [String: Any] = [:]) throws -> GeoJSONMarkerAnnotationView {
        let propertiesJSON = String(decoding: try JSONSerialization.data(withJSONObject: properties), as: UTF8.self)
        let text = """
        {"type":"FeatureCollection","features":[{"type":"Feature","properties":\(propertiesJSON),"geometry":{"type":"Point","coordinates":[-122.3380,47.6830]}}]}
        """
        let map = GeoJSONMapView(plan: GeoJSONViewerPlan.resolved(path: "waypoint.geojson", text: text))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 220))
        window.addSubview(map)
        map.frame = window.bounds
        window.isHidden = false
        map.layoutIfNeeded()
        let mapView = try #require(map.subviews.compactMap { $0 as? MKMapView }.first)
        let annotation = try #require(mapView.annotations.first)
        let view = try #require(map.mapView(mapView, viewFor: annotation) as? GeoJSONMarkerAnnotationView)
        // A view outside a hierarchy never lays out, and the size is applied in
        // `layoutSubviews`.
        window.addSubview(view)
        view.layoutIfNeeded()
        return view
    }

    @Test func markerSizeScalesTheMarkerAndKeepsItsTailOnTheCoordinate() throws {
        let medium = try marker(["title": "Water fountain"])
        #expect(medium.transform.a == 1)
        #expect(medium.centerOffset.y == -medium.bounds.height / 2)

        let large = try marker(["title": "Water fountain", "marker-size": "large"])
        #expect(large.transform.a == 1.25)
        let tail = large.centerOffset.y + large.bounds.height * 1.25 / 2
        #expect(abs(tail) < 0.01, "marker tail sat \(tail) pt off the coordinate")

        let small = try marker(["title": "Water fountain", "marker-size": "small"])
        #expect(small.transform.a < 1)
        #expect(abs(small.centerOffset.y + small.bounds.height * 0.8 / 2) < 0.01)
    }

    @Test func aMarkerDrawsItsOwnColourAndGlyph() throws {
        let symbol = try marker(["marker-color": "#ff8800", "marker-symbol": "water"])
        #expect(symbol.markerTintColor == UIColor(red: 1, green: 0x88 / 255.0, blue: 0, alpha: 1))
        #expect(symbol.glyphImage != nil)
        #expect(symbol.glyphText == nil)

        let character = try marker(["marker-symbol": "☕"])
        #expect(character.glyphText == "☕")
        #expect(character.glyphImage == nil)

        let plain = try marker(["title": "No symbol"])
        #expect(plain.glyphImage == nil)
        #expect(plain.glyphText == nil)
    }
}

/// A screenshot preview that cannot draw is worse than none: the two map pages
/// must load, and the styled one must be the document they describe — 2,000
/// coloured segments, a park, and four titled markers.
@MainActor
@Suite("GeoJSON map preview fixtures")
struct GeoJSONMapPreviewFixtureTests {
    private func load(_ text: String) -> GeoJSONMapModel.Contents {
        GeoJSONMapModel.load(GeoJSONViewerPlan.resolved(path: "preview.geojson", text: text))
    }

    @Test func theStyledPageDrawsATwoThousandSegmentTrackAParkAndFourMarkers() {
        let styled = load(GeoJSONMapsPreviewFixture.styledGeoJSON)
        #expect(styled.failure == nil)
        let lines = styled.overlays.compactMap { $0.overlay as? MKPolyline }
        // Every one of the 2,000 segments is on the track: a joined run of n
        // segments holds n + 1 points, so the count less the runs is the segments.
        #expect(lines.reduce(0) { $0 + $1.pointCount } - lines.count == 2_000)
        #expect(lines.count < 100, "the track joined into \(lines.count) runs")
        #expect(styled.overlays.count == lines.count + 1, "the track and the park")
        #expect(styled.annotations.count == 4)
        #expect(styled.annotations.compactMap(\.title).count == 4)
        // Three colours of pace are enough to see the track is split by colour.
        let strokes = Set(styled.overlays.compactMap { $0.style.stroke })
        #expect(strokes.count == 5)
    }

    @Test func theUnstyledPageDrawsWithTheMapsOwnLook() {
        let plain = load(GeoJSONMapsPreviewFixture.plainGeoJSON)
        #expect(plain.failure == nil)
        #expect(plain.overlays.count == 2)
        #expect(plain.annotations.count == 1)
        // The page names titles and nothing that draws.
        #expect(plain.overlays.allSatisfy {
            $0.style.stroke == nil && $0.style.fill == nil && $0.style.strokeWidth == nil
        })
    }
}
