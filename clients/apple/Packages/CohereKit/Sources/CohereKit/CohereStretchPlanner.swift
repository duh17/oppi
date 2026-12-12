// Cohere Transcribe 2 — where a take changes language, and what each stretch may be.
//
// One greedy decode keeps writing the language it started in: over a take that mixes
// English and Chinese it drops the Chinese. Live text decodes 2 s windows, and the words
// each live step timed show where the script changes. Every 100 ms of the take takes the
// script most of the words within 1.5 s of it were written in; runs of one script at
// least 3 s long are the take's stretches of Latin-script words and of Han, kana or
// Hangul characters, cut at the quietest point between them.
//
// Each stretch gets its language, or the candidates to decide it between:
//
// - a word stretch: the session language (auto in a Chinese, Japanese or Korean
//   session, where its words are most likely another language);
// - a character stretch: Korean when it holds decisive Hangul (>= 4 distinct Hangul
//   characters and >= 20% of its distinct CJK characters) without decisive kana, Japanese
//   when it holds decisive kana without decisive Hangul and Japanese is a candidate, the
//   only candidate when there is one, otherwise the CJK-capable candidates among the session
//   language and the device's preferred languages (never a Latin-script session language,
//   adding ja when kana appeared, ko when Hangul appeared, and zh when non-decisive Han
//   appeared), falling back to zh/ja for Han (plus ko if Hangul appeared), ko for decisive
//   Hangul, and ja for decisive kana when none are configured. Script alone cannot tell
//   Japanese from Chinese: live text can write Japanese speech in Han characters with no
//   kana, and a stray kana or Hangul character in noisy Chinese must not skip scoring.
//
// Pure: timed words and audio in, stretches out. `CohereSegmentedFinalPass` decodes
// and joins them.

import Foundation

/// One stretch of a take: its samples, and its language or the candidates for it.
public struct CohereStretch: Sendable, Equatable {
    public enum Language: Sendable, Equatable {
        /// Decode with this language; nil is the auto language token.
        case decided(String?)
        /// Decode with each and keep the one the model scores higher.
        case candidates([String])
    }

    public let range: Range<Int>
    public let language: Language

    public init(range: Range<Int>, language: Language) {
        self.range = range
        self.language = language
    }
}

public enum CohereStretchPlanner {
    /// A run of one script shorter than this is not a stretch: the take there is left to
    /// the stretches around it, and the cut between them falls in it.
    static let minimumStretchSeconds = 3.0
    /// Each frame of the take takes the script of most words over the frames this close.
    static let frameSeconds = 0.1
    static let voteReachSeconds = 1.5
    /// A cut is searched for at least this wide around the boundary between two stretches.
    static let minimumCutGapSeconds = 0.2
    static let maximumCandidates = 3
    /// Live text in these languages is written in characters: its Latin words are most
    /// likely another language, decoded with the auto language token.
    static let characterSessionLanguages: Set<String> = ["ja", "ko", "zh"]
    /// Frame over which the quietest cut point is measured.
    static let quietFrameSamples = 160
    /// Minimum distinct kana or Hangul characters in a character stretch to decide Japanese or
    /// Korean without model scoring, set from the auto-language gate measurement.
    static let minimumDecisiveScriptCharacters = 4
    /// Minimum share (1 / 5 = 20%) of a stretch's distinct CJK characters that must be kana or
    /// Hangul to decide Japanese or Korean without scoring.
    static let minimumDecisiveScriptDenominator = 5

    /// The CJK-capable languages a character stretch may be: the session language, then the
    /// device's preferred languages the model supports in Han, kana or Hangul, without
    /// repeats, at most three.
    public static func candidates(session: String?, preferred: [String]) -> [String] {
        var languages: [String] = []
        let raw = [session].compactMap(\.self) + preferred
        for language in raw.compactMap(CohereTokenizer.promptLanguage)
        where characterSessionLanguages.contains(language)
            && !languages.contains(language)
            && languages.count < maximumCandidates {
            languages.append(language)
        }
        return languages
    }

    /// The take's stretches from the words live steps timed (session-clock seconds from the
    /// take's first sample; successive windows time the same speech again), or nil when the
    /// take is one stretch.
    public static func plan(
        words: [CohereTimedWord],
        samples: [Float],
        sessionLanguage: String?,
        candidates: [String],
        sampleRate: Int = CohereAudioFrontEnd.sampleRate
    ) -> [CohereStretch]? {
        let runs = stretches(runs(words))
        guard runs.count > 1 else { return nil }
        var cuts: [Int] = []
        for index in 1 ..< runs.count {
            // Between one stretch's last frame and the next one's first, widened when the
            // two touch.
            let end = runs[index - 1].end
            let start = runs[index].start
            let middle = (end + start) / 2
            let half = max(abs(start - end), minimumCutGapSeconds) / 2
            let gap = Int(((middle - half) * Double(sampleRate)).rounded()) ..< Int(((middle + half) * Double(sampleRate)).rounded())
            cuts.append(quietestPoint(in: gap, of: samples, after: cuts.last ?? 0))
        }
        let bounds = [0] + cuts + [samples.count]
        let counted = withScriptCounts(runs, bounds: bounds, words: words, sampleRate: sampleRate)
        return counted.indices.map { index in
            CohereStretch(
                range: bounds[index] ..< bounds[index + 1],
                language: language(of: counted[index], session: sessionLanguage, candidates: candidates)
            )
        }
    }

