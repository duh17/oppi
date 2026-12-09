import Testing
import SwiftUI
import UIKit
@testable import Oppi

@Suite("ProviderColor")
struct ProviderColorTests {
    private let palette = ThemePalettes.dark

    @Test func mapsKnownProvidersToPaletteColors() {
        expectColor("anthropic/claude-sonnet-4", equals: palette.orange)
        expectColor("openai/gpt-4.1", equals: palette.green)
        expectColor("google/gemini-2.5", equals: palette.blue)
        expectColor("meta/llama-3", equals: palette.cyan)
        expectColor("meta-llama/llama-3", equals: palette.cyan)
        expectColor("mistral/mistral-large", equals: palette.red)
        expectColor("mistralai/mistral-medium", equals: palette.red)
        expectColor("mlx-serve/Qwen3.8-Flash-Next", equals: palette.red)
        expectColor("deepseek/deepseek-r1", equals: palette.blue)
        expectColor("ds4/deepseek-v4-flash", equals: palette.blue)
        expectColor("xai/grok-3", equals: palette.yellow)

        // Provider matching is case-insensitive.
        expectColor("OPENAI/gpt-4o", equals: palette.green)
    }

    @Test func resolvesDeepSeekProviderDisplayMetadata() {
        #expect(providerDisplayLabel("deepseek") == "DeepSeek")
        #expect(providerMonogram("deepseek") == "D")
        #expect(providerLogoAssetName("deepseek") == "provider-deepseek")
    }

    @Test func resolvesDS4ProviderDisplayMetadata() {
        #expect(providerDisplayLabel("ds4") == "DS4 Dwarf Star")
        #expect(providerMonogram("ds4") == "D")
        #expect(providerLogoAssetName("ds4") == "provider-ds4")
    }

    @Test func resolvesMLXServeProviderDisplayMetadata() {
        expectColor("mlx-serve/Qwen3.8-Flash-Next", equals: palette.red)
        #expect(providerDisplayLabel("mlx-serve") == "MLX Serve")
        #expect(providerLogoAssetName("mlx-serve") == "provider-mlx-serve")
    }

    @Test func resolvesCursorProviderDisplayMetadata() {
        expectColor("cursor/composer-2.5", equals: palette.fg)
        #expect(providerDisplayLabel("cursor") == "Cursor")
        #expect(providerLogoAssetName("cursor") == "provider-cursor")
    }

    @Test func resolvesGoogleProviderDisplayMetadata() {
        expectColor("google/gemini-2.5-pro", equals: palette.blue)
        expectColor("google-ai-ultra/gemini-4-neon", equals: palette.blue)
        expectColor("GOOGLE-AI-ULTRA/gemini-4-hydrogen", equals: palette.blue)
        expectColor("google-vertex/gemini-2.5-flash", equals: palette.blue)
        expectColor("google-antigravity/gemini-3-pro", equals: palette.blue)
        expectColor("google-gemini-cli/gemini-2.5-pro", equals: palette.blue)
        #expect(ProviderColor.color(forProvider: " google-ai-ultra ", palette: palette) == palette.ui.blue)
        #expect(providerDisplayLabel("google-ai-ultra") == "Google AI Ultra")
        #expect(providerMonogram("google-ai-ultra") == "G")
        #expect(providerLogoAssetName("google-ai-ultra") == "provider-google")
    }

    @Test func resolvesOpenCodeProviderDisplayMetadata() {
        expectColor("opencode/kimi-k3", equals: palette.cyan)
        expectColor("opencode-go/glm-5.3", equals: palette.cyan)
        #expect(providerDisplayLabel("opencode-go") == "OpenCode Go")
        #expect(providerLogoAssetName("opencode-go") == "provider-opencode")
    }

    @Test func fallsBackToPurpleForMissingMalformedOrUnknownModel() {
        expectColor(nil, equals: palette.purple)
        expectColor("", equals: palette.purple)
        expectColor("gpt-4o", equals: palette.purple)
        expectColor("custom/provider", equals: palette.purple)
    }

    private func expectColor(_ model: String?, equals expected: ThemeColor) {
        let resolved = ProviderColor.color(for: model, palette: palette)
        #expect(resolved == expected)
    }
}
