import Foundation
import Testing
import UIKit
@testable import Oppi

/// What `EntityIcon` draws for each entity: the chosen fallback symbol, an
/// Agent's Genmoji coming from the server's icon cache (and what a failed load
/// leaves behind), and the geometry a sandbox workspace needs for its mark. The
/// suite is serialized because the owner keeps one process-wide raster cache and
/// load counter.
@MainActor
@Suite(.serialized)
struct EntityIconTests {
    // MARK: - Fallbacks

    @Test func defaultWorkspaceDrawsTheGridSymbolNotAFolder() {
        let defaulted = EntityIcon.image(.workspace(nil, sandbox: false), size: 22)
        let grid = EntityIcon.image(.workspace(.symbol("square.grid.2x2"), sandbox: false), size: 22)
        let folder = EntityIcon.image(.workspace(.symbol("folder"), sandbox: false), size: 22)
        #expect(png(defaulted) == png(grid))
        #expect(png(defaulted) != png(folder))
    }

    @Test func agentWithoutAnIconDrawsPersonCropCircle() {
        let defaulted = EntityIcon.image(.agent(nil), size: 22)
        let expected = EntityIcon.image(.agent(.symbol("person.crop.circle")), size: 22)
        #expect(png(defaulted) == png(expected))
    }

    // MARK: - Artwork kinds

    @Test func emojiDrawsInsteadOfTheFallbackAtTheAskedSize() {
        let emoji = EntityIcon.image(.agent(.emoji("🐙")), size: 22)
        #expect(png(emoji) != png(EntityIcon.image(.agent(nil), size: 22)))
        // Drawn at the points the caller laid out, at the screen's own scale.
        #expect(abs(emoji.size.width - 22) < 0.5)
        #expect(abs(emoji.size.height - 22) < 0.5)
        #expect(emoji.scale >= 2)
    }

    @Test func providerMarksDifferByProvider() {
        let anthropic = EntityIcon.image(.provider("anthropic"), size: 18)
        let openai = EntityIcon.image(.provider("openai"), size: 18)
        #expect(png(anthropic) != png(openai))
        // A model asks for its provider's mark, so the pill and the breakdown agree.
        #expect(png(EntityIcon.image(.model("anthropic/claude-sonnet-4"), size: 18)) == png(anthropic))
    }

    @Test func modelOfAnotherMakerDrawsItsMakerMark() {
        let meta = EntityIcon.image(.provider("meta"), size: 18)
        let qwen = EntityIcon.image(.provider("qwen"), size: 18)
        #expect(png(EntityIcon.image(.model("omlx/muse-1"), size: 18)) == png(meta))
        #expect(png(EntityIcon.image(.model("gateway/qwen/qwen3-32b"), size: 18)) == png(qwen))
        // No maker known: the provider's mark stays.
        let gateway = EntityIcon.image(.provider("gateway"), size: 18)
        #expect(png(EntityIcon.image(.model("gateway/mystery-1"), size: 18)) == png(gateway))
        // A provider the server names differently falls back to the name's letter.
        let named = EntityIcon.image(.providerNamed("compatible-endpoint", "omlx"), size: 18)
        #expect(png(named) != png(EntityIcon.image(.provider("compatible-endpoint"), size: 18)))
        #expect(png(EntityIcon.image(.modelNamed("compatible-endpoint/mystery-1", "omlx"), size: 18)) == png(named))
    }

    @Test func providerMarkIsDrawnInBrandColour() throws {
        // No logo asset, so the monogram draws: it must be the brand colour, not
        // the plain comment grey the Usage mark used before.
        let monogram = EntityIcon.image(.provider("not-a-provider"), size: 16)
        let colour = try #require(averageColour(monogram))
        #expect(colour.a > 0.05)
        let spread = max(colour.r, max(colour.g, colour.b)) - min(colour.r, min(colour.g, colour.b))
        #expect(spread > 0.05)
    }

    // MARK: - Sandbox geometry

