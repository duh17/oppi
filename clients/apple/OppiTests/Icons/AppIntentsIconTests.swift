import Foundation
import Testing
@testable import Oppi

/// App Shortcuts and App Enum images are read by Xcode at build time, which takes only literals, so their symbol
/// names are spelled at the declaration. These tests read the metadata Xcode wrote into the built app (what
/// Shortcuts, Siri and Spotlight show) and hold each name to its role.
@Suite("App Intents icons")
struct AppIntentsIconTests {
    private static func metadata() throws -> [String: Any] {
        let url = try #require(
            Bundle.main.url(forResource: "extract", withExtension: "actionsdata", subdirectory: "Metadata.appintents")
        )
        return try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    @Test func everyAppShortcutDrawsItsRolesSymbol() throws {
        let expected: [String: IconRole] = [
            "Live Voice": .actionLiveVoice,
            "Talk to Agent": .actionLiveVoice,
            "New Agent Session": .actionNewAgentSession,
            "New Session": .actionNewSession,
            "Start Session": .actionNewSession,
            "Ask Pi": .actionAsk,
        ]
        let shortcuts = try #require(Self.metadata()["autoShortcuts"] as? [[String: Any]])
        var drawn: [String: String] = [:]
        for shortcut in shortcuts {
            let title = try #require((shortcut["shortTitle"] as? [String: Any])?["key"] as? String)
            drawn[title] = shortcut["systemImageName"] as? String
        }
        #expect(drawn == expected.mapValues(\.appleName))
    }

    @Test func everyQuickSessionModeDrawsItsRolesSymbol() throws {
        let expected: [QuickSessionMode: IconRole] = [
            .message: .actionNewSession,
            .dictation: .actionDictate,
            .liveVoice: .actionLiveVoice,
        ]
        let enums = try #require(Self.metadata()["enums"] as? [[String: Any]])
        let mode = try #require(enums.first { $0["identifier"] as? String == "QuickSessionMode" })
        let cases = try #require(mode["cases"] as? [[String: Any]])
        var drawn: [String: String] = [:]
        for entry in cases {
            let id = try #require(entry["identifier"] as? String)
            let image = (entry["displayRepresentation"] as? [String: Any])?["image"] as? [String: Any]
            drawn[id] = (image?["systemImageName"] as? [String: Any])?["_0"] as? String
        }
        #expect(drawn == Dictionary(uniqueKeysWithValues: expected.map { ($0.key.rawValue, $0.value.appleName) }))
    }
}
