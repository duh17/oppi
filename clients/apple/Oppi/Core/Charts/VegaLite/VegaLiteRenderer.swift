import CoreGraphics
import CoreText
import Foundation

/// Native static Vega-Lite renderer: one `GraphicalDocumentRenderer` beside
/// Mermaid, so `DocumentRenderPipeline`'s layout and raster caches,
/// background render, full screen, and export all apply.
///
/// Layout resolves scales, axes, legends, and marks for the width it is
/// given and records a display list; draw replays it. Phone rules come from
/// `ChartAxisLayout` (labels skip rather than overlap, legends wrap, the
/// value-axis title sits above the plot). Two rules come from the device
/// benchmarks (view grammar §7.3–7.4): a line or area series longer than the
/// pixel budget is reduced min-max per pixel column before it is stroked,
/// and every point is filled on its own instead of as one path.
///
/// `.still` draws everything but the selection layers: an interactive chart
/// shows that as its raster or canvas and draws the selection layers above
/// it (`VegaLiteChartInteractionView`). Its layouts are cached under their
/// own identity (`stillIdentity`), apart from the whole chart's.
struct VegaLiteRenderer: GraphicalDocumentRenderer, Sendable {
    typealias Document = VegaLiteChart
    typealias LayoutResult = VegaLiteLayout

    enum Part: Sendable { case whole, still }

    var part: Part = .whole

    static func stillIdentity(_ identity: String) -> String { identity + "|still" }

    nonisolated func layout(_ chart: VegaLiteChart, configuration: RenderConfiguration) -> VegaLiteLayout {
        VegaLiteLayoutBuilder(chart: chart, configuration: configuration).build()
    }

    nonisolated func draw(_ layout: VegaLiteLayout, in ctx: CGContext, at origin: CGPoint) {
        switch part {
        case .whole: layout.draw(in: ctx, at: origin)
        case .still: layout.draw(layout.items, in: ctx, at: origin)
        }
    }

    nonisolated func boundingBox(_ layout: VegaLiteLayout) -> CGSize {
        layout.size
    }
}

/// A laid-out chart: its size and what to draw, in order.
struct VegaLiteLayout: Sendable {
    enum Curve: Sendable { case linear, monotone }

    enum TextAlign: Sendable { case left, center, right }

    struct Text: Sendable {
        var string: String
        var origin: CGPoint
        var width: CGFloat?
        var align: TextAlign = .left
        var fontSize: CGFloat
        var bold = false
        var color: CGColor
        /// Turns the text by `radians` around `pivot`.
        var rotation: (pivot: CGPoint, radians: CGFloat)?
    }

    enum Item: Sendable {
        case rect(CGRect, fill: CGColor?, stroke: CGColor?, lineWidth: CGFloat, corners: Corners, clip: CGRect?)
        case line([CGPoint], curve: Curve, stroke: CGColor, width: CGFloat, dash: [CGFloat], clip: CGRect?)
        case area(top: [CGPoint], bottom: [CGPoint], curve: Curve, fill: CGColor, clip: CGRect?)
        case symbol(CGPoint, radius: CGFloat, shape: String, fill: CGColor?, stroke: (color: CGColor, width: CGFloat)?, clip: CGRect?)
        case segment(CGPoint, CGPoint, stroke: CGColor, width: CGFloat, dash: [CGFloat], clip: CGRect?)
        case text(Text, clip: CGRect?)
        case gradient(CGRect, colors: [CGColor])
        case sector(VegaLiteHitIndex.Sector, fill: CGColor, clip: CGRect?)
    }

    struct Corners: Sendable {
        var topLeft: CGFloat = 0, topRight: CGFloat = 0, bottomRight: CGFloat = 0, bottomLeft: CGFloat = 0
        var isZero: Bool { topLeft == 0 && topRight == 0 && bottomRight == 0 && bottomLeft == 0 }
    }

    let size: CGSize
    /// Everything but the selection layers, in drawing order.
    let items: [Item]
    /// The selection layers with nothing selected, drawn over `items`.
    let selectionItems: [Item]
    /// Rows drawn after reduction versus rows given, when a series was reduced.
    let reduction: (from: Int, to: Int)?
    /// Number of marks drawn, for tests and accessibility.
    let markCount: Int
    /// Hit targets, the readout, and the selection layers drawn again.
    let interaction: VegaLiteInteraction

    // MARK: Drawing

    /// The whole chart with nothing selected.
    func draw(in ctx: CGContext, at origin: CGPoint) {
        draw(items + selectionItems, in: ctx, at: origin)
    }

    func draw(_ items: [Item], in ctx: CGContext, at origin: CGPoint) {
        ctx.saveGState()
        ctx.translateBy(x: origin.x, y: origin.y)
        ctx.clip(to: CGRect(origin: .zero, size: size))
        for item in items {
            draw(item, in: ctx)
        }
        ctx.restoreGState()
    }

