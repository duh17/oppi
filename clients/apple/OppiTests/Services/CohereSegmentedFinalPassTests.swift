import Foundation
import Testing
@testable import Oppi

@Suite("Cohere stretch planner")
struct CohereStretchPlannerTests {
    private static let rate = 16_000

    /// A loud take with silence over `quiet` (seconds).
    private static func samples(seconds: Double, quiet: ClosedRange<Double>) -> [Float] {
        (0 ..< Int(seconds * Double(rate))).map { index in
            let time = Double(index) / Double(rate)
            return quiet.contains(time) ? 0 : 0.3 * sin(Float(index) * 0.2)
        }
    }

    private static func words(_ spans: [(String, Double, Double)]) -> [CohereTimedWord] {
        spans.map { CohereTimedWord(text: $0.0, start: $0.1, end: $0.2) }
    }

    private static func plan(
        _ words: [CohereTimedWord],
        _ audio: [Float],
        session: String? = "en",
        candidates: [String] = ["en", "ja", "zh"]
    ) -> [CohereStretch]? {
        CohereStretchPlanner.plan(words: words, samples: audio, sessionLanguage: session, candidates: candidates)
    }

    @Test func aOneScriptTakeIsNotSplit() {
        let audio = Self.samples(seconds: 8, quiet: 7.9 ... 8)
        let english = Self.words([("We", 0.2, 0.5), ("ship", 0.6, 1.0), ("the", 1.1, 1.3), ("fix", 1.4, 2.0), ("today.", 5.0, 6.0)])
        #expect(Self.plan(english, audio) == nil)
        let chinese = Self.words([("很多人认为它们并非恐龙", 0.2, 3.5), ("因为它们有羽毛", 4.0, 6.0)])
        #expect(Self.plan(chinese, audio) == nil)
    }

