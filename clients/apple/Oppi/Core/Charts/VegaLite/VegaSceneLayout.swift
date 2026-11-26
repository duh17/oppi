import CoreGraphics
import Foundation
import ImageIO

/// A Vega scene (`VegaScene`) as the native display list: groups translate
/// and clip their marks, marks draw in Vega's z-order, and each item becomes
/// a `VegaLiteLayout.Item` in the theme's inks (`VegaSceneTheme`). Vega draws
/// what the native renderer would compute — scales, axes, legends, stacks —
/// so nothing here lays anything out; it only follows Vega's canvas renderer.
///
/// Touch reads the same tree: every interactive data mark (role `mark`) is a
/// hit target carrying its tooltip readout and the view cell it sits in, and
/// each entry of a fill or stroke colour legend is a chip that hides the
/// marks whose colour field has its value (`Item.key`), never marks that only
/// share its colour. Hidden series lose their marks and targets; scales stay,
/// as in the native renderer.
struct VegaSceneLayout {
    typealias Item = VegaLiteLayout.Item

    let scene: VegaScene
    let theme: RenderTheme

    func build() -> VegaLiteLayout {
        var walk = Walk(theme: theme, hidden: scene.hidden)
        let origin = CGPoint(x: scene.originX, y: scene.originY)
        walk.collectChips(scene.root, at: origin)
        walk.draw(scene.root, at: origin, group: nil, clip: nil, dim: false)
        let size = CGSize(width: max(scene.width, 1), height: max(scene.height, 1))
        let plot = walk.cells.reduce(CGRect.null) { $0.union($1) }
        let readouts = VegaLiteInteraction.SceneReadouts(
            lines: walk.readouts, cells: walk.cells, markType: walk.markType, hiddenSeries: scene.hidden
        )
        let interaction = VegaLiteInteraction(
            scene: readouts, size: size, plot: plot.isNull ? CGRect(origin: .zero, size: size) : plot,
            targets: walk.targets, legendChips: walk.chips
        )
        return VegaLiteLayout(
            size: size, items: walk.items, selectionItems: [], reduction: nil,
            markCount: walk.markCount, interaction: interaction
        )
    }

    private struct Walk {
        let theme: RenderTheme
        let hidden: Set<VegaLiteValue>
        var items: [Item] = []
        var markCount = 0
        var targets: [VegaLiteHitIndex.Target] = []
        var readouts: [[String]] = []
        var cells: [CGRect] = []
        var chips: [VegaLiteInteraction.LegendChip] = []
        private var kinds: Set<String> = []

        init(theme: RenderTheme, hidden: Set<VegaLiteValue>) {
            self.theme = theme
            self.hidden = hidden
        }

        /// What the readout layer's cursor treats the targets as: slices,
        /// bars, or points.
        var markType: VegaLiteSpec.MarkType {
            if kinds == ["arc"] { return .arc }
            if kinds.isSubset(of: ["rect"]) { return .bar }
            return .point
        }

        // MARK: Legend

        /// Colour legend entries, as chips: the entry's bounds, its label, and
        /// the colour of its symbol. Two entries naming one value cannot tell
        /// their series apart, so then there are no chips.
        mutating func collectChips(_ mark: VegaScene.Mark, at origin: CGPoint) {
            for group in mark.groups {
                let at = CGPoint(x: origin.x + group.x, y: origin.y + group.y)
                if let entry = group.entry {
                    if let (css, frame) = Self.chip(of: group, at: at), let color = VegaSceneTheme.color(css, theme: theme) {
                        chips.append(.init(value: .string(entry.value), label: entry.label, color: color, rect: frame))
                    }
                    continue
                }
                for child in group.marks { collectChips(child, at: at) }
            }
            if Set(chips.map(\.value)).count != chips.count { chips = [] }
        }

