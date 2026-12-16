// Cohere Transcribe 2 — dictionary correction for the stop-time final pass.
//
// A dictionary is a short list of written phrases (Oppi, Yuwp, cohere-metal). Nothing here
// runs in live dictation; `CohereDictionaryCorrector.finalPass` runs the final pass with it.
//
// - `CohereDictionaryMatcher` proposes: each run of up to three decoded words whose letters or
//   Metaphone code are close to a phrase's (edit distance), or that spell it exactly apart from
//   case, spaces and hyphens (`tail scale` -> `Tailscale`); never a real word alone only recased
//   (`opus` stays `opus`), never a run with punctuation between its words (`tail. Scale`).
// - `CohereDictionaryCorrector.correct` decides (`CohereDictionaryCheck`): a respelling is
//   always taken (the CTC head cannot hear case or word joins); a near match is taken on text,
//   or checked by forced alignment on the layer-8 CTC timing head (the phrase against the span's
//   own words over the span's frames ± `paddingFrames`) when its words are all real words, or
//   always; optionally only where the decoder's token log-probability fell below `trigger`.
//   Words that already write a phrase as written are kept: no swap touches them (`MLX serve`
//   never becomes `mlx serve`, `on MLX` never `oMLX`).
//
// The CTC head was trained for alignment (Bayes-risk CTC), so it checks a candidate; its free
// argmax never proposes one.

import Foundation
import NaturalLanguage

/// The defaults are the conservative setting the app runs (σ 0.80, real-word CTC check, θ 1,
/// δ 2).
public struct CohereDictionaryParameters: Sendable, Equatable {
    /// σ: a span is a candidate for a phrase when their similarity (mean of letter and
    /// Metaphone edit similarity) is at least this.
    public var similarity: Double = 0.80
    public var check = CohereDictionaryCheck.knownWords
    /// τ: when set, only spans holding a word whose lowest token log-probability is below it.
    public var trigger: Float?
    /// θ: a checked phrase replaces the span when its alignment wins by more than this, in
    /// nats per frame.
    public var margin: Double = 1
    /// δ: encoder frames (80 ms) added on each side of the span's aligned frames.
    public var paddingFrames: Int = 2
    /// Longest run of decoded words one phrase may replace.
    public var maxSpanWords: Int = 3
    /// α: each class's log prior over the window (log of its mean posterior across frames) is
    /// subtracted α times from its frame scores. 0 scores the raw log-posteriors.
    public var priorWeight: Float = 0
    /// A CTC class left out of the softmax before the prior (Nano's class 8834 takes nearly all
    /// the mass on every frame). A per-frame shift, so it never changes a margin with α = 0.
    public var maskedClass: Int?
    /// Report every candidate in the result's `candidates`.
    public var report = false

    public init() {}
}

/// Which near matches the CTC head must confirm. A respelling (same letters apart from case,
/// spaces and hyphens) is never checked.
public enum CohereDictionaryCheck: String, Sendable, Equatable {
    /// None: a near match of real words only is dropped, any other is taken.
    case text
    /// A near match of real words only (`Herder` -> `Herdr`); any other is taken on text.
    case knownWords
    /// Every near match.
    case all
}

public struct CohereDictionarySwap: Sendable, Equatable, Codable {
    public let firstWord: Int
    public let wordCount: Int
    public let original: String
    public let replacement: String
    public let similarity: Double?
    /// Phrase alignment score minus original alignment score per frame of the window; nil when
    /// not checked, or when both spell the same CTC labels.
    public let margin: Double?
}

public struct CohereDictionaryCandidate: Sendable, Equatable, Codable {
    public let firstWord: Int
    public let wordCount: Int
    public let original: String
    public let phrase: String
    public let similarity: Double?
    public let margin: Double?
    /// Lowest decoder token log-probability among the span's words (nil when unknown).
    public let minLogProb: Float?
    public let accepted: Bool
}

public struct CohereDictionaryResult: Sendable {
    public var text: String
    public var swaps: [CohereDictionarySwap] = []
    public var candidates: [CohereDictionaryCandidate] = []
    /// Words below the trigger (0 without one).
    public var triggeredWords = 0
    /// Why nothing was checked, when the window could not be scored.
    public var skipped: String?
}

