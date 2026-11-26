import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Oppi

/// A Vega scene, in the shape `VegaEngineBridge.js` exports, laid out as the
/// native display list: each mark type, groups' offsets and clips, z-order,
/// gradients, images, the theme's inks for the engine's colour tokens, and
/// the targets and legend chips touch reads.
@Suite("Vega engine scenes")
struct VegaSceneTests {
    private static let theme = RenderTheme.fallback

    private func scene(_ marks: String, hidden: Set<VegaLiteValue> = []) throws -> VegaScene {
        let json = """
        {"width": 300, "height": 200, "originX": 10, "originY": 5, "warnings": [],
         "root": {"type": "group", "role": "frame", "items": [{"x": 0, "y": 0, "width": 280, "height": 180, "marks": [\(marks)]}]}}
        """
        var scene = try JSONDecoder().decode(VegaScene.self, from: Data(json.utf8))
        scene.hidden = hidden
        return scene
    }

    private func layout(_ marks: String, hidden: Set<VegaLiteValue> = []) throws -> VegaLiteLayout {
        VegaLiteRenderer().layout(.scene(try scene(marks, hidden: hidden)), configuration: RenderConfiguration(
            fontSize: 14, maxWidth: 360, theme: Self.theme, displayMode: .document
        ))
    }

    private struct Shape {
        let box: CGRect
        let fill: CGColor?
        let gradient: VegaLiteLayout.Gradient?
        let stroke: VegaLiteLayout.Stroke?
        let clip: CGRect?
    }

    private func shapes(_ layout: VegaLiteLayout) -> [Shape] {
        layout.items.compactMap { item in
            guard case .shape(let outline, let fill, let stroke, let clip) = item else { return nil }
            let path = outline.path
            var color: CGColor?
            var gradient: VegaLiteLayout.Gradient?
            switch fill {
            case .color(let value)?: color = value
            case .gradient(let value)?: gradient = value
            case nil: break
            }
            return Shape(box: path.boundingBoxOfPath, fill: color, gradient: gradient, stroke: stroke, clip: clip)
        }
    }

    private func labels(_ layout: VegaLiteLayout) -> [VegaLiteLayout.Label] {
        layout.items.compactMap { if case .label(let label, _) = $0 { label } else { nil } }
    }

