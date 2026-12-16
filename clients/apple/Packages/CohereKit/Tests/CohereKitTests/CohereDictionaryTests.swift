import Testing
@testable import CohereKit

@Suite("Cohere dictionary correction")
struct CohereDictionaryTests {
    private static let common: Set<String> = [
        "the", "fish", "test", "flight", "to", "push", "metal", "pie", "herder", "and", "ask",
        "a", "single", "tail", "scale", "fell", "off", "lizard", "start", "serve", "with", "sessions", "on",
    ]
    private static let isKnown: @Sendable (String) -> Bool = { common.contains($0) }
    private static let matcher = CohereDictionaryMatcher(
        phrases: ["Oppi", "Yuwp", "cohere-metal", "TestFlight", "Fish", "Pi", "Herdr"]
    )

    private static func proposals(_ text: String, minimum: Double = 0.75) -> [String] {
        let words = text.split(separator: " ").map(String.init)
        return matcher.candidates(words: words, maxSpanWords: 3, minimum: minimum, isKnown: isKnown).map {
            words[$0.span].joined(separator: " ") + " -> " + $0.phrase
        }
    }

    /// Text-only correction (no CTC timer) with the app's conservative parameters.
    private static func corrected(_ text: String, phrases: [String]) -> String {
        CohereDictionaryCorrector(phrases: phrases, timer: nil)
            .correct(text: text, tokens: [], tokenLogProbs: [], window: nil, isKnown: isKnown).text
    }

    @Test func misheardTermsAreProposedBySpellingAndSound() {
        let found = Self.proposals("push the Opi build to Herder")
        #expect(found.contains("Opi -> Oppi"))
        #expect(found.contains("Herder -> Herdr"))
        #expect(Self.proposals("ship it to test flight").contains("test flight -> TestFlight"))
    }

    @Test func aRealWordIsNeverOnlyRecasedAndItsNearMatchesAreMarked() {
        #expect(!Self.proposals("the fish and the pie").contains("fish -> Fish"))
        let words = ["ask", "the", "herder", "and", "Opi"]
        let found = Self.matcher.candidates(words: words, maxSpanWords: 1, minimum: 0.75, isKnown: Self.isKnown)
        #expect(found.first { $0.phrase == "Herdr" }?.knownWords == true)
        #expect(found.first { $0.phrase == "Oppi" }?.knownWords == false)
    }

    @Test func properNounsNeedTheCheckWhileAllCapsWordsMayBeRecased() {
        // Like a system spell checker: `London` only capitalized, and any all-caps word.
        let isKnown: (String) -> Bool = { $0 == "London" || $0 == "the" || $0 == $0.uppercased() }
        let words = ["the", "London", "WEX"]
        #expect(CohereDictionaryMatcher.letterRuns(of: words) == ["the", "london", "London", "wex"])
        let found = CohereDictionaryMatcher(phrases: ["Londo", "wex"])
            .candidates(words: words, maxSpanWords: 1, minimum: 0.75, isKnown: isKnown)
        #expect(found.first { $0.phrase == "Londo" }?.knownWords == true)
        #expect(found.contains { $0.phrase == "wex" && $0.exact })
    }

    @Test func metaphoneMergesSpellingsThatSoundAlike() {
        #expect(CohereDictionaryMatcher.metaphone("yuwp") == CohereDictionaryMatcher.metaphone("yep"))
        #expect(CohereDictionaryMatcher.metaphone("herdr") == CohereDictionaryMatcher.metaphone("herder"))
        #expect(CohereDictionaryMatcher.metaphone("thought") == "0T")
    }

    @Test func aSwapKeepsTheSpansPunctuationAndPossessive() {
        #expect(CohereDictionaryCorrector.replacing(["OB."], with: "Oppi") == "Oppi.")
        #expect(CohereDictionaryCorrector.replacing(["\"coherent", "metal,\""], with: "cohere-metal") == "\"cohere-metal,\"")
        #expect(CohereDictionaryCorrector.replacing(["YUWT's"], with: "Yuwp") == "Yuwp's")
    }

    @Test func overlappingSwapsKeepTheHigherRank() {
        func swap(_ first: Int, _ count: Int, _ rank: Double) -> (swap: CohereDictionarySwap, range: Range<Int>, rank: Double) {
            (CohereDictionarySwap(firstWord: first, wordCount: count, original: "", replacement: "X\(first)",
                                  similarity: nil, margin: nil), first ..< first + count, rank)
        }
        let kept = CohereDictionaryCorrector.nonOverlapping([swap(1, 2, 0.2), swap(2, 1, 0.5), swap(4, 1, 0.1)])
        #expect(kept.map(\.firstWord) == [2, 4])
        #expect(CohereDictionaryCorrector.apply(kept, to: ["a", "b", "c", "d", "e"]) == "a b X2 d X4")
    }

    @Test func wordsThatAlreadyWriteAPhraseAreNeverRewritten() {
        let phrases = ["MLX", "mlx serve", "oMLX"]
        // A wider respelling would lowercase the correct `MLX`.
        #expect(Self.corrected("sessions with MLX serve on", phrases: phrases) == "sessions with MLX serve on")
        // A phrase written exactly is not folded into a near one with its neighbour.
        #expect(Self.corrected("fine on MLX, but", phrases: phrases) == "fine on MLX, but")
        // A respelling that writes no phrase yet still takes the longest one.
        #expect(Self.corrected("start Mlx Serve now", phrases: phrases) == "start mlx serve now")
    }