/// A whole final pass with the dictionary (`CohereDictionaryCorrector.finalPass`).
public struct CohereDictionaryPassResult: Sendable {
    public var text: String
    /// The same pass without the dictionary.
    public var plainText: String
    public var swaps: [CohereDictionarySwap] = []
    public var candidates: [CohereDictionaryCandidate] = []
    public var triggeredWords = 0
    /// Why a window was not corrected (`no speech`, or `CohereDictionaryResult.skipped`).
    public var skipped: [String] = []
}

/// Proposes dictionary phrases for runs of decoded words by spelling and sound.
public struct CohereDictionaryMatcher: Sendable {
    struct Entry: Sendable {
        let phrase: String
        let key: String
        let code: String
    }

    struct Proposal: Equatable {
        let span: Range<Int>
        let phrase: String
        let similarity: Double
        /// Same letters and digits as the phrase.
        let exact: Bool
        /// Every word of the span is a real word.
        let knownWords: Bool
    }

    let entries: [Entry]
    private let writtenForms: Set<String>

    public init(phrases: [String]) {
        self.entries = phrases.compactMap { phrase in
            let key = Self.compact(phrase)
            return key.isEmpty ? nil : Entry(phrase: phrase, key: key, code: Self.metaphone(key))
        }
        self.writtenForms = Set(entries.map(\.phrase))
    }

    /// The letter runs of `words` (`deep-sea`: `deep`, `sea`) in lowercase, and as written when
    /// mixed case: what `isKnown` is asked (`known(_:asWritten:isKnown:)`).
    public static func letterRuns(of words: [String]) -> Set<String> {
        var runs = Set<String>()
        for word in words {
            for part in word.split(whereSeparator: { !$0.isLetter }).map(String.init) {
                runs.insert(part.lowercased())
                if Self.mixedCase(part) { runs.insert(part) }
            }
        }
        return runs
    }

    /// Whether every letter run of `word` is a real word in lowercase (`opus`), or with
    /// `asWritten` also as written: spell checkers know `London` and `Xcode` but not `london`.
    /// An all-caps run is asked in lowercase only, since spell checkers pass every all-caps word.
    static func known(_ word: String, asWritten: Bool, isKnown: (String) -> Bool) -> Bool {
        let parts = word.split(whereSeparator: { !$0.isLetter }).map(String.init)
        return !parts.isEmpty && parts.allSatisfy { part in
            isKnown(part.lowercased()) || (asWritten && Self.mixedCase(part) && isKnown(part))
        }
    }

    /// Has both a capital and a lowercase letter.
    private static func mixedCase(_ text: String) -> Bool {
        text != text.lowercased() && text != text.uppercased()
    }