        /// An entry's symbol colour and its chip: the entry's frame (Vega
        /// sizes it to the symbol and the label), grown to a finger's chip.
        static func chip(of entry: VegaScene.Group, at origin: CGPoint) -> (String, CGRect)? {
            let css = entry.marks.first { $0.type == "symbol" }?.items.first?.style.color
            guard let css, let width = entry.width, let height = entry.height else { return nil }
            let frame = CGRect(x: origin.x, y: origin.y, width: width, height: height)
            return (css, frame.insetBy(dx: -VegaLiteLayoutBuilder.chipPadding / 2, dy: -3))
        }

        /// Whether the legend hides the series a data mark with `key` belongs to.
        private func isHidden(_ key: String?) -> Bool {
            guard let key, !chips.isEmpty else { return false }
            return hidden.contains(.string(key))
        }

        // MARK: Drawing

        /// Draws `mark` with its group's origin at `origin`. `group` is the
        /// enclosing group's frame, which a mark with `clip` clips to.
        mutating func draw(_ mark: VegaScene.Mark, at origin: CGPoint, group: CGRect?, clip: CGRect?, dim: Bool) {
            let clip = mark.clip ? Self.intersect(clip, group) : clip
            if mark.type == "group" {
                for item in mark.groups { draw(group: item, of: mark, at: origin, clip: clip, dim: dim) }
                return
            }
            let isData = mark.role == "mark"
            if ["line", "area", "trail"].contains(mark.type) {
                drawSeries(mark, at: origin, cell: group, clip: clip, dim: dim, isData: isData)
                return
            }
            for item in mark.items {
                if isData, isHidden(item.key) { continue }
                draw(item, of: mark, at: origin, clip: clip, dim: dim)
                if isData { addTarget(item, of: mark.type, at: origin, cell: group) }
            }
        }

        private mutating func draw(group: VegaScene.Group, of mark: VegaScene.Mark, at origin: CGPoint, clip: CGRect?, dim: Bool) {
            let at = CGPoint(x: origin.x + group.x, y: origin.y + group.y)
            let frame = CGRect(origin: at, size: CGSize(width: group.width ?? 0, height: group.height ?? 0))
            let background: CGPath? = group.width != nil || group.height != nil
                ? VegaLiteLayout.roundedRect(frame, .init(
                    topLeft: group.cornerRadius, topRight: group.cornerRadius,
                    bottomRight: group.cornerRadius, bottomLeft: group.cornerRadius
                ))
                : nil
            // Vega fills a group under its marks, and strokes it under them too
            // unless its stroke is in the foreground.
            if let background { append(background, style: group.style, clip: clip, dim: dim, strokes: !group.strokeForeground) }
            let inner = group.clip ? Self.intersect(clip, frame) : clip
            // A hidden series' legend entry stays, dimmed, so it can be shown again.
            let isChip = group.entry != nil && !chips.isEmpty
            let dimmed = dim || (isChip && group.entry.map { hidden.contains(.string($0.value)) } == true)
            if isChip, let (_, chip) = Self.chip(of: group, at: at) {
                // The chip a finger toggles, drawn as the native legend draws it.
                let radius = chip.height / 2
                items.append(.rect(
                    chip, fill: theme.foreground.copy(alpha: dimmed ? 0.03 : 0.08), stroke: nil, lineWidth: 0,
                    corners: .init(topLeft: radius, topRight: radius, bottomRight: radius, bottomLeft: radius), clip: clip
                ))
            }
            // Vega draws a group's marks by z-index, stable within one.
            let marks = group.marks.enumerated().sorted { a, b in
                a.element.zindex != b.element.zindex ? a.element.zindex < b.element.zindex : a.offset < b.offset
            }
            for (_, child) in marks { draw(child, at: at, group: frame, clip: inner, dim: dimmed) }
            if let background, group.strokeForeground {
                append(background, style: group.style, clip: clip, dim: dim, fills: false)
            }
        }

        private mutating func drawSeries(
            _ mark: VegaScene.Mark, at origin: CGPoint, cell: CGRect?, clip: CGRect?, dim: Bool, isData: Bool
        ) {
            guard let d = mark.path, let style = mark.style else { return }
            if isData, isHidden(mark.key) { return }
            if let path = VegaScenePath.parse(d, transform: CGAffineTransform(translationX: origin.x, y: origin.y)) {
                append(path, style: style, clip: clip, dim: dim)
            }
            guard isData else { return }
            for item in mark.items { addTarget(item, of: mark.type, at: origin, cell: cell) }
        }