    private static func language(of run: Run, session: String?, candidates: [String]) -> CohereStretch.Language {
        if !run.characters {
            return .decided(session.flatMap { characterSessionLanguages.contains($0) ? nil : $0 })
        }
        if run.hasDecisiveHangul, !run.hasDecisiveKana { return .decided("ko") }
        var pool: [String] = []
        for candidate in candidates
        where characterSessionLanguages.contains(candidate)
            && !pool.contains(candidate)
            && pool.count < maximumCandidates {
            pool.append(candidate)
        }
        if pool.isEmpty {
            pool = fallbackCandidates(for: run)
        } else {
            if run.kanaCount > 0, !pool.contains("ja"), pool.count < maximumCandidates {
                pool.append("ja")
            }
            if run.hangulCount > 0, !pool.contains("ko"), pool.count < maximumCandidates {
                pool.append("ko")
            }
            if run.hanCount > 0, !run.hasDecisiveKana, !run.hasDecisiveHangul,
               !pool.contains("zh"), pool.count < maximumCandidates {
                pool.append("zh")
            }
        }
        if run.hasDecisiveKana, !run.hasDecisiveHangul, pool.contains("ja") { return .decided("ja") }
        return pool.count < 2 ? .decided(pool.first) : .candidates(pool)
    }

    private static func fallbackCandidates(for run: Run) -> [String] {
        switch (run.hasDecisiveKana, run.hasDecisiveHangul) {
        case (true, true): ["ja", "ko"]
        case (true, false): ["ja"]
        case (false, true): ["ko"]
        case (false, false): run.hangulCount > 0 ? ["zh", "ja", "ko"] : ["zh", "ja"]
        }
    }

    /// Counts distinct Han/kana/Hangul characters from `words` falling within each character
    /// stretch's audio bounds, deduplicating overlapping time spans from repeated live windows
    /// so one spoken character seen across multiple steps is counted once. When a later window
    /// produces a longer timing overlapping an earlier cut-off edge word, the longer timing
    /// replaces the overlapping earlier entries.
    private static func withScriptCounts(
        _ runs: [Run],
        bounds: [Int],
        words: [CohereTimedWord],
        sampleRate: Int
    ) -> [Run] {
        struct CountedWord {
            let span: Range<Double>
            let cjk: Int
            let kana: Int
            let hangul: Int
            var duration: Double { span.upperBound - span.lowerBound }
        }

        var entries = [[CountedWord]](repeating: [], count: runs.count)
        let rate = Double(sampleRate)
        for word in words {
            var cjk = 0
            var kana = 0
            var hangul = 0
            for character in word.text where character.isLetter && CohereTextAgreement.isCharacterScript(character) {
                cjk += 1
                if CohereTextAgreement.isKana(character) { kana += 1 }
                if CohereTextAgreement.isHangul(character) { hangul += 1 }
            }
            guard cjk > 0 else { continue }
            let wordEnd = max(word.start, word.end)
            let midpoint = (word.start + wordEnd) / 2
            guard let index = runs.indices.first(where: { index in
                guard runs[index].characters else { return false }
                let lower = Double(bounds[index]) / rate
                let upper = Double(bounds[index + 1]) / rate
                let isLast = index == runs.count - 1
                return midpoint >= lower && (midpoint < upper || (isLast && midpoint <= upper))
            }) else { continue }

            let span = word.start ..< max(wordEnd, word.start + 0.001)
            let candidate = CountedWord(span: span, cjk: cjk, kana: kana, hangul: hangul)
            let overlappingIndices = entries[index].indices.filter { existingIndex in
                let existing = entries[index][existingIndex].span
                return existing.lowerBound < span.upperBound && span.lowerBound < existing.upperBound
            }
            if overlappingIndices.isEmpty {
                entries[index].append(candidate)
            } else {
                let coveredDuration = overlappingIndices.reduce(0.0) { $0 + entries[index][$1].duration }
                let coveredCjk = overlappingIndices.reduce(0) { $0 + entries[index][$1].cjk }
                let shouldReplace = candidate.duration > coveredDuration
                    || (candidate.duration == coveredDuration && candidate.cjk > coveredCjk)
                if shouldReplace {
                    for existingIndex in overlappingIndices.reversed() {
                        entries[index].remove(at: existingIndex)
                    }
                    entries[index].append(candidate)
                }
            }
        }

        var counted = runs
        for index in counted.indices {
            for entry in entries[index] {
                counted[index].characterCount += entry.cjk
                counted[index].kanaCount += entry.kana
                counted[index].hangulCount += entry.hangul
            }
        }
        return counted
    }