    /// The dominant language of `text` (`it`) and the recognizer's confidence in it; nil when
    /// undetermined.
    public static func dominantLanguage(of text: String) -> (language: String, confidence: Double)? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let dominant = recognizer.dominantLanguage, dominant != .undetermined else { return nil }
        return (dominant.rawValue, recognizer.languageHypotheses(withMaximum: 1)[dominant] ?? 0)
    }

    /// Below this confidence the detected language is a guess (`Undo.` as Portuguese at 0.38):
    /// its own checker is not asked, though its script still picks the user's checkers.
    static let minimumLanguageConfidence = 0.5

    /// Which of `words` are real: known (`isKnown(word, checker)`) to the spell checker of the
    /// `detected` language or of any of the user's `preferred` languages (`en-US`, `it`) written
    /// in its script, among the `available` checkers. A short English take may be detected as
    /// Indonesian with high confidence, whose checker flags English words; the user's own
    /// languages keep them real. A checker of another script (`zh_Hans`) passes every Latin word,
    /// so it never judges this text. The detected language's own checker counts only at
    /// `minimumLanguageConfidence` or above; a low-confidence guess still names the script
    /// (`Open herdr.` as English at 0.18 is still Latin). When the language is undetermined or no
    /// checker is left, every word is real, so every near match needs the CTC check.
    public static func knownWords(
        _ words: Set<String>,
        detected: (language: String, confidence: Double)?,
        preferred: [String],
        available: [String],
        isKnown: (_ word: String, _ checker: String) -> Bool
    ) -> Set<String> {
        guard let detected else { return words }
        var checkers: [String] = []
        if detected.confidence >= minimumLanguageConfidence,
           let checker = spellChecker(for: detected.language, among: available) {
            checkers.append(checker)
        }
        let script = Locale.Language(identifier: detected.language).script
        for language in preferred where Locale.Language(identifier: language).script == script {
            if let other = spellChecker(for: language, among: available), !checkers.contains(other) {
                checkers.append(other)
            }
        }
        guard !checkers.isEmpty else { return words }
        return words.filter { word in checkers.contains { isKnown(word, $0) } }
    }

    /// The spell checker among `available` (`en_US`, `it`, `pt_BR`) for `language` (`it`, `en-GB`):
    /// the language's own region, else the bare language, else the device region's, else any
    /// variant; nil when the language has none.
    static func spellChecker(for language: String, among available: [String]) -> String? {
        let parsed = Locale.Language(identifier: language)
        guard let base = parsed.languageCode?.identifier else { return nil }
        let variants = available.filter { Locale.Language(identifier: $0).languageCode?.identifier == base }
        let own = parsed.region.map { "\(base)_\($0.identifier)" }
        let regional = Locale.current.region.map { "\(base)_\($0.identifier)" }
        return variants.first { $0 == own } ?? variants.first { $0 == base }
            ?? variants.first { $0 == regional } ?? variants.first
    }

    /// The runs of `words` that already write a phrase as written, the longest at each word
    /// first, never overlapping.
    func writtenPhrases(words: [String], maxSpanWords: Int) -> [(span: Range<Int>, phrase: String)] {
        let cores = words.map(CohereDictionaryCorrector.core)
        var found: [(span: Range<Int>, phrase: String)] = []
        var first = 0
        while first < words.count {
            let longest = stride(from: min(maxSpanWords, words.count - first), through: 1, by: -1).first { length in
                writtenForms.contains(cores[first ..< first + length].joined(separator: " "))
            }
            if let longest {
                found.append((first ..< first + longest, cores[first ..< first + longest].joined(separator: " ")))
                first += longest
            } else {
                first += 1
            }
        }
        return found
    }

    /// The best phrase for each span of `words` (in `spans`, or every span up to `maxSpanWords`
    /// words) whose similarity reaches `minimum`; a span that spells a phrase exactly has
    /// similarity 1, except a single real word, which is never only recased. `isKnown` says
    /// whether a word (a letter run from `letterRuns`) is a real word (a spell checker's
    /// dictionary).
    func candidates(
        words: [String],
        maxSpanWords: Int,
        minimum: Double,
        isKnown: (String) -> Bool,
        within spans: Set<Range<Int>>? = nil
    ) -> [Proposal] {
        let cores = words.map { Self.compact(CohereDictionaryCorrector.core($0)) }
        // A real word as written needs the CTC check for a near match (`London`); only one
        // whose lowercase is real is never recased (`opus`, while `WEX` may become `wex`).
        let real = words.map { Self.known(CohereDictionaryCorrector.core($0), asWritten: true, isKnown: isKnown) }
        let realLowercase = words.map {
            Self.known(CohereDictionaryCorrector.core($0), asWritten: false, isKnown: isKnown)
        }
        let punctuated = words.map(CohereDictionaryCorrector.punctuationEdges)
        var found: [Proposal] = []
        for first in words.indices {
            for length in 1 ... max(1, maxSpanWords) where first + length <= words.count {
                let span = first ..< first + length
                if let spans, !spans.contains(span) { continue }
                let key = cores[span].joined()
                guard !key.isEmpty, !cores[first].isEmpty, !cores[span.upperBound - 1].isEmpty else { continue }
                // Punctuation inside the run (`the tail. Scale it`) parts what one phrase would join.
                guard !span.dropLast().contains(where: { punctuated[$0].trailing }),
                      !span.dropFirst().contains(where: { punctuated[$0].leading })
                else { continue }
                let written = words[span].map(CohereDictionaryCorrector.core).joined(separator: " ")
                let knownWords = span.allSatisfy { real[$0] }
                let code = Self.metaphone(key)
                var best: Proposal?
                for entry in entries where entry.phrase != written {
                    let exact = entry.key == key
                    if exact && length == 1 && realLowercase[first] { continue }
                    let ratio = Double(min(key.count, entry.key.count)) / Double(max(key.count, entry.key.count))
                    guard exact || ratio >= 0.5 else { continue }
                    let similarity = exact ? 1 : (Self.similarity(key, entry.key) + Self.similarity(code, entry.code)) / 2
                    if similarity >= minimum, similarity > (best?.similarity ?? -1) {
                        best = Proposal(
                            span: span, phrase: entry.phrase, similarity: similarity, exact: exact, knownWords: knownWords
                        )
                    }
                }
                if let best { found.append(best) }
            }
        }
        return found
    }

    /// Lowercase letters and digits only.
    static func compact(_ text: String) -> String {
        String(String.UnicodeScalarView(text.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }))
    }

    /// 1 - Levenshtein distance / longer length.
    static func similarity(_ a: String, _ b: String) -> Double {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty || !b.isEmpty else { return 1 }
        var previous = Array(0 ... b.count)
        var current = previous
        for i in 1 ... max(1, a.count) where !a.isEmpty {
            current[0] = i
            for j in 1 ... max(1, b.count) where !b.isEmpty {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&previous, &current)
        }
        let distance = a.isEmpty ? b.count : (b.isEmpty ? a.count : previous[b.count])
        return 1 - Double(distance) / Double(max(a.count, b.count))
    }

    /// Metaphone (Philips, 1990) of a lowercase word: consonant classes, vowels only at the
    /// start, `0` for `th`. Digits pass through.
    static func metaphone(_ word: String) -> String {
        var letters = Array(word.uppercased())
        // Adjacent duplicate letters are one, except C.
        letters = letters.enumerated().compactMap { index, letter in
            index > 0 && letter == letters[index - 1] && letter != "C" ? nil : letter
        }
        guard !letters.isEmpty else { return "" }
        let start = String(letters.prefix(2))
        if ["KN", "GN", "PN", "AE", "WR"].contains(start) { letters.removeFirst() }
        if letters.first == "X" { letters[0] = "S" }
        if start == "WH" { letters.remove(at: 1) }
        let vowels: Set<Character> = ["A", "E", "I", "O", "U"]
        func at(_ index: Int) -> Character? { letters.indices.contains(index) ? letters[index] : nil }
        func isVowel(_ index: Int) -> Bool { at(index).map(vowels.contains) ?? false }
        var code = ""
        var index = 0
        while index < letters.count {
            let letter = letters[index]
            let next = at(index + 1)
            let previous = at(index - 1)
            switch letter {
            case "A", "E", "I", "O", "U":
                if index == 0 { code.append(letter) }
            case "B":
                if !(previous == "M" && index == letters.count - 1) { code.append("B") }
            case "C":
                if next == "I", at(index + 2) == "A" {
                    code.append("X")
                } else if next == "H" {
                    code.append(previous == "S" ? "K" : "X")
                    index += 1
                } else if let next, "IEY".contains(next) {
                    if previous != "S" { code.append("S") }
                } else {
                    code.append("K")
                }
            case "D":
                if next == "G", let after = at(index + 2), "EIY".contains(after) {
                    code.append("J")
                    index += 2
                } else {
                    code.append("T")
                }
            case "G":
                if next == "H", !isVowel(index + 2), index + 2 < letters.count {
                    break
                } else if next == "N", index + 2 == letters.count || (at(index + 2) == "E" && at(index + 3) == "D") {
                    break
                } else if let next, "IEY".contains(next) {
                    code.append("J")
                } else {
                    code.append("K")
                }
            case "H":
                let silentAfter = previous.map { "CSPTG".contains($0) } ?? false
                if !silentAfter, !(isVowel(index - 1) && !isVowel(index + 1)) { code.append("H") }
            case "K":
                if previous != "C" { code.append("K") }
            case "P":
                if next == "H" {
                    code.append("F")
                    index += 1
                } else {
                    code.append("P")
                }
            case "Q":
                code.append("K")
            case "S":
                if next == "H" {
                    code.append("X")
                    index += 1
                } else if next == "I", let after = at(index + 2), "OA".contains(after) {
                    code.append("X")
                } else {
                    code.append("S")
                }
            case "T":
                if next == "I", let after = at(index + 2), "OA".contains(after) {
                    code.append("X")
                } else if next == "H" {
                    code.append("0")
                    index += 1
                } else if !(next == "C" && at(index + 2) == "H") {
                    code.append("T")
                }
            case "V":
                code.append("F")
            case "W", "Y":
                if isVowel(index + 1) { code.append(letter) }
            case "X":
                code.append("KS")
            case "Z":
                code.append("S")
            default:
                code.append(letter)
            }
            index += 1
        }
        return code
    }
}

