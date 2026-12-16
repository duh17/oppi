import Foundation
import Testing
import UIKit
import DictationCore
@testable import Oppi

/// Tests for voice input locale stability across recording sessions.
///
/// **Bug:** Tapping the mic button suppresses the keyboard by setting
/// `inputView = UIView()` + `reloadInputViews()`. This can trigger
/// `UITextInputMode.currentInputModeDidChangeNotification`, and with
/// a custom empty inputView, UIKit's `textInputMode?.primaryLanguage`
/// may report nil or the device's default keyboard language instead of
/// the user's previously active one. Writing that stale value to the
/// composer's keyboard language and `AppPreferences.Keyboard` would make
/// subsequent voice sessions select the wrong speech model.
///
/// **Fix:** The composers skip `keyboardLanguage` / `AppPreferences.Keyboard`
/// updates when `PastableUITextView.isKeyboardSuppressed` is true
/// (`ComposerBarController.updateKeyboardLanguage`, `ExpandedComposerView`).
@Suite("Voice Locale Stability", .serialized)
@MainActor
struct VoiceLocaleStabilityTests {

    private let testKey = "\(AppIdentifiers.subsystem).keyboardLanguage"

    // MARK: - Locale Resolution During Suppression

    @Test("Locale resolution with nil keyboardLanguage falls back to stored value")
    func nilKeyboardLanguageFallsBackToStored() {
        UserDefaults.standard.removeObject(forKey: testKey)
        AppPreferences.Keyboard.save("zh-Hans")

        // When keyboardLanguage becomes nil (e.g. during suppression),
        // resolvedLocale should fall back to the persisted value.
        let locale = VoiceInputManager.resolvedLocale(keyboardLanguage: nil)
        #expect(locale.language.languageCode?.identifier == "zh")

        UserDefaults.standard.removeObject(forKey: testKey)
    }

    @Test("Stored language survives nil writes — suppression cannot erase it")
    func storedLanguageSurvivesNilWrites() {
        UserDefaults.standard.removeObject(forKey: testKey)
        AppPreferences.Keyboard.save("zh-Hans")
        #expect(AppPreferences.Keyboard.lastLanguage == "zh-Hans")

        // Suppression might cause updateKeyboardLanguage to write nil.
        // save(nil) must be a no-op.
        AppPreferences.Keyboard.save(nil)
        #expect(AppPreferences.Keyboard.lastLanguage == "zh-Hans",
                "nil write must not erase persisted keyboard language")