        private mutating func draw(_ item: VegaScene.Item, of mark: VegaScene.Mark, at origin: CGPoint, clip: CGRect?, dim: Bool) {
            switch mark.type {
            case "rule":
                let path = CGMutablePath()
                path.move(to: CGPoint(x: origin.x + item.x, y: origin.y + item.y))
                path.addLine(to: CGPoint(x: origin.x + (item.x2 ?? item.x), y: origin.y + (item.y2 ?? item.y)))
                append(path, style: item.style, clip: clip, dim: dim, fills: false)
            case "text":
                drawText(item, at: origin, clip: clip, dim: dim)
            case "image":
                drawImage(item, at: origin, clip: clip, dim: dim)
            default:
                guard let d = item.path else { return }
                // A rect's outline is in its group's space; the others' sit on the item.
                var transform = mark.type == "rect"
                    ? CGAffineTransform(translationX: origin.x, y: origin.y)
                    : CGAffineTransform(translationX: origin.x + item.x, y: origin.y + item.y)
                if item.angle != 0, mark.type != "rect" { transform = transform.rotated(by: item.angle * .pi / 180) }
                if let path = VegaScenePath.parse(d, transform: transform) {
                    append(path, style: item.style, clip: clip, dim: dim)
                }
            }
        }

        /// Fills, then strokes, as Vega's canvas renderer does: opacity times
        /// the fill's or stroke's own, a stroke 1 wide unless it says.
        private mutating func append(
            _ path: CGPath, style: VegaScene.Style, clip: CGRect?, dim: Bool, fills: Bool = true, strokes: Bool = true
        ) {
            let alpha = style.opacity * (dim ? 0.35 : 1)
            let fill = fills ? style.fill.flatMap { paint($0, alpha: alpha * style.fillOpacity) } : nil
            var stroke: VegaLiteLayout.Stroke?
            if strokes, case .color(let css)? = style.stroke, style.strokeWidth > 0,
               let color = ink(css, alpha: alpha * style.strokeOpacity) {
                stroke = VegaLiteLayout.Stroke(
                    color: color, width: style.strokeWidth, dash: style.strokeDash, dashPhase: style.strokeDashOffset,
                    cap: Self.cap(style.strokeCap), join: Self.join(style.strokeJoin), miterLimit: style.strokeMiterLimit
                )
            }
            guard fill != nil || stroke != nil else { return }
            items.append(.shape(VegaLiteLayout.Outline(path: path), fill: fill, stroke: stroke, clip: clip))
            markCount += 1
        }

        private func ink(_ css: String, alpha: CGFloat) -> CGColor? {
            guard alpha > 0, let color = VegaSceneTheme.color(css, theme: theme) else { return nil }
            return alpha < 1 ? color.copy(alpha: color.alpha * alpha) : color
        }

        private func paint(_ paint: VegaScene.Paint, alpha: CGFloat) -> VegaLiteLayout.Fill? {
            switch paint {
            case .color(let css):
                return ink(css, alpha: alpha).map { .color($0) }
            case .gradient(let gradient):
                let stops = gradient.stops.compactMap { stop in ink(stop.color, alpha: alpha).map { (offset: stop.offset, color: $0) } }
                guard !stops.isEmpty else { return nil }
                let kind: VegaLiteLayout.Gradient.Kind = gradient.gradient == "radial"
                    ? .radial(
                        start: CGPoint(x: gradient.x1 ?? 0.5, y: gradient.y1 ?? 0.5), startRadius: gradient.r1 ?? 0,
                        end: CGPoint(x: gradient.x2 ?? 0.5, y: gradient.y2 ?? 0.5), endRadius: gradient.r2 ?? 0.5
                    )
                    : .linear(start: CGPoint(x: gradient.x1 ?? 0, y: gradient.y1 ?? 0), end: CGPoint(x: gradient.x2 ?? 1, y: gradient.y2 ?? 0))
                return .gradient(VegaLiteLayout.Gradient(kind: kind, stops: stops))
            }
        }

