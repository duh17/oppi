import CoreGraphics
import Foundation

/// The scenegraph the Vega engine drew for a chart outside the native subset
/// (`VegaEngine`), as `VegaEngineBridge.js` exports it: Vega's tree of mark
/// nodes and group items, with each path-like item's outline already an SVG
/// path from Vega's own generators, each text's lines already truncated, and
/// the tap readout of every interactive mark item. `VegaSceneLayout` turns it
/// into the native display list in the app's theme.
///
/// Coordinates are Vega's: a group item's children sit relative to it, and
/// the root group sits at `origin`.
struct VegaScene: Decodable, Equatable, Sendable {
    let width: CGFloat
    let height: CGFloat
    let originX: CGFloat
    let originY: CGFloat
    let root: Mark
    /// Vega-Lite's compile warnings, for the log.
    let warnings: [String]
    /// Legend entries (`Group.entry.value`) whose series are hidden.
    var hidden: Set<VegaLiteValue> = []
    /// The spec's title, for the card and accessibility; Vega draws its own.
    var title: String?

    private enum CodingKeys: String, CodingKey {
        case width, height, originX, originY, root, warnings
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        width = try c.decode(CGFloat.self, forKey: .width)
        height = try c.decode(CGFloat.self, forKey: .height)
        originX = try c.decodeIfPresent(CGFloat.self, forKey: .originX) ?? 0
        originY = try c.decodeIfPresent(CGFloat.self, forKey: .originY) ?? 0
        root = try c.decode(Mark.self, forKey: .root)
        warnings = try c.decodeIfPresent([String].self, forKey: .warnings) ?? []
    }

    /// Items in the scene, for the loader's cache cost.
    var itemCount: Int { root.itemCount }

    /// A mark node: its type, its role (`mark` for data marks, `axis-label`,
    /// `legend-symbol`, ...), and its items. A `group` mark's items are groups.
    struct Mark: Decodable, Equatable, Sendable {
        let type: String
        let role: String
        let clip: Bool
        let zindex: Double
        let interactive: Bool
        /// A line, area or trail: one outline for all its items, styled by the first.
        let path: String?
        let style: Style?
        /// A series' value in its colour legend (`Item.key`).
        let key: String?
        let groups: [Group]
        let items: [Item]

        private enum CodingKeys: String, CodingKey {
            case type, role, clip, zindex, interactive, path, style, key, items
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try c.decode(String.self, forKey: .type)
            role = try c.decodeIfPresent(String.self, forKey: .role) ?? ""
            clip = try c.decodeIfPresent(Bool.self, forKey: .clip) ?? false
            zindex = try c.decodeIfPresent(Double.self, forKey: .zindex) ?? 0
            interactive = try c.decodeIfPresent(Bool.self, forKey: .interactive) ?? true
            path = try c.decodeIfPresent(String.self, forKey: .path)
            style = try c.decodeIfPresent(Style.self, forKey: .style)
            key = try c.decodeIfPresent(String.self, forKey: .key)
            if type == "group" {
                groups = try c.decodeIfPresent([Group].self, forKey: .items) ?? []
                items = []
            } else {
                groups = []
                items = try c.decodeIfPresent([Item].self, forKey: .items) ?? []
            }
        }

        var itemCount: Int { items.count + groups.reduce(0) { $0 + 1 + $1.marks.reduce(0) { $0 + $1.itemCount } } }
    }

    /// A group item: an origin for its marks, an optional background and
    /// clip, and for a legend entry the value it names.
    struct Group: Decodable, Equatable, Sendable {
        let x: CGFloat
        let y: CGFloat
        let width: CGFloat?
        let height: CGFloat?
        let clip: Bool
        let cornerRadius: CGFloat
        /// Its stroke draws over its marks, not under them.
        let strokeForeground: Bool
        let style: Style
        /// Set on an entry of a fill or stroke colour legend only.
        let entry: Entry?
        let marks: [Mark]

        struct Entry: Decodable, Equatable, Sendable {
            let label: String
            let value: String
        }

        private enum CodingKeys: String, CodingKey {
            case x, y, width, height, clip, cornerRadius, strokeForeground, entry, marks
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            x = try c.decodeIfPresent(CGFloat.self, forKey: .x) ?? 0
            y = try c.decodeIfPresent(CGFloat.self, forKey: .y) ?? 0
            width = try c.decodeIfPresent(CGFloat.self, forKey: .width)
            height = try c.decodeIfPresent(CGFloat.self, forKey: .height)
            clip = try c.decodeIfPresent(Bool.self, forKey: .clip) ?? false
            cornerRadius = try c.decodeIfPresent(CGFloat.self, forKey: .cornerRadius) ?? 0
            strokeForeground = try c.decodeIfPresent(Bool.self, forKey: .strokeForeground) ?? false
            entry = try c.decodeIfPresent(Entry.self, forKey: .entry)
            marks = try c.decodeIfPresent([Mark].self, forKey: .marks) ?? []
            style = try Style(from: decoder)
        }
    }