public struct CohereDictionaryCorrector: Sendable {
    public let matcher: CohereDictionaryMatcher
    /// The model's word timer: its CTC head checks near matches. Nil leaves only what text
    /// decides (a near match that needs the check is then not taken).
    public let timer: CohereWordTimer?
    public var parameters: CohereDictionaryParameters

    public init(
        phrases: [String],
        timer: CohereWordTimer?,
        parameters: CohereDictionaryParameters = CohereDictionaryParameters()
    ) {
        self.matcher = CohereDictionaryMatcher(phrases: phrases)
        self.timer = timer
        self.parameters = parameters
    }

    /// The final pass over a take's 16 kHz samples: each chunk decoded as the plain final pass
    /// decodes it (with its CTC activations when the check needs them), then post-corrected,
    /// except a chunk whose loudest 100 ms stays under `speechRMSThreshold`: a phrase there
    /// would be a glossary hallucination. `knownWords` returns which of the given words
    /// (`CohereDictionaryMatcher.letterRuns`) of the decoded chunk text are real words (a spell
    /// checker of the text's or the user's languages, `CohereDictionaryMatcher.knownWords`), asked
    /// once per corrected chunk.
    public func finalPass(
        engine: some CohereLiveEngine,
        samples: [Float],
        language: String?,
        mode: String,
        speechRMSThreshold: Float,
        knownWords: @Sendable (_ words: Set<String>, _ text: String) async -> Set<String>
    ) async throws -> CohereDictionaryPassResult {
        let promptLanguage = CohereTokenizer.promptLanguage(language)
        let activations = parameters.check != .text
        let scoring = parameters.trigger != nil || parameters.report
        let tenth = CohereAudioFrontEnd.sampleRate / 10
        var texts: [String] = []
        var plainTexts: [String] = []
        var result = CohereDictionaryPassResult(text: "", plainText: "")
        if samples.count >= CohereAudioFrontEnd.hopLength {
            for range in CohereAudioFrontEnd.chunkRanges(samples) {
                try Task.checkCancellation()
                let chunk = Array(samples[range])
                let decoded = try await engine.decodeWindow(
                    samples: chunk,
                    language: language,
                    mode: mode,
                    maxNewTokens: nil,
                    stopOnRepetition: true,
                    captureActivations: activations,
                    scoring: scoring,
                    suppressing: []
                )
                guard !decoded.text.isEmpty else { continue }
                plainTexts.append(decoded.text)
                let speech = stride(from: 0, to: chunk.count, by: tenth).contains { start in
                    CohereLiveSession.rms(chunk[start ..< min(chunk.count, start + tenth)]) >= speechRMSThreshold
                }
                guard speech else {
                    result.skipped.append("no speech")
                    texts.append(decoded.text)
                    continue
                }
                let words = decoded.text.split(separator: " ").map(String.init)
                let known = await knownWords(CohereDictionaryMatcher.letterRuns(of: words), decoded.text)
                let corrected = correct(
                    text: decoded.text,
                    tokens: decoded.tokens,
                    tokenLogProbs: decoded.tokenLogProbs,
                    window: decoded.activations,
                    isKnown: { known.contains($0) }
                )
                if !corrected.text.isEmpty { texts.append(corrected.text) }
                result.swaps += corrected.swaps
                result.candidates += corrected.candidates
                result.triggeredWords += corrected.triggeredWords
                if let reason = corrected.skipped { result.skipped.append(reason) }
            }
        }
        result.text = CohereTokenizer.joinChunks(texts, language: promptLanguage)
        result.plainText = CohereTokenizer.joinChunks(plainTexts, language: promptLanguage)
        return result
    }