        /// Vega's text placement (`vega-scenegraph` text.js): the anchor moved
        /// out by `radius` at `theta`, then `dx`, `dy` and a baseline offset
        /// from the alphabetic baseline, in the turned frame.
        private mutating func drawText(_ item: VegaScene.Item, at origin: CGPoint, clip: CGRect?, dim: Bool) {
            guard let lines = item.lines, lines.contains(where: { !$0.isEmpty }),
                  case .color(let css)? = item.style.fill,
                  let color = ink(css, alpha: item.style.opacity * item.style.fillOpacity * (dim ? 0.35 : 1)) else { return }
            let size = item.fontSize ?? 11
            guard size > 0 else { return }
            var anchor = CGPoint(x: origin.x + item.x, y: origin.y + item.y)
            if item.radius != 0 {
                let t = item.theta - .pi / 2
                anchor.x += item.radius * cos(t)
                anchor.y += item.radius * sin(t)
            }
            let lineHeight = item.lineHeight ?? size + 2
            let baseline: CGFloat = switch item.baseline {
            case "top": (0.79 * size).rounded()
            case "middle": (0.30 * size).rounded()
            case "bottom": (-0.21 * size).rounded()
            case "line-top": (0.29 * size + 0.5 * lineHeight).rounded()
            case "line-bottom": (0.29 * size - 0.5 * lineHeight).rounded()
            default: 0
            }
            let align: VegaLiteLayout.TextAlign = switch item.align {
            case "center": .center
            case "right": .right
            default: .left
            }
            let weight = item.fontWeight ?? ""
            let bold = weight == "bold" || weight == "bolder" || (Double(weight) ?? 0) >= 600
            items.append(.label(VegaLiteLayout.Label(
                lines: lines, anchor: anchor, offset: CGPoint(x: item.dx, y: item.dy + baseline),
                angle: item.angle * .pi / 180, align: align, lineHeight: lineHeight, fontSize: size, bold: bold, color: color
            ), clip: clip))
            markCount += 1
        }

        /// An image mark: inline data only. The app never fetches a URL for a chart.
        private mutating func drawImage(_ item: VegaScene.Item, at origin: CGPoint, clip: CGRect?, dim: Bool) {
            guard item.style.opacity * (dim ? 0.35 : 1) > 0,
                  let url = item.url, let source = Self.dataImageSource(url),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let pixelWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
                  let pixelHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
                  pixelWidth > 0, pixelHeight > 0 else { return }
            var size = CGSize(width: item.width ?? pixelWidth, height: item.height ?? pixelHeight)
            if item.aspect {
                let ratio = pixelWidth / pixelHeight
                if size.width / size.height > ratio { size.width = size.height * ratio } else { size.height = size.width / ratio }
            }
            guard size.width > 0, size.height > 0, let image = Self.thumbnail(source, fitting: size) else { return }
            var x = origin.x + item.x, y = origin.y + item.y
            if item.align == "center" { x -= size.width / 2 } else if item.align == "right" { x -= size.width }
            if item.baseline == "middle" { y -= size.height / 2 } else if item.baseline == "bottom" { y -= size.height }
            items.append(.image(image, CGRect(x: x, y: y, width: size.width, height: size.height), clip: clip))
            markCount += 1
        }

        /// The largest bitmap an image mark decodes to: its drawn size at the
        /// raster's 3x, never more than this on a side, whatever the data holds.
        static let maxImagePixels: CGFloat = 2048

        static func dataImageSource(_ url: String) -> CGImageSource? {
            guard url.hasPrefix("data:image/"), let comma = url.firstIndex(of: ",") else { return nil }
            let header = url[..<comma]
            let payload = String(url[url.index(after: comma)...])
            let data = header.hasSuffix(";base64")
                ? Data(base64Encoded: payload)
                : payload.removingPercentEncoding.map { Data($0.utf8) }
            guard let data else { return nil }
            return CGImageSourceCreateWithData(data as CFData, nil)
        }

