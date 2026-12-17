import CohereKit
import Foundation

/// A take's split by language for its final pass: the words live steps timed, whether live
/// decoding skipped audio, and the CJK-capable languages a Han, kana or Hangul stretch may
/// be (among the device's preferred ones). At stop it composes the plan
/// (`CohereStretchPlanner`, always with `sessionLanguage: nil` for auto detection) with the
/// per-stretch decode and the join (`CohereSegmentedFinalPass`).
@MainActor
final class CohereLanguageSplit {
    /// Placeholder language code for a candidate stretch whose scoring has not finished.
    static let pendingLanguage = "pending"

    /// The CJK-capable languages the take may be in; live steps write no other CJK script.
    let candidates: [String]
    private var timedWords: [CohereTimedWord] = []
    private var skippedAudio = false
    /// The stretches' metadata, when the final pass split the take (never the transcript text).
    private(set) var result: CohereTakeMetrics.FinalSplit?

    init(preferredLanguages: [String]) {
        self.candidates = CohereStretchPlanner.candidates(session: nil, preferred: preferredLanguages)
    }

    func record(_ step: CohereLiveStepResult) {
        timedWords += step.timedWords
    }

    /// Live decoding took in audio without stepping (the app was inactive): its words miss
    /// part of the take.
    func recordSkippedAudio() {
        skippedAudio = true
    }

    /// The final text decoded per language stretch when live decoding heard the whole take
    /// and saw a script change, or one whole-take auto pass otherwise. `bias` steers every
    /// decode of the pass toward the take's dictionary phrases.
    func transcribe(
        samples: [Float],
        liveHeardTake: Bool,
        engine: any CohereTranscribing,
        mode: String,
        bias: CohereBias?
    ) async throws -> String {
        guard liveHeardTake, !skippedAudio,
              let stretches = CohereStretchPlanner.plan(
                  words: timedWords,
                  samples: samples,
                  sessionLanguage: nil,
                  candidates: candidates
              )
        else {
            return try await engine.transcribe(samples: samples, language: nil, mode: mode, suppressing: [], bias: bias)
        }
        self.result = CohereTakeMetrics.FinalSplit(
            languages: stretches.map(Self.plannedLanguage(for:)),
            scoredCount: 0
        )
        let result = try await CohereSegmentedFinalPass.transcribe(
            samples: samples,
            stretches: stretches,
            transcribe: { try await engine.transcribe(samples: $0, language: $1, mode: mode, suppressing: [], bias: bias) },
            transcribeScored: { try await engine.transcribeScored(samples: $0, language: $1, mode: mode, bias: bias) },
            onStretch: { @MainActor index, decoded in
                self.recordDecoded(decoded, at: index)
            }
        )
        self.result = CohereTakeMetrics.FinalSplit(
            languages: result.languages,
            scoredCount: result.scoredCount
        )
        return result.text
    }

    private func recordDecoded(_ decoded: CohereDecodedStretch, at index: Int) {
        guard !Task.isCancelled, var languages = result?.languages, languages.indices.contains(index) else { return }
        languages[index] = decoded.language ?? "auto"
        let scoredCount = (result?.scoredCount ?? 0) + (decoded.scored ? 1 : 0)
        result = CohereTakeMetrics.FinalSplit(languages: languages, scoredCount: scoredCount)
    }

    private static func plannedLanguage(for stretch: CohereStretch) -> String {
        switch stretch.language {
        case .decided(let language): language ?? "auto"
        case .candidates: pendingLanguage
        }
    }
}
