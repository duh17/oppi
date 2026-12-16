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
    private(set) var result: VoiceSessionLiveMetrics.FinalSplit?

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
    /// and saw a script change, or one whole-take auto pass otherwise. The whole-take pass
    /// corrects its text with `dictionary` (`CohereDictionaryCorrector`, the default
    /// conservative setting); a take split by language keeps its stretches' plain text.
    func transcribe(
        samples: [Float],
        liveHeardTake: Bool,
        engine: any CohereTranscribing,
        mode: String,
        dictionary: [String] = [],
        speechRMSThreshold: Float = CohereLiveConfig.defaultSpeechRMSThreshold
    ) async throws -> String {
        guard liveHeardTake, !skippedAudio,
              let stretches = CohereStretchPlanner.plan(
                  words: timedWords,
                  samples: samples,
                  sessionLanguage: nil,
                  candidates: candidates
              )
        else {
            guard !dictionary.isEmpty else {
                return try await engine.transcribe(samples: samples, language: nil, mode: mode)
            }
            let corrector = CohereDictionaryCorrector(
                phrases: dictionary, timer: engine.liveWordTimer as? CohereWordTimer
            )
            return try await corrector.finalPass(
                engine: engine,
                samples: samples,
                language: nil,
                mode: mode,
                speechRMSThreshold: speechRMSThreshold,
                knownWords: { await DictationKnownWords.known($0, in: $1) }
            ).text
        }
        self.result = VoiceSessionLiveMetrics.FinalSplit(
            languages: stretches.map(Self.plannedLanguage(for:)),
            scoredCount: 0
        )
        let result = try await CohereSegmentedFinalPass.transcribe(
            samples: samples,
            stretches: stretches,
            transcribe: { try await engine.transcribe(samples: $0, language: $1, mode: mode) },
            transcribeScored: { try await engine.transcribeScored(samples: $0, language: $1, mode: mode) },
            onStretch: { @MainActor index, decoded in
                self.recordDecoded(decoded, at: index)
            }
        )
        self.result = VoiceSessionLiveMetrics.FinalSplit(
            languages: result.languages,
            scoredCount: result.scoredCount
        )
        return result.text
    }

    private func recordDecoded(_ decoded: CohereDecodedStretch, at index: Int) {
        guard !Task.isCancelled, var languages = result?.languages, languages.indices.contains(index) else { return }
        languages[index] = decoded.language ?? "auto"
        let scoredCount = (result?.scoredCount ?? 0) + (decoded.scored ? 1 : 0)
        result = VoiceSessionLiveMetrics.FinalSplit(languages: languages, scoredCount: scoredCount)
    }

    private static func plannedLanguage(for stretch: CohereStretch) -> String {
        switch stretch.language {
        case .decided(let language): language ?? "auto"
        case .candidates: pendingLanguage
        }
    }
}
