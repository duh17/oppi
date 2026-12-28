import Testing
import UIKit
@testable import Oppi

@Suite("ProviderIcons")
struct ProviderIconTests {
    @Test func separatesProviderFromModelName() {
        #expect(modelProviderKey("anthropic/claude-sonnet-4-6-20250514") == "anthropic")
        #expect(displayModelName("anthropic/claude-sonnet-4-6-20250514") == "sonnet-4-6")
        #expect(modelProviderKey("gpt-5.5") == nil)
    }

    @Test func providerLogoAssetNamesIncludeOmlx() {
        #expect(providerLogoAssetName("omlx") == "provider-omlx")
        #expect(providerDisplayLabel("omlx") == "OMLX")
    }

    @Test func makerLogoTableMapsTheStartOfTheModelID() {
        #expect(modelMakerProviderKey("omlx/muse-1") == "meta")
        #expect(modelMakerProviderKey("omlx/qwen3-32b") == "qwen")
        #expect(modelMakerProviderKey("gateway/qwen/qwen3-coder") == "qwen")
        #expect(modelMakerProviderKey("gateway/glm-4.7") == "zai")
        #expect(modelMakerProviderKey("studio-lan/deepseek-r1") == "deepseek")
        #expect(modelMakerProviderKey("gateway/gemma-4-12b") == "google")
        #expect(modelMakerProviderKey("gateway/gemini-3.5-flash") == "google")
        #expect(modelMakerProviderKey("gateway/kimi-k2") == "kimi-coding")
        #expect(modelMakerProviderKey("gateway/minimax-m2") == "minimax")
        #expect(modelMakerProviderKey("gateway/mistral-small") == "mistral")
        #expect(modelMakerProviderKey("gateway/gpt-oss-120b") == "openai")
        // A model the table does not know keeps its provider's logo.
        #expect(modelMakerProviderKey("omlx/llama-3") == nil)
        #expect(modelLogoProviderKey("omlx/llama-3") == "omlx")
        #expect(modelLogoProviderKey("anthropic/claude-sonnet-4") == "anthropic")
    }

    @Test func unknownProviderMonogramFallsBackToThePersonsName() {
        #expect(providerMonogram("compatible-endpoint", name: "omlx") == "O")
        #expect(providerMonogram("compatible-endpoint", name: "studio-lan") == "S")
        #expect(providerMonogram("compatible-endpoint") == "C")
    }

    @Test func mlxServeUsesMenuBarTrayMark() {
        #expect(providerDisplayLabel("mlx-serve") == "MLX Serve")
        #expect(providerLogoAssetName("mlx-serve") == "provider-mlx-serve")
        #expect(providerMonogram("mlx-serve") == "M")
    }

    @Test func providerLogoAssetNamesIncludeQwen() {
        #expect(providerLogoAssetName("qwen") == "provider-qwen")
        #expect(providerLogoAssetName("qwen-token-plan") == "provider-qwen")
        #expect(providerLogoAssetName("qwen-token-plan-cn") == "provider-qwen")
        #expect(providerDisplayLabel("qwen") == "Qwen")
        #expect(providerDisplayLabel("qwen-token-plan") == "Qwen Token Plan")
        #expect(providerDisplayLabel("qwen-token-plan-cn") == "Qwen Token Plan CN")
    }

    @Test func providerLogoAssetNamesIncludeCursorAndOpenCode() {
        #expect(providerLogoAssetName("cursor") == "provider-cursor")
        #expect(providerDisplayLabel("cursor") == "Cursor")

        #expect(providerLogoAssetName("opencode") == "provider-opencode")
        #expect(providerLogoAssetName("opencode-go") == "provider-opencode")
        #expect(providerDisplayLabel("opencode") == "OpenCode")
        #expect(providerDisplayLabel("opencode-go") == "OpenCode Go")
    }

    @Test func providerLogoAssetNamesIncludeGoogleAIUltra() {
        #expect(providerLogoAssetName("google") == "provider-google")
        #expect(providerLogoAssetName("google-ai-ultra") == "provider-google")
        #expect(providerLogoAssetName("google-vertex") == "provider-google")
        #expect(providerLogoAssetName("google-antigravity") == "provider-google")
        #expect(providerLogoAssetName("google-gemini-cli") == "provider-google")
        #expect(providerDisplayLabel("google") == "Google")
        #expect(providerDisplayLabel("google-ai-ultra") == "Google AI Ultra")
        #expect(providerDisplayLabel("google-vertex") == "Google Vertex AI")
        #expect(providerDisplayLabel("google-antigravity") == "Google Antigravity")
        #expect(providerDisplayLabel("google-gemini-cli") == "Gemini CLI")
        #expect(providerMonogram("google-ai-ultra") == "G")
    }