    @Test func spokenTailScaleJoinsToTailscale() {
        #expect(Self.corrected("A single tail scale fell off the lizard.", phrases: ["Tailscale"])
            == "A single Tailscale fell off the lizard.")
    }

    @Test func aPhraseNeverJoinsWordsAcrossPunctuation() {
        #expect(Self.corrected("Grab the tail. Scale it up", phrases: ["Tailscale"]) == "Grab the tail. Scale it up")
        #expect(Self.corrected("Grab the tail \"scale\" it up", phrases: ["Tailscale"]) == "Grab the tail \"scale\" it up")
        // Punctuation around the whole run stays with the phrase.
        #expect(Self.corrected("Grab the (tail scale), now", phrases: ["Tailscale"]) == "Grab the (Tailscale), now")
    }

    @Test func theSpellCheckersFollowTheTextsAndTheUsersLanguages() {
        let available = ["en_GB", "en_US", "it", "pt_BR"]
        let italian = CohereDictionaryMatcher.dominantLanguage(
            of: "Ieri sera abbiamo parlato dell'oppio con gli amici al bar."
        )
        #expect(italian?.language == "it")
        #expect(CohereDictionaryMatcher.spellChecker(for: "it", among: available) == "it")
        #expect(CohereDictionaryMatcher.spellChecker(for: "en-GB", among: available) == "en_GB")
        #expect(CohereDictionaryMatcher.spellChecker(for: "pt", among: available) == "pt_BR")
        #expect(CohereDictionaryMatcher.spellChecker(for: "de", among: available) == nil)
    }

    /// A short English take detected as another language with a spell checker (`Reset herder.`
    /// as Dutch at 0.77 on macOS): the user's English checker keeps `herder` real, so its near
    /// match `Herdr` still needs the CTC check instead of being taken on text.
    @Test func aShortTakeInAWrongLanguageStillNeedsTheCheck() {
        let text = "Reset herder."
        let runs = CohereDictionaryMatcher.letterRuns(of: text.split(separator: " ").map(String.init))
        // The Dutch checker knows neither word here; the English one knows both.
        // A Chinese checker passes every Latin word, as iOS's does.
        let isKnown: (String, String) -> Bool = { word, checker in checker != "nl" && runs.contains(word) }
        func corrected(detected: (String, Double)?, preferred: [String]) -> String {
            let known = CohereDictionaryMatcher.knownWords(
                runs, detected: detected, preferred: preferred, available: ["en_US", "nl", "zh_Hans"],
                isKnown: isKnown
            )
            return CohereDictionaryCorrector(phrases: ["Herdr"], timer: nil)
                .correct(text: text, tokens: [], tokenLogProbs: [], window: nil, isKnown: known.contains).text
        }
        // Without a CTC window the check cannot pass, so the take stays as decoded.
        #expect(corrected(detected: ("nl", 0.77), preferred: ["en-US"]) == text)
        // Judged by the Dutch checker alone, the near match would be taken on text.
        #expect(corrected(detected: ("nl", 0.77), preferred: []) == "Reset Herdr.")
        // A user language of another script never judges Latin words.
        #expect(corrected(detected: ("nl", 0.77), preferred: ["zh-Hans-US"]) == "Reset Herdr.")
        // A guess under the confidence floor, or a language without a checker, counts every word real.
        #expect(corrected(detected: ("nl", 0.38), preferred: []) == text)
        #expect(corrected(detected: ("de", 0.9), preferred: []) == text)
    }

    /// A short command detected under the confidence floor (`Open herdr.` as English at 0.18 on
    /// macOS) is still judged by the user's same-script checker, so the dictionary still recases
    /// a word that checker does not know.
    @Test func aLowConfidenceShortTakeStillRecasesItsPhrase() {
        let text = "Open herdr."
        let runs = CohereDictionaryMatcher.letterRuns(of: text.split(separator: " ").map(String.init))
        let known = CohereDictionaryMatcher.knownWords(
            runs, detected: ("en", 0.18), preferred: ["en-US"], available: ["en_US"],
            isKnown: { word, _ in word == "open" }
        )
        let corrected = CohereDictionaryCorrector(phrases: ["Herdr"], timer: nil)
            .correct(text: text, tokens: [], tokenLogProbs: [], window: nil, isKnown: known.contains).text
        #expect(corrected == "Open Herdr.")
    }

    @Test func aWindowWithoutSpeechIsNeverCorrected() async throws {
        let engine = ScriptedEngine(text: "push the Opi build")
        let corrector = CohereDictionaryCorrector(phrases: ["Oppi"], timer: nil)
        let samples = [Float](repeating: 0.0005, count: 16_000)
        let silent = try await corrector.finalPass(
            engine: engine, samples: samples, language: "en", mode: "clean",
            speechRMSThreshold: 0.003, knownWords: { _, _ in [] }
        )
        #expect(silent.text == "push the Opi build")
        #expect(silent.skipped == ["no speech"])

        let loud = [Float](repeating: 0.1, count: 16_000)
        let spoken = try await corrector.finalPass(
            engine: engine, samples: loud, language: "en", mode: "clean",
            speechRMSThreshold: 0.003, knownWords: { _, _ in [] }
        )
        #expect(spoken.text == "push the Oppi build")
        #expect(spoken.plainText == "push the Opi build")
    }
}

/// Decodes every window to the same text.
private actor ScriptedEngine: CohereLiveEngine {
    let text: String

    init(text: String) {
        self.text = text
    }

    func transcribe(samples: [Float], language: String?, mode: String, suppressing: CohereSuppressedScripts) async throws -> String {
        text
    }

    func decodeWindow(
        samples: [Float],
        language: String?,
        mode: String,
        maxNewTokens: Int?,
        stopOnRepetition: Bool,
        captureActivations: Bool,
        scoring: Bool,
        suppressing: CohereSuppressedScripts
    ) async throws -> CohereWindowResult {
        CohereWindowResult(text: text, tokens: [])
    }
}