    /// A leaf item: what its mark type reads, plus its style.
    struct Item: Decodable, Equatable, Sendable {
        let x: CGFloat
        let y: CGFloat
        let x2: CGFloat?
        let y2: CGFloat?
        let width: CGFloat?
        let height: CGFloat?
        /// A rect's outline in its group's space; an arc's, symbol's or
        /// path's around its own `x`, `y`, turned by `angle`.
        let path: String?
        let angle: CGFloat
        let startAngle: CGFloat?
        let endAngle: CGFloat?
        let outerRadius: CGFloat?
        // Text
        let lines: [String]?
        let dx: CGFloat
        let dy: CGFloat
        let radius: CGFloat
        let theta: CGFloat
        let align: String?
        let baseline: String?
        let fontSize: CGFloat?
        let fontWeight: String?
        let lineHeight: CGFloat?
        // Image
        let url: String?
        let aspect: Bool
        /// The tap readout, for an interactive data mark.
        let readout: [String]?
        /// A data mark's value in its colour legend: the chip with this value
        /// (`Group.Entry.value`) hides it. Nil for a mark no colour legend names.
        let key: String?
        let style: Style

        private enum CodingKeys: String, CodingKey {
            case x, y, x2, y2, width, height, path, angle, startAngle, endAngle, outerRadius
            case lines, dx, dy, radius, theta, align, baseline, fontSize, fontWeight, lineHeight
            case url, aspect, readout, key
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func number(_ key: CodingKeys) throws -> CGFloat? { try c.decodeIfPresent(CGFloat.self, forKey: key) }
            x = try number(.x) ?? 0
            y = try number(.y) ?? 0
            x2 = try number(.x2)
            y2 = try number(.y2)
            width = try number(.width)
            height = try number(.height)
            path = try c.decodeIfPresent(String.self, forKey: .path)
            angle = try number(.angle) ?? 0
            startAngle = try number(.startAngle)
            endAngle = try number(.endAngle)
            outerRadius = try number(.outerRadius)
            lines = try c.decodeIfPresent([String].self, forKey: .lines)
            dx = try number(.dx) ?? 0
            dy = try number(.dy) ?? 0
            radius = try number(.radius) ?? 0
            theta = try number(.theta) ?? 0
            align = try c.decodeIfPresent(String.self, forKey: .align)
            baseline = try c.decodeIfPresent(String.self, forKey: .baseline)
            fontSize = try number(.fontSize)
            if let weight = try? c.decodeIfPresent(String.self, forKey: .fontWeight) {
                fontWeight = weight
            } else {
                fontWeight = try c.decodeIfPresent(Double.self, forKey: .fontWeight).map { String(Int($0)) }
            }
            lineHeight = try number(.lineHeight)
            url = try c.decodeIfPresent(String.self, forKey: .url)
            aspect = try c.decodeIfPresent(Bool.self, forKey: .aspect) ?? true
            readout = try c.decodeIfPresent([String].self, forKey: .readout)
            key = try c.decodeIfPresent(String.self, forKey: .key)
            style = try Style(from: decoder)
        }
    }

    /// Fill and stroke as Vega's canvas renderer reads them.
    struct Style: Decodable, Equatable, Sendable {
        let fill: Paint?
        let stroke: Paint?
        let opacity: CGFloat
        let fillOpacity: CGFloat
        let strokeOpacity: CGFloat
        let strokeWidth: CGFloat
        let strokeDash: [CGFloat]
        let strokeDashOffset: CGFloat
        let strokeCap: String?
        let strokeJoin: String?
        let strokeMiterLimit: CGFloat

        private enum CodingKeys: String, CodingKey {
            case fill, stroke, opacity, fillOpacity, strokeOpacity, strokeWidth, strokeDash, strokeDashOffset
            case strokeCap, strokeJoin, strokeMiterLimit
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            fill = try c.decodeIfPresent(Paint.self, forKey: .fill)
            stroke = try c.decodeIfPresent(Paint.self, forKey: .stroke)
            opacity = try c.decodeIfPresent(CGFloat.self, forKey: .opacity) ?? 1
            fillOpacity = try c.decodeIfPresent(CGFloat.self, forKey: .fillOpacity) ?? 1
            strokeOpacity = try c.decodeIfPresent(CGFloat.self, forKey: .strokeOpacity) ?? 1
            strokeWidth = try c.decodeIfPresent(CGFloat.self, forKey: .strokeWidth) ?? 1
            strokeDash = (try? c.decodeIfPresent([CGFloat].self, forKey: .strokeDash)) ?? []
            strokeDashOffset = try c.decodeIfPresent(CGFloat.self, forKey: .strokeDashOffset) ?? 0
            strokeCap = try c.decodeIfPresent(String.self, forKey: .strokeCap)
            strokeJoin = try c.decodeIfPresent(String.self, forKey: .strokeJoin)
            strokeMiterLimit = try c.decodeIfPresent(CGFloat.self, forKey: .strokeMiterLimit) ?? 4
        }