    @Test func sandboxMarkIsTheSizeItAlwaysWas() throws {
        let sandboxed = EntityIcon.image(.workspace(nil, sandbox: true), size: 16)
        // The mark's orange fill, inside its 1 pt background-coloured ring: the
        // disc itself is max(11, frame * 0.34) points across.
        let ring = try #require(warmestPixel(in: sandboxed))
        let fill = try #require(inBlob(sandboxed, near: ring, tolerance: 40))
        #expect(fill.width >= 8.5, "mark fill \(fill.width) pt across (disc 11 pt with its ring), rect \(fill)")
        #expect(fill.width <= 9.6)
        #expect(abs(fill.height - fill.width) <= 0.5, "the mark is a disc: \(fill)")
        // It sits against the frame's trailing edge, where main let it overhang.
        #expect(fill.maxX >= 14.5, "the mark ends at \(fill.maxX) pt in a 16 pt frame")
        #expect(fill.minY >= 4, "the mark starts at \(fill.minY) pt, in the bottom half")
    }

    /// The mark's own geometry, exactly as the drawer computes it, and the content
    /// box each caller lays out: a row keeps its glyph, the Guided pill steps back.
    @Test func geometryIsWhatMainDrew() {
        #expect(EntityIcon.sandboxMarkRect(inFrame: 16) == CGRect(x: 5, y: 5, width: 11, height: 11))
        let wide = EntityIcon.sandboxMarkRect(inFrame: 36)
        #expect(wide.width == 36 * 0.34)
        #expect(wide.maxX == 36, "the mark sits against the frame's corner")
        #expect(wide.maxY == 36)

        // The Guided pill draws a 12 pt icon in a 16 pt canvas.
        #expect(EntityIcon.contentRect(inFrame: 16, content: 12) == CGRect(x: 2, y: 2, width: 12, height: 12))
    }

    /// The content box is how each caller keeps its own size: the Guided pill
    /// steps a 12 pt icon back inside a 16 pt canvas to make room for the mark.
    @Test func eachCallerKeepsItsTileSizeWhenTheMarkAppears() {
        let rowSandbox = EntityIcon.image(
            .workspace(.symbol("square.grid.2x2"), sandbox: true),
            size: 36,
            contentSize: 36
        )
        let narrower = EntityIcon.image(
            .workspace(.symbol("square.grid.2x2"), sandbox: true),
            size: 36,
            contentSize: 18
        )
        #expect(png(rowSandbox) != png(narrower), "a row's content box is what draws")
    }

    // MARK: - Pi mark

    /// The cached Pi mark is the style chosen now: switching Color to Monochrome
    /// and back never serves the other style's raster.
    @Test func piMarkFollowsTheChosenStyleThroughTheCache() {
        let defaults = UserDefaults.standard
        let key = AppPreferenceStore.Appearance.piIconStyleKey
        let saved = defaults.object(forKey: key)
        defer {
            if let saved { defaults.set(saved, forKey: key) } else { defaults.removeObject(forKey: key) }
        }

        defaults.set(PiIconStyle.color.rawValue, forKey: key)
        let color = EntityIcon.image(.pi, size: 22)
        defaults.set(PiIconStyle.monochrome.rawValue, forKey: key)
        let monochrome = EntityIcon.image(.pi, size: 22)
        #expect(png(monochrome) != png(color))
        defaults.set(PiIconStyle.color.rawValue, forKey: key)
        #expect(png(EntityIcon.image(.pi, size: 22)) == png(color))
    }

    // MARK: - Tile

    /// Every Agent icon kind, Pi included, is the same rounded tile: its edge
    /// midpoints are painted and its corners are clear, so a list of mixed
    /// icons lines up in one shape.
    @Test func everyKindSharesOneRoundedTile() throws {
        let entities: [IconEntity] = [
            .agent(nil), .agent(.emoji("🦊")), .agent(.symbol("checkmark.shield")),
            .agent(.symbol("sparkles", effect: .bounce)), .pi, .workspace(.symbol("hammer"), sandbox: false),
        ]
        for entity in entities {
            let grid = pixelGrid(EntityIcon.image(entity, size: 36))
            let edge = grid.pixels[1 * grid.width + grid.width / 2]
            let corner = grid.pixels[0]
            #expect(edge.a > 0, "\(entity) paints the tile to its top edge")
            #expect(corner.a == 0, "\(entity) leaves the rounded corner clear")
        }
    }