    /// Post-correction of one decoded window: `tokens` and `tokenLogProbs` from a scored decode,
    /// `window` its activations (nil for text only), `isKnown` whether a word (a letter run from
    /// `CohereDictionaryMatcher.letterRuns`) is a real word. Spaced languages only.
    public func correct(
        text: String,
        tokens: [Int],
        tokenLogProbs: [Float],
        window: CohereWindowActivations?,
        isKnown: (String) -> Bool
    ) -> CohereDictionaryResult {
        var result = CohereDictionaryResult(text: text)
        let words = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard !words.isEmpty else { return result }
        let minimums = wordMinimumLogProbs(tokens: tokens, logProbs: tokenLogProbs, wordCount: words.count)

        var spans: Set<Range<Int>>?
        if let trigger = parameters.trigger {
            guard let minimums else {
                result.skipped = "token-word mismatch"
                return result
            }
            let triggered = minimums.indices.filter { minimums[$0] < trigger }
            result.triggeredWords = triggered.count
            var within = Set<Range<Int>>()
            for index in triggered {
                for length in 1 ... max(1, parameters.maxSpanWords) {
                    for first in max(0, index - length + 1) ... index where first + length <= words.count {
                        within.insert(first ..< first + length)
                    }
                }
            }
            spans = within
        }
        let written = matcher.writtenPhrases(words: words, maxSpanWords: parameters.maxSpanWords)
        let proposals = matcher.candidates(
            words: words,
            maxSpanWords: parameters.maxSpanWords,
            minimum: parameters.similarity,
            isKnown: isKnown,
            within: spans
        ).filter { proposal in
            // Words that already write a phrase stay as written: no swap touches them (`on MLX`
            // would read as `oMLX`, `MLX serve` as `mlx serve`).
            !written.contains { $0.span.overlaps(proposal.span) }
        }
        guard !proposals.isEmpty else { return result }
        func needsCheck(_ proposal: CohereDictionaryMatcher.Proposal) -> Bool {
            guard !proposal.exact else { return false }
            switch parameters.check {
            case .text: return false
            case .knownWords: return proposal.knownWords
            case .all: return true
            }
        }

        var scorer: CohereCTCSpanScorer?
        if proposals.contains(where: needsCheck) {
            guard let window, let timer, let built = CohereCTCSpanScorer(
                timer: timer,
                words: words,
                phrases: proposals.map(\.phrase),
                window: window,
                priorWeight: parameters.priorWeight,
                maskedClass: parameters.maskedClass
            ) else {
                result.skipped = "no alignment"
                return result
            }
            scorer = built
        }

        var accepted: [(swap: CohereDictionarySwap, range: Range<Int>, rank: Double)] = []
        for proposal in proposals {
            let span = proposal.span
            let replacement = Self.replacing(words[span], with: proposal.phrase)
            var margin: Double?
            // Text alone never takes a near match of real words.
            var passes = proposal.exact || !proposal.knownWords || parameters.check != .text
            if needsCheck(proposal), let scorer {
                let original = scorer.labels(span)
                let candidate = scorer.labels(of: replacement)
                if original != candidate {
                    if let frames = scorer.window(words: span, padding: parameters.paddingFrames),
                       let originalScore = scorer.score(labels: original, frames: frames),
                       let candidateScore = scorer.score(labels: candidate, frames: frames) {
                        margin = (candidateScore - originalScore) / Double(frames.count)
                    }
                    passes = margin.map { $0 > parameters.margin } ?? false
                }
            }
            let swap = CohereDictionarySwap(
                firstWord: span.lowerBound,
                wordCount: span.count,
                original: words[span].joined(separator: " "),
                replacement: replacement,
                similarity: proposal.similarity,
                margin: margin
            )
            if parameters.report {
                result.candidates.append(CohereDictionaryCandidate(
                    firstWord: swap.firstWord,
                    wordCount: swap.wordCount,
                    original: swap.original,
                    phrase: proposal.phrase,
                    similarity: proposal.similarity,
                    margin: margin,
                    minLogProb: minimums.flatMap { values in span.map { values[$0] }.min() },
                    accepted: passes
                ))
            }
            // The most similar proposal wins an overlap; a wider span breaks a tie.
            if passes { accepted.append((swap, span, proposal.similarity + Double(span.count) * 1e-3)) }
        }
        result.swaps = Self.nonOverlapping(accepted)
        result.text = Self.apply(result.swaps, to: words)
        return result
    }

