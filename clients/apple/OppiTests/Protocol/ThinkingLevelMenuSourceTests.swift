import Foundation
import Testing
import UIKit
@testable import Oppi

@Suite("ThinkingLevelMenuSource")
struct ThinkingLevelMenuSourceTests {
    @Test("A model that can't think has no thinking button", arguments: [
        ([ThinkingLevel.off], ["session.toolbar.model"]),
        ([.off, .high], ["session.toolbar.model", "session.toolbar.thinking"]),
    ])
    @MainActor func thinkingButton(_ levels: [ThinkingLevel], _ shown: [String]) {
        let row = ComposerActionRow.sessionToolbar(
            modelTitle: "Quick", modelProvider: nil, thinkingLevel: .medium, thinkingTint: .blue, supportedThinkingLevels: levels,
            colors: ComposerThemeColors(palette: ThemeID.dark.palette), onModelTap: { _ in }, onThinkingSelect: { _ in }, onSaveThinkingAsDefault: nil
        )
        #expect(row.trailing.map(\.id) == shown)
    }

    @Test func missingCatalogFallsBackToAllCases() {
        #expect(ThinkingLevelMenuSource.levels(for: nil) == ThinkingLevel.allCases)
        #expect(
            ThinkingLevelMenuSource.levels(
                for: ModelInfo(id: "sonnet", name: "Sonnet", provider: "anthropic", contextWindow: 200_000)
            ) == ThinkingLevel.allCases
        )
    }

    @Test func advertisedLevelsKeepProtocolOrderAndDropUnsupported() {
        let model = ModelInfo(
            id: "sonnet",
            name: "Sonnet",
            provider: "anthropic",
            contextWindow: 200_000,
            thinkingLevels: [.high, .off, .low]
        )
        #expect(ThinkingLevelMenuSource.levels(for: model) == [.off, .low, .high])
    }

    @Test func looksUpCurrentSessionModelFromCatalog() {
        let models = [
            ModelInfo(
                id: "claude-sonnet-4-0",
                name: "Sonnet",
                provider: "anthropic",
                contextWindow: 200_000,
                thinkingLevels: [.off, .high]
            ),
            ModelInfo(
                id: "gpt-5.5",
                name: "GPT",
                provider: "openai",
                contextWindow: 200_000,
                thinkingLevels: [.off]
            ),
        ]
        #expect(
            ThinkingLevelMenuSource.levels(for: "anthropic/claude-sonnet-4-0", in: models) == [.off, .high]
        )
        #expect(ThinkingLevelMenuSource.levels(for: "openai/gpt-5.5", in: models) == [.off])
    }
}
