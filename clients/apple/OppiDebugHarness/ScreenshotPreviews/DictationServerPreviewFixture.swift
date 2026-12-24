#if DEBUG
import DictationAudio
import UIKit

/// The settings sweep's dictation server pages, over whatever answers at
/// `SCREENSHOT_DICTATION_URL` with the key `SCREENSHOT_DICTATION_KEY` and the live model
/// `SCREENSHOT_DICTATION_MODEL`, so each state is the one the app finds by asking:
/// `dictation-server-voice-none` (the Voice page without one), `dictation-server-voice` (with
/// one), `dictation-server-empty`, `dictation-server-page`, `dictation-server-scan` (Scan opens
/// the scanner's own state on this simulator), `dictation-server-paste` (empty, with that
/// server's code on the clipboard) and `dictation-server-take` (the local home, whose
/// microphone is the WAV file at `SCREENSHOT_DICTATION_AUDIO`). `dictation-server-words` is the
/// Words page and `dictation-server-words-copy` its preview of a server's dictionary. The key and the server live in
/// memory; consent is asked again on every launch.
@MainActor
enum DictationServerPreviewFixture {
    static func covers(_ page: String) -> Bool { page.hasPrefix("dictation-server-") }

    static func screen(page: String, root: AppRootEnvironment) -> UIViewController {
        let environment = ProcessInfo.processInfo.environment
        let suite = "dictation-server-preview"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        AISharingConsent.device.withdrawAll(serverId: DictationServer.consentScope)
        var key: String?
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        let words = DictationWordsStore(defaults: defaults)
        words.add(["Maria Okafor", "Quill", "Linden Garden", "Pi"])
        let store = DictationServerStore(
            defaults: defaults,
            keys: DictationServerKeyStorage(load: { key }, save: { key = $0 }, delete: { key = nil }),
            words: words
        )
        let isSet = ["dictation-server-voice", "dictation-server-page", "dictation-server-take"].contains(page)
        let address = environment["SCREENSHOT_DICTATION_URL"] ?? ""
        let madeUpKey = environment["SCREENSHOT_DICTATION_KEY"] ?? "made-up-key"
        if page == "dictation-server-paste" {
            UIPasteboard.general.string = #"{"base_url":"\#(address)","api_key":"\#(madeUpKey)"}"#
        }
        if isSet, let entry = try? DictationServerEntry(address: address, key: madeUpKey) {
            try? store.save(entry, model: environment["SCREENSHOT_DICTATION_MODEL"])
        }
        ScreenshotVolatileDefaults.apply([
            AppPreferenceStore.Voice.engineModeKey:
                (isSet ? AppPreferenceStore.Voice.EngineMode.customServer : .onDevice).rawValue,
        ])
        switch page {
        case "dictation-server-voice", "dictation-server-voice-none":
            return SettingsVoiceViewController(
                root: root, modelStore: .preview(state: .notDownloaded),
                dictationServer: store, words: words
            )
        case "dictation-server-words":
            return DictationWordsViewController(root: root, store: words)
        case "dictation-server-words-copy":
            return DictationWordsCopyViewController(
                store: words, serverName: "mac-studio", phrases: ["Oppi", "Quill", "Rex", "Tailscale", "Linden Garden"]
            )
        case "dictation-server-take":
            return LocalHomeViewController(
                root: root,
                manager: manager(store: store, words: words, audio: environment["SCREENSHOT_DICTATION_AUDIO"] ?? ""),
                draftURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
            )
        default:
            return DictationServerViewController(store: store, canScan: true)
        }
    }

    private static func manager(store: DictationServerStore, words: DictationWordsStore, audio: String) -> VoiceInputManager {
        VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [
                AppleOnDeviceVoiceProvider(engine: .modernSpeech),
                AppleOnDeviceVoiceProvider(engine: .classicDictation),
                DictationServerProvider(store: store, audioSourceFactory: {
                    DictationFileSource(url: URL(fileURLWithPath: audio), pace: .realTime)
                }),
            ]),
            systemAccess: FileMicrophoneAccess(),
            dictationServer: store,
            words: words
        )
    }

    /// No microphone to open or permit; the consent sheet is the app's own.
    private struct FileMicrophoneAccess: VoiceInputSystemAccessing {
        var hasMicPermission: Bool { true }
        func requestMicPermission() async -> Bool { true }
        func activateAudioSession(inAppPlaybackActive _: Bool) throws {}
        func activateBuiltInAudioSession(inAppPlaybackActive _: Bool) throws {}
        func deactivateAudioSession() {}
        func allowSystemAlertInterruptions() {}
        func allowServerDictation(to recipient: AISharingConsent.Recipient, serverId: String?) async -> Bool {
            await VoiceInputSystemAccess.live.allowServerDictation(to: recipient, serverId: serverId)
        }
    }
}
#endif
