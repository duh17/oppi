import Foundation
import UIKit

/// Single owner for resolving and tracking the live keyboard language for dictation.
///
/// Resolution order at take start (`resolveForTake(responder:in:)`):
/// 1. `responder` itself when it is first responder and its keyboard is not suppressed.
/// 2. Any other active text-input first responder in the given window (or foreground
///    key/visible windows) whose keyboard is not suppressed.
/// 3. `nil`, letting `VoiceInputManager.resolvedLocale(keyboardLanguage:)` fall back to
///    `AppPreferences.Keyboard.lastLanguage` (kept fresh by observers on focus,
///    `keyboardWillShowNotification`, `currentInputModeDidChangeNotification`, keyboard
///    restore, and terminal `becomeFirstResponder`) and finally `Locale.current`.
///
/// We never read or save `textInputMode` from an unfocused responder: UIKit may report
/// `nil` or the device's default keyboard when a view does not hold focus, and views
/// with restricted traits (such as `.asciiCapable` on the terminal) must not overwrite
/// the stored language after blur. We also avoid `UITextInputMode.activeInputModes`,
/// which is a Required Reason API (`NSPrivacyAccessedAPICategoryActiveKeyboards`) outside
/// Oppi's privacy manifest and returns all Settings-enabled keyboards rather than reliably
/// identifying the active one.
@MainActor
final class KeyboardLanguageResolver {
    static let shared = KeyboardLanguageResolver()

    /// Scoped notification subscription for input-mode changes and keyboard presentation.
    /// Removes its NotificationCenter tokens automatically on `invalidate()` or `deinit`.
    @MainActor
    final class Observation {
        private let center: NotificationCenter
        nonisolated(unsafe) private var tokens: [NSObjectProtocol]

        init(center: NotificationCenter, tokens: [NSObjectProtocol]) {
            self.center = center
            self.tokens = tokens
        }

        func invalidate() {
            for token in tokens {
                center.removeObserver(token)
            }
            tokens.removeAll()
        }

        deinit {
            for token in tokens {
                center.removeObserver(token)
            }
        }
    }

    init() {}

    /// True when the responder hides the system keyboard with an empty/custom `inputView`
    /// (for example `PastableUITextView` during voice suppression or `HardwareKeybindingResponder`).
    /// Reading `textInputMode` on such a responder can report `nil` or a stale default language.
    static func isSuppressed(_ responder: UIResponder) -> Bool {
        if let pastable = responder as? PastableUITextView, pastable.isKeyboardSuppressed {
            return true
        }
        return responder.inputView != nil
    }

    /// Refresh `AppPreferences.Keyboard.lastLanguage` from `responder`'s live `textInputMode`.
    ///
    /// No-ops and returns `nil` when `responder` is not first responder or is keyboard-suppressed.
    @discardableResult
    func observe(responder: UIResponder) -> String? {
        guard responder.isFirstResponder, !Self.isSuppressed(responder) else {
            return nil
        }
        guard let language = Self.normalizedLanguage(of: responder) else {
            return nil
        }
        AppPreferences.Keyboard.save(language)
        return language
    }