        /// The image decoded no larger than `size` at 3x needs: a huge image
        /// in a small mark never costs its full bitmap.
        static func thumbnail(_ source: CGImageSource, fitting size: CGSize) -> CGImage? {
            let side = min(maxImagePixels, (max(size.width, size.height) * 3).rounded(.up))
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(side, 1),
                kCGImageSourceShouldCacheImmediately: true,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }

        // MARK: Targets

        /// A data item as a hit target: where the cursor sits on it and what
        /// a finger can land in. Text labels and items without a readout are
        /// not targets.
        private mutating func addTarget(_ item: VegaScene.Item, of type: String, at origin: CGPoint, cell: CGRect?) {
            guard let lines = item.readout, !lines.isEmpty, type != "text" else { return }
            let x = origin.x + item.x, y = origin.y + item.y
            var point = CGPoint(x: x, y: y)
            var rect: CGRect?
            var sector: VegaLiteHitIndex.Sector?
            switch type {
            case "rect":
                let frame = CGRect(x: x, y: y, width: item.width ?? 0, height: item.height ?? 0).standardized
                rect = frame
                point = CGPoint(x: frame.midX, y: frame.minY)
            case "arc":
                let start = item.startAngle ?? 0, end = item.endAngle ?? 0, radius = item.outerRadius ?? 0
                sector = VegaLiteHitIndex.Sector(center: point, radius: radius, start: min(start, end), end: max(start, end))
                let mid = (start + end) / 2
                point = CGPoint(x: x + sin(mid) * radius * 0.6, y: y - cos(mid) * radius * 0.6)
            case "rule":
                point = CGPoint(x: x, y: min(y, origin.y + (item.y2 ?? item.y)))
            default:
                break
            }
            var target = VegaLiteHitIndex.Target(row: readouts.count, point: point, rect: rect)
            target.sector = sector
            targets.append(target)
            readouts.append(lines)
            cells.append(cell ?? CGRect(origin: point, size: .zero))
            kinds.insert(type == "rect" || type == "arc" ? type : "point")
        }

        // MARK: Helpers

        private static func intersect(_ clip: CGRect?, _ frame: CGRect?) -> CGRect? {
            guard let frame else { return clip }
            guard let clip else { return frame }
            return clip.intersection(frame)
        }

        private static func cap(_ name: String?) -> CGLineCap {
            switch name {
            case "round": .round
            case "square": .square
            default: .butt
            }
        }

        private static func join(_ name: String?) -> CGLineJoin {
            switch name {
            case "round": .round
            case "bevel": .bevel
            default: .miter
            }
        }
    }
}

