import CoreText
import Foundation
import GhosttyVt
import Metal
import Testing
import UIKit
@testable import Oppi

@Suite("SSH terminal Metal pixels", .serialized)
@MainActor
struct SSHTerminalMetalTests {
    @Test func offscreenPixelsMatchCellBackgroundGlyphCursorAndAttributes() throws {
        let harness = try Harness(columns: 8, rows: 4)
        defer { harness.finish() }

        harness.engine.setColors(
            foreground: .init(r: 255, g: 255, b: 255),
            background: .init(r: 0, g: 0, b: 16),
            dark: true
        )
        harness.engine.receive(Data("\u{1b}[?25l\u{1b}[2J\u{1b}[H".utf8))
        var shot = try harness.render()
        shot.expectBackground(column: 0, row: 0, r: 0, g: 0, b: 16)

        harness.engine.receive(Data("\u{1b}[48;2;200;10;10m \u{1b}[0m".utf8))
        shot = try harness.render()
        shot.expectBackground(column: 0, row: 0, r: 200, g: 10, b: 10)

        harness.engine.receive(Data("\u{1b}[2J\u{1b}[H\u{1b}[38;2;255;255;255mX \u{1b}[0m".utf8))
        shot = try harness.render()
        #expect(shot.hasInk(column: 0, row: 0), "glyph ink inside its cell")
        #expect(!shot.hasInk(column: 1, row: 0), "no ink outside the glyph cell")

        harness.engine.receive(Data("\u{1b}[2J\u{1b}[H中x".utf8))
        shot = try harness.render()
        #expect(shot.hasInk(column: 0, row: 0) || shot.hasInk(column: 1, row: 0), "wide glyph spans two cells")
        #expect(shot.hasInk(column: 0, row: 0))
        #expect(shot.hasInk(column: 1, row: 0) || shot.backgroundDiffers(column: 1, row: 0, from: (0, 0, 16)))
        #expect(!shot.hasInk(column: 3, row: 0), "cell after the wide glyph + x stays empty")

        for (code, name) in [
            ("1", "block"), ("5", "bar"), ("3", "underline"),
        ] {
            harness.engine.receive(Data("\u{1b}[2J\u{1b}[H\u{1b}[?25h\u{1b}[\(code) q".utf8))
            shot = try harness.render()
            #expect(shot.hasInk(column: 0, row: 0), "cursor \(name) draws")
        }
        harness.engine.receive(Data("\u{1b}[?25l".utf8))

        harness.engine.receive(Data("\u{1b}[2J\u{1b}[H\u{1b}[4m \u{1b}[0m".utf8))
        shot = try harness.render()
        #expect(shot.hasInk(column: 0, row: 0), "underline draws on a blank cell")

        harness.engine.receive(Data("\u{1b}[2J\u{1b}[H\u{1b}[9mX\u{1b}[0m".utf8))
        shot = try harness.render()
        #expect(shot.hasInk(column: 0, row: 0), "strikethrough cell has ink")

        harness.engine.receive(Data("\u{1b}[2J\u{1b}[H\u{1b}[38;2;255;255;255mX\u{1b}[0m".utf8))
        let full = try harness.render()
        harness.engine.receive(Data("\u{1b}[2J\u{1b}[H\u{1b}[2;38;2;255;255;255mX\u{1b}[0m".utf8))
        let faint = try harness.render()
        #expect(faint.maxChannel(column: 0, row: 0) < full.maxChannel(column: 0, row: 0), "faint is lower alpha")

        harness.engine.receive(Data("\u{1b}[2J\u{1b}[H\u{1b}[8mX\u{1b}[0m".utf8))
        shot = try harness.render()
        #expect(!shot.hasInk(column: 0, row: 0), "invisible draws no ink")

        harness.engine.receive(Data("\u{1b}[2J\u{1b}[H\u{1b}[8;4m \u{1b}[0m".utf8))
        shot = try harness.render()
        #expect(!shot.hasInk(column: 0, row: 0), "invisible plus underline draws no ink")

        harness.engine.receive(Data("\u{1b}[2J\u{1b}[H\u{E0B0}".utf8))
        shot = try harness.render()
        #expect(shot.hasInk(column: 0, row: 0), "Nerd Font symbol has ink")
    }

    /// Cells are the font's advance and line height rounded to whole device
    /// pixels, Ghostty's rule: SF Mono 13 gets 8 pt cells, and none of its
    /// printable ASCII glyphs, regular or bold, inks more than half a pixel
    /// past its cell, where it is clipped.
    @Test func sfMonoCellsHoldItsGlyphsToHalfAPixel() throws {
        let ascii = (0x21...0x7E).map { UniChar($0) }
        let font = FontPreferenceStore.CodeFontFamily.system.font(size: 13, weight: .regular)
        let bold = FontPreferenceStore.CodeFontFamily.system.font(size: 13, weight: .bold)
        for scale: CGFloat in [2, 3] {
            let cell = SSHTerminalCellMetrics(font: font, boldFont: bold, scale: scale).cellSize
            for face in [font, bold] {
                var glyphs = [CGGlyph](repeating: 0, count: ascii.count)
                #expect(CTFontGetGlyphsForCharacters(face as CTFont, ascii, &glyphs, ascii.count))
                var boxes = [CGRect](repeating: .zero, count: glyphs.count)
                CTFontGetBoundingRectsForGlyphs(face as CTFont, .default, glyphs, &boxes, glyphs.count)
                let widest = zip(ascii, boxes).max { $0.1.maxX < $1.1.maxX }
                let overflow = ((widest?.1.maxX ?? 0) - cell.width) * scale
                #expect(overflow <= 0.5, "@\(Int(scale))x \(face.fontName) '\(widest.map { String(UnicodeScalar(UInt8($0.0))) } ?? "")' inks \(overflow) px past its cell")
            }
        }
        let sfMono = SSHTerminalCellMetrics(
            font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            boldFont: .monospacedSystemFont(ofSize: 13, weight: .bold), scale: 3
        )
        #expect(sfMono.cellSize.width == 8, "SF Mono 13 draws its 8.04 pt glyphs in 8 pt cells")
    }