    @Test func aMixedTakeSplitsAtTheQuietestPointBetweenItsStretches() throws {
        let audio = Self.samples(seconds: 10, quiet: 5.5 ... 5.6)
        let words = Self.words([
            ("Congress", 0.2, 0.8), ("began", 0.9, 1.4), ("funding", 1.5, 2.2), ("the", 2.3, 2.5), ("initiative.", 2.6, 5.0),
            ("很多人认为它们并非恐龙", 6.0, 9.5),
        ])
        #expect(
            Self.plan(words, audio) == [
                CohereStretch(range: 0 ..< 88_000, language: .decided("en")),
                CohereStretch(range: 88_000 ..< 160_000, language: .candidates(["ja", "zh"])),
            ]
        )
    }

    @Test func kanaOrASingleCandidateDecidesACharacterStretch() throws {
        let audio = Self.samples(seconds: 10, quiet: 5.5 ... 5.6)
        let words = Self.words([
            ("We", 0.2, 0.8), ("went", 0.9, 1.4), ("there", 1.5, 2.2), ("by", 2.3, 2.5), ("train.", 2.6, 5.0),
            ("東京に行きました", 6.0, 9.5),
        ])
        let kana = try #require(Self.plan(words, audio))
        #expect(kana.map(\.language) == [.decided("en"), .decided("ja")])
        // No CJK preferred language: kana falls back to Japanese, never the Latin session.
        let fallbackKana = try #require(
            Self.plan(words, audio, candidates: CohereStretchPlanner.candidates(session: "en", preferred: ["en"]))
        )
        #expect(fallbackKana.map(\.language) == [.decided("en"), .decided("ja")])
        // A Latin stretch in a Japanese session is decoded with the auto language token.
        let japanese = try #require(Self.plan(words, audio, session: "ja", candidates: ["ja", "en"]))
        #expect(japanese.map(\.language) == [.decided(nil), .decided("ja")])
    }

    @Test func characterStretchesNeverIncludeALatinSessionLanguage() throws {
        let audio = Self.samples(seconds: 10, quiet: 5.5 ... 5.6)
        let hanWords = Self.words([
            ("Congress", 0.2, 0.8), ("began", 0.9, 1.4), ("funding", 1.5, 2.2), ("the", 2.3, 2.5), ("initiative.", 2.6, 5.0),
            ("很多人认为它们并非恐龙", 6.0, 9.5),
        ])
        // Han in an en session with preferred [en] falls back to [zh, ja]; Latin keeps en.
        let noCjkPreferred = try #require(
            Self.plan(hanWords, audio, session: "en", candidates: CohereStretchPlanner.candidates(session: "en", preferred: ["en"]))
        )
        #expect(noCjkPreferred.map(\.language) == [.decided("en"), .candidates(["zh", "ja"])])

        // With preferred [en, ja], only [ja] is CJK-capable, so Han is decided without scoring.
        let singleCjkPreferred = try #require(
            Self.plan(hanWords, audio, session: "en", candidates: CohereStretchPlanner.candidates(session: "en", preferred: ["en", "ja"]))
        )
        #expect(singleCjkPreferred.map(\.language) == [.decided("en"), .decided("ja")])

        // Hangul in an en session with preferred [en] or [en, ja] is decided as ko.
        let hangulWords = Self.words([
            ("We", 0.2, 0.8), ("went", 0.9, 1.4), ("there", 1.5, 2.2), ("by", 2.3, 2.5), ("train.", 2.6, 5.0),
            ("안녕하세요반갑습니다", 6.0, 9.5),
        ])
        let fallbackHangul = try #require(
            Self.plan(hangulWords, audio, session: "en", candidates: CohereStretchPlanner.candidates(session: "en", preferred: ["en"]))
        )
        #expect(fallbackHangul.map(\.language) == [.decided("en"), .decided("ko")])
        let hangulWithJapanesePreferred = try #require(
            Self.plan(hangulWords, audio, session: "en", candidates: CohereStretchPlanner.candidates(session: "en", preferred: ["en", "ja"]))
        )
        #expect(hangulWithJapanesePreferred.map(\.language) == [.decided("en"), .decided("ko")])
    }

    @Test func aWordStartingAfterTheLastWordsEndDoesNotCrash() throws {
        let audio = Self.samples(seconds: 10, quiet: 5.5 ... 5.6)
        let words = Self.words([
            ("Congress", 0.2, 0.8), ("began", 0.9, 1.4), ("funding", 1.5, 2.2), ("the", 2.3, 2.5), ("initiative.", 2.6, 5.0),
            ("很多人认为它们并非恐龙", 6.0, 9.5),
            ("stray", 12.0, 1.0),
        ])
        let stretches = try #require(Self.plan(words, audio))
        #expect(stretches.map(\.language) == [.decided("en"), .candidates(["ja", "zh"])])
    }

    @Test func aShortStretchJoinsItsLongerNeighbour() {
        let audio = Self.samples(seconds: 12, quiet: 11.9 ... 12)
        // A loanword inside Chinese, and a two-character reply inside English.
        let loanword = Self.words([("很多人认为它们并非恐龙", 0.2, 4.0), ("ChatGPT", 4.1, 4.6), ("因为它们有羽毛会飞", 4.8, 9.0)])
        #expect(Self.plan(loanword, audio) == nil)
        let reply = Self.words([
            ("we", 0.2, 0.5), ("ship", 0.6, 1.0), ("the", 1.1, 1.3), ("fix", 1.4, 4.0),
            ("好的", 4.2, 4.6),
            ("and", 5.0, 5.4), ("then", 5.5, 6.0), ("we", 6.1, 6.4), ("rest.", 6.5, 9.0),
        ])
        #expect(Self.plan(reply, audio) == nil)
    }

    @Test func candidatesAreTheSupportedCjkSessionAndPreferredLanguagesAtMostThree() {
        #expect(
            CohereStretchPlanner.candidates(
                session: "en",
                preferred: ["en-US", "zh-Hant-TW", "ja-JP", "zh-Hans-CN", "ko-KR"]
            ) == ["ja", "zh", "ko"]
        )
        #expect(CohereStretchPlanner.candidates(session: "en", preferred: ["en-US", "fr-FR"]) == [])
        #expect(CohereStretchPlanner.candidates(session: "en", preferred: ["en", "ja"]) == ["ja"])
        #expect(CohereStretchPlanner.candidates(session: "zh", preferred: ["en-US", "ja-JP"]) == ["zh", "ja"])
    }
}

