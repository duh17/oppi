import Foundation

/// The [simplestyle-spec](https://github.com/mapbox/simplestyle-spec) 1.1 keys
/// on one GeoJSON feature, read from `properties`.
///
/// Every key is optional, and a value that does not parse is dropped rather
/// than drawn wrong: a feature with `"stroke": "not a colour"` draws in the
/// map's own colour, the same as a feature with no style at all. Colours are
/// CSS text read by the chart engine's parser (`VegaLiteColor`), so `#f00`,
/// `#ff0000`, `#ff000080`, `rgb(255 0 0)` and the common named colours work.
struct GeoJSONSimpleStyle: Equatable, Sendable {
    /// `marker-size`: how large a marker draws. Anything else is ignored.
    enum MarkerSize: String, Sendable {
        case small
        case medium
        case large

        /// The scale a standard marker view draws at.
        var scale: CGFloat {
            switch self {
            case .small: 0.8
            case .medium: 1
            case .large: 1.25
            }
        }
    }

    /// What a marker shows inside it.
    enum MarkerGlyph: Equatable, Sendable {
        /// An SF Symbol name, from a Maki name the map has a symbol for.
        case symbol(String)
        /// One or two characters, which is what `MKMarkerAnnotationView.glyphText`
        /// takes: an emoji or a letter the document chose.
        case character(String)
    }

    /// No style at all: the map's own look.
    static let none = GeoJSONSimpleStyle()

    var stroke: VegaLiteColor?
    /// Points of line width. Kept to 0...40 so a document cannot ask for a
    /// stroke that covers the screen.
    var strokeWidth: Double?
    /// 0...1, multiplied into the stroke colour.
    var strokeOpacity: Double?
    var fill: VegaLiteColor?
    /// 0...1, multiplied into the fill colour.
    var fillOpacity: Double?
    var markerColor: VegaLiteColor?
    /// `marker-symbol` as written; `glyph` resolves it for MapKit.
    var markerSymbol: String?
    var markerSize: MarkerSize?
    /// The marker callout's title.
    var title: String?
    /// The marker callout's second line.
    var description: String?

    init() {}

    /// The feature's properties as `MKGeoJSONFeature` hands them over: the
    /// bytes between `"properties"` and their closing brace.
    init(properties data: Data?) {
        let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        self.init(properties: object ?? [:])
    }

    init(properties: [String: Any]) {
        stroke = Self.color(properties["stroke"])
        strokeWidth = Self.width(properties["stroke-width"])
        strokeOpacity = Self.opacity(properties["stroke-opacity"])
        fill = Self.color(properties["fill"])
        fillOpacity = Self.opacity(properties["fill-opacity"])
        markerColor = Self.color(properties["marker-color"])
        markerSymbol = Self.text(properties["marker-symbol"])
        markerSize = Self.text(properties["marker-size"]).flatMap { MarkerSize(rawValue: $0.lowercased()) }
        // `title` is simplestyle's; `name` is what togeojson and hand-written
        // files use for the same thing, and the upper-case keys are what
        // exports of some map tools carry.
        title = Self.text(properties["title"])
            ?? Self.text(properties["name"])
            ?? Self.text(properties["NAME"])
            ?? Self.text(properties["Title"])
        description = Self.text(properties["description"])
    }

    /// Whether `other` draws a line the same way, which is what lets two joined
    /// segments be one overlay: the same colour, width and opacity, whichever of
    /// `stroke` or `fill` they took it from.
    func drawsSameLine(as other: Self) -> Bool {
        (stroke ?? fill) == (other.stroke ?? other.fill)
            && strokeWidth == other.strokeWidth
            && strokeOpacity == other.strokeOpacity
    }

    /// The marker glyph MapKit draws, or nil for a plain marker.
    var glyph: MarkerGlyph? {
        guard let markerSymbol else { return nil }
        if let symbol = Self.symbols[markerSymbol.lowercased()] {
            return .symbol(symbol)
        }
        // `glyphText` shows at most two characters, so a short string that is
        // not a Maki name is drawn as it is: an emoji, a star, a leg letter.
        guard markerSymbol.count <= 2 else { return nil }
        return .character(markerSymbol)
    }

    /// Maki names, which is what `marker-symbol` carries, and the SF Symbol
    /// that says the same thing. A name not here draws a plain marker.
    private static let symbols: [String: String] = [
        "airport": "airplane",
        "bar": "wineglass.fill",
        "bicycle": "bicycle",
        "bus": "bus.fill",
        "cafe": "cup.and.saucer.fill",
        "camera": "camera.fill",
        "circle": "circle.fill",
        "cross": "cross.fill",
        "fire-station": "flame.fill",
        "fuel": "fuelpump.fill",
        "heart": "heart.fill",
        "home": "house.fill",
        "hospital": "cross.case.fill",
        "lodging": "bed.double.fill",
        "mountain": "mountain.2.fill",
        "museum": "building.columns.fill",
        "music": "music.note",
        "park": "tree.fill",
        "parking": "parkingsign",
        "rail": "tram.fill",
        "restaurant": "fork.knife",
        "school": "graduationcap.fill",
        "shop": "cart.fill",
        "square": "square.fill",
        "star": "star.fill",
        "swimming": "figure.pool.swim",
        "triangle": "triangle.fill",
        "water": "drop.fill",
    ]

    private static func text(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func color(_ value: Any?) -> VegaLiteColor? {
        text(value).flatMap { VegaLiteColor(css: $0) }
    }

    /// A number or a numeric string, as some writers emit `"stroke-width": "3"`.
    private static func number(_ value: Any?) -> Double? {
        let number: Double?
        if let double = value as? Double {
            number = double
        } else if let int = value as? Int {
            number = Double(int)
        } else if let string = text(value) {
            number = Double(string)
        } else {
            number = nil
        }
        guard let number, number.isFinite else { return nil }
        return number
    }

    private static func width(_ value: Any?) -> Double? {
        guard let width = number(value), (0 ... 40).contains(width) else { return nil }
        return width
    }

    private static func opacity(_ value: Any?) -> Double? {
        guard let opacity = number(value), (0 ... 1).contains(opacity) else { return nil }
        return opacity
    }
}