    // MARK: - Words

    /// Each word's lowest token log-probability, or nil when the tokens do not split into
    /// `wordCount` words. A word starts at a token that begins with `▁`.
    func wordMinimumLogProbs(tokens: [Int], logProbs: [Float], wordCount: Int) -> [Float]? {
        guard let timer, logProbs.count >= tokens.count else { return nil }
        var minimums: [Float] = []
        for (index, token) in tokens.enumerated() where !timer.tokenizer.isSpecialToken(token) {
            guard let piece = timer.tokenizer.token(for: token) else { return nil }
            if minimums.isEmpty || piece.hasPrefix("▁") {
                minimums.append(logProbs[index])
            } else {
                minimums[minimums.count - 1] = min(minimums[minimums.count - 1], logProbs[index])
            }
        }
        return minimums.count == wordCount ? minimums : nil
    }

    private static let edgePunctuation = CharacterSet.punctuationCharacters.union(.symbols)

    /// The text without the punctuation around it.
    static func core(_ text: String) -> String {
        text.trimmingCharacters(in: edgePunctuation)
    }

    /// Whether a word starts or ends with punctuation.
    static func punctuationEdges(_ word: String) -> (leading: Bool, trailing: Bool) {
        (
            word.unicodeScalars.first.map(edgePunctuation.contains) ?? false,
            word.unicodeScalars.last.map(edgePunctuation.contains) ?? false
        )
    }