    // MARK: - Runs

    private struct Run {
        var characters: Bool
        var start: Double
        var end: Double
        var characterCount = 0
        var kanaCount = 0
        var hangulCount = 0

        var hanCount: Int {
            max(0, characterCount - kanaCount - hangulCount)
        }

        var hasDecisiveKana: Bool {
            kanaCount >= CohereStretchPlanner.minimumDecisiveScriptCharacters
                && kanaCount * CohereStretchPlanner.minimumDecisiveScriptDenominator >= characterCount
        }

        var hasDecisiveHangul: Bool {
            hangulCount >= CohereStretchPlanner.minimumDecisiveScriptCharacters
                && hangulCount * CohereStretchPlanner.minimumDecisiveScriptDenominator >= characterCount
        }
    }

    /// Runs of frames in one script. Each word votes for its script (that of most of its
    /// letters) on the frames it covers; a frame takes the script with most votes within
    /// `voteReachSeconds`, and one with none or a tie ends a run.
    private static func runs(_ words: [CohereTimedWord]) -> [Run] {
        guard let last = words.map(\.end).max(), last > 0 else { return [] }
        let frames = Int((last / frameSeconds).rounded(.up))
        var characterVotes = [Int](repeating: 0, count: frames)
        var wordVotes = [Int](repeating: 0, count: frames)
        for word in words {
            var characters = 0
            var others = 0
            for character in word.text where character.isLetter {
                if CohereTextAgreement.isCharacterScript(character) {
                    characters += 1
                } else {
                    others += 1
                }
            }
            guard characters + others > 0 else { continue }
            let first = min(frames, max(0, Int((word.start / frameSeconds).rounded(.down))))
            let end = min(frames, max(first + 1, Int((word.end / frameSeconds).rounded(.up))))
            for frame in first ..< end {
                if characters > others {
                    characterVotes[frame] += 1
                } else {
                    wordVotes[frame] += 1
                }
            }
        }
        let reach = Int((voteReachSeconds / frameSeconds).rounded())
        let characterTotals = runningTotals(characterVotes)
        let wordTotals = runningTotals(wordVotes)
        var runs: [Run] = []
        var previousFrame = -2
        for frame in 0 ..< frames {
            let lower = max(0, frame - reach)
            let upper = min(frames, frame + reach + 1)
            let characterCount = characterTotals[upper] - characterTotals[lower]
            let wordCount = wordTotals[upper] - wordTotals[lower]
            guard characterCount != wordCount else { continue }
            let characters = characterCount > wordCount
            let start = Double(frame) * frameSeconds
            if var run = runs.last, run.characters == characters, previousFrame == frame - 1 {
                run.end = start + frameSeconds
                runs[runs.count - 1] = run
            } else {
                runs.append(Run(
                    characters: characters,
                    start: start,
                    end: start + frameSeconds
                ))
            }
            previousFrame = frame
        }
        return runs
    }

    private static func runningTotals(_ votes: [Int]) -> [Int] {
        var totals = [0]
        totals.reserveCapacity(votes.count + 1)
        for vote in votes { totals.append(totals[totals.count - 1] + vote) }
        return totals
    }

    /// The runs at least `minimumStretchSeconds` long, with runs of one script that only
    /// shorter ones or no votes separate joined into one stretch.
    private static func stretches(_ runs: [Run]) -> [Run] {
        var stretches: [Run] = []
        for run in runs where run.end - run.start >= minimumStretchSeconds {
            if var last = stretches.last, last.characters == run.characters {
                last.end = run.end
                stretches[stretches.count - 1] = last
            } else {
                stretches.append(run)
            }
        }
        return stretches
    }

    /// The start of the quietest frame between two stretches' words, never before the
    /// previous cut; the gap's middle when it is shorter than a frame.
    static func quietestPoint(in gap: Range<Int>, of samples: [Float], after previous: Int) -> Int {
        let lower = min(max(gap.lowerBound, previous + 1), samples.count - 1)
        let upper = min(max(gap.upperBound, lower), samples.count - 1)
        guard upper - lower >= quietFrameSamples else { return (lower + upper) / 2 }
        var best = lower
        var bestEnergy = Float.infinity
        var start = lower
        while start + quietFrameSamples <= upper {
            var energy: Float = 0
            for sample in samples[start ..< start + quietFrameSamples] { energy += sample * sample }
            if energy < bestEnergy {
                bestEnergy = energy
                best = start
            }
            start += quietFrameSamples
        }
        return best
    }
}
