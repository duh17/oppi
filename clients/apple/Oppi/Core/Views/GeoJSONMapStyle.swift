import UIKit

/// A feature's simplestyle properties resolved against the app's theme: what
/// MapKit draws, with today's look for every key the feature leaves out.
///
/// The defaults are the app's accent blue, a 3 pt line (2 pt for a polygon's
/// edge) and the light 0.22 wash a polygon fills with — the colours and widths
/// this map drew before it read styles at all.
struct GeoJSONMapStyle: Equatable {
    /// Already carries its opacity, so a renderer sets it as it is.
    let stroke: UIColor
    let strokeWidth: CGFloat
    let fill: UIColor
    let markerColor: UIColor
    let glyph: GeoJSONSimpleStyle.MarkerGlyph?
    let markerScale: CGFloat

    /// - Parameter isArea: a polygon or multipolygon, whose edge is thinner and
    ///   whose fill is drawn at all.
    init(_ style: GeoJSONSimpleStyle, isArea: Bool, palette: ThemeUIKitPalette) {
        // A feature that names one colour colours all of itself; one that names
        // both is drawn as it says.
        self.stroke = Self.painted(style.stroke ?? style.fill, theme: palette.blue, opacity: style.strokeOpacity ?? 1)
        self.strokeWidth = style.strokeWidth.map { CGFloat($0) } ?? (isArea ? 2 : 3)
        self.fill = Self.painted(style.fill ?? style.stroke, theme: palette.blue, opacity: style.fillOpacity ?? 0.22)
        self.markerColor = Self.painted(style.markerColor, theme: palette.blue, opacity: 1)
        self.glyph = style.glyph
        self.markerScale = style.markerSize?.scale ?? 1
    }

    /// The style's colour at `opacity`, or the theme's colour there when the
    /// feature names none. A style colour keeps its own alpha (`#rrggbbaa`,
    /// `rgba(…)`) under the opacity; the theme's accents are opaque.
    private static func painted(_ color: VegaLiteColor?, theme: UIColor, opacity: Double) -> UIColor {
        guard let color else { return theme.withAlphaComponent(CGFloat(opacity)) }
        return UIColor(red: color.r, green: color.g, blue: color.b, alpha: color.a * opacity)
    }
}
