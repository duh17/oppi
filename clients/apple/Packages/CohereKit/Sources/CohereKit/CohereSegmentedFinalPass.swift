// Cohere Transcribe 2 — decode a take's language stretches and join them.
//
// `CohereStretchPlanner` says where a take changes language and what each stretch may
// be. Here each stretch is decoded on its own (`decode`), with its language, or with
// every candidate keeping the decode the model scores higher: the mean log-probability
// of the tokens it chose. A Japanese decode writes kana, so one without any is not
// kept, however confident. `joined` puts the texts back in order, and `transcribe`
// composes the two over a take.

import Foundation

/// A transcript and how confident the model was in it: the mean log-probability of the
/// tokens it chose, end-of-text included.
public struct CohereScoredTranscript: Sendable, Equatable {
    public let text: String
    public let meanLogProb: Double

    public init(text: String, meanLogProb: Double) {
        self.text = text
        self.meanLogProb = meanLogProb
    }
}

/// One stretch's text, the language it was decoded with (nil for auto), and whether the
/// model's score chose that language.
public struct CohereDecodedStretch: Sendable, Equatable {
    public let text: String
    public let language: String?
    public let scored: Bool
}

/// The joined final text, each stretch's language code in order (`auto` for none), and
/// how many stretches the model's score decided.
public struct CohereSegmentedTranscript: Sendable, Equatable {
    public let text: String
    public let languages: [String]
    public let scoredCount: Int
}

public enum CohereSegmentedFinalPass {
    /// Decodes one stretch: once with its language, or once per candidate.
    public static func decode(
        _ stretch: CohereStretch,
        samples: [Float],
        transcribe: @Sendable ([Float], String?) async throws -> String,
        transcribeScored: @Sendable ([Float], String) async throws -> CohereScoredTranscript
    ) async throws -> CohereDecodedStretch {
        let audio = Array(samples[stretch.range])
        switch stretch.language {
        case .decided(let language):
            try Task.checkCancellation()
            return CohereDecodedStretch(text: try await transcribe(audio, language), language: language, scored: false)
        case .candidates(let candidates):
            var best: (language: String, transcript: CohereScoredTranscript)?
            for candidate in candidates {
                try Task.checkCancellation()
                let scored = try await transcribeScored(audio, candidate)
                // Japanese is written with kana: a Japanese decode without any is Chinese
                // speech in Japanese characters, however confident.
                if candidate == "ja", !scored.text.contains(where: { $0.isLetter && CohereTextAgreement.isKana($0) }) {
                    continue
                }
                if best.map({ scored.meanLogProb > $0.transcript.meanLogProb }) ?? true {
                    best = (candidate, scored)
                }
            }
            return CohereDecodedStretch(text: best?.transcript.text ?? "", language: best?.language, scored: true)
        }
    }

    /// Decodes each stretch in order and joins their texts, notifying `onStretch` after each
    /// stretch finishes.
    public static func transcribe(
        samples: [Float],
        stretches: [CohereStretch],
        transcribe: @Sendable ([Float], String?) async throws -> String,
        transcribeScored: @Sendable ([Float], String) async throws -> CohereScoredTranscript,
        onStretch: (@Sendable (Int, CohereDecodedStretch) async -> Void)? = nil
    ) async throws -> CohereSegmentedTranscript {
        var decoded: [CohereDecodedStretch] = []
        decoded.reserveCapacity(stretches.count)
        for (index, stretch) in stretches.enumerated() {
            try Task.checkCancellation()
            let stretchResult = try await decode(
                stretch,
                samples: samples,
                transcribe: transcribe,
                transcribeScored: transcribeScored
            )
            try Task.checkCancellation()
            decoded.append(stretchResult)
            await onStretch?(index, stretchResult)
        }
        return CohereSegmentedTranscript(
            text: joined(decoded.map(\.text)),
            languages: decoded.map { $0.language ?? "auto" },
            scoredCount: decoded.count(where: \.scored)
        )
    }

    /// The stretches' texts in order: no space between Han or kana on both sides, one
    /// space otherwise.
    public static func joined(_ texts: [String]) -> String {
        var result = ""
        for text in texts.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !text.isEmpty {
            if let last = result.last(where: \.isLetter), let first = text.first(where: \.isLetter),
               CohereTextAgreement.isCharacterScript(last), CohereTextAgreement.isCharacterScript(first) {
                result += text
            } else {
                result += result.isEmpty ? text : " " + text
            }
        }
        return result
    }
}