@Suite("Cohere segmented final pass")
struct CohereSegmentedFinalPassTests {
    private actor Calls {
        var plain: [String?] = []
        var scored: [String] = []
        func record(plain language: String?) { plain.append(language) }
        func record(scored language: String) { scored.append(language) }
    }

    private static let audio = [Float](repeating: 0, count: 20)

    @Test func theModelsScoreDecidesBetweenCandidates() async throws {
        let calls = Calls()
        let result = try await CohereSegmentedFinalPass.transcribe(
            samples: Self.audio,
            stretches: [
                CohereStretch(range: 0 ..< 10, language: .decided("en")),
                CohereStretch(range: 10 ..< 20, language: .candidates(["en", "ja", "zh"])),
            ],
            transcribe: { _, language in
                await calls.record(plain: language)
                return "Congress began funding."
            },
            transcribeScored: { _, language in
                await calls.record(scored: language)
                let scores = ["en": -2.0, "ja": -0.3, "zh": -0.9]
                return CohereScoredTranscript(
                    text: language == "ja" ? "東京に行きました。" : "东京",
                    meanLogProb: scores[language, default: -.infinity]
                )
            }
        )
        #expect(result.text == "Congress began funding. 東京に行きました。")
        #expect(result.languages == ["en", "ja"])
        #expect(result.scoredCount == 1)
        #expect(await calls.plain == ["en"])
        #expect(await calls.scored == ["en", "ja", "zh"])
    }

    @Test func aJapaneseDecodeWithoutKanaIsNotKeptHoweverConfident() async throws {
        let decoded = try await CohereSegmentedFinalPass.decode(
            CohereStretch(range: 0 ..< 20, language: .candidates(["en", "ja", "zh"])),
            samples: Self.audio,
            transcribe: { _, _ in "" },
            transcribeScored: { _, language in
                let decodes = [
                    "en": CohereScoredTranscript(text: "二十九岁的医生", meanLogProb: -0.14),
                    "ja": CohereScoredTranscript(text: "二十九歳的医生", meanLogProb: -0.12),
                    "zh": CohereScoredTranscript(text: "二十九岁的医生", meanLogProb: -0.13),
                ]
                return decodes[language, default: CohereScoredTranscript(text: "", meanLogProb: -.infinity)]
            }
        )
        #expect(decoded == CohereDecodedStretch(text: "二十九岁的医生", language: "zh", scored: true))
    }

    @Test func aDecidedLanguageIsDecodedOnceUnscored() async throws {
        let calls = Calls()
        let decoded = try await CohereSegmentedFinalPass.decode(
            CohereStretch(range: 0 ..< 20, language: .decided(nil)),
            samples: Self.audio,
            transcribe: { _, language in
                await calls.record(plain: language)
                return "and then"
            },
            transcribeScored: { _, language in
                await calls.record(scored: language)
                return CohereScoredTranscript(text: "", meanLogProb: 0)
            }
        )
        #expect(decoded == CohereDecodedStretch(text: "and then", language: nil, scored: false))
        #expect(await calls.plain == [nil])
        #expect(await calls.scored.isEmpty)
    }

    @Test func stretchesJoinWithoutASpaceOnlyBetweenHanOrKana() {
        #expect(CohereSegmentedFinalPass.joined(["你好。", "世界"]) == "你好。世界")
        #expect(CohereSegmentedFinalPass.joined(["Hello.", " 你好", "", "and you?"]) == "Hello. 你好 and you?")
    }
}