    @Test func shortModelNameKeepsGeminiPrefixAndMatchesDisplayModelName() {
        #expect(shortModelName("google-ai-ultra/gemini-4-neon") == "gemini-4-neon")
        #expect(shortModelName("google-ai-ultra/gemini-4-hydrogen") == "gemini-4-hydrogen")
        #expect(shortModelName("google/gemini-3.5-flash-lite") == "gemini-3.5-flash-lite")
        #expect(shortModelName("google/gemini-2.5-pro") == "gemini-2.5-pro")
        #expect(shortModelName("anthropic/claude-sonnet-4-0") == "sonnet-4-0")

        #expect(displayModelName("google-ai-ultra/gemini-4-neon") == "gemini-4-neon")
        #expect(displayModelName("google-ai-ultra/gemini-4-hydrogen") == "gemini-4-hydrogen")
        #expect(displayModelName("google/gemini-3.5-flash-lite") == "gemini-3.5-flash-lite")
        #expect(displayModelName("google/gemini-2.5-pro") == "gemini-2.5-pro")
    }

    /// Template rendering keeps only alpha, so an asset that converted to an
    /// opaque rectangle would show as a filled block instead of a mark.
    @Test(arguments: ["provider-cursor", "provider-opencode", "provider-mlx-serve"])
    func newProviderTemplateAssetsCarryTransparency(assetName: String) throws {
        let image = try #require(UIImage(named: assetName))
        let raster = try #require(rasterize(image))

        #expect(raster.opaqueFraction > 0.1)
        #expect(raster.opaqueFraction < 0.9)
    }

    /// OpenCode's mark is a frame; the vendor file fills that opening with an
    /// opaque backdrop that has to be dropped during asset generation.
    @Test func openCodeTemplateAssetKeepsFrameOpening() throws {
        let image = try #require(UIImage(named: "provider-opencode"))
        let raster = try #require(rasterize(image))

        #expect(raster.alpha(normalizedX: 0.5, normalizedY: 0.5) == 0)
    }

    @Test func qwenTemplateAssetPreservesNegativeSpace() throws {
        let image = try #require(UIImage(named: "provider-qwen"))
        let raster = try #require(rasterize(image))

        #expect(raster.alpha(normalizedX: 0.5, normalizedY: 0.5) == 255)
        #expect(raster.alpha(normalizedX: 0.5, normalizedY: 0.375) == 0)
    }

    @Test func providerIconTintMeetsContrastFloorOnThemeSurfaces() {
        let palette = ThemePalettes.dark
        let backgrounds = [palette.bg, palette.bgDark, palette.bgHighlight]
        let preferred = [palette.green, palette.blue, palette.orange, palette.red, palette.purple]

        for color in preferred {
            let tinted = providerIconTint(color, palette: palette)
            let ratio = minimumContrastRatio(of: tinted, on: backgrounds)
            #expect(ratio != nil)
            #expect((ratio ?? 0) >= 3.0)
        }
    }

    private struct RasterAlpha {
        let width: Int
        let height: Int
        let pixels: [UInt8]

        func alpha(normalizedX: CGFloat, normalizedY: CGFloat) -> UInt8 {
            let x = min(width - 1, max(0, Int(CGFloat(width) * normalizedX)))
            let y = min(height - 1, max(0, Int(CGFloat(height) * normalizedY)))
            return pixels[((y * width) + x) * 4 + 3]
        }

        var opaqueFraction: Double {
            let total = width * height
            guard total > 0 else { return 0 }
            var opaque = 0
            for index in stride(from: 3, to: pixels.count, by: 4) where pixels[index] > 127 {
                opaque += 1
            }
            return Double(opaque) / Double(total)
        }
    }

    private func rasterize(_ image: UIImage) -> RasterAlpha? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { return nil }

        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return RasterAlpha(width: width, height: height, pixels: pixels)
    }
}