    /// `phrase` in place of `words`, keeping the punctuation before the first word, after the
    /// last, and a possessive `'s`.
    static func replacing(_ words: ArraySlice<String>, with phrase: String) -> String {
        guard let first = words.first, let last = words.last else { return phrase }
        let leading = String(first.prefix { $0.unicodeScalars.allSatisfy(edgePunctuation.contains) })
        var trailing = String(last.reversed().prefix { $0.unicodeScalars.allSatisfy(edgePunctuation.contains) }.reversed())
        let body = last.dropLast(trailing.count)
        for possessive in ["'s", "’s"] where body.hasSuffix(possessive) && !phrase.hasSuffix(possessive) {
            trailing = possessive + trailing
        }
        return leading + phrase + trailing
    }

    /// The accepted swaps that do not overlap, highest `rank` first.
    static func nonOverlapping(
        _ accepted: [(swap: CohereDictionarySwap, range: Range<Int>, rank: Double)]
    ) -> [CohereDictionarySwap] {
        var taken: [Range<Int>] = []
        var swaps: [CohereDictionarySwap] = []
        for item in accepted.sorted(by: { $0.rank > $1.rank })
        where !taken.contains(where: { $0.overlaps(item.range) }) {
            taken.append(item.range)
            swaps.append(item.swap)
        }
        return swaps.sorted { $0.firstWord < $1.firstWord }
    }

    static func apply(_ swaps: [CohereDictionarySwap], to words: [String]) -> String {
        var output: [String] = []
        var index = 0
        for swap in swaps {
            output += words[index ..< swap.firstWord]
            output.append(swap.replacement)
            index = swap.firstWord + swap.wordCount
        }
        output += words[index...]
        return output.joined(separator: " ")
    }
}

/// Forced-alignment scores on one window's CTC timing head: the decoded words' frame spans
/// from aligning the whole text, and the best-path log-probability of any label sequence over
/// a frame range. Log-probabilities are normalized over the head's full vocabulary, so scores
/// of different label sequences compare.
struct CohereCTCSpanScorer {
    let timer: CohereWordTimer
    let classes: Int
    private let classIndex: [Int: Int]
    private let logProbs: [Float]
    private let frames: Int
    private let wordLabels: [[Int]]
    /// Each word's aligned frames, nil for a word without labels (punctuation).
    private let wordFrames: [Range<Int>?]
    private let blankColumn: Int