/// SVG path data as a `CGPath`: the commands d3-path and Vega's path
/// renderer write (M L H V C S Q T A Z, absolute and relative).
enum VegaScenePath {
    static func parse(_ d: String, transform: CGAffineTransform = .identity) -> CGPath? {
        var scanner = Scanner(Array(d.utf8))
        let path = CGMutablePath()
        var current = CGPoint.zero, start = CGPoint.zero
        var lastControl: CGPoint?
        var lastCommand: UInt8 = 0
        var command: UInt8 = 0
        while true {
            scanner.skipSeparators()
            guard let byte = scanner.peek() else { break }
            if Self.isCommand(byte) {
                command = byte
                scanner.advance()
            } else if command == 0 {
                return nil
            } else if command == UInt8(ascii: "M") {
                command = UInt8(ascii: "L")
            } else if command == UInt8(ascii: "m") {
                command = UInt8(ascii: "l")
            }
            let relative = command >= UInt8(ascii: "a")
            let base = relative ? current : .zero
            func point() -> CGPoint? {
                guard let x = scanner.number(), let y = scanner.number() else { return nil }
                return CGPoint(x: base.x + x, y: base.y + y)
            }
            switch command | 0x20 {
            case UInt8(ascii: "m"):
                guard let p = point() else { return nil }
                path.move(to: p)
                current = p
                start = p
                lastControl = nil
            case UInt8(ascii: "l"):
                guard let p = point() else { return nil }
                path.addLine(to: p)
                current = p
                lastControl = nil
            case UInt8(ascii: "h"):
                guard let x = scanner.number() else { return nil }
                current = CGPoint(x: (relative ? current.x : 0) + x, y: current.y)
                path.addLine(to: current)
                lastControl = nil
            case UInt8(ascii: "v"):
                guard let y = scanner.number() else { return nil }
                current = CGPoint(x: current.x, y: (relative ? current.y : 0) + y)
                path.addLine(to: current)
                lastControl = nil
            case UInt8(ascii: "c"):
                guard let c1 = point(), let c2 = point(), let p = point() else { return nil }
                path.addCurve(to: p, control1: c1, control2: c2)
                current = p
                lastControl = c2
            case UInt8(ascii: "s"):
                guard let c2 = point(), let p = point() else { return nil }
                let reflects = [UInt8(ascii: "c"), UInt8(ascii: "s")].contains(lastCommand | 0x20)
                let c1 = reflects ? Self.reflect(lastControl, about: current) : current
                path.addCurve(to: p, control1: c1, control2: c2)
                current = p
                lastControl = c2
            case UInt8(ascii: "q"):
                guard let c = point(), let p = point() else { return nil }
                path.addQuadCurve(to: p, control: c)
                current = p
                lastControl = c
            case UInt8(ascii: "t"):
                guard let p = point() else { return nil }
                let reflects = [UInt8(ascii: "q"), UInt8(ascii: "t")].contains(lastCommand | 0x20)
                let c = reflects ? Self.reflect(lastControl, about: current) : current
                path.addQuadCurve(to: p, control: c)
                current = p
                lastControl = c
            case UInt8(ascii: "a"):
                guard let rx = scanner.number(), let ry = scanner.number(), let rotation = scanner.number(),
                      let large = scanner.flag(), let sweep = scanner.flag(), let p = point() else { return nil }
                Self.addArc(to: path, from: current, to: p, radii: CGSize(width: rx, height: ry), rotation: rotation, large: large, sweep: sweep)
                current = p
                lastControl = nil
            case UInt8(ascii: "z"):
                path.closeSubpath()
                current = start
                lastControl = nil
            default:
                return nil
            }
            lastCommand = command
        }
        guard !path.isEmpty else { return nil }
        if transform.isIdentity { return path }
        var transform = transform
        return path.copy(using: &transform)
    }

    private static func isCommand(_ byte: UInt8) -> Bool {
        switch byte | 0x20 {
        case UInt8(ascii: "m"), UInt8(ascii: "l"), UInt8(ascii: "h"), UInt8(ascii: "v"), UInt8(ascii: "c"),
             UInt8(ascii: "s"), UInt8(ascii: "q"), UInt8(ascii: "t"), UInt8(ascii: "a"), UInt8(ascii: "z"):
            byte != UInt8(ascii: "e") && byte != UInt8(ascii: "E")
        default:
            false
        }
    }

    private static func reflect(_ control: CGPoint?, about point: CGPoint) -> CGPoint {
        guard let control else { return point }
        return CGPoint(x: 2 * point.x - control.x, y: 2 * point.y - control.y)
    }