    /// An image fills its tile edge to edge, clipped to the same rounded corners.
    @Test func imageFillsTheTileEdgeToEdge() async throws {
        let assetId = "ia_" + String(repeating: "T", count: 43)
        let cache = IconAssetCache(
            fetch: { _ in Data([1, 2, 3]) },
            decode: { _, _ in (Self.solid(.systemPink, side: 8), NSObject()) }
        )
        let entity = IconEntity.agent(.image(assetId: assetId))
        let generation = EntityIcon.loadGeneration
        _ = EntityIcon.image(entity, size: 36, assets: cache)
        try await waitForLoad(since: generation)
        let grid = pixelGrid(EntityIcon.image(entity, size: 36, assets: cache))
        let edge = grid.pixels[1 * grid.width + grid.width / 2]
        #expect(edge.r > 200 && edge.g < 120, "the image reaches the tile's edge: \(edge)")
        #expect(grid.pixels[0].a == 0, "the image is clipped to the tile's corner")
    }

    // MARK: - Circle

    /// A circle gives its content room: the Pi mark, a symbol, and an emoji sit
    /// inside an inset of about 55-60% of the diameter, where a tile's take more,
    /// so the mark never runs into the round edge.
    @Test func aCircleKeepsItsContentInsideAnInset() throws {
        let side: CGFloat = 56
        let kinds: [(String, IconEntity)] = [
            ("the Pi mark", .pi),
            ("a symbol", .agent(.symbol("sparkles"))),
            ("an emoji", .agent(.emoji("🦊"))),
        ]
        for (name, entity) in kinds {
            let circle = try #require(inkExtent(
                EntityIcon.image(entity, size: side, shape: .circle),
                over: EntityIcon.tile(side: side, shape: .circle),
                in: side
            ))
            let tile = try #require(inkExtent(
                EntityIcon.image(entity, size: side),
                over: EntityIcon.tile(side: side),
                in: side
            ))
            #expect(circle > 0.45 && circle <= 0.64, "\(name) covers \(circle) of the diameter")
            #expect(circle < tile, "\(name) steps in on a circle and keeps the tile's share on a tile")
        }
    }

    /// A circle's edge carries a hairline in the theme's foreground: lighter than
    /// the fill in a dark theme, darker in a light one, and never a hard line.
    @Test func aCircleRingsItsEdgeOnTheThemeForeground() throws {
        let original = ThemeRuntimeState.currentThemeID()
        defer { ThemeRuntimeState.setThemeID(original) }
        let side: CGFloat = 96

        ThemeRuntimeState.setThemeID(.dark)
        let dark = pixelGrid(EntityIcon.image(.pi, size: side, shape: .circle))
        let darkRing = try #require(pixel(in: dark, at: CGPoint(x: side / 2, y: 0.25)))
        let darkFill = try #require(pixel(in: dark, at: CGPoint(x: side / 2, y: 4)))
        #expect(darkRing.a > darkFill.a, "the ring adds a line at the edge")
        #expect(brightness(darkRing) > brightness(darkFill), "a dark theme lights the ring")
        // The fill is lit from the top: the same distance in at the bottom is darker.
        let darkFoot = try #require(pixel(in: dark, at: CGPoint(x: side / 2, y: side - 4)))
        #expect(brightness(darkFill) > brightness(darkFoot), "the fill is lit from the top")

        ThemeRuntimeState.setThemeID(.light)
        let light = pixelGrid(EntityIcon.image(.pi, size: side, shape: .circle))
        let lightRing = try #require(pixel(in: light, at: CGPoint(x: side / 2, y: 0.25)))
        let lightFill = try #require(pixel(in: light, at: CGPoint(x: side / 2, y: 4)))
        #expect(brightness(lightRing) < brightness(lightFill), "a light theme darkens the ring")
    }

    /// An image still fills its circle edge to edge, under the same ring.
    @Test func imageStillFillsItsCircleEdgeToEdge() async throws {
        let assetId = "ia_" + String(repeating: "C", count: 43)
        let cache = IconAssetCache(
            fetch: { _ in Data([1, 2, 3]) },
            decode: { _, _ in (Self.solid(.systemPink, side: 8), NSObject()) }
        )
        let entity = IconEntity.agent(.image(assetId: assetId))
        let generation = EntityIcon.loadGeneration
        _ = EntityIcon.image(entity, size: 36, assets: cache, shape: .circle)
        try await waitForLoad(since: generation)

        let grid = pixelGrid(EntityIcon.image(entity, size: 36, assets: cache, shape: .circle))
        let edge = grid.pixels[2 * grid.width + grid.width / 2]
        #expect(edge.r > 200 && edge.g < 120, "the image reaches the circle's edge: \(edge)")
        #expect(grid.pixels[0].a == 0, "the image is clipped to the circle")
    }

    // MARK: - Genmoji

    @Test func genmojiDrawsTheFallbackUntilTheArtworkArrives() async throws {
        let assetId = "ia_" + String(repeating: "G", count: 43)
        let cache = IconAssetCache(
            fetch: { _ in Data([1, 2, 3]) },
            decode: { _, _ in (Self.solid(.systemPink, side: 8), NSObject()) }
        )
        let genmoji = IconEntity.agent(.genmoji(assetId: assetId, contentDescription: "Octopus"))

        let before = EntityIcon.image(genmoji, size: 22, assets: cache)
        #expect(png(before) == png(EntityIcon.image(.agent(nil), size: 22)))

        try await waitForLoad(since: EntityIcon.loadGeneration)

        let after = EntityIcon.image(genmoji, size: 22, assets: cache)
        #expect(png(after) != png(before))
        let colour = try #require(averageColour(after))
        #expect(colour.r > colour.g)
        #expect(colour.b > colour.g)
    }

    /// A Genmoji that cannot be fetched leaves its fallback up: no redraw, no
    /// second fetch, whatever asks again.
    @Test func failedGenmojiLoadLeavesTheFallbackFinal() async throws {
        let assetId = "ia_" + String(repeating: "F", count: 43)
        let fetches = FetchCounter()
        let cache = IconAssetCache(
            fetch: { requested in
                await fetches.record(requested)
                throw APIError.server(status: 404, message: "no such icon")
            },
            decode: { _, _ in (Self.solid(.systemPink, side: 8), NSObject()) }
        )
        let genmoji = IconEntity.agent(.genmoji(assetId: assetId, contentDescription: "Octopus"))
        let generation = EntityIcon.loadGeneration

        let first = EntityIcon.image(genmoji, size: 22, assets: cache)
        #expect(png(first) == png(EntityIcon.image(.agent(nil), size: 22)))

        // Let the failing load finish.
        for _ in 0..<100 where await fetches.count() == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(50))

        #expect(await fetches.count() == 1)
        #expect(EntityIcon.loadGeneration == generation, "a failed load announces nothing")

        // The next pass draws the same fallback and does not fetch again.
        let second = EntityIcon.image(genmoji, size: 22, assets: cache)
        #expect(png(second) == png(first))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await fetches.count() == 1, "a failed asset is not fetched a second time")
    }

    // MARK: - Helpers

    /// Waits for the owner to announce artwork that arrived after `generation`.
    private func waitForLoad(since generation: Int) async throws {
        for _ in 0..<200 where EntityIcon.loadGeneration == generation {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(EntityIcon.loadGeneration > generation)
    }

    private func png(_ image: UIImage) -> Data {
        image.pngData() ?? Data()
    }

    /// The share of `side` the content's ink covers: where `image` differs from
    /// the same shape drawn without content.
    private func inkExtent(_ image: UIImage, over plain: UIImage, in side: CGFloat) -> CGFloat? {
        let drawn = pixelGrid(image)
        let empty = pixelGrid(plain)
        guard drawn.width == empty.width, drawn.height == empty.height else { return nil }
        var minX = drawn.width, maxX = -1, minY = drawn.height, maxY = -1
        for (index, pixel) in drawn.pixels.enumerated() where pixel != empty.pixels[index] {
            let x = index % drawn.width
            let y = index / drawn.width
            minX = min(minX, x); maxX = max(maxX, x)
            minY = min(minY, y); maxY = max(maxY, y)
        }
        guard maxX >= minX else { return nil }
        return CGFloat(max(maxX - minX, maxY - minY) + 1) / (side * drawn.scale)
    }

    /// The pixel at `point`, in image points.
    private func pixel(in grid: PixelGrid, at point: CGPoint) -> RGBAPixel? {
        let x = Int(point.x * grid.scale)
        let y = Int(point.y * grid.scale)
        guard x >= 0, x < grid.width, y >= 0, y < grid.height else { return nil }
        return grid.pixels[y * grid.width + x]
    }

    /// How light a pixel's own colour is, whatever its coverage: the channels
    /// premultiplied by alpha, divided back out.
    private func brightness(_ pixel: RGBAPixel) -> Double {
        let alpha = Double(max(pixel.a, 1))
        return (Double(pixel.r) + Double(pixel.g) + Double(pixel.b)) / 3 / alpha
    }

    private func averageColour(_ image: UIImage) -> AverageColour? {
        let grid = pixelGrid(image)
        guard !grid.pixels.isEmpty else { return nil }
        let count = CGFloat(grid.pixels.count)
        return AverageColour(
            r: grid.pixels.reduce(0) { $0 + CGFloat($1.r) } / count / 255,
            g: grid.pixels.reduce(0) { $0 + CGFloat($1.g) } / count / 255,
            b: grid.pixels.reduce(0) { $0 + CGFloat($1.b) } / count / 255,
            a: grid.pixels.reduce(0) { $0 + CGFloat($1.a) } / count / 255
        )
    }

    /// The most orange pixel in the bottom-trailing quadrant: the sandbox mark's
    /// fill, whatever the theme's exact orange is.
    private func warmestPixel(in image: UIImage) -> RGBAPixel? {
        let grid = pixelGrid(image)
        var best: RGBAPixel?
        var bestWarmth = 40
        for y in (grid.height / 2)..<grid.height {
            for x in (grid.width / 2)..<grid.width {
                let pixel = grid.pixels[y * grid.width + x]
                guard pixel.a > 200 else { continue }
                let warmth = Int(pixel.r) - Int(pixel.b)
                if warmth > bestWarmth {
                    bestWarmth = warmth
                    best = pixel
                }
            }
        }
        return best
    }

    /// The bounding box of the pixels close to `pixel`, in image points.
    private func inBlob(
        _ image: UIImage,
        near pixel: RGBAPixel,
        tolerance: Int
    ) -> CGRect? {
        let grid = pixelGrid(image)
        var minX = grid.width
        var minY = grid.width
        var maxX = -1
        var maxY = -1
        for (index, other) in grid.pixels.enumerated() {
            guard other.a > 200,
                  abs(Int(other.r) - Int(pixel.r)) < tolerance,
                  abs(Int(other.g) - Int(pixel.g)) < tolerance,
                  abs(Int(other.b) - Int(pixel.b)) < tolerance else { continue }
            let x = index % grid.width
            let y = index / grid.width
            minX = min(minX, x)
            minY = min(minY, y)
            maxX = max(maxX, x)
            maxY = max(maxY, y)
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return CGRect(
            x: CGFloat(minX) / grid.scale,
            y: CGFloat(minY) / grid.scale,
            width: CGFloat(maxX - minX + 1) / grid.scale,
            height: CGFloat(maxY - minY + 1) / grid.scale
        )
    }

    /// Pixels and their own dimensions: the CGImage's, never the point size times a
    /// scale, which can round to a different count.
    private struct RGBAPixel: Equatable {
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8
    }

    private struct PixelGrid {
        let pixels: [RGBAPixel]
        let width: Int
        let height: Int
        let scale: CGFloat
    }

    private func pixelGrid(_ image: UIImage) -> PixelGrid {
        guard let cgImage = image.cgImage else {
            return PixelGrid(pixels: [], width: 0, height: 0, scale: image.scale)
        }
        let width = cgImage.width
        let height = cgImage.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { storage -> Bool in
            guard let context = CGContext(
                data: storage.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else {
            return PixelGrid(pixels: [], width: width, height: height, scale: image.scale)
        }
        let pixels = stride(from: 0, to: bytes.count, by: 4).map { offset in
            RGBAPixel(r: bytes[offset], g: bytes[offset + 1], b: bytes[offset + 2], a: bytes[offset + 3])
        }
        return PixelGrid(pixels: pixels, width: width, height: height, scale: image.scale)
    }

    private static func solid(_ colour: UIColor, side: CGFloat) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
            colour.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    private actor FetchCounter {
        private var ids: [String] = []

        func record(_ assetId: String) { ids.append(assetId) }

        func count() -> Int { ids.count }
    }
}