    /// Nil when the window cannot hold the text's alignment without splitting frames.
    init?(
        timer: CohereWordTimer,
        words: [String],
        phrases: [String],
        window: CohereWindowActivations,
        priorWeight: Float = 0,
        maskedClass: Int? = nil
    ) {
        let factor = timer.parameters.subsamplingFactor
        let frames = min(window.encoderFrames, (window.validFrames + factor - 1) / factor)
        guard frames > 0 else { return nil }
        let targets = timer.labeled(words)
        let wordLabels = targets.map(\.labels)
        var universe = Set(wordLabels.joined())
        for phrase in phrases {
            let phraseWords = phrase.split(separator: " ").map(String.init)
            universe.formUnion(timer.labeled(phraseWords).flatMap(\.labels))
        }
        let classList = universe.sorted() + [timer.blank]
        let classIndex = Dictionary(uniqueKeysWithValues: classList.enumerated().map { ($1, $0) })
        var logProbs: [Float]
        if let maskedClass, !universe.contains(maskedClass), maskedClass != timer.blank {
            // Renormalize without the masked class: subtract log(1 - p(masked)) on each frame.
            guard let selected = try? timer.heads.timestampLogProbs(
                window.timingHidden, frames: frames, classes: classList + [maskedClass]
            ) else { return nil }
            let width = classList.count + 1
            logProbs = []
            logProbs.reserveCapacity(frames * classList.count)
            for frame in 0 ..< frames {
                let rest = -expm1(selected[frame * width + classList.count])
                let shift = log(max(rest, .leastNormalMagnitude))
                for column in classList.indices { logProbs.append(selected[frame * width + column] - shift) }
            }
        } else {
            guard let all = try? timer.heads.timestampLogProbs(window.timingHidden, frames: frames, classes: classList)
            else { return nil }
            logProbs = all
        }
        if priorWeight != 0 {
            for column in classList.indices {
                var peak = -Float.infinity
                for frame in 0 ..< frames { peak = max(peak, logProbs[frame * classList.count + column]) }
                var sum: Float = 0
                for frame in 0 ..< frames { sum += exp(logProbs[frame * classList.count + column] - peak) }
                let logPrior = peak + log(sum / Float(frames))
                for frame in 0 ..< frames { logProbs[frame * classList.count + column] -= priorWeight * logPrior }
            }
        }
        let blankColumn = classList.count - 1
        self.timer = timer
        self.frames = frames
        self.classes = classList.count
        self.classIndex = classIndex
        self.logProbs = logProbs
        self.wordLabels = wordLabels
        self.blankColumn = blankColumn

        let columns = wordLabels.joined().compactMap { classIndex[$0] }
        guard !columns.isEmpty,
              let path = CohereCTC.forcedAlign(logProbs: logProbs, classes: classList.count, targets: columns, blank: blankColumn)
        else { return nil }
        var spans = CohereCTC.mergeTokens(path, blank: blankColumn).makeIterator()
        var wordFrames: [Range<Int>?] = []
        for labels in wordLabels {
            guard !labels.isEmpty else {
                wordFrames.append(nil)
                continue
            }
            var first: Range<Int>?
            var last: Range<Int>?
            for _ in labels {
                last = spans.next()
                first = first ?? last
            }
            guard let first, let last else { return nil }
            wordFrames.append(first.lowerBound ..< last.upperBound)
        }
        self.wordFrames = wordFrames
    }

    func labels(_ words: Range<Int>) -> [Int] {
        Array(wordLabels[words].joined())
    }

    func labels(of text: String) -> [Int] {
        let words = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        return timer.labeled(words).flatMap(\.labels)
    }

    /// The frames of `words` with `padding` frames on each side, nil when none of them has labels.
    func window(words: Range<Int>, padding: Int) -> Range<Int>? {
        let spans = wordFrames[words].compactMap { $0 }
        guard let first = spans.first, let last = spans.last else { return nil }
        return max(0, first.lowerBound - padding) ..< min(frames, last.upperBound + padding)
    }

    /// The best CTC path's log-probability for `labels` over `range`, nil when it cannot fit.
    func score(labels: [Int], frames range: Range<Int>) -> Double? {
        guard !labels.isEmpty else { return nil }
        let columns = labels.compactMap { classIndex[$0] }
        // A label outside the selected classes (a phrase's rare punctuation) cannot be scored.
        guard columns.count == labels.count else { return nil }
        let rows = Array(logProbs[(range.lowerBound * classes) ..< (range.upperBound * classes)])
        guard let path = CohereCTC.forcedAlign(logProbs: rows, classes: classes, targets: columns, blank: blankColumn) else {
            return nil
        }
        var total = 0.0
        for (frame, column) in path.enumerated() {
            total += Double(rows[frame * classes + column])
        }
        return total
    }
}