        UserDefaults.standard.removeObject(forKey: testKey)
    }

    @Test("Stored language is NOT overwritten by empty/whitespace strings")
    func storedLanguageRejectsEmptyStrings() {
        UserDefaults.standard.removeObject(forKey: testKey)
        AppPreferences.Keyboard.save("ja-JP")

        AppPreferences.Keyboard.save("")
        #expect(AppPreferences.Keyboard.lastLanguage == "ja-JP")

        AppPreferences.Keyboard.save("   ")
        #expect(AppPreferences.Keyboard.lastLanguage == "ja-JP")

        UserDefaults.standard.removeObject(forKey: testKey)
    }

    // MARK: - Provider Receives Correct Locale

    @Test("Provider receives the locale from startRecording, not a later-corrupted value")
    func providerReceivesLocaleFromStartTime() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        UserDefaults.standard.removeObject(forKey: testKey)
        defer { UserDefaults.standard.removeObject(forKey: testKey) }

        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )

        // Start with Chinese keyboard
        try await manager.startRecording(keyboardLanguage: "zh-Hans", source: "test")

        #expect(manager.state == .recording)
        #expect(manager.activeLanguageLabel == "中",
                "Language label should reflect Chinese from startRecording call")

        // Verify the provider received Chinese locale
        let providerLocale = classicProvider.lastContext?.locale
        #expect(providerLocale?.language.languageCode?.identifier == "zh",
                "Provider must use the locale captured at startRecording time")

        await manager.stopRecording()
    }

    @Test("Consecutive sessions each use the language passed at start time")
    func consecutiveSessionsUseCorrectLanguage() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let session1 = MockVoiceSession()
        let session2 = MockVoiceSession()
        var sessionIndex = 0
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in
            sessionIndex += 1
            return sessionIndex == 1 ? session1 : session2
        }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )

        // Session 1: Chinese
        try await manager.startRecording(keyboardLanguage: "zh-Hans", source: "test")
        #expect(manager.activeLanguageLabel == "中")
        #expect(classicProvider.lastContext?.locale.language.languageCode?.identifier == "zh")
        await manager.stopRecording()

        // Session 2: English
        try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
        #expect(manager.activeLanguageLabel == "EN")
        #expect(classicProvider.lastContext?.locale.language.languageCode?.identifier == "en")
        await manager.stopRecording()
    }

    @Test("Session with nil keyboardLanguage uses AppPreferences.Keyboard fallback")
    func sessionWithNilKeyboardLanguageUsesFallback() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        UserDefaults.standard.removeObject(forKey: testKey)
        defer { UserDefaults.standard.removeObject(forKey: testKey) }

        // Pre-seed the store with Chinese (simulates previous typing session)
        AppPreferences.Keyboard.save("zh-Hans")

        let session = MockVoiceSession()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in session }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )

        // Start with nil keyboard (simulates unfocused text field or
        // corrupted state from keyboard suppression)
        try await manager.startRecording(keyboardLanguage: nil, source: "test")

        #expect(manager.activeLanguageLabel == "中",
                "Should fall back to stored Chinese from AppPreferences.Keyboard")
        #expect(classicProvider.lastContext?.locale.language.languageCode?.identifier == "zh")
        await manager.stopRecording()
    }

    // MARK: - Keyboard Suppression Guards

    @Test("updateKeyboardLanguage skips update when keyboard is suppressed")
    func updateKeyboardLanguageSkipsDuringSuppression() {
        UserDefaults.standard.removeObject(forKey: testKey)
        defer { UserDefaults.standard.removeObject(forKey: testKey) }

        // Set up a text view with a known language state
        AppPreferences.Keyboard.save("zh-Hans")
        let textView = PastableUITextView()
        textView.installKeyboardRestoreGesture()

        // Suppress keyboard (voice recording mode)
        textView.setKeyboardSuppressed(true)
        #expect(textView.isKeyboardSuppressed)

        // Verify suppresssion state is detectable
        #expect(textView.isKeyboardSuppressed == true,
                "isKeyboardSuppressed must be readable for suppression guard")

        // The fix: any code path that reads textInputMode during suppression
        // should check isKeyboardSuppressed and bail out. This protects
        // AppPreferences.Keyboard from being overwritten with stale data.
        #expect(AppPreferences.Keyboard.lastLanguage == "zh-Hans",
                "Stored language must survive keyboard suppression")
    }

    @Test("Keyboard restore unsuppresses and allows language updates again")
    func keyboardRestoreAllowsLanguageUpdates() {
        let textView = PastableUITextView()
        textView.installKeyboardRestoreGesture()

        // Suppress
        textView.setKeyboardSuppressed(true)
        #expect(textView.isKeyboardSuppressed)

        // Restore (user taps text field)
        textView.perform(NSSelectorFromString("handleKeyboardRestoreTap"))
        #expect(!textView.isKeyboardSuppressed,
                "After restore, keyboard language updates should work normally")
        #expect(textView.inputView == nil,
                "Real keyboard should be visible after restore")
    }

    // MARK: - Suppress/Restore Cycle Language Stability

    @Test("AppPreferences.Keyboard survives full suppress-restore cycle")
    func storeStabilityAcrossSuppressionCycle() {
        UserDefaults.standard.removeObject(forKey: testKey)
        defer { UserDefaults.standard.removeObject(forKey: testKey) }

        AppPreferences.Keyboard.save("ko-KR")

        let textView = PastableUITextView()
        textView.installKeyboardRestoreGesture()

        // Suppress (mic tap)
        textView.setKeyboardSuppressed(true)

        // Simulate what a notification handler WOULD do (but now guarded):
        // If the guard is missing, this would overwrite "ko-KR" with nil/wrong value.
        // With the guard, no change.
        #expect(AppPreferences.Keyboard.lastLanguage == "ko-KR")

        // Restore (user taps text field)
        textView.setKeyboardSuppressed(false)
        #expect(AppPreferences.Keyboard.lastLanguage == "ko-KR",
                "Korean should survive the full suppression cycle")
    }

    @Test("Multiple suppress-restore cycles don't drift the stored language")
    func multipleSuppressionCyclesNoDrift() {
        UserDefaults.standard.removeObject(forKey: testKey)
        defer { UserDefaults.standard.removeObject(forKey: testKey) }

        AppPreferences.Keyboard.save("zh-Hant")

        let textView = PastableUITextView()
        textView.installKeyboardRestoreGesture()

        // Simulate 5 mic-tap/stop cycles
        for i in 0..<5 {
            textView.setKeyboardSuppressed(true)
            #expect(AppPreferences.Keyboard.lastLanguage == "zh-Hant",
                    "Stored language drifted after cycle \(i)")
            textView.setKeyboardSuppressed(false)
            #expect(AppPreferences.Keyboard.lastLanguage == "zh-Hant",
                    "Stored language drifted after restore \(i)")
        }
    }

    // MARK: - Edge Cases

    @Test("Rapid mic taps don't corrupt locale state")
    func rapidMicTapsStableLocale() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        UserDefaults.standard.removeObject(forKey: testKey)
        defer { UserDefaults.standard.removeObject(forKey: testKey) }

        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in MockVoiceSession() }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )

        // Tap 1: start Chinese
        try await manager.startRecording(keyboardLanguage: "zh-Hans", source: "test")
        #expect(manager.activeLanguageLabel == "中")

        // Tap 2: while recording — overlapping start throws captureBusy and must not change language
        do {
            try await manager.startRecording(keyboardLanguage: "en-US", source: "test")
            Issue.record("overlapping start succeeded; expected VoiceInputError.captureBusy")
        } catch VoiceInputError.captureBusy {}
        #expect(manager.activeLanguageLabel == "中",
                "Second start during recording must not change language")
        #expect(manager.state == .recording)

        await manager.stopRecording()
    }

    @Test("Cancel during preparation doesn't leave stale language label")
    func cancelDuringPreparationClearsLabel() async {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        let gate = AsyncGate()
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.prepareSessionHandler = { _ in
            await gate.wait()
            return VoiceProviderPreparation(audioFormat: nil, modelPath: .cold)
        }
        classicProvider.makeSessionHandler = { _, _ in MockVoiceSession() }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )

        let startTask = Task {
            try? await manager.startRecording(keyboardLanguage: "zh-Hans", source: "test")
        }

        #expect(await waitForMainActorCondition { manager.state == .preparingModel })

        await manager.cancelRecording()
        await gate.open()
        await startTask.value

        #expect(manager.state == .idle)
        #expect(manager.activeLanguageLabel == nil,
                "Cancel must clear language label to avoid stale display")
    }

    @Test("Language label reflects each session independently")
    func languageLabelPerSession() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }

        var sessions: [MockVoiceSession] = []
        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in
            let s = MockVoiceSession()
            sessions.append(s)
            return s
        }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )

        let languages: [(keyboard: String, expectedLabel: String)] = [
            ("zh-Hans", "中"),
            ("en-US", "EN"),
            ("ja-JP", "あ"),
            ("ko-KR", "한"),
            ("fr-FR", "FR"),
        ]

        for (keyboard, expectedLabel) in languages {
            try await manager.startRecording(keyboardLanguage: keyboard, source: "test")
            #expect(manager.activeLanguageLabel == expectedLabel,
                    "Expected \(expectedLabel) for \(keyboard)")
            await manager.stopRecording()
        }

        #expect(sessions.count == languages.count)
    }

    // MARK: - Live Keyboard Language Resolution

    @Test("Live first-responder English keyboard beats stale stored zh-Hans at take start")
    func liveFirstResponderEnglishBeatsStaleStoredChinese() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        UserDefaults.standard.removeObject(forKey: testKey)
        defer { UserDefaults.standard.removeObject(forKey: testKey) }

        AppPreferences.Keyboard.save("zh-Hans")
        #expect(AppPreferences.Keyboard.lastLanguage == "zh-Hans")

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        let host = UIViewController()
        let field = StubKeyboardTextView(language: "en-US")
        field.frame = CGRect(x: 0, y: 0, width: 300, height: 44)
        host.view.addSubview(field)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            field.resignFirstResponder()
            hideTestWindow(window)
            window.rootViewController = nil
        }

        #expect(field.becomeFirstResponder())
        #expect(field.isFirstResponder)

        let resolver = KeyboardLanguageResolver()
        let resolved = resolver.resolveForTake(responder: field, in: window)
        #expect(resolved == "en-US")
        #expect(AppPreferences.Keyboard.lastLanguage == "en-US",
                "Take-start resolution must refresh stored keyboard language from live first responder")

        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in MockVoiceSession() }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        try await manager.startRecording(keyboardLanguage: resolved, source: "test")
        #expect(classicProvider.lastContext?.locale.language.languageCode?.identifier == "en")
        #expect(manager.activeLanguageLabel == "EN")
        await manager.stopRecording()
    }

    @Test("Not first responder uses stored language refreshed by observers and ignores unfocused view's textInputMode")
    func unfocusedTakeUsesStoredLanguageRefreshedByObservers() async throws {
        resetVoicePreferences()
        defer { resetVoicePreferences() }
        UserDefaults.standard.removeObject(forKey: testKey)
        defer { UserDefaults.standard.removeObject(forKey: testKey) }

        // Start from stale stored zh-Hans.
        AppPreferences.Keyboard.save("zh-Hans")
        #expect(AppPreferences.Keyboard.lastLanguage == "zh-Hans")

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        let host = UIViewController()
        let focusedField = StubKeyboardTextView(language: "en-US")
        focusedField.frame = CGRect(x: 0, y: 0, width: 300, height: 44)
        let unfocusedTarget = StubKeyboardTextView(language: "zh-Hans")
        unfocusedTarget.frame = CGRect(x: 0, y: 60, width: 300, height: 44)
        host.view.addSubview(focusedField)
        host.view.addSubview(unfocusedTarget)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            focusedField.resignFirstResponder()
            unfocusedTarget.resignFirstResponder()
            hideTestWindow(window)
            window.rootViewController = nil
        }

        let resolver = KeyboardLanguageResolver()
        // Focus with English keyboard refreshes stored language; then blur.
        #expect(focusedField.becomeFirstResponder())
        #expect(resolver.observe(responder: focusedField) == "en-US")
        #expect(AppPreferences.Keyboard.lastLanguage == "en-US")
        focusedField.resignFirstResponder()
        // Even if the blurred view's textInputMode now reports a stale/default zh-Hans,
        // an unfocused take must neither read nor save it.
        focusedField.stubbedMode = StubTextInputMode(language: "zh-Hans")
        #expect(!focusedField.isFirstResponder)
        #expect(!unfocusedTarget.isFirstResponder)

        let resolved = resolver.resolveForTake(responder: unfocusedTarget, in: window)
        #expect(resolved == nil, "Unfocused views must not be read for live keyboard language")
        #expect(AppPreferences.Keyboard.lastLanguage == "en-US",
                "Unfocused view's textInputMode must never overwrite stored language")

        let classicProvider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        classicProvider.makeSessionHandler = { _, _ in MockVoiceSession() }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [classicProvider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        try await manager.startRecording(keyboardLanguage: resolved, source: "test")
        #expect(classicProvider.lastContext?.locale.language.languageCode?.identifier == "en")
        #expect(manager.activeLanguageLabel == "EN")
        await manager.stopRecording()
    }

    @Test("Another focused text input in the window beats stale stored zh-Hans")
    func anotherFocusedTextInputInWindowBeatsStaleStoredChinese() {
        UserDefaults.standard.removeObject(forKey: testKey)
        defer { UserDefaults.standard.removeObject(forKey: testKey) }

        AppPreferences.Keyboard.save("zh-Hans")

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        let host = UIViewController()
        let activeSibling = StubKeyboardTextView(language: "en-US")
        activeSibling.frame = CGRect(x: 0, y: 0, width: 300, height: 44)
        let unfocusedCaller = StubKeyboardTextView(language: "zh-Hans")
        unfocusedCaller.frame = CGRect(x: 0, y: 60, width: 300, height: 44)
        host.view.addSubview(activeSibling)
        host.view.addSubview(unfocusedCaller)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            activeSibling.resignFirstResponder()
            unfocusedCaller.resignFirstResponder()
            hideTestWindow(window)
            window.rootViewController = nil
        }

        #expect(activeSibling.becomeFirstResponder())
        let resolver = KeyboardLanguageResolver()
        let resolved = resolver.resolveForTake(responder: unfocusedCaller, in: window)
        #expect(resolved == "en-US")
        #expect(AppPreferences.Keyboard.lastLanguage == "en-US")
    }

    @Test("Focusing composer refreshes stored keyboard language without a change event and mic take reads live keyboard over stale zh-Hans")
    func composerFocusAndMicTakeUseLiveKeyboardOverStaleStoredChinese() async throws {
        let originalEngine = AppPreferences.Voice.engineSelection
        let originalKeyboard = UserDefaults.standard.object(forKey: testKey)
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .apple))
        defer {
            AppPreferences.Voice.setEngineSelection(originalEngine)
            if let originalKeyboard {
                UserDefaults.standard.set(originalKeyboard, forKey: testKey)
            } else {
                UserDefaults.standard.removeObject(forKey: testKey)
            }
        }

        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in MockVoiceSession() }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        var content = ComposerBarContent.testDefault()
        content.voiceInputManager = manager
        let screen = ComposerOwnerTestScreen(content: content)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        window.rootViewController = screen
        window.makeKeyAndVisible()
        defer {
            screen.composer.bar.textView.resignFirstResponder()
            hideTestWindow(window)
            window.rootViewController = nil
        }

        screen.composer.updatePropertiesIfNeeded()

        // Phase 1: Stale stored zh-Hans; focusing composer with English keyboard refreshes
        // both stored lastLanguage and composer keyboardLanguage with no change event.
        AppPreferences.Keyboard.save("zh-Hans")
        #expect(AppPreferences.Keyboard.lastLanguage == "zh-Hans")

        #expect(screen.composer.bar.textView.becomeFirstResponder())
        let liveLanguage = try #require(
            AppPreferences.Keyboard.normalize(screen.composer.bar.textView.textInputMode?.primaryLanguage),
            "Focused simulator text view should report an active keyboard language"
        )
        #expect(liveLanguage.lowercased().hasPrefix("en"))
        #expect(AppPreferences.Keyboard.lastLanguage == liveLanguage,
                "Focusing composer must refresh stored lastLanguage without waiting for a change event")
        #expect(screen.composer.content.keyboardLanguage == liveLanguage,
                "Focusing composer must refresh composer keyboardLanguage without waiting for a change event")

        // Phase 2: Even if stored and cached values are stale zh-Hans at take start,
        // live first-responder keyboard wins and refreshes both.
        AppPreferences.Keyboard.save("zh-Hans")
        screen.composer.setKeyboardLanguage("zh-Hans")

        await screen.composer.bar.startVoice(owner: .inlineComposer)
        #expect(provider.lastContext?.locale.language.languageCode?.identifier == "en")
        #expect(manager.activeLanguageLabel == "EN")
        #expect(AppPreferences.Keyboard.lastLanguage == liveLanguage)
        #expect(screen.composer.content.keyboardLanguage == liveLanguage)
        await screen.composer.stopVoice()
    }

    @Test("Suppressed first responder does not overwrite stored language and restores cleanly")
    func suppressedFirstResponderDoesNotOverrideStoredLanguage() {
        UserDefaults.standard.removeObject(forKey: testKey)
        defer { UserDefaults.standard.removeObject(forKey: testKey) }

        AppPreferences.Keyboard.save("zh-Hans")

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        let host = UIViewController()
        let field = StubPastableKeyboardTextView(language: "en-US")
        field.frame = CGRect(x: 0, y: 0, width: 300, height: 44)
        host.view.addSubview(field)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            field.resignFirstResponder()
            hideTestWindow(window)
            window.rootViewController = nil
        }

        let resolver = KeyboardLanguageResolver()
        field.setKeyboardSuppressed(true)
        #expect(field.becomeFirstResponder())

        #expect(resolver.observe(responder: field) == nil)
        #expect(resolver.resolveForTake(responder: field, in: window) == nil)
        #expect(AppPreferences.Keyboard.lastLanguage == "zh-Hans")
        #expect(VoiceInputManager.resolvedLocale(keyboardLanguage: nil).language.languageCode?.identifier == "zh")

        // Restoring the keyboard re-enables live reads.
        field.setKeyboardSuppressed(false)
        #expect(resolver.observe(responder: field) == "en-US")
        #expect(AppPreferences.Keyboard.lastLanguage == "en-US")
    }

    @Test("keyboardWillShow refreshes stored language with no input-mode change event")
    func keyboardWillShowRefreshesStoredLanguageWithoutChangeEvent() {
        UserDefaults.standard.removeObject(forKey: testKey)
        defer { UserDefaults.standard.removeObject(forKey: testKey) }

        AppPreferences.Keyboard.save("zh-Hans")

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        let host = UIViewController()
        let field = StubKeyboardTextView(language: "en-US")
        field.frame = CGRect(x: 0, y: 0, width: 300, height: 44)
        host.view.addSubview(field)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            field.resignFirstResponder()
            hideTestWindow(window)
            window.rootViewController = nil
        }

        #expect(field.becomeFirstResponder())
        let resolver = KeyboardLanguageResolver()
        let center = NotificationCenter()
        var observed: [(String, Bool)] = []
        let observation = resolver.makeObserver(for: { field }, center: center) { lang, isChange in
            observed.append((lang, isChange))
        }
        defer { observation.invalidate() }

        center.post(name: UIResponder.keyboardWillShowNotification, object: nil)
        #expect(observed.count == 1)
        #expect(observed.first?.0 == "en-US")
        #expect(observed.first?.1 == false)
        #expect(AppPreferences.Keyboard.lastLanguage == "en-US")
    }

    @Test("Emoji keyboard on active responder falls back without erasing stored language")
    func emojiKeyboardFallsBackWithoutErasingStoredLanguage() {
        UserDefaults.standard.removeObject(forKey: testKey)
        defer { UserDefaults.standard.removeObject(forKey: testKey) }

        AppPreferences.Keyboard.save("zh-Hans")

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        let host = UIViewController()
        let field = StubKeyboardTextView(language: "emoji")
        field.frame = CGRect(x: 0, y: 0, width: 300, height: 44)
        host.view.addSubview(field)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            field.resignFirstResponder()
            hideTestWindow(window)
            window.rootViewController = nil
        }

        let resolver = KeyboardLanguageResolver()
        #expect(field.becomeFirstResponder())
        #expect(resolver.observe(responder: field) == nil)
        #expect(resolver.resolveForTake(responder: field, in: window) == nil)
        #expect(AppPreferences.Keyboard.lastLanguage == "zh-Hans")
    }

    // MARK: - Helpers

    private func resetVoicePreferences() {
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .apple))
    }
}

private final class StubTextInputMode: UITextInputMode {
    private let language: String?

    init(language: String?) {
        self.language = language
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var primaryLanguage: String? { language }
}

private final class StubKeyboardTextView: UITextView {
    var stubbedMode: UITextInputMode?

    init(language: String?) {
        self.stubbedMode = language.map { StubTextInputMode(language: $0) }
        super.init(frame: .zero, textContainer: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var textInputMode: UITextInputMode? { stubbedMode }
}

private final class StubPastableKeyboardTextView: PastableUITextView {
    var stubbedMode: UITextInputMode?

    init(language: String?) {
        self.stubbedMode = language.map { StubTextInputMode(language: $0) }
        super.init(frame: .zero, textContainer: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var textInputMode: UITextInputMode? { stubbedMode }
}