    /// An SVG endpoint arc as cubic Béziers (SVG 1.1 implementation notes, F.6.5).
    private static func addArc(
        to path: CGMutablePath, from p0: CGPoint, to p1: CGPoint, radii: CGSize, rotation: CGFloat, large: Bool, sweep: Bool
    ) {
        var rx = abs(radii.width), ry = abs(radii.height)
        guard rx > 0, ry > 0, p0 != p1 else {
            if p0 != p1 { path.addLine(to: p1) }
            return
        }
        let phi = rotation * .pi / 180
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
        let x1 = cosPhi * dx + sinPhi * dy, y1 = -sinPhi * dx + cosPhi * dy
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 {
            rx *= sqrt(lambda)
            ry *= sqrt(lambda)
        }
        let numerator = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var factor = denominator == 0 ? 0 : sqrt(max(0, numerator / denominator))
        if large == sweep { factor = -factor }
        let cx1 = factor * rx * y1 / ry, cy1 = -factor * ry * x1 / rx
        let center = CGPoint(
            x: cosPhi * cx1 - sinPhi * cy1 + (p0.x + p1.x) / 2,
            y: sinPhi * cx1 + cosPhi * cy1 + (p0.y + p1.y) / 2
        )
        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let sign: CGFloat = ux * vy - uy * vx < 0 ? -1 : 1
            let dot = (ux * vx + uy * vy) / (hypot(ux, uy) * hypot(vx, vy))
            return sign * acos(min(1, max(-1, dot)))
        }
        let theta1 = angle(1, 0, (x1 - cx1) / rx, (y1 - cy1) / ry)
        var delta = angle((x1 - cx1) / rx, (y1 - cy1) / ry, (-x1 - cx1) / rx, (-y1 - cy1) / ry)
        if !sweep, delta > 0 { delta -= 2 * .pi } else if sweep, delta < 0 { delta += 2 * .pi }
        let segments = max(1, Int(ceil(abs(delta) / (.pi / 2))))
        let step = delta / CGFloat(segments)
        let k = 4 / 3 * tan(step / 4)
        func at(_ t: CGFloat) -> (point: CGPoint, tangent: CGPoint) {
            let x = rx * cos(t), y = ry * sin(t)
            let tx = -rx * sin(t), ty = ry * cos(t)
            return (
                CGPoint(x: center.x + cosPhi * x - sinPhi * y, y: center.y + sinPhi * x + cosPhi * y),
                CGPoint(x: cosPhi * tx - sinPhi * ty, y: sinPhi * tx + cosPhi * ty)
            )
        }
        var t = theta1
        for _ in 0..<segments {
            let a = at(t), b = at(t + step)
            path.addCurve(
                to: b.point,
                control1: CGPoint(x: a.point.x + k * a.tangent.x, y: a.point.y + k * a.tangent.y),
                control2: CGPoint(x: b.point.x - k * b.tangent.x, y: b.point.y - k * b.tangent.y)
            )
            t += step
        }
    }

    /// Numbers and flags of path data, over its UTF-8 bytes.
    private struct Scanner {
        let bytes: [UInt8]
        var index = 0

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        func peek() -> UInt8? { index < bytes.count ? bytes[index] : nil }
        mutating func advance() { index += 1 }

        mutating func skipSeparators() {
            while let byte = peek(), byte == UInt8(ascii: " ") || byte == UInt8(ascii: ",") || byte == 10 || byte == 13 || byte == 9 {
                index += 1
            }
        }

        mutating func number() -> CGFloat? {
            skipSeparators()
            let begin = index
            if let byte = peek(), byte == UInt8(ascii: "-") || byte == UInt8(ascii: "+") { index += 1 }
            var digits = false, dot = false
            while let byte = peek() {
                if byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
                    digits = true
                } else if byte == UInt8(ascii: "."), !dot {
                    dot = true
                } else {
                    break
                }
                index += 1
            }
            guard digits else {
                index = begin
                return nil
            }
            if let byte = peek(), byte == UInt8(ascii: "e") || byte == UInt8(ascii: "E") {
                let mark = index
                index += 1
                if let sign = peek(), sign == UInt8(ascii: "-") || sign == UInt8(ascii: "+") { index += 1 }
                var exponent = false
                while let byte = peek(), byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
                    exponent = true
                    index += 1
                }
                if !exponent { index = mark }
            }
            return String(decoding: bytes[begin..<index], as: UTF8.self).withCString { CGFloat(strtod($0, nil)) }
        }

        /// An arc flag: one digit, which SVG lets run into the next number.
        mutating func flag() -> Bool? {
            skipSeparators()
            guard let byte = peek(), byte == UInt8(ascii: "0") || byte == UInt8(ascii: "1") else { return nil }
            index += 1
            return byte == UInt8(ascii: "1")
        }
    }
}
