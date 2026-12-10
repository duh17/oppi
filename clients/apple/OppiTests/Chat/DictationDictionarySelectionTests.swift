import Foundation
import Testing
@testable import Oppi

@Suite("Dictation dictionary selection")
@MainActor
struct DictationDictionarySelectionTests {
    @Test func workspaceFirstDedupeAndGlobalOnly() {
        let local = DictationDictionarySelection.make(
            workspace: ["Yuwp", "Alex Ifone"], global: ["Alex Ifone", "kypu"]
        )
        #expect(local.selected == ["Yuwp", "Alex Ifone", "kypu"])
        #expect(local.entries[2].exclusion == .duplicate)
        #expect(DictationDictionarySelection.make(workspace: [], global: ["kypu"]).selected == ["kypu"])
    }

    @Test func serverSendConsentIsFreshAndScopedToServerAndProvider() {
        let server = UUID().uuidString
        #expect(!DictationDictionaryConsent.isEnabled(serverId: server, provider: "xai"))
        #expect(!DictationDictionaryConsent.hasAnyEnabled(serverId: server))
        DictationDictionaryConsent.setEnabled(true, serverId: server, provider: "xai")
        defer { DictationDictionaryConsent.setEnabled(false, serverId: server, provider: "xai") }
        #expect(DictationDictionaryConsent.isEnabled(serverId: server, provider: "xai"))
        #expect(DictationDictionaryConsent.hasAnyEnabled(serverId: server))
        #expect(!DictationDictionaryConsent.isEnabled(serverId: server, provider: "http"))
        let otherServer = UUID().uuidString
        #expect(!DictationDictionaryConsent.isEnabled(serverId: otherServer, provider: "xai"))
        #expect(!DictationDictionaryConsent.hasAnyEnabled(serverId: otherServer))
    }

    @Test func takePayloadKeepsOnDeviceHintsWhenServerConsentIsOff() {
        let phrases = ["Yuwp", "kypu"]
        #expect(VoiceInputManager.contextualStringsForTake(
            selected: phrases, engine: .modernSpeech, sendToServer: false, provider: "xai"
        ) == phrases)
        #expect(VoiceInputManager.contextualStringsForTake(
            selected: phrases, engine: .classicDictation, sendToServer: false, provider: "xai"
        ) == phrases)
    }

    @Test func takePayloadDoesNotSendWithoutConsent() {
        #expect(VoiceInputManager.contextualStringsForTake(
            selected: ["Yuwp"], engine: .serverDictation, sendToServer: false, provider: "xai"
        ).isEmpty)
    }

    @Test func takePayloadFiltersXAIPhrasesByUnicodeScalarsNotCharacters() {
        let boundary = String(repeating: "a", count: 50)
        let overBoundary = boundary + "a"
        let combining = String(repeating: "e\u{301}", count: 26) // 26 Characters, 52 scalars.
        #expect(VoiceInputManager.contextualStringsForTake(
            selected: [boundary, overBoundary, combining, "Yuwp"],
            engine: .serverDictation, sendToServer: true, provider: "xai"
        ) == [boundary, "Yuwp"])
        #expect(VoiceInputManager.contextualStringsForTake(
            selected: [overBoundary], engine: .serverDictation, sendToServer: true, provider: "http"
        ) == [overBoundary])
    }

    @Test func takePayloadFailsClosedAfterDictionaryFetchFailure() {
        // nil represents either the global or workspace fetch failing. Never reuse an earlier take.
        #expect(VoiceInputManager.contextualStringsForTake(
            selected: nil, engine: .modernSpeech, sendToServer: true, provider: "xai"
        ).isEmpty)
        #expect(VoiceInputManager.contextualStringsForTake(
            selected: nil, engine: .serverDictation, sendToServer: true, provider: "xai"
        ).isEmpty)
    }

    @Test func consentFooterNamesCloudVendorButNotLocalASRImplementation() {
        let http = SettingsVoiceViewController.sendHintsFooter(serverName: "mac-studio", provider: "http")
        let unknown = SettingsVoiceViewController.sendHintsFooter(serverName: "mac-studio", provider: "other")
        let xai = SettingsVoiceViewController.sendHintsFooter(serverName: "mac-studio", provider: "xai")
        for copy in [http, unknown, xai] {
            #expect(!copy.localizedCaseInsensitiveContains("yuwp"))
            #expect(copy.contains("mac-studio"))
            #expect(copy.contains("speech-to-text service"))
        }
        #expect(http.contains("its configured speech-to-text service"))
        #expect(!http.contains("HTTP"))
        #expect(xai.contains("its configured xAI speech-to-text service"))
    }

    @Test func overflowRemainsVisibleAsExcluded() {
        let phrases = (0..<101).map { "name\($0)" }
        let selected = DictationDictionarySelection.make(workspace: phrases, global: ["global"])
        #expect(selected.selected.count == 100)
        #expect(selected.entries.count == 102)
        #expect(selected.entries[100].exclusion == .phraseCount)
        #expect(selected.entries[101].exclusion == .phraseCount)
        let tooLong = DictationDictionarySelection.make(workspace: [String(repeating: "é", count: 129)], global: ["ok"])
        #expect(tooLong.entries[0].exclusion == .phraseBytes)
        #expect(tooLong.selected == ["ok"])
        let total = DictationDictionarySelection.make(
            workspace: (0..<50).map { "\($0)" + String(repeating: "a", count: 198) },
            global: ["ordinary"]
        )
        #expect(total.entries.contains { $0.exclusion == .totalBytes })
    }
}