        /// The colour it is drawn in, fill first: a legend chip's colour.
        var color: String? {
            if case .color(let fill)? = fill, !VegaSceneTheme.isClear(fill) { return fill }
            if case .color(let stroke)? = stroke, !VegaSceneTheme.isClear(stroke) { return stroke }
            return nil
        }
    }

    enum Paint: Decodable, Equatable, Sendable {
        case color(String)
        case gradient(Gradient)

        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let text = try? c.decode(String.self) {
                self = .color(text)
            } else {
                self = .gradient(try c.decode(Gradient.self))
            }
        }
    }

    struct Gradient: Decodable, Equatable, Sendable {
        struct Stop: Decodable, Equatable, Sendable {
            let offset: CGFloat
            let color: String
        }

        let gradient: String
        let x1: CGFloat?
        let y1: CGFloat?
        let x2: CGFloat?
        let y2: CGFloat?
        let r1: CGFloat?
        let r2: CGFloat?
        let stops: [Stop]
    }
}

/// The Vega-Lite config the engine draws with, and the theme it stands for.
///
/// The engine draws once per chart, whatever the theme: its colours are
/// placeholder tokens (`#fe00..`) that `color(_:theme:)` maps to the theme's
/// inks when the scene is laid out, so a theme change lays out again without
/// running the engine. Sizes and fonts are the native renderer's
/// (`VegaLiteLayoutBuilder`: Helvetica, a 14 pt title, 10.5 pt labels, a 168 pt
/// plot), and categorical colours cycle the theme's diagram accents, so an
/// engine chart reads like a native one.
enum VegaSceneTheme {
    static let foreground = "#fe0001"
    static let foregroundDim = "#fe0002"
    static let grid = "#fe0003"
    static let axisLine = "#fe0004"
    static let comment = "#fe0005"
    /// `#fe0010` to `#fe0016`: `RenderTheme.diagramAccents`, in order.
    static let accents = (0..<7).map { String(format: "#fe00%02x", 0x10 + $0) }

    /// The width a single view or layer is laid out at: the native renderer's
    /// chat-bubble design width (`ChartAxisLayout`). A compound view lays out
    /// its own cells.
    static let designWidth: CGFloat = 360

    static func config() -> [String: Any] {
        let labels = 10.5, small = 11.9
        let axis: [String: Any] = [
            "labelColor": foregroundDim, "titleColor": foregroundDim, "labelFontSize": labels, "titleFontSize": small,
            "titleFontWeight": "normal", "gridColor": grid, "gridWidth": 0.5, "domainColor": axisLine, "domainWidth": 1,
            "tickColor": axisLine, "tickSize": 4, "labelPadding": 4, "titlePadding": 6,
        ]
        let legend: [String: Any] = [
            "labelColor": foregroundDim, "titleColor": foregroundDim, "labelFontSize": small, "titleFontSize": small,
            "titleFontWeight": "normal", "orient": "top", "symbolType": "square", "symbolSize": 100, "columnPadding": 12,
        ]
        return [
            "font": "Helvetica",
            "background": NSNull(),
            "padding": ["left": 16, "right": 16, "top": 8, "bottom": 8],
            "view": ["stroke": NSNull(), "continuousHeight": 168],
            "title": [
                "color": foreground, "fontSize": 14, "fontWeight": "bold", "anchor": "start", "offset": 8,
                "subtitleColor": foregroundDim, "subtitleFontSize": small,
            ] as [String: Any],
            "axis": axis,
            "axisY": ["domain": false, "ticks": false],
            "legend": legend,
            "header": ["labelColor": foregroundDim, "titleColor": foregroundDim, "labelFontSize": small, "titleFontSize": small],
            "mark": ["color": accents[0], "tooltip": ["content": "encoding"]] as [String: Any],
            "rule": ["color": foreground],
            "text": ["color": foreground],
            // Vega-Lite draws whiskers black, which a dark card hides.
            "boxplot": ["rule": ["color": foregroundDim]],
            "errorbar": ["rule": ["color": foregroundDim]],
            "range": ["category": accents],
        ]
    }

    static func isClear(_ css: String) -> Bool {
        css == "transparent" || css == "none" || css.isEmpty
    }

    /// The theme's ink for a token, else the CSS colour as written.
    static func color(_ css: String, theme: RenderTheme) -> CGColor? {
        switch css {
        case foreground: return theme.foreground
        case foregroundDim: return theme.foregroundDim
        case grid: return ChartAxisLayout.gridColor(theme)
        case axisLine: return ChartAxisLayout.axisLineColor(theme)
        case comment: return theme.comment
        default:
            if let index = accents.firstIndex(of: css) {
                let inks = theme.diagramAccents
                return inks[index % inks.count]
            }
            guard !isClear(css), let color = VegaLiteColor(css: css), color.a > 0 else { return nil }
            return color.cgColor
        }
    }
}
