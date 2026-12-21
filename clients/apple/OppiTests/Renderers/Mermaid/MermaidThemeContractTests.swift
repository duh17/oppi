import Testing
import UIKit
@testable import Oppi

/// A Mermaid block reuses its raster for the same source and palette, redraws
/// for a palette change, and never lets a cancelled render replace a newer one.
@Suite("Mermaid theme and canvas contract")
struct MermaidThemeContractTests {
    @Test @MainActor func inlineReuseUsesTheSuppliedPaletteAndInvalidatesForThemeChanges() throws {
        let originalThemeID = ThemeRuntimeState.currentThemeID()
        defer { ThemeRuntimeState.setThemeID(originalThemeID) }
        DocumentRenderPipeline.debugRemoveAllCachedRendersForTesting()

        let source = "flowchart TD\n A[Start] --> B[Done]"
        let view = NativeMermaidBlockView()
        view.frame = CGRect(x: 0, y: 0, width: 360, height: 300)

        ThemeRuntimeState.setThemeID(.light)
        view.applyAsDiagramSync(code: source, palette: ThemePalettes.dark)
        let suppliedDarkImage = try #require(view.debugRenderedImageForTesting)
        #expect(view.debugRenderCountForTesting == 1)

        view.applyAsDiagramSync(code: source, palette: ThemePalettes.dark)
        #expect(view.debugRenderCountForTesting == 1, "Identical theme and source should reuse the raster")

        view.applyAsDiagramSync(code: source, palette: ThemePalettes.light)
        let suppliedLightImage = try #require(view.debugRenderedImageForTesting)
        #expect(view.debugRenderCountForTesting == 2, "A palette change must invalidate render reuse")
        #expect(
            suppliedDarkImage.pngData() != suppliedLightImage.pngData(),
            "The graphical cache must keep theme-specific rasters separate"
        )

        DocumentRenderPipeline.debugRemoveAllCachedRendersForTesting()
        ThemeRuntimeState.setThemeID(.dark)
        let control = NativeMermaidBlockView()
        control.frame = view.frame
        control.applyAsDiagramSync(code: source, palette: ThemePalettes.dark)
        let runtimeDarkImage = try #require(control.debugRenderedImageForTesting)

        #expect(
            suppliedDarkImage.pngData() == runtimeDarkImage.pngData(),
            "Raster colors must come from the supplied palette, not stale runtime theme state"
        )
    }

    @Test @MainActor func rapidThemeReversalCannotCommitTheCancelledRaster() async throws {
        let initial = NativeMermaidBlockView.RasterResult(
            image: Self.solidImage(color: .red),
            size: CGSize(width: 120, height: 80)
        )
        let stale = NativeMermaidBlockView.RasterResult(
            image: Self.solidImage(color: .green),
            size: CGSize(width: 120, height: 80)
        )
        let controlled = ControlledMermaidRasterizer()
        let view = NativeMermaidBlockView(rasterizer: .init(
            renderSync: { _, _, _ in initial },
            renderAsync: { _, _, _ in await controlled.render() }
        ))
        view.frame = CGRect(x: 0, y: 0, width: 360, height: 200)

        view.applyAsDiagramSync(code: "flowchart TD\n A --> B", palette: ThemePalettes.dark)
        let expected = try #require(view.debugRenderedImageForTesting?.pngData())

        view.applyAsDiagram(code: "flowchart TD\n A --> B", palette: ThemePalettes.light)
        await controlled.waitUntilRequested()
        view.applyAsDiagram(code: "flowchart TD\n A --> B", palette: ThemePalettes.dark)
        await controlled.finish(with: stale)
        await Task.yield()
        await Task.yield()

        #expect(
            view.debugRenderedImageForTesting?.pngData() == expected,
            "Completing a cancelled light render must not replace the desired dark raster"
        )
    }

    private static func solidImage(color: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }
}

private actor ControlledMermaidRasterizer {
    private var pending: CheckedContinuation<NativeMermaidBlockView.RasterResult?, Never>?
    private var requestWaiter: CheckedContinuation<Void, Never>?

    func render() async -> NativeMermaidBlockView.RasterResult? {
        await withCheckedContinuation { continuation in
            pending = continuation
            requestWaiter?.resume()
            requestWaiter = nil
        }
    }

    func waitUntilRequested() async {
        guard pending == nil else { return }
        await withCheckedContinuation { continuation in
            requestWaiter = continuation
        }
    }

    func finish(with result: NativeMermaidBlockView.RasterResult?) {
        pending?.resume(returning: result)
        pending = nil
    }
}