    private func draw(_ item: Item, in ctx: CGContext) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        switch item {
        case .rect(let rect, let fill, let stroke, let lineWidth, let corners, let clip):
            if let clip { ctx.clip(to: clip) }
            let path = Self.roundedRect(rect, corners)
            if let fill {
                ctx.setFillColor(fill)
                ctx.addPath(path)
                ctx.fillPath()
            }
            if let stroke, lineWidth > 0 {
                ctx.setStrokeColor(stroke)
                ctx.setLineWidth(lineWidth)
                ctx.addPath(path)
                ctx.strokePath()
            }
        case .line(let points, let curve, let stroke, let width, let dash, let clip):
            guard points.count >= 2 else { return }
            if let clip { ctx.clip(to: clip) }
            let path = CGMutablePath()
            Self.add(points, curve: curve, to: path, move: true)
            ctx.setStrokeColor(stroke)
            ctx.setLineWidth(width)
            ctx.setLineJoin(.round)
            ctx.setLineCap(dash.isEmpty ? .round : .butt)
            if !dash.isEmpty { ctx.setLineDash(phase: 0, lengths: dash) }
            ctx.addPath(path)
            ctx.strokePath()
        case .area(let top, let bottom, let curve, let fill, let clip):
            guard top.count >= 2 else { return }
            if let clip { ctx.clip(to: clip) }
            let path = CGMutablePath()
            Self.add(top, curve: curve, to: path, move: true)
            Self.add(bottom.reversed(), curve: curve, to: path, move: false)
            path.closeSubpath()
            ctx.setFillColor(fill)
            ctx.addPath(path)
            ctx.fillPath()
        case .symbol(let center, let radius, let shape, let fill, let stroke, let clip):
            if let clip { ctx.clip(to: clip) }
            let path = Self.symbolPath(shape, center: center, radius: radius)
            if let fill {
                ctx.setFillColor(fill)
                ctx.addPath(path)
                ctx.fillPath()
            }
            if let stroke, stroke.width > 0 {
                ctx.setStrokeColor(stroke.color)
                ctx.setLineWidth(stroke.width)
                ctx.addPath(path)
                ctx.strokePath()
            }
        case .segment(let a, let b, let stroke, let width, let dash, let clip):
            if let clip { ctx.clip(to: clip) }
            ctx.setStrokeColor(stroke)
            ctx.setLineWidth(width)
            if !dash.isEmpty { ctx.setLineDash(phase: 0, lengths: dash) }
            ctx.move(to: a)
            ctx.addLine(to: b)
            ctx.strokePath()
        case .text(let text, let clip):
            if let clip { ctx.clip(to: clip) }
            if let rotation = text.rotation {
                ctx.translateBy(x: rotation.pivot.x, y: rotation.pivot.y)
                ctx.rotate(by: rotation.radians)
                ctx.translateBy(x: -rotation.pivot.x, y: -rotation.pivot.y)
            }
            let font = VegaLiteLayoutBuilder.font(size: text.fontSize, bold: text.bold)
            let alignment: MermaidTextUtils.TextAlignment = switch text.align {
            case .left: .left
            case .center: .center
            case .right: .right
            }
            MermaidTextUtils.drawText(
                text.string,
                at: text.origin,
                width: text.width,
                font: font,
                fontSize: text.fontSize,
                foregroundColor: text.color,
                alignment: alignment,
                in: ctx
            )
        case .sector(let sector, let fill, let clip):
            if let clip { ctx.clip(to: clip) }
            // Angles run clockwise from twelve o'clock; in this y-down space an
            // increasing Core Graphics angle sweeps clockwise.
            ctx.move(to: sector.center)
            ctx.addArc(
                center: sector.center, radius: sector.radius,
                startAngle: sector.start - .pi / 2, endAngle: sector.end - .pi / 2, clockwise: false
            )
            ctx.closePath()
            ctx.setFillColor(fill)
            ctx.fillPath()
        case .gradient(let rect, let colors):
            guard colors.count >= 2,
                  let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil)
            else { return }
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil))
            ctx.clip()
            ctx.drawLinearGradient(gradient, start: CGPoint(x: rect.minX, y: rect.midY), end: CGPoint(x: rect.maxX, y: rect.midY), options: [])
        }
    }

    static func roundedRect(_ rect: CGRect, _ c: Corners) -> CGPath {
        guard !c.isZero else { return CGPath(rect: rect, transform: nil) }
        let r = rect.standardized
        func clamp(_ v: CGFloat) -> CGFloat { min(v, r.width / 2, r.height / 2) }
        let tl = clamp(c.topLeft), tr = clamp(c.topRight), br = clamp(c.bottomRight), bl = clamp(c.bottomLeft)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: r.minX + tl, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX - tr, y: r.minY))
        path.addArc(tangent1End: CGPoint(x: r.maxX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.minY + tr), radius: tr)
        path.addLine(to: CGPoint(x: r.maxX, y: r.maxY - br))
        path.addArc(tangent1End: CGPoint(x: r.maxX, y: r.maxY), tangent2End: CGPoint(x: r.maxX - br, y: r.maxY), radius: br)
        path.addLine(to: CGPoint(x: r.minX + bl, y: r.maxY))
        path.addArc(tangent1End: CGPoint(x: r.minX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.maxY - bl), radius: bl)
        path.addLine(to: CGPoint(x: r.minX, y: r.minY + tl))
        path.addArc(tangent1End: CGPoint(x: r.minX, y: r.minY), tangent2End: CGPoint(x: r.minX + tl, y: r.minY), radius: tl)
        path.closeSubpath()
        return path
    }

    /// Appends `points` as a polyline or d3's monotone-x cubic.
    static func add(_ points: [CGPoint], curve: Curve, to path: CGMutablePath, move: Bool) {
        guard let first = points.first else { return }
        if move { path.move(to: first) } else { path.addLine(to: first) }
        guard curve == .monotone, points.count > 2 else {
            for point in points.dropFirst() { path.addLine(to: point) }
            return
        }
        let n = points.count
        var tangents = [CGFloat](repeating: 0, count: n)
        func slope3(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint) -> CGFloat {
            let h0 = p1.x - p0.x, h1 = p2.x - p1.x
            guard h0 != 0 || h1 != 0 else { return 0 }
            let s0 = h0 != 0 ? (p1.y - p0.y) / h0 : 0
            let s1 = h1 != 0 ? (p2.y - p1.y) / h1 : 0
            let p = (s0 * h1 + s1 * h0) / (h0 + h1)
            let sign: CGFloat = (s0 > 0 ? 1 : s0 < 0 ? -1 : 0) + (s1 > 0 ? 1 : s1 < 0 ? -1 : 0)
            let value = sign * min(abs(s0), abs(s1), 0.5 * abs(p))
            return value.isFinite ? value : 0
        }
        for i in 1..<(n - 1) { tangents[i] = slope3(points[i - 1], points[i], points[i + 1]) }
        func slope2(_ p0: CGPoint, _ p1: CGPoint, _ t: CGFloat) -> CGFloat {
            let h = p1.x - p0.x
            return h != 0 ? (3 * (p1.y - p0.y) / h - t) / 2 : t
        }
        tangents[0] = slope2(points[0], points[1], tangents[1])
        tangents[n - 1] = slope2(points[n - 2], points[n - 1], tangents[n - 2])
        for i in 0..<(n - 1) {
            let p0 = points[i], p1 = points[i + 1]
            let dx = (p1.x - p0.x) / 3
            path.addCurve(
                to: p1,
                control1: CGPoint(x: p0.x + dx, y: p0.y + dx * tangents[i]),
                control2: CGPoint(x: p1.x - dx, y: p1.y - dx * tangents[i + 1])
            )
        }
    }

    static func symbolPath(_ shape: String, center c: CGPoint, radius r: CGFloat) -> CGPath {
        switch shape {
        case "square":
            return CGPath(rect: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r), transform: nil)
        case "diamond":
            let path = CGMutablePath()
            path.addLines(between: [CGPoint(x: c.x, y: c.y - r * 1.3), CGPoint(x: c.x + r, y: c.y), CGPoint(x: c.x, y: c.y + r * 1.3), CGPoint(x: c.x - r, y: c.y)])
            path.closeSubpath()
            return path
        case "triangle-up", "triangle":
            let path = CGMutablePath()
            path.addLines(between: [CGPoint(x: c.x, y: c.y - r * 1.2), CGPoint(x: c.x + r * 1.1, y: c.y + r * 0.8), CGPoint(x: c.x - r * 1.1, y: c.y + r * 0.8)])
            path.closeSubpath()
            return path
        case "triangle-down":
            let path = CGMutablePath()
            path.addLines(between: [CGPoint(x: c.x, y: c.y + r * 1.2), CGPoint(x: c.x + r * 1.1, y: c.y - r * 0.8), CGPoint(x: c.x - r * 1.1, y: c.y - r * 0.8)])
            path.closeSubpath()
            return path
        case "cross":
            let a = r * 0.35
            let path = CGMutablePath()
            path.addLines(between: [
                CGPoint(x: c.x - a, y: c.y - r), CGPoint(x: c.x + a, y: c.y - r), CGPoint(x: c.x + a, y: c.y - a),
                CGPoint(x: c.x + r, y: c.y - a), CGPoint(x: c.x + r, y: c.y + a), CGPoint(x: c.x + a, y: c.y + a),
                CGPoint(x: c.x + a, y: c.y + r), CGPoint(x: c.x - a, y: c.y + r), CGPoint(x: c.x - a, y: c.y + a),
                CGPoint(x: c.x - r, y: c.y + a), CGPoint(x: c.x - r, y: c.y - a), CGPoint(x: c.x - a, y: c.y - a),
            ])
            path.closeSubpath()
            return path
        default:
            return CGPath(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r), transform: nil)
        }
    }
}