    /// In a drawable wider than its columns, the renderer draws column 0 at the
    /// pixel where the grid's touch mapping puts it, so a touch lands on the
    /// cell that is drawn under it.
    @Test func aWiderTargetDrawsColumnZeroWhereTouchPutsIt() throws {
        let scale: CGFloat = 3
        let harness = try Harness(columns: 4, rows: 1, scale: scale)
        harness.engine.setColors(
            foreground: .init(r: 255, g: 255, b: 255),
            background: .init(r: 0, g: 0, b: 16),
            dark: true
        )
        harness.engine.receive(Data("\u{1b}[?25l\u{1b}[2J\u{1b}[H\u{1b}[48;2;200;10;10m \u{1b}[0m".utf8))
        let cell = harness.metrics.cellSize.width
        let width = cell * 4 + 2 * SSHTerminalGridInset.side + 5
        let shot = try harness.render(width: Int(width * scale))
        let touchOrigin = Int((SSHTerminalGridInset.originX(width: width, columns: 4, cellWidth: cell, scale: scale) * scale).rounded())
        let y = shot.height / 2
        let firstRed = (0..<shot.width).first { shot.bytes[(y * shot.width + $0) * 4 + 2] > 150 }
        #expect(touchOrigin > 0)
        #expect(firstRed == touchOrigin, "column 0 drawn at \(String(describing: firstRed)) px, touched at \(touchOrigin) px")
    }

    /// Column 0 sits at least `side` from the left edge, the last column ends
    /// at least `side` from the right, the width left over from whole columns
    /// is split between the two sides to the pixel, and no further column fits.
    @Test func columnsKeepTheSidePaddingAndSplitTheRemainder() {
        var failures: [String] = []
        for scale in [2, 3] {
            let side = Int(SSHTerminalGridInset.side) * scale
            for cellPixels in 14...30 {
                for width in 200...1400 {
                    let viewPixels = width * scale
                    let columns = SSHTerminalGridInset.columns(
                        width: CGFloat(width), cellWidth: CGFloat(cellPixels) / CGFloat(scale), scale: CGFloat(scale)
                    )
                    let left = SSHTerminalGridInset.leftPixels(
                        viewPixels: viewPixels, columns: columns, cellPixels: cellPixels
                    )
                    let right = viewPixels - left - columns * cellPixels
                    if left < side || right < side || abs(left - right) > 1
                        || (columns + 1) * cellPixels <= viewPixels - 2 * side {
                        failures.append("\(width)pt @\(scale)x cell \(cellPixels)px: \(columns) columns, left \(left) right \(right)")
                    }
                }
            }
        }
        #expect(failures.isEmpty, "\(failures.prefix(5))")
    }

    /// With no host palette the 16 ANSI colors are the app theme's. On every
    /// built-in theme the grey (bright black) is drawn at 4.5:1 or better on the
    /// theme's background, and on the dark ones faint default text at 5:1 or
    /// better: WCAG 2 contrast of the pixels the renderer draws.
    @Test func themeGreyAndFaintTextMeetTheirContrastTargets() throws {
        func luminance(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Double {
            func linear(_ value: UInt8) -> Double {
                let v = Double(value) / 255
                return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }
        func contrast(_ pixel: BGRAPixel, _ background: GhosttyColorRgb) -> Double {
            let a = luminance(pixel.r, pixel.g, pixel.b)
            let b = luminance(background.r, background.g, background.b)
            return (max(a, b) + 0.05) / (min(a, b) + 0.05)
        }
        for theme in ThemeID.builtins {
            let harness = try Harness(columns: 2, rows: 1, scale: 2)
            let palette = theme.palette
            let background = palette.bg.terminalRGB
            harness.engine.setColors(.init(
                foreground: palette.fg.terminalRGB, background: background,
                dark: theme.preferredColorScheme == .dark,
                palette: SSHTerminalColorTheme.paletteEntries(theme, colors: nil)
            ))
            harness.engine.receive(Data("\u{1b}[?25l\u{1b}[90m\u{2588}\u{1b}[0m\u{1b}[2m\u{2588}\u{1b}[0m".utf8))
            let shot = try harness.render()
            let grey = contrast(shot.pixel(column: 0, row: 0), background)
            #expect(grey >= 4.5, "\(theme.displayName) grey \(grey):1")
            guard theme.preferredColorScheme == .dark else { continue }
            let faint = contrast(shot.pixel(column: 1, row: 0), background)
            #expect(faint >= 5, "\(theme.displayName) faint \(faint):1")
        }
    }

    @Test func fallbackGlyphsFitInsideTheirCellWithoutMovingCoveredGlyphs() throws {
        let metrics = SSHTerminalCellMetrics(
            font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            boldFont: .monospacedSystemFont(ofSize: 13, weight: .bold),
            scale: 2
        )
        let scale: CGFloat = 2
        let font = metrics.font
        let italic = styledFont(font, italic: true)
        let bold = metrics.boldFont
        let boldItalic = styledFont(bold, italic: true)
        let record = "\u{23FA}"
        let powerline = "\u{E0B0}"
        let wide = "\u{4E2D}"
        let nerd = NerdFontSymbols.font(size: font.pointSize) ?? font

        #expect(!fontCovers(font, record), "primary code font must not cover U+23FA")
        #expect(!NerdFontSymbols.isPrivateUse("\u{23FA}"), "U+23FA is not PUA")
        #expect(fontCovers(font, "M"), "M is a covered code-font glyph")

        let fallback = resolvedRunFont(text: record, font: font)
        let cell = metrics.cellSize
        let unclipped = originDrawInk(
            text: record, font: font, canvas: CGSize(width: cell.width * 3, height: cell.height * 2), scale: scale
        )
        let italicCoversBar = fontCovers(italic, "\u{2502}")
        let boldItalicCoversHeavy = fontCovers(boldItalic, "\u{2501}")
        print(
            "FALLBACK_DIAGNOSIS primary=\(font.fontName) resolved=\(fallback) " +
            "cellW=\(cell.width) cellH=\(cell.height) unclippedInk=\(unclipped.bounds) " +
            "unclippedMaxX=\(unclipped.maxX) italicCoversBar=\(italicCoversBar) " +
            "boldItalicCoversHeavy=\(boldItalicCoversHeavy)"
        )
        #expect(
            unclipped.maxX > cell.width + 0.5,
            "U+23FA with the primary font must overflow a width-1 cell (resolved \(fallback), ink \(unclipped.bounds))"
        )

        let recordBytes = try rasterize(record, font: font, metrics: metrics, columns: 1, scale: scale)
        let chopped = originClippedRasterize(record, font: font, metrics: metrics, columns: 1, scale: scale)
        let recordInk = atlasInk(recordBytes.bytes, width: recordBytes.width, height: recordBytes.height)
        try writeAtlas(recordBytes, name: "atlas-23fa.png")
        try writeAtlas(chopped, name: "atlas-23fa-origin-clipped.png")

        let harness = try Harness(columns: 20, rows: 3, scale: scale)
        defer { harness.finish() }
        harness.engine.setColors(
            foreground: .init(r: 255, g: 255, b: 255),
            background: .init(r: 0, g: 0, b: 16),
            dark: true
        )
        harness.engine.receive(Data("\u{1b}[?25l\u{1b}[2J\u{1b}[H\u{23FA} Bash(x)\r\n\u{23FA} Read(y)".utf8))
        let frame = harness.engine.frame()
        let recordWidth = frame.rows[0][0].width
        let shot = try harness.render()
        try writeShot(shot, name: "grid-record-glyph.png")

        let ink = try #require(recordInk)
        // swiftlint:disable:next empty_count - AtlasInk.count is a pixel tally, not a collection
        #expect(ink.count > 0, "U+23FA must have ink")
        #expect(ink.minX > 0, "U+23FA ink must not sit on the left clip edge (\(ink))")
        #expect(
            edgeCoverage(recordBytes, column: recordBytes.width - 1) < 128,
            "U+23FA ink must not be cut at the right clip edge (\(ink))"
        )
        #expect(ink.minY > 0, "U+23FA ink must not sit on the top clip edge (\(ink))")
        #expect(ink.maxY < recordBytes.height - 1, "U+23FA ink must not sit on the bottom clip edge (\(ink))")
        #expect(
            recordBytes.bytes != chopped.bytes,
            "U+23FA must not be the origin-clipped Apple Color Emoji overflow"
        )

