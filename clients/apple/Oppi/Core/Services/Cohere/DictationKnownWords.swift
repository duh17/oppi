import CohereKit
import UIKit

/// Real words for the dictionary correction (`CohereDictionaryCorrector`): those the system
/// spell checker of the decoded text's language, or of one of the user's languages (device and
/// keyboard languages) written in its script, knows, including words the user taught it. When the text's language is
/// unclear or has no spell checker, every word counts as real, so near matches need the CTC
/// check (`CohereDictionaryMatcher.knownWords`).
@MainActor
enum DictationKnownWords {
    private static let checker = UITextChecker()

    static func known(_ words: Set<String>, in text: String) -> Set<String> {
        CohereDictionaryMatcher.knownWords(
            words,
            detected: CohereDictionaryMatcher.dominantLanguage(of: text),
            preferred: Locale.preferredLanguages + UITextInputMode.activeInputModes.compactMap(\.primaryLanguage),
            available: UITextChecker.availableLanguages
        ) { word, language in
            checker.rangeOfMisspelledWord(
                in: word,
                range: NSRange(location: 0, length: (word as NSString).length),
                startingAt: 0,
                wrap: false,
                language: language
            ).location == NSNotFound
        }
    }
}