    private func close(_ a: CGRect, _ b: CGRect, _ tolerance: CGFloat = 0.01) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }

    @Test func rectsAndRulesDrawInTheThemesInksAtTheirGroupsOrigin() throws {
        let laidOut = try layout("""
        {"type": "rule", "role": "axis-grid", "interactive": false,
         "items": [{"x": 0, "y": 50, "x2": 280, "y2": 50, "stroke": "#fe0003", "strokeWidth": 0.5}]},
        {"type": "rect", "role": "mark",
         "items": [{"x": 10, "y": 20, "width": 30, "height": 40, "path": "M10,20h30v40h-30Z", "fill": "#fe0010", "opacity": 0.5}]}
        """)
        #expect(laidOut.size == CGSize(width: 300, height: 200))
        let drawn = shapes(laidOut)
        try #require(drawn.count == 2)
        // The rule: stroked only, in the theme's grid ink, across the group.
        #expect(drawn[0].fill == nil)
        #expect(drawn[0].stroke?.color == ChartAxisLayout.gridColor(Self.theme))
        #expect(drawn[0].stroke?.width == 0.5)
        #expect(close(drawn[0].box, CGRect(x: 10, y: 55, width: 280, height: 0)))
        // The rect: its group's origin plus its own place, the first accent at half opacity.
        #expect(close(drawn[1].box, CGRect(x: 20, y: 25, width: 30, height: 40)))
        #expect(drawn[1].fill == Self.theme.diagramAccents[0].copy(alpha: 0.5))
        #expect(drawn[1].stroke == nil)
        #expect(laidOut.markCount == 2)
    }

    @Test func aSeriesDrawsAsOnePathAndEachPointIsATarget() throws {
        let laidOut = try layout("""
        {"type": "line", "role": "mark", "path": "M0,100L50,40L100,70",
         "style": {"stroke": "#fe0011", "strokeWidth": 2, "strokeDash": [4, 2], "strokeCap": "round"},
         "items": [{"x": 0, "y": 100, "readout": ["week: Jan 5", "km: 40"]},
                   {"x": 50, "y": 40, "readout": ["week: Jan 12", "km: 52"]},
                   {"x": 100, "y": 70, "readout": ["week: Jan 19", "km: 46"]}]}
        """)
        let line = try #require(shapes(laidOut).first)
        #expect(shapes(laidOut).count == 1)
        #expect(close(line.box, CGRect(x: 10, y: 45, width: 100, height: 60)))
        #expect(line.fill == nil)
        #expect(line.stroke?.color == Self.theme.diagramAccents[1])
        #expect(line.stroke?.dash == [4, 2])
        #expect(line.stroke?.cap == .round)

        let interaction = laidOut.interaction
        let layer = try #require(interaction.readoutLayer)
        let nearest = try #require(interaction.indexes[layer]?.nearest(to: CGPoint(x: 62, y: 0)))
        #expect(nearest.point == CGPoint(x: 60, y: 45))
        #expect(interaction.readout(layer: layer, row: nearest.row, at: nearest.point).lines.map(\.text) == ["week: Jan 12", "km: 52"])
        #expect(interaction.markType(layer: layer) == .point)
        // The cursor runs the height of the view cell that holds the mark.
        #expect(interaction.cursorSpan(layer: layer, row: nearest.row) == 5 ... 185)
    }

    @Test func symbolsAndArcsSitOnTheirItemAndArcsAreSlices() throws {
        let laidOut = try layout("""
        {"type": "symbol", "role": "legend-symbol", "interactive": false,
         "items": [{"x": 50, "y": 60, "path": "M-5,-5h10v10h-10Z", "angle": 45, "fill": "#fe0012"}]},
        {"type": "arc", "role": "mark",
         "items": [{"x": 150, "y": 100, "path": "M0,-40A40,40,0,0,1,40,0L0,0Z", "startAngle": 0, "endAngle": 1.5707963,
                    "outerRadius": 40, "fill": "#fe0013", "readout": ["sport: Run", "load: 120"]}]}
        """)
        let drawn = shapes(laidOut)
        try #require(drawn.count == 2)
        // A 10-pt square turned 45° about its item: a diamond 14.1 pt across.
        #expect(close(drawn[0].box, CGRect(x: 60 - 7.071, y: 65 - 7.071, width: 14.142, height: 14.142), 0.01))
        // A quarter arc from twelve o'clock to three, around (160, 105).
        #expect(close(drawn[1].box, CGRect(x: 160, y: 65, width: 40, height: 40), 0.01))

        let interaction = laidOut.interaction
        #expect(interaction.markType(layer: 0) == .arc)
        let slice = try #require(interaction.slice(at: CGPoint(x: 180, y: 85)))
        #expect(interaction.readoutLines(layer: slice.layer, row: slice.target.row) == ["sport: Run", "load: 120"])
        #expect(interaction.slice(at: CGPoint(x: 140, y: 125)) == nil, "the empty quarter is not the slice")
    }

    @Test func textSitsOnItsBaselineAlignedAndTurned() throws {
        let laidOut = try layout("""
        {"type": "text", "role": "axis-title", "interactive": false,
         "items": [{"lines": ["km"], "x": 140, "y": 170, "align": "center", "baseline": "top", "fontSize": 10, "fill": "#fe0002"},
                   {"lines": ["load", "per week"], "x": -20, "y": 90, "dx": 2, "angle": -90, "align": "right", "baseline": "bottom",
                    "fontSize": 12, "fontWeight": 700, "lineHeight": 15, "fill": "#fe0001"}]}
        """)
        let drawn = labels(laidOut)
        try #require(drawn.count == 2)
        #expect(drawn[0].anchor == CGPoint(x: 150, y: 175))
        // A `top` baseline sits 0.79 em below the anchor, as Vega's canvas puts it.
        #expect(drawn[0].offset == CGPoint(x: 0, y: 8))
        #expect(drawn[0].align == .center)
        #expect(drawn[0].color == Self.theme.foregroundDim)
        #expect(!drawn[0].bold)
        #expect(drawn[1].lines == ["load", "per week"])
        #expect(drawn[1].offset == CGPoint(x: 2, y: -3))
        #expect(abs(drawn[1].angle + .pi / 2) < 0.0001)
        #expect(drawn[1].align == .right)
        #expect(drawn[1].lineHeight == 15)
        #expect(drawn[1].bold)
        #expect(drawn[1].color == Self.theme.foreground)
    }

    @Test func groupsOffsetTheirMarksAndClipThem() throws {
        let laidOut = try layout("""
        {"type": "group", "role": "scope", "items": [
          {"x": 20, "y": 10, "width": 50, "height": 30, "clip": true, "fill": "#1a1b26", "stroke": "transparent", "marks": [
            {"type": "rect", "role": "mark", "items": [{"x": 40, "y": 0, "width": 30, "height": 10, "path": "M40,0h30v10h-30Z", "fill": "#fe0010"}]},
            {"type": "group", "role": "scope", "items": [{"x": 5, "y": 5, "width": 100, "height": 100, "marks": [
              {"type": "rect", "role": "mark", "clip": true,
               "items": [{"x": 0, "y": 0, "width": 4, "height": 4, "path": "M0,0h4v4h-4Z", "fill": "#ff0000"}]}]}]}]}]}
        """)
        let drawn = shapes(laidOut)
        try #require(drawn.count == 3)
        // The group's own background, then its rect, inside its clip.
        let clip = CGRect(x: 30, y: 15, width: 50, height: 30)
        #expect(close(drawn[0].box, clip))
        #expect(drawn[0].stroke == nil, "a transparent stroke draws nothing")
        #expect(close(drawn[1].box, CGRect(x: 70, y: 15, width: 30, height: 10)))
        #expect(drawn[1].clip == clip)
        // A nested group adds its offset; a mark with `clip` clips to that group, inside the outer clip.
        #expect(close(drawn[2].box, CGRect(x: 35, y: 20, width: 4, height: 4)))
        #expect(drawn[2].clip == CGRect(x: 35, y: 20, width: 45, height: 25))
        #expect(drawn[2].fill == CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
    }

    @Test func marksDrawInZIndexOrderWithinTheirGroup() throws {
        let laidOut = try layout("""
        {"type": "rect", "role": "mark", "zindex": 1, "items": [{"x": 0, "y": 0, "width": 9, "height": 9, "path": "M0,0h9v9h-9Z", "fill": "#fe0010"}]},
        {"type": "rule", "role": "axis-grid", "items": [{"x": 0, "y": 5, "x2": 280, "stroke": "#fe0003"}]}
        """)
        let drawn = shapes(laidOut)
        try #require(drawn.count == 2)
        #expect(drawn[0].stroke != nil && drawn[0].fill == nil, "the grid, z-index 0, draws first")
        #expect(drawn[1].fill == Self.theme.diagramAccents[0])
    }

    @Test func gradientsAndInlineImagesDraw() throws {
        let png = try Self.onePixelPNG().base64EncodedString()
        let laidOut = try layout("""
        {"type": "rect", "role": "legend-gradient", "interactive": false,
         "items": [{"x": 0, "y": 0, "width": 100, "height": 10, "path": "M0,0h100v10h-100Z",
                    "fill": {"gradient": "linear", "stops": [{"offset": 0, "color": "#440154"}, {"offset": 1, "color": "#fe0010"}]}}]},
        {"type": "image", "role": "mark", "interactive": false,
         "items": [{"x": 20, "y": 40, "width": 30, "height": 10, "url": "data:image/png;base64,\(png)", "align": "center", "aspect": true},
                   {"x": 0, "y": 0, "width": 9, "height": 9, "url": "https://example.com/logo.png"}]}
        """)
        let gradient = try #require(shapes(laidOut).first?.gradient)
        #expect(gradient.stops.map(\.offset) == [0, 1])
        #expect(gradient.stops.last?.color == Self.theme.diagramAccents[0])
        guard case .linear(let start, let end) = gradient.kind else {
            Issue.record("expected a linear gradient")
            return
        }
        #expect(start == CGPoint(x: 0, y: 0) && end == CGPoint(x: 1, y: 0))

        let images = laidOut.items.compactMap { if case .image(_, let rect, _) = $0 { rect } else { nil } }
        // The square image keeps its aspect inside 30×10, centred on its x; the remote one never loads.
        #expect(images == [CGRect(x: 25, y: 45, width: 10, height: 10)])
    }

    /// Two colour legend entries, Run and Ride, both drawn in the first accent
    /// (more categories than accents), and their marks: a Run bar, a Ride bar,
    /// and a mark of a layer no colour legend names.
    private static let legendMarks = """
    {"type": "group", "role": "legend-entry", "interactive": false, "items": [
      {"x": 200, "y": 0, "width": 40, "height": 11, "entry": {"label": "Run", "value": "Run"}, "marks": [
        {"type": "symbol", "role": "legend-symbol", "items": [{"x": 6, "y": 6, "path": "M-5,-5h10v10h-10Z", "fill": "#fe0010"}]},
        {"type": "text", "role": "legend-label", "items": [{"lines": ["Run"], "x": 16, "y": 6, "baseline": "middle", "fill": "#fe0002"}]}]},
      {"x": 250, "y": 0, "width": 40, "height": 11, "entry": {"label": "Ride", "value": "Ride"}, "marks": [
        {"type": "symbol", "role": "legend-symbol", "items": [{"x": 6, "y": 6, "path": "M-5,-5h10v10h-10Z", "fill": "#fe0010"}]}]}]},
    {"type": "rect", "role": "mark", "items": [
      {"x": 0, "y": 50, "width": 10, "height": 50, "path": "M0,50h10v50h-10Z", "fill": "#fe0010", "readout": ["sport: Run"], "key": "Run"},
      {"x": 20, "y": 60, "width": 10, "height": 40, "path": "M20,60h10v40h-10Z", "fill": "#fe0010", "readout": ["sport: Ride"], "key": "Ride"}]},
    {"type": "symbol", "role": "mark", "items": [
      {"x": 100, "y": 70, "path": "M-3,-3h6v6h-6Z", "fill": "#fe0010", "readout": ["goal"]}]}
    """

    @Test func legendChipsHideTheSeriesTheyNameNotTheirColour() throws {
        let shown = try layout(Self.legendMarks)
        #expect(shown.interaction.legendChips.map(\.label) == ["Run", "Ride"])
        #expect(shown.interaction.legendChips.first?.color == Self.theme.diagramAccents[0])
        let chip = try #require(shown.interaction.legendChip(at: CGPoint(x: 225, y: 10), tolerance: 4))
        #expect(chip.value == .string("Run"))
        #expect(shown.interaction.indexes[0]?.targets.count == 3)

        let hidden = try layout(Self.legendMarks, hidden: shown.interaction.toggling(chip))
        let bars = shapes(hidden).filter { $0.box.minY >= 50 }
        // The Ride bar, in the same colour, and the unkeyed mark stay.
        #expect(bars.count == 2)
        #expect(bars.contains { abs($0.box.minX - 30) < 0.01 })
        #expect(hidden.interaction.indexes[0]?.targets.count == 2)
        #expect(hidden.interaction.hiddenSeries == [.string("Run")])
        // Its chip stays, dimmed, so a tap shows the series again.
        #expect(hidden.interaction.legendChips.count == 2)
        let runLabel = try #require(labels(hidden).first)
        #expect(runLabel.color.alpha < 0.5)
    }

    @Test func entriesNamingOneValueTwiceGiveNoChips() throws {
        let twice = Self.legendMarks.replacingOccurrences(of: #""value": "Ride""#, with: #""value": "Run""#)
        let laidOut = try layout(twice, hidden: [.string("Run")])
        #expect(laidOut.interaction.legendChips.isEmpty)
        // With no chips nothing is hidden, whatever was hidden before.
        #expect(laidOut.interaction.indexes[0]?.targets.count == 3)
    }

    @Test func aGroupStrokeInTheForegroundDrawsOverItsMarks() throws {
        func strokeIndex(foreground: Bool) throws -> Int {
            let laidOut = try layout("""
            {"type": "group", "role": "scope", "items": [{"x": 0, "y": 0, "width": 40, "height": 40, "stroke": "#fe0004",
              "strokeForeground": \(foreground), "marks": [
              {"type": "rect", "role": "mark", "items": [{"x": 0, "y": 0, "width": 9, "height": 9, "path": "M0,0h9v9h-9Z", "fill": "#fe0010"}]}]}]}
            """)
            return try #require(shapes(laidOut).firstIndex { $0.stroke != nil })
        }
        #expect(try strokeIndex(foreground: false) == 0)
        #expect(try strokeIndex(foreground: true) == 1)
    }

    @Test func aHugeInlineImageDecodesOnlyAsLargeAsItIsDrawn() throws {
        let png = try Self.onePixelPNG(side: 4000).base64EncodedString()
        let laidOut = try layout("""
        {"type": "image", "role": "mark", "interactive": false,
         "items": [{"x": 0, "y": 0, "width": 20, "height": 20, "url": "data:image/png;base64,\(png)"}]}
        """)
        let images = laidOut.items.compactMap { if case .image(let image, let rect, _) = $0 { (image, rect) } else { nil } }
        let (image, rect) = try #require(images.first)
        #expect(rect == CGRect(x: 10, y: 5, width: 20, height: 20))
        // 20 pt at the raster's 3x, not the 4000-pixel source.
        #expect(max(image.width, image.height) <= 60)
    }

    @Test func drawingPaintsTheSceneInsideItsClip() throws {
        let laidOut = try layout("""
        {"type": "group", "role": "scope", "items": [{"x": 0, "y": 0, "width": 40, "height": 40, "clip": true, "marks": [
          {"type": "rect", "role": "mark", "items": [{"x": 0, "y": 0, "width": 80, "height": 20, "path": "M0,0h80v20h-80Z", "fill": "#ff0000"}]}]}]}
        """)
        let pixels = try Self.render(laidOut)
        #expect(pixels(25, 15) == [255, 0, 0, 255], "inside the rect and the clip")
        #expect(pixels(70, 15) == [0, 0, 0, 0], "past the clip")
        #expect(pixels(25, 40) == [0, 0, 0, 0], "below the rect")
    }

    // MARK: Path data

    @Test func pathDataReadsEveryCommandD3AndVegaWrite() throws {
        func box(_ d: String) throws -> CGRect { try #require(VegaScenePath.parse(d)).boundingBoxOfPath }
        #expect(close(try box("M0,0h10v20h-10Z"), CGRect(x: 0, y: 0, width: 10, height: 20)))
        #expect(close(try box("M5 5 H15 V25 L5 25 z"), CGRect(x: 5, y: 5, width: 10, height: 20)))
        #expect(close(try box("m1,1 l4,0 l0,4 m10,10 l1e1,0"), CGRect(x: 1, y: 1, width: 24, height: 14)))
        // An implicit command after M is a line to.
        #expect(close(try box("M0,0 10,10 20,0"), CGRect(x: 0, y: 0, width: 20, height: 10)))
        // A half circle from (0,0) to (10,0) sweeping clockwise passes over (5,-5).
        #expect(close(try box("M0,0A5,5,0,0,1,10,0"), CGRect(x: 0, y: -5, width: 10, height: 5), 0.05))
        // Flags may run into the next number.
        #expect(close(try box("M0,0a5 5 0 0110 0"), CGRect(x: 0, y: -5, width: 10, height: 5), 0.05))
        // Curves end where they say; their control points pull the box.
        let curves = try box("M0,0C0,10 10,10 10,0S20,-10 20,0Q25,5 30,0T40,0")
        #expect(curves.minX == 0 && curves.maxX == 40)
        #expect(VegaScenePath.parse("") == nil)
        #expect(VegaScenePath.parse("10,10") == nil, "data must start with a command")
    }

    // MARK: Helpers

    private static func onePixelPNG(side: Int = 1) throws -> Data {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 4 * side,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// The layout drawn at 1x, y-down, read back as RGBA by point.
    private static func render(_ layout: VegaLiteLayout) throws -> (Int, Int) -> [UInt8] {
        let width = Int(layout.size.width), height = Int(layout.size.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            VegaLiteRenderer().draw(layout, in: context, at: .zero)
        }
        return { x, y in
            let index = (y * width + x) * 4
            return Array(bytes[index ..< index + 4])
        }
    }
}