        let wideBytes = try rasterize(wide, font: font, metrics: metrics, columns: 2, scale: scale)
        let wideOrigin = originClippedRasterize(wide, font: font, metrics: metrics, columns: 2, scale: scale)
        #expect(atlasInk(wideBytes.bytes, width: wideBytes.width, height: wideBytes.height) != nil, "width-2 CJK must have ink")
        #expect(wideBytes.bytes == wideOrigin.bytes, "CJK cascade must keep origin-clipped drawing")

        for (glyph, label, glyphFont) in [
            ("M", "Latin M", font),
            ("\u{2500}", "light horizontal", font),
            ("\u{2502}", "light vertical", font),
            ("\u{2501}", "heavy horizontal", font),
            ("\u{2588}", "full block", font),
            ("\u{2502}", "italic light vertical", italic),
            ("\u{2500}", "italic light horizontal", italic),
            ("\u{2501}", "italic heavy horizontal", italic),
            ("\u{2502}", "bold light vertical", bold),
            ("\u{2500}", "bold light horizontal", bold),
            ("\u{2501}", "bold heavy horizontal", bold),
            ("\u{2502}", "bold-italic light vertical", boldItalic),
            ("\u{2501}", "bold-italic heavy horizontal", boldItalic),
            ("\u{2588}", "bold-italic full block", boldItalic),
        ] as [(String, String, UIFont)] {
            let product = try rasterize(glyph, font: glyphFont, metrics: metrics, columns: 1, scale: scale)
            let origin = originClippedRasterize(glyph, font: glyphFont, metrics: metrics, columns: 1, scale: scale)
            #expect(
                product.bytes == origin.bytes,
                "\(label) must keep origin-clipped cascade metrics"
            )
        }

        // Symbols Nerd Font Mono draws 1 em wide, wider than a cell: icons
        // shrink inside the cell, Powerline separators fill it edge to edge.
        let icon = try rasterize("\u{E718}", font: nerd, metrics: metrics, columns: 1, scale: scale)
        let iconInk = try #require(atlasInk(icon.bytes, width: icon.width, height: icon.height))
        #expect(
            iconInk.minX > 0 && iconInk.maxX < icon.width - 1 && iconInk.minY > 0 && iconInk.maxY < icon.height - 1,
            "Nerd icon must sit whole inside the cell, not on a clip edge \(iconInk)"
        )
        for separator in [powerline, "\u{E0B2}"] {
            let product = try rasterize(separator, font: nerd, metrics: metrics, columns: 1, scale: scale)
            let ink = try #require(atlasInk(product.bytes, width: product.width, height: product.height))
            #expect(
                ink.minX == 0 && ink.maxX == product.width - 1 && ink.minY == 0 && ink.maxY == product.height - 1,
                "Powerline \(separator) must fill the cell \(ink)"
            )
        }

        #expect(recordWidth == 1, "libghostty-vt width of U+23FA is 1, got \(recordWidth)")
        #expect(shot.hasInk(column: 0, row: 0), "rendered U+23FA has ink")
        #expect(!shot.hasInk(column: 1, row: 0), "width-1 U+23FA must not spill into the next cell")
    }

    @Test func emojiPresentationSelectorKeepsColorAndTextFallbackFits() throws {
        let metrics = SSHTerminalCellMetrics(
            font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            boldFont: .monospacedSystemFont(ofSize: 13, weight: .bold),
            scale: 2
        )
        let scale: CGFloat = 2
        let font = metrics.font
        let record = "\u{23FA}"
        let selected = "\u{23FA}\u{FE0F}"
        let heart = "\u{2764}\u{FE0F}"
        let recordBytes = try rasterize(record, font: font, metrics: metrics, columns: 1, scale: scale)
        let selectedBytes = try rasterize(selected, font: font, metrics: metrics, columns: 1, scale: scale)
        let heartBytes = try rasterize(heart, font: font, metrics: metrics, columns: 1, scale: scale)
        let choppedRecord = originClippedRasterize(record, font: font, metrics: metrics, columns: 1, scale: scale)

        #expect(
            recordBytes.bytes != choppedRecord.bytes,
            "bare U+23FA must not be the origin-clipped Apple Color Emoji overflow"
        )
        let recordInk = try #require(atlasInk(recordBytes.bytes, width: recordBytes.width, height: recordBytes.height))
        #expect(recordInk.minX > 0)
        #expect(edgeCoverage(recordBytes, column: recordBytes.width - 1) < 128)
        #expect(recordInk.minY > 0 && recordInk.maxY < recordBytes.height - 1)

        let selectedInk = try #require(atlasInk(selectedBytes.bytes, width: selectedBytes.width, height: selectedBytes.height))
        // swiftlint:disable:next empty_count - AtlasInk.count is a pixel tally, not a collection
        #expect(selectedInk.count > 0, "U+23FA U+FE0F must have ink")
        #expect(
            selectedInk.minX > 0 && selectedInk.maxX < selectedBytes.width - 1,
            "U+23FA U+FE0F must sit inside the cell, not on the clip edge \(selectedInk)"
        )
        #expect(
            selectedInk.minY > 0 && selectedInk.maxY < selectedBytes.height - 1,
            "U+23FA U+FE0F must sit inside the cell, not on the clip edge \(selectedInk)"
        )

        let heartInk = try #require(atlasInk(heartBytes.bytes, width: heartBytes.width, height: heartBytes.height))
        // swiftlint:disable:next empty_count - AtlasInk.count is a pixel tally, not a collection
        #expect(heartInk.count > 0, "❤️ must have ink")
        #expect(heartInk.maxX < heartBytes.width, "❤️ must stay inside the cell \(heartInk)")
        #expect(heartInk.maxY < heartBytes.height, "❤️ must stay inside the cell \(heartInk)")
        let heartRB = atlasMaxRedMinusBlue(heartBytes.bytes, width: heartBytes.width, height: heartBytes.height)
        #expect(heartRB > 20, "❤️ is emoji presentation, so R > B (R-B \(heartRB))")

        let harness = try Harness(columns: 8, rows: 1, scale: scale)
        defer { harness.finish() }
        harness.engine.setColors(
            foreground: .init(r: 255, g: 255, b: 255),
            background: .init(r: 0, g: 0, b: 16),
            dark: true
        )
        harness.engine.receive(Data("\u{1b}[?25l\u{1b}[2J\u{1b}[H\u{2764}\u{FE0F} \u{23FA}".utf8))
        let frame = harness.engine.frame()
        let heartWidth = frame.rows[0][0].width
        let recordColumn = heartWidth + 1
        let shot = try harness.render()
        #expect(heartWidth >= 1)
        #expect(shot.hasInk(column: 0, row: 0), "❤️ has ink")
        let gridRB = shot.maxRedMinusBlue(column: 0, row: 0)
        #expect(gridRB > 20, "grid ❤️ is red-dominant (R-B \(gridRB))")
        #expect(!shot.hasInk(column: heartWidth, row: 0), "width-\(heartWidth) ❤️ must not spill into the next cell")
        #expect(shot.hasInk(column: recordColumn, row: 0), "bare U+23FA after ❤️ has ink")
        #expect(!shot.hasInk(column: recordColumn + 1, row: 0), "bare U+23FA must not spill")
    }

    @Test func cursorOutlineBlendsOverAColouredCell() throws {
        let harness = try Harness(columns: 4, rows: 2)
        defer { harness.finish() }
        harness.engine.setColors(
            foreground: .init(r: 255, g: 255, b: 255),
            background: .init(r: 0, g: 0, b: 16),
            dark: true
        )
        harness.engine.receive(Data("\u{1b}[?25h\u{1b}[1 q\u{1b}[2J\u{1b}[H\u{1b}[48;2;200;10;10m \u{1b}[0m\u{1b}[H".utf8))
        let shot = try harness.render()
        let p = shot.pixel(column: 0, row: 0, dx: 0.5, dy: 0.05)
        // Source-over white 0.65 on rgb(200,10,10) is ~236,169,169, not raw white or raw red.
        #expect(Int(p.r) > 210 && Int(p.r) < 250, "cursor red \(p)")
        #expect(Int(p.g) > 80 && Int(p.g) < 220, "cursor green \(p)")
        #expect(!(p.r > 240 && p.g > 240 && p.b > 240), "cursor must not replace with raw white")
    }

    @Test func atlasOverflowResetsAndRepacksOrRefuses() throws {
        let metrics = SSHTerminalCellMetrics(
            font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            boldFont: .monospacedSystemFont(ofSize: 13, weight: .bold),
            scale: 1
        )
        let cellW = Int(metrics.cellSize.width.rounded(.up))
        let cellH = Int(metrics.cellSize.height.rounded(.up))
        let pipeline = try SSHTerminalMetalPipeline.shared()

        let tight = try SSHTerminalMetalRenderer(
            pipeline: pipeline, metrics: metrics, scale: 1, atlasSide: cellW * 2
        )
        let engine = try SSHTerminalEngine(geometry: .init(columns: 4, rows: 1, cellWidth: 8, cellHeight: 17)) { _ in }
        engine.setColors(foreground: .init(r: 255, g: 255, b: 255), background: .init(r: 0, g: 0, b: 16), dark: true)
        engine.receive(Data("\u{1b}[?25l\u{1b}[2J\u{1b}[HAB".utf8))
        let first = try render(engine: engine, renderer: tight, metrics: metrics)
        #expect(first.shot.hasInk(column: 0, row: 0))
        #expect(first.shot.hasInk(column: 1, row: 0))

        engine.receive(Data("\u{1b}[2J\u{1b}[HCD".utf8))
        let second = try render(engine: engine, renderer: tight, metrics: metrics)
        #expect(second.cost.submitted, "reset mid-pack still presents the complete new frame")
        #expect(second.shot.hasInk(column: 0, row: 0), "first packed cell after reset")
        #expect(second.shot.hasInk(column: 1, row: 0), "last packed cell after reset")

        let tiny = try SSHTerminalMetalRenderer(
            pipeline: pipeline, metrics: metrics, scale: 1, atlasSide: max(1, min(cellW, cellH) / 2)
        )
        engine.receive(Data("\u{1b}[2J\u{1b}[HX".utf8))
        let frame = engine.frame()
        let width = max(1, Int(metrics.cellSize.width * 4))
        let height = max(1, Int(metrics.cellSize.height))
        let texture = try #require(tiny.makeOffscreenTexture(width: width, height: height))
        let refused = tiny.encodeOffscreen(
            frame: frame, cursorColor: SIMD4(1, 1, 1, 0.65), texture: texture, waitUntilCompleted: true
        )
        #expect(!refused.submitted, "a glyph larger than the atlas is not presented")
        #expect(refused.miss == .deterministic, "overflow is a deterministic miss, not a retry")
    }

    @Test func missedPackDoesNotCacheBlankGlyphsForALaterFrame() throws {
        let metrics = SSHTerminalCellMetrics(
            font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            boldFont: .monospacedSystemFont(ofSize: 13, weight: .bold),
            scale: 1
        )
        let scale: CGFloat = 1
        let glyphW = max(1, Int(ceil(metrics.cellSize.width * scale)))
        let glyphH = max(1, Int(ceil(metrics.cellSize.height * scale)))
        func shelfFits(_ side: Int, count: Int) -> Bool {
            var x = 0, y = 0, rowHeight = 0
            for _ in 0..<count {
                if x + glyphW > side {
                    x = 0
                    y += rowHeight
                    rowHeight = 0
                }
                if y + glyphH > side { return false }
                x += glyphW
                rowHeight = max(rowHeight, glyphH)
            }
            return true
        }
        var atlasSide = max(glyphW, glyphH)
        while atlasSide < 8192 && !shelfFits(atlasSide, count: 2) {
            atlasSide += 1
        }
        #expect(shelfFits(atlasSide, count: 2) && !shelfFits(atlasSide, count: 3),
                "need an atlas that packs AB but not ABC")

        let pipeline = try SSHTerminalMetalPipeline.shared()
        let renderer = try SSHTerminalMetalRenderer(
            pipeline: pipeline, metrics: metrics, scale: scale, atlasSide: atlasSide
        )
        let engine = try SSHTerminalEngine(
            geometry: .init(columns: 3, rows: 1, cellWidth: 8, cellHeight: 17)
        ) { _ in }
        engine.setColors(
            foreground: .init(r: 255, g: 255, b: 255),
            background: .init(r: 0, g: 0, b: 16),
            dark: true
        )
        engine.receive(Data("\u{1b}[?25l\u{1b}[2J\u{1b}[HABC".utf8))
        let width = max(1, Int((metrics.cellSize.width * 3).rounded()))
        let height = max(1, Int(metrics.cellSize.height.rounded()))
        let textureA = try #require(renderer.makeOffscreenTexture(width: width, height: height))
        let costA = renderer.encodeOffscreen(
            frame: engine.frame(), cursorColor: SIMD4(1, 1, 1, 0.65),
            texture: textureA, waitUntilCompleted: true
        )
        #expect(!costA.submitted, "frame A cannot fit; packing must not submit")
        #expect(costA.miss == .deterministic, "a pack that cannot fit is deterministic")

        engine.receive(Data("\u{1b}[2J\u{1b}[HAB".utf8))
        let textureB = try #require(renderer.makeOffscreenTexture(width: width, height: height))
        let costB = renderer.encodeOffscreen(
            frame: engine.frame(), cursorColor: SIMD4(1, 1, 1, 0.65),
            texture: textureB, waitUntilCompleted: true
        )
        #expect(costB.submitted, "frame B fits and must submit")
        #expect(costB.completed)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            textureB.getBytes(
                base, bytesPerRow: width * 4,
                from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0
            )
        }
        let shot = Shot(width: width, height: height, bytes: bytes, cell: metrics.cellSize)
        #expect(shot.hasInk(column: 0, row: 0), "reused A still has ink after a missed pack")
        #expect(shot.hasInk(column: 1, row: 0), "reused B still has ink after a missed pack")
    }

    @Test func coldFrameWithHundredsOfNewGlyphsStillPresentsInk() throws {
        let metrics = SSHTerminalCellMetrics(
            font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            boldFont: .monospacedSystemFont(ofSize: 13, weight: .bold),
            scale: 3
        )
        let scale: CGFloat = 3
        let glyphH = max(1, Int(ceil(metrics.cellSize.height * scale)))
        #expect(400 * glyphH > 16384, "past the old one-glyph-per-row staging cap")
        let scalars = Self.uniqueCoveredScalars(font: metrics.font, count: 400)
        #expect(scalars.count == 400, "need 400 unique font-covered graphemes")

        let columns = 40
        let rows = 10
        let pipeline = try SSHTerminalMetalPipeline.shared()
        let renderer = try SSHTerminalMetalRenderer(pipeline: pipeline, metrics: metrics, scale: scale)
        let engine = try SSHTerminalEngine(
            geometry: .init(columns: columns, rows: rows, cellWidth: 8, cellHeight: 17)
        ) { _ in }
        engine.setColors(
            foreground: .init(r: 255, g: 255, b: 255),
            background: .init(r: 0, g: 0, b: 16),
            dark: true
        )
        let body = String(String.UnicodeScalarView(scalars))
        engine.receive(Data("\u{1b}[?25l\u{1b}[2J\u{1b}[H\(body)".utf8))
        let width = max(1, Int((metrics.cellSize.width * CGFloat(columns) * scale).rounded()))
        let height = max(1, Int((metrics.cellSize.height * CGFloat(rows) * scale).rounded()))
        let texture = try #require(renderer.makeOffscreenTexture(width: width, height: height))
        let cost = renderer.encodeOffscreen(
            frame: engine.frame(), cursorColor: SIMD4(1, 1, 1, 0.65),
            texture: texture, waitUntilCompleted: true
        )
        #expect(cost.submitted, "a cold screen that fits the atlas must not fail staging")
        #expect(cost.completed)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.getBytes(
                base, bytesPerRow: width * 4,
                from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0
            )
        }
        let cell = CGSize(
            width: metrics.cellSize.width * scale,
            height: metrics.cellSize.height * scale
        )
        let shot = Shot(width: width, height: height, bytes: bytes, cell: cell)
        #expect(shot.hasInk(column: 0, row: 0), "first unique cell has ink")
        #expect(shot.hasInk(column: 39, row: 9), "last unique cell has ink")
    }

    private func render(
        engine: SSHTerminalEngine,
        renderer: SSHTerminalMetalRenderer,
        metrics: SSHTerminalCellMetrics
    ) throws -> (shot: Shot, cost: SSHTerminalMetalFrameCost) {
        let frame = engine.frame()
        let width = max(1, Int((metrics.cellSize.width * CGFloat(max(1, frame.rows.first?.count ?? 1))).rounded()))
        let height = max(1, Int((metrics.cellSize.height * CGFloat(max(1, frame.rows.count))).rounded()))
        let texture = try #require(renderer.makeOffscreenTexture(width: width, height: height))
        let cost = renderer.encodeOffscreen(
            frame: frame, cursorColor: SIMD4(1, 1, 1, 0.65), texture: texture, waitUntilCompleted: true
        )
        guard cost.completed else { throw TestError.encodeFailed(cost.errorDescription) }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.getBytes(base, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return (Shot(width: width, height: height, bytes: bytes, cell: metrics.cellSize), cost)
    }

    @Test func inFlightSlotIsNotRewrittenUntilCompletion() throws {
        let harness = try Harness(columns: 4, rows: 2)
        defer { harness.finish() }
        harness.engine.receive(Data("ab".utf8))
        let frame = harness.engine.frame()
        guard let texture = harness.renderer.makeOffscreenTexture(
            width: Int(harness.metrics.cellSize.width * 4),
            height: Int(harness.metrics.cellSize.height * 2)
        ) else {
            Issue.record("no offscreen texture")
            return
        }
        let before = harness.renderer.freeSlotCount
        let cost = harness.renderer.encodeOffscreen(
            frame: frame, cursorColor: SIMD4(1, 1, 1, 0.65), texture: texture, waitUntilCompleted: true
        )
        #expect(cost.submitted)
        #expect(cost.completed)
        #expect(harness.renderer.freeSlotCount == before)
        #expect(harness.renderer.inFlightCount == 0)
    }

    @Test func dirtyRowReusesCachedInstancesUntilResizeScrollThemeOrFont() throws {
        let metrics = SSHTerminalCellMetrics(
            font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            boldFont: .monospacedSystemFont(ofSize: 13, weight: .bold),
            scale: 1
        )
        let pipeline = try SSHTerminalMetalPipeline.shared()
        let renderer = try SSHTerminalMetalRenderer(pipeline: pipeline, metrics: metrics, scale: 1)
        let engine = try SSHTerminalEngine(
            geometry: .init(columns: 40, rows: 10, cellWidth: 8, cellHeight: 17)
        ) { _ in }
        engine.setColors(
            foreground: .init(r: 255, g: 255, b: 255),
            background: .init(r: 0, g: 0, b: 16),
            dark: true
        )
        let line = String(repeating: "abcdefghij", count: 4)
        engine.receive(Data((Array(repeating: line, count: 10).joined(separator: "\r\n") + "\u{1b}[5;1H").utf8))
        let width = max(1, Int((metrics.cellSize.width * 40).rounded()))
        let height = max(1, Int((metrics.cellSize.height * 10).rounded()))
        let texture = try #require(renderer.makeOffscreenTexture(width: width, height: height))

        let first = renderer.encodeOffscreen(
            frame: engine.frame(), cursorColor: SIMD4(1, 1, 1, 0.65),
            texture: texture, waitUntilCompleted: true, fullRebuild: true
        )
        #expect(first.submitted)
        #expect(first.reusedRowCount == 0)
        #expect(first.rebuiltRowCount == 10)

        engine.receive(Data("x".utf8))
        let dirty = renderer.encodeOffscreen(
            frame: engine.frame(), cursorColor: SIMD4(1, 1, 1, 0.65),
            texture: texture, waitUntilCompleted: true, fullRebuild: false
        )
        #expect(dirty.submitted)
        #expect(dirty.rebuiltRowCount == 1, "only the edited row repacks")
        #expect(dirty.reusedRowCount == 9)

        renderer.setMetrics(
            SSHTerminalCellMetrics(
                font: .monospacedSystemFont(ofSize: 17, weight: .regular),
                boldFont: .monospacedSystemFont(ofSize: 17, weight: .bold),
                scale: 1
            ),
            scale: 1
        )
        engine.receive(Data("y".utf8))
        let afterFont = renderer.encodeOffscreen(
            frame: engine.frame(), cursorColor: SIMD4(1, 1, 1, 0.65),
            texture: texture, waitUntilCompleted: true, fullRebuild: true
        )
        #expect(afterFont.submitted)
        #expect(afterFont.reusedRowCount == 0, "font change must drop the row cache")

        engine.scroll(rows: -1)
        let scrolled = renderer.encodeOffscreen(
            frame: engine.frame(), cursorColor: SIMD4(1, 1, 1, 0.65),
            texture: texture, waitUntilCompleted: true, fullRebuild: false
        )
        #expect(scrolled.submitted)
        #expect(scrolled.reusedRowCount == 0, "scroll rebuilds every row")
        #expect(scrolled.rebuiltRowCount == 10)

        engine.resize(.init(columns: 40, rows: 8, cellWidth: 8, cellHeight: 17))
        let resized = renderer.encodeOffscreen(
            frame: engine.frame(), cursorColor: SIMD4(1, 1, 1, 0.65),
            texture: texture, waitUntilCompleted: true, fullRebuild: false
        )
        #expect(resized.submitted)
        #expect(resized.reusedRowCount == 0, "resize rebuilds every row")
        #expect(resized.rebuiltRowCount == 8)
    }

    @Test func colorEmojiKeepsChrominanceAndRecordGlyphStaysInOneCell() throws {
        let harness = try Harness(columns: 8, rows: 2, scale: 2)
        defer { harness.finish() }
        harness.engine.setColors(
            foreground: .init(r: 255, g: 255, b: 255),
            background: .init(r: 0, g: 0, b: 16),
            dark: true
        )
        harness.engine.receive(Data("\u{1b}[?25l\u{1b}[2J\u{1b}[H\u{1F600}\u{23FA}\r\n\u{1F534}".utf8))
        let frame = harness.engine.frame()
        let emojiWidth = frame.rows[0][0].width
        let recordColumn = emojiWidth
        let shot = try harness.render()
        #expect(emojiWidth >= 1)
        #expect(shot.hasInk(column: 0, row: 0), "emoji has ink")
        let chroma = shot.chroma(column: 0, row: 0)
        #expect(chroma > 20, "color emoji must not be an fg-tinted silhouette (chroma \(chroma))")
        let smileyRB = shot.maxRedMinusBlue(column: 0, row: 0)
        #expect(smileyRB > 20, "grinning face is yellow, so R > B (R-B \(smileyRB))")
        #expect(frame.rows[1][0].width >= 2, "red circle must stay on the color-emoji path")
        let redRB = shot.maxRedMinusBlue(column: 0, row: 1)
        #expect(redRB > 20, "red circle is red-dominant, so R > B (R-B \(redRB))")
        #expect(shot.hasInk(column: recordColumn, row: 0), "U+23FA has ink")
        #expect(
            !shot.hasInk(column: recordColumn + 1, row: 0),
            "width-1 U+23FA after emoji must not spill"
        )
    }

    @Test func historyShiftDrawsTheRowBelowTheViewportIntoTheGap() throws {
        let harness = try Harness(columns: 2, rows: 3)
        defer { harness.finish() }
        harness.engine.setColors(
            foreground: .init(r: 255, g: 255, b: 255), background: .init(r: 0, g: 0, b: 0), dark: true
        )
        // Six lines, each a solid background so a pixel names its line.
        func color(_ line: Int) -> (UInt8, UInt8, UInt8) { (UInt8(40 * line), UInt8(200 - 30 * line), 90) }
        let lines = (0..<6).map { line in
            let c = color(line)
            return "\u{1b}[48;2;\(c.0);\(c.1);\(c.2)m  \u{1b}[0m"
        }
        harness.engine.receive(Data(("\u{1b}[?25l" + lines.joined(separator: "\r\n")).utf8))
        #expect(harness.engine.frame().rowsBelowViewport == 0, "nothing below the live screen")

        harness.engine.scrollToRow(1)
        let frame = harness.engine.frame()
        #expect(frame.rowsBelowViewport == 2)
        #expect(frame.rows.count == 5)

        // A viewport-sized target, as on screen, shifted up half a row.
        let cell = harness.metrics.cellSize
        let width = Int(cell.width * 2)
        let height = Int(cell.height * 3)
        let shift = Int(cell.height / 2)
        let texture = try #require(harness.renderer.makeOffscreenTexture(width: width, height: height))
        let cost = harness.renderer.encodeOffscreen(
            frame: frame, cursorColor: SIMD4(1, 1, 1, 0.65), texture: texture,
            waitUntilCompleted: true, shiftPixels: shift
        )
        #expect(cost.completed)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.getBytes(base, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        func line(atY y: Int) -> Int? {
            let offset = (y * width + width / 2) * 4
            let rgb = (bytes[offset + 2], bytes[offset + 1], bytes[offset])
            return (0..<6).first { color($0) == rgb }
        }
        // Screen row 0 starts halfway into line 1; the bottom gap shows
        // line 4, the first row under the viewport.
        #expect(line(atY: 1) == 1)
        #expect(line(atY: Int(cell.height) - shift - 2) == 1)
        #expect(line(atY: Int(cell.height) - shift + 2) == 2)
        #expect(line(atY: height - 2) == 4)
    }

    @MainActor
    private final class Harness {
        let engine: SSHTerminalEngine
        let metrics: SSHTerminalCellMetrics
        let renderer: SSHTerminalMetalRenderer
        let scale: CGFloat

        init(columns: Int, rows: Int, scale: CGFloat = 1) throws {
            engine = try SSHTerminalEngine(geometry: .init(columns: columns, rows: rows, cellWidth: 8, cellHeight: 17)) { _ in }
            metrics = SSHTerminalCellMetrics(
                font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                boldFont: .monospacedSystemFont(ofSize: 13, weight: .bold),
                scale: scale
            )
            self.scale = max(scale, 1)
            let pipeline = try SSHTerminalMetalPipeline.shared()
            renderer = try SSHTerminalMetalRenderer(pipeline: pipeline, metrics: metrics, scale: self.scale)
        }

        func finish() {}

        /// The frame drawn into a target exactly its columns wide, or `width`
        /// pixels wide.
        func render(width: Int? = nil) throws -> Shot {
            let frame = engine.frame()
            let cell = CGSize(
                width: metrics.cellSize.width * scale,
                height: metrics.cellSize.height * scale
            )
            let width = width ?? max(1, Int((cell.width * CGFloat(max(1, frame.rows.first?.count ?? 1))).rounded()))
            let height = max(1, Int((cell.height * CGFloat(max(1, frame.rows.count))).rounded()))
            guard let texture = renderer.makeOffscreenTexture(width: width, height: height) else {
                throw TestError.noTexture
            }
            let cost = renderer.encodeOffscreen(
                frame: frame, cursorColor: SIMD4(1, 1, 1, 0.65), texture: texture, waitUntilCompleted: true
            )
            guard cost.completed else { throw TestError.encodeFailed(cost.errorDescription) }
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            bytes.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                texture.getBytes(base, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            return Shot(width: width, height: height, bytes: bytes, cell: cell)
        }
    }

    private func rasterize(
        _ text: String, font: UIFont, metrics: SSHTerminalCellMetrics, columns: Int, scale: CGFloat
    ) throws -> (bytes: [UInt8], width: Int, height: Int) {
        let width = max(1, Int(ceil(metrics.cellSize.width * CGFloat(columns) * scale)))
        let height = max(1, Int(ceil(metrics.cellSize.height * scale)))
        let bytes = try #require(SSHTerminalGlyphAtlas.rasterize(
            text: text, font: font, width: width, height: height,
            cellSize: metrics.cellSize, columns: columns, scale: scale
        ))
        return (bytes, width, height)
    }

    private func originClippedRasterize(
        _ text: String, font: UIFont, metrics: SSHTerminalCellMetrics, columns: Int, scale: CGFloat
    ) -> (bytes: [UInt8], width: Int, height: Int) {
        let width = max(1, Int(ceil(metrics.cellSize.width * CGFloat(columns) * scale)))
        let height = max(1, Int(ceil(metrics.cellSize.height * scale)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let points = CGSize(width: metrics.cellSize.width * CGFloat(columns), height: metrics.cellSize.height)
        let image = UIGraphicsImageRenderer(size: points, format: format).image { ctx in
            let area = CGRect(origin: .zero, size: points)
            ctx.cgContext.clip(to: area)
            (text as NSString).draw(at: area.origin, withAttributes: [
                .font: font,
                .foregroundColor: UIColor.white,
            ])
        }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        if let cgImage = image.cgImage {
            let space = CGColorSpaceCreateDeviceRGB()
            _ = bytes.withUnsafeMutableBytes { raw -> Bool in
                guard let bitmap = CGContext(
                    data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return false }
                bitmap.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
        }
        return (bytes, width, height)
    }

    /// The strongest coverage in one pixel column. A glyph the clip cuts has
    /// solid ink on the edge; one that only reaches it (U+23FA is as wide as
    /// an 8 pt cell) leaves its antialiased fringe there.
    private func edgeCoverage(_ atlas: (bytes: [UInt8], width: Int, height: Int), column: Int) -> UInt8 {
        (0..<atlas.height).map { atlas.bytes[($0 * atlas.width + column) * 4 + 3] }.max() ?? 0
    }

    private func originDrawInk(
        text: String, font: UIFont, canvas: CGSize, scale: CGFloat
    ) -> (bounds: CGRect, maxX: CGFloat) {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: canvas, format: format).image { _ in
            (text as NSString).draw(at: .zero, withAttributes: [
                .font: font,
                .foregroundColor: UIColor.white,
            ])
        }
        guard let cgImage = image.cgImage else { return (.null, 0) }
        let w = cgImage.width, h = cgImage.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        _ = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let bitmap = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            bitmap.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard let ink = atlasInk(bytes, width: w, height: h) else { return (.null, 0) }
        let bounds = CGRect(
            x: CGFloat(ink.minX) / scale,
            y: CGFloat(ink.minY) / scale,
            width: CGFloat(ink.maxX - ink.minX + 1) / scale,
            height: CGFloat(ink.maxY - ink.minY + 1) / scale
        )
        return (bounds, bounds.maxX)
    }

    private func atlasMaxRedMinusBlue(_ bytes: [UInt8], width: Int, height: Int) -> Int {
        var best = 0
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                if bytes[offset + 3] <= 8 { continue }
                best = max(best, Int(bytes[offset]) - Int(bytes[offset + 2]))
            }
        }
        return best
    }

    private struct AtlasInk {
        let minX: Int
        let maxX: Int
        let minY: Int
        let maxY: Int
        let count: Int
    }

    private func atlasInk(_ bytes: [UInt8], width: Int, height: Int) -> AtlasInk? {
        var minX = width, maxX = -1, minY = height, maxY = -1, count = 0
        for y in 0..<height {
            for x in 0..<width where bytes[(y * width + x) * 4 + 3] > 8 {
                minX = min(minX, x)
                maxX = max(maxX, x)
                minY = min(minY, y)
                maxY = max(maxY, y)
                count += 1
            }
        }
        if count == 0 { return nil }
        return AtlasInk(minX: minX, maxX: maxX, minY: minY, maxY: maxY, count: count)
    }

    private func styledFont(_ font: UIFont, italic: Bool) -> UIFont {
        guard italic else { return font }
        return font.fontDescriptor.withSymbolicTraits(.traitItalic)
            .map { UIFont(descriptor: $0, size: font.pointSize) } ?? font
    }

    private func fontCovers(_ font: UIFont, _ text: String) -> Bool {
        let units = Array(text.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        return CTFontGetGlyphsForCharacters(font as CTFont, units, &glyphs, units.count)
    }

    private func resolvedRunFont(text: String, font: UIFont) -> String {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun], let run = runs.first else {
            return font.fontName
        }
        let attrs = CTRunGetAttributes(run) as NSDictionary
        if let runFont = attrs[kCTFontAttributeName] as? UIFont {
            return runFont.fontName
        }
        if let runFont = attrs[kCTFontAttributeName] {
            return String(describing: runFont)
        }
        return font.fontName
    }

    private func writeShot(_ shot: Shot, name: String) throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var bytes = shot.bytes
        let image: CGImage = try bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: shot.width,
                height: shot.height,
                bitsPerComponent: 8,
                bytesPerRow: shot.width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ), let image = ctx.makeImage() else {
                throw TestError.encodeFailed("png")
            }
            return image
        }
        let url = try testArtifactURL(name, in: "fallback-glyph-fit")
        guard let data = UIImage(cgImage: image).pngData() else { throw TestError.encodeFailed("png") }
        try data.write(to: url)
    }

    private func writeAtlas(
        _ atlas: (bytes: [UInt8], width: Int, height: Int), name: String
    ) throws {
        try writeShot(
            Shot(width: atlas.width, height: atlas.height, bytes: atlas.bytes, cell: CGSize(width: atlas.width, height: atlas.height)),
            name: name
        )
    }

    private static func uniqueCoveredScalars(font: UIFont, count: Int) -> [Unicode.Scalar] {
        let ctFont = font as CTFont
        var result: [Unicode.Scalar] = []
        result.reserveCapacity(count)
        let ranges: [ClosedRange<UInt32>] = [
            0x21...0x7E,
            0xA1...0x24F,
            0x370...0x3FF,
            0x400...0x52F,
            0x1E00...0x1EFF,
        ]
        for range in ranges {
            for value in range {
                guard result.count < count, let scalar = Unicode.Scalar(value) else { continue }
                let character = Character(scalar)
                guard !character.isWhitespace, !character.isNewline else { continue }
                var units = Array(String(scalar).utf16)
                var glyphs = [CGGlyph](repeating: 0, count: units.count)
                guard CTFontGetGlyphsForCharacters(ctFont, &units, &glyphs, units.count) else { continue }
                result.append(scalar)
            }
            if result.count >= count { break }
        }
        return result
    }

    private enum TestError: Error {
        case noTexture
        case encodeFailed(String?)
    }

    private struct Shot {
        let width: Int
        let height: Int
        let bytes: [UInt8]
        let cell: CGSize

        func pixel(column: Int, row: Int, dx: CGFloat = 0.5, dy: CGFloat = 0.5) -> BGRAPixel {
            let x = min(width - 1, max(0, Int(CGFloat(column) * cell.width + dx * cell.width)))
            let y = min(height - 1, max(0, Int(CGFloat(row) * cell.height + dy * cell.height)))
            let offset = (y * width + x) * 4
            return BGRAPixel(b: bytes[offset], g: bytes[offset + 1], r: bytes[offset + 2], a: bytes[offset + 3])
        }

        func expectBackground(column: Int, row: Int, r: UInt8, g: UInt8, b: UInt8, slack: Int = 12) {
            let p = pixel(column: column, row: row, dx: 0.15, dy: 0.15)
            #expect(abs(Int(p.r) - Int(r)) <= slack && abs(Int(p.g) - Int(g)) <= slack && abs(Int(p.b) - Int(b)) <= slack,
                    "bg \(p) vs \(r),\(g),\(b)")
        }

        func hasInk(column: Int, row: Int) -> Bool {
            let samples: [(CGFloat, CGFloat)] = [
                (0.5, 0.45), (0.4, 0.5), (0.6, 0.5), (0.5, 0.2), (0.5, 0.8),
                (0.15, 0.5), (0.05, 0.5), (0.5, 0.9), (0.5, 0.05), (0.5, 0.95),
            ]
            return samples.contains { dx, dy in
                let p = pixel(column: column, row: row, dx: dx, dy: dy)
                return Int(p.r) + Int(p.g) + Int(p.b) > 40
            }
        }

        func backgroundDiffers(column: Int, row: Int, from rgb: (UInt8, UInt8, UInt8)) -> Bool {
            let p = pixel(column: column, row: row, dx: 0.15, dy: 0.15)
            return abs(Int(p.r) - Int(rgb.0)) > 20 || abs(Int(p.g) - Int(rgb.1)) > 20 || abs(Int(p.b) - Int(rgb.2)) > 20
        }

        func maxChannel(column: Int, row: Int) -> Int {
            let p = pixel(column: column, row: row)
            return max(Int(p.r), Int(p.g), Int(p.b))
        }

        func chroma(column: Int, row: Int) -> Int {
            let samples: [(CGFloat, CGFloat)] = [
                (0.5, 0.45), (0.4, 0.5), (0.6, 0.5), (0.5, 0.35), (0.35, 0.4),
            ]
            return samples.map { dx, dy in
                let p = pixel(column: column, row: row, dx: dx, dy: dy)
                let r = Int(p.r), g = Int(p.g), b = Int(p.b)
                return max(r, g, b) - min(r, g, b)
            }.max() ?? 0
        }

        func maxRedMinusBlue(column: Int, row: Int) -> Int {
            let samples: [(CGFloat, CGFloat)] = [
                (0.5, 0.45), (0.4, 0.5), (0.6, 0.5), (0.5, 0.35), (0.35, 0.4),
                (0.45, 0.4), (0.55, 0.4), (0.5, 0.55), (0.4, 0.4), (0.6, 0.4),
            ]
            return samples.map { dx, dy in
                let p = pixel(column: column, row: row, dx: dx, dy: dy)
                return Int(p.r) - Int(p.b)
            }.max() ?? 0
        }
    }
}