    /// Observe `currentInputModeDidChangeNotification` and `keyboardWillShowNotification`
    /// for `responder`, refreshing `AppPreferences.Keyboard.lastLanguage` and invoking
    /// `onObserved` whenever a live normalized language is read.
    func makeObserver(
        for responder: @escaping @MainActor () -> UIResponder?,
        center: NotificationCenter = .default,
        onObserved: @escaping @MainActor (_ language: String, _ isInputModeChange: Bool) -> Void
    ) -> Observation {
        let inputModeToken = center.addObserver(
            forName: UITextInputMode.currentInputModeDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let target = responder(),
                      let language = self.observe(responder: target) else { return }
                onObserved(language, true)
            }
        }
        let keyboardShowToken = center.addObserver(
            forName: UIResponder.keyboardWillShowNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let target = responder(),
                      let language = self.observe(responder: target) else { return }
                onObserved(language, false)
            }
        }
        return Observation(center: center, tokens: [inputModeToken, keyboardShowToken])
    }

    /// Resolve the live keyboard language for a dictation take (or prewarm) that is about to start.
    ///
    /// Only focused, unsuppressed responders are read. When no eligible responder holds
    /// focus, returns `nil` so callers fall back to `AppPreferences.Keyboard.lastLanguage`
    /// (kept fresh by observers) and then `Locale.current`.
    func resolveForTake(
        responder: UIResponder?,
        in window: UIWindow? = nil
    ) -> String? {
        // 1. Caller's own responder while it actively holds the keyboard.
        if let responder, let language = observe(responder: responder) {
            return language
        }

        // 2. Any other active text-input first responder in the window or foreground app
        //    (e.g. split-pane composer or terminal grid while Comment & Dictate opens).
        let targetWindow = window ?? (responder as? UIView)?.window
        if let active = Self.activeTextInputFirstResponder(in: targetWindow),
           active !== responder,
           let language = observe(responder: active) {
            return language
        }

        return nil
    }

    private static func normalizedLanguage(of responder: UIResponder) -> String? {
        AppPreferences.Keyboard.normalize(responder.textInputMode?.primaryLanguage)
    }

    private static func activeTextInputFirstResponder(in window: UIWindow?) -> UIResponder? {
        if let window, let found = window.firstResponderDescendant, found is UIKeyInput {
            return found
        }
        var fallbackCandidate: UIResponder?
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene,
                  windowScene.activationState == .foregroundActive else { continue }
            for sceneWindow in windowScene.windows where sceneWindow !== window && !sceneWindow.isHidden {
                guard let found = sceneWindow.firstResponderDescendant, found is UIKeyInput else { continue }
                if sceneWindow.isKeyWindow {
                    return found
                }
                if fallbackCandidate == nil {
                    fallbackCandidate = found
                }
            }
        }
        return fallbackCandidate
    }
}

extension VoiceInputManager {
    /// Resolve locale from a keyboard language string (BCP 47).
    /// Priority: active keyboard → persisted last keyboard → device locale.
    static func resolvedLocale(keyboardLanguage: String? = nil) -> Locale {
        if let lang = AppPreferences.Keyboard.normalize(keyboardLanguage) {
            return Locale(identifier: lang)
        }
        if let stored = AppPreferences.Keyboard.lastLanguage {
            return Locale(identifier: stored)
        }
        return Locale.current
    }

    /// Preferred on-device engine before device and locale capabilities are checked.
    ///
    /// `DictationTranscriber` uses the same models as keyboard dictation and
    /// consumes `AnalysisContext` phrase hints. Runtime routing falls back to
    /// `SpeechTranscriber` when classic dictation is unavailable.
    static func preferredEngine(for locale: Locale) -> TranscriptionEngine {
        _ = locale
        return .classicDictation
    }

    /// Compact language label for display in the mic button.
    /// CJK languages get their native script character, others get 2-letter code.
    static func languageLabel(for locale: Locale) -> String {
        let langCode = locale.language.languageCode?.identifier ?? "en"
        switch langCode {
        case "zh": return "中"
        case "ja": return "あ"
        case "ko": return "한"
        default: return langCode.uppercased().prefix(2).description
        }
    }

    /// Language mark shown on the mic button: the keyboard code for Apple on-device takes,
    /// or nil for engines that detect the spoken language (Cohere, both kinds of server).
    static func activeLanguageLabel(for engine: TranscriptionEngine, keyboardLocale: Locale) -> String? {
        switch engine {
        case .cohere, .serverDictation, .customServer: nil
        case .modernSpeech, .classicDictation: languageLabel(for: keyboardLocale)
        }
    }

    /// Value reported in the `locale` telemetry tag: `"auto"` for engines that detect the
    /// spoken language (Cohere and both kinds of server), or the resolved keyboard BCP-47 locale
    /// for Apple on-device dictation.
    static func telemetryLocale(for engine: TranscriptionEngine, keyboardLocale: Locale) -> String {
        switch engine {
        case .cohere, .serverDictation, .customServer: "auto"
        case .modernSpeech, .classicDictation: keyboardLocale.identifier(.bcp47)
        }
    }
}
