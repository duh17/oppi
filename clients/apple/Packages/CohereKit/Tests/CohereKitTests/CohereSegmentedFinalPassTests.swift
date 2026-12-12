import Foundation
import Testing
@testable import CohereKit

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

        // With preferred [en, ja], pure Han adds zh so Chinese speech is scored, not forced to ja.
        let singleCjkPreferred = try #require(
            Self.plan(hanWords, audio, session: "en", candidates: CohereStretchPlanner.candidates(session: "en", preferred: ["en", "ja"]))
        )
        #expect(singleCjkPreferred.map(\.language) == [.decided("en"), .candidates(["ja", "zh"])])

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
        #expect(
            CohereStretchPlanner.candidates(
                session: nil,
                preferred: ["en-US", "zh-Hant-TW", "ja-JP", "zh-Hans-CN", "ko-KR"]
            ) == ["ja", "zh", "ko"]
        )
        #expect(CohereStretchPlanner.candidates(session: nil, preferred: ["en-US", "fr-FR"]) == [])
        #expect(CohereStretchPlanner.candidates(session: nil, preferred: ["en-US", "zh-Hans-CN"]) == ["zh"])
    }

    @Test func autoSessionDecodesLatinWithAutoAndUsesPreferredOrFallbackForCjkStretches() throws {
        let audio = Self.samples(seconds: 10, quiet: 5.5 ... 5.6)
        let hanWords = Self.words([
            ("Congress", 0.2, 0.8), ("began", 0.9, 1.4), ("funding", 1.5, 2.2), ("the", 2.3, 2.5), ("initiative.", 2.6, 5.0),
            ("很多人认为它们并非恐龙", 6.0, 9.5),
        ])
        // Preferred [en, ja, zh] -> Latin auto, Han scores [ja, zh].
        let preferredBoth = try #require(
            Self.plan(hanWords, audio, session: nil, candidates: CohereStretchPlanner.candidates(session: nil, preferred: ["en-US", "ja-JP", "zh-Hans-CN"]))
        )
        #expect(preferredBoth.map(\.language) == [.decided(nil), .candidates(["ja", "zh"])])

        // Preferred [en, zh] -> Latin auto, Han decided zh without scoring.
        let preferredZh = try #require(
            Self.plan(hanWords, audio, session: nil, candidates: CohereStretchPlanner.candidates(session: nil, preferred: ["en-US", "zh-Hans-CN"]))
        )
        #expect(preferredZh.map(\.language) == [.decided(nil), .decided("zh")])

        // No CJK preferred -> Latin auto, Han falls back to [zh, ja], kana to ja, Hangul to ko.
        let noCjkPreferred = CohereStretchPlanner.candidates(session: nil, preferred: ["en-US"])
        let fallbackHan = try #require(Self.plan(hanWords, audio, session: nil, candidates: noCjkPreferred))
        #expect(fallbackHan.map(\.language) == [.decided(nil), .candidates(["zh", "ja"])])

        let kanaWords = Self.words([
            ("We", 0.2, 0.8), ("went", 0.9, 1.4), ("there", 1.5, 2.2), ("by", 2.3, 2.5), ("train.", 2.6, 5.0),
            ("東京に行きました", 6.0, 9.5),
        ])
        let fallbackKana = try #require(Self.plan(kanaWords, audio, session: nil, candidates: noCjkPreferred))
        #expect(fallbackKana.map(\.language) == [.decided(nil), .decided("ja")])

        let hangulWords = Self.words([
            ("We", 0.2, 0.8), ("went", 0.9, 1.4), ("there", 1.5, 2.2), ("by", 2.3, 2.5), ("train.", 2.6, 5.0),
            ("안녕하세요반갑습니다", 6.0, 9.5),
        ])
        let fallbackHangul = try #require(Self.plan(hangulWords, audio, session: nil, candidates: noCjkPreferred))
        #expect(fallbackHangul.map(\.language) == [.decided(nil), .decided("ko")])

        // Single-stretch takes are not split under session nil -> one auto pass.
        let singleEnglish = Self.words([("We", 0.2, 0.5), ("ship", 0.6, 1.0), ("the", 1.1, 1.3), ("fix", 1.4, 2.0), ("today.", 5.0, 6.0)])
        #expect(Self.plan(singleEnglish, audio, session: nil, candidates: noCjkPreferred) == nil)
        let singleChinese = Self.words([("很多人认为它们并非恐龙", 0.2, 3.5), ("因为它们有羽毛", 4.0, 6.0)])
        #expect(Self.plan(singleChinese, audio, session: nil, candidates: noCjkPreferred) == nil)
    }

    @Test func strayKanaOrHangulScoresCandidatesWhileDecisiveEvidenceShortCircuits() throws {
        let audio = Self.samples(seconds: 10, quiet: 5.5 ... 5.6)
        let englishLead = Self.words([
            ("We", 0.2, 0.8), ("went", 0.9, 1.4), ("there", 1.5, 2.2), ("by", 2.3, 2.5), ("train.", 2.6, 5.0),
        ])

        // 1 stray kana in a 12-char Han stretch (1 < 4, 8.3% < 20%): scored, not forced to ja.
        let strayKana = englishLead + Self.words([("很多人认为它们并非恐龙", 6.0, 9.0), ("や", 9.0, 9.5)])
        #expect(
            try #require(Self.plan(strayKana, audio, session: nil, candidates: ["zh", "ja"])).map(\.language)
                == [.decided(nil), .candidates(["zh", "ja"])]
        )
        #expect(
            try #require(Self.plan(strayKana, audio, session: nil, candidates: [])).map(\.language)
                == [.decided(nil), .candidates(["zh", "ja"])]
        )

        // 4 kana out of 25 CJK chars (16% < 20%): still scored, not forced to ja.
        let lowShareKana = englishLead + Self.words([
            ("很多人认为它们并非恐龙因为它们有羽毛会飞翔", 6.0, 8.5), ("ありがとう", 8.5, 9.5),
        ])
        #expect(
            try #require(Self.plan(lowShareKana, audio, session: nil, candidates: ["zh", "ja"])).map(\.language)
                == [.decided(nil), .candidates(["zh", "ja"])]
        )

        // Real Japanese stretch (5 kana / 8 CJK = 62.5%, >= 4 and >= 20%): short-circuits to ja.
        let realJapanese = englishLead + Self.words([("東京に行きました", 6.0, 9.5)])
        #expect(
            try #require(Self.plan(realJapanese, audio, session: nil, candidates: ["zh", "ja"])).map(\.language)
                == [.decided(nil), .decided("ja")]
        )
        #expect(
            try #require(Self.plan(realJapanese, audio, session: nil, candidates: [])).map(\.language)
                == [.decided(nil), .decided("ja")]
        )

        // 1 stray Hangul in a 12-char Han stretch: adds ko to candidates and scores, never forces ko.
        let strayHangul = englishLead + Self.words([("很多人认为它们并非恐龙", 6.0, 9.0), ("아", 9.0, 9.5)])
        #expect(
            try #require(Self.plan(strayHangul, audio, session: nil, candidates: ["zh", "ja"])).map(\.language)
                == [.decided(nil), .candidates(["zh", "ja", "ko"])]
        )
        #expect(
            try #require(Self.plan(strayHangul, audio, session: nil, candidates: ["zh"])).map(\.language)
                == [.decided(nil), .candidates(["zh", "ko"])]
        )
        #expect(
            try #require(Self.plan(strayHangul, audio, session: nil, candidates: [])).map(\.language)
                == [.decided(nil), .candidates(["zh", "ja", "ko"])]
        )

        // 4 Hangul out of 25 CJK chars (16% < 20%): adds ko and scores, never forces ko.
        let lowShareHangul = englishLead + Self.words([
            ("很多人认为它们并非恐龙因为它们有羽毛会飞翔", 6.0, 8.5), ("안녕하세", 8.5, 9.5),
        ])
        #expect(
            try #require(Self.plan(lowShareHangul, audio, session: nil, candidates: ["zh", "ja"])).map(\.language)
                == [.decided(nil), .candidates(["zh", "ja", "ko"])]
        )

        // Real Korean stretch (10 Hangul / 10 CJK = 100%, >= 4 and >= 20%): short-circuits to ko.
        let realKorean = englishLead + Self.words([("안녕하세요반갑습니다", 6.0, 9.5)])
        #expect(
            try #require(Self.plan(realKorean, audio, session: nil, candidates: ["zh", "ja"])).map(\.language)
                == [.decided(nil), .decided("ko")]
        )
        #expect(
            try #require(Self.plan(realKorean, audio, session: nil, candidates: [])).map(\.language)
                == [.decided(nil), .decided("ko")]
        )
    }

    @Test func strayKanaOrHangulRepeatedAcrossOverlappingLiveWindowsCountsOnceAndIsScored() throws {
        let audio = Self.samples(seconds: 10, quiet: 5.5 ... 5.6)
        let englishLead = Self.words([
            ("We", 0.2, 0.8), ("went", 0.9, 1.4), ("there", 1.5, 2.2), ("by", 2.3, 2.5), ("train.", 2.6, 5.0),
        ])

        // Simulates CohereLanguageSplit.record() appending overlapping 2 s windows: the SAME
        // single stray kana around 8.0..8.4 s appears in 6 overlapping steps (6 raw occurrences,
        // > 4 and > 20% if un-deduped), but only 1 distinct spoken kana -> must score, not decide ja.
        let repeatedStrayKana = englishLead + Self.words([
            ("很多人", 6.0, 7.0), ("认为它们", 7.0, 8.0), ("や", 8.0, 8.4),
            ("认为它们", 7.02, 8.01), ("や", 8.02, 8.42), ("并非恐龙", 8.45, 9.2),
            ("や", 7.98, 8.38), ("并非恐龙", 8.44, 9.22),
            ("や", 8.01, 8.41),
            ("や", 8.00, 8.40),
            ("や", 7.99, 8.39),
        ])
        #expect(
            try #require(Self.plan(repeatedStrayKana, audio, session: nil, candidates: ["zh", "ja"])).map(\.language)
                == [.decided(nil), .candidates(["zh", "ja"])]
        )

        // Same for 1 stray Hangul repeated across 6 overlapping windows -> adds ko and scores, not decided ko.
        let repeatedStrayHangul = englishLead + Self.words([
            ("很多人", 6.0, 7.0), ("认为它们", 7.0, 8.0), ("아", 8.0, 8.4),
            ("认为它们", 7.02, 8.01), ("아", 8.02, 8.42), ("并非恐龙", 8.45, 9.2),
            ("아", 7.98, 8.38), ("并非恐龙", 8.44, 9.22),
            ("아", 8.01, 8.41),
            ("아", 8.00, 8.40),
            ("아", 7.99, 8.39),
        ])
        #expect(
            try #require(Self.plan(repeatedStrayHangul, audio, session: nil, candidates: ["zh", "ja"])).map(\.language)
                == [.decided(nil), .candidates(["zh", "ja", "ko"])]
        )

        // Real Japanese re-timed across overlapping windows with cut-off edge words (early window
        // starts with cut-off Han "東" before later windows emit the full kana phrase): longer
        // overlapping timings replace the cut-off edge words, so decisive kana still decides ja.
        let overlappingRealJapanese = englishLead + Self.words([
            ("東", 6.0, 6.5), ("京", 6.5, 7.0),
            ("東京に", 6.0, 7.4), ("行", 7.4, 7.8),
            ("行きました", 7.4, 9.2), ("よ", 9.2, 9.5),
            ("行きました", 7.42, 9.18),
        ])
        #expect(
            try #require(Self.plan(overlappingRealJapanese, audio, session: nil, candidates: ["zh", "ja"])).map(\.language)
                == [.decided(nil), .decided("ja")]
        )
        #expect(
            try #require(Self.plan(overlappingRealJapanese, audio, session: nil, candidates: ["zh"])).map(\.language)
                == [.decided(nil), .decided("ja")]
        )
    }

    @Test func singleCjkPreferredDeviceDoesNotForceTheOtherCjkLanguage() throws {
        let audio = Self.samples(seconds: 10, quiet: 5.5 ... 5.6)
        let englishLead = Self.words([
            ("We", 0.2, 0.8), ("went", 0.9, 1.4), ("there", 1.5, 2.2), ("by", 2.3, 2.5), ("train.", 2.6, 5.0),
        ])
        let chineseWords = englishLead + Self.words([("很多人认为它们并非恐龙", 6.0, 9.5)])
        let japaneseWords = englishLead + Self.words([("東京に行きました", 6.0, 9.5)])
        let hanWithStrayKana = englishLead + Self.words([("很多人认为它们并非恐龙", 6.0, 9.0), ("や", 9.0, 9.5)])

        // [en, zh] device: real Japanese appends ja and short-circuits to ja (not forced to zh);
        // stray kana appends ja and scores [zh, ja]; pure Chinese stays decided zh.
        let zhOnly = CohereStretchPlanner.candidates(session: nil, preferred: ["en-US", "zh-Hans-CN"])
        #expect(try #require(Self.plan(japaneseWords, audio, session: nil, candidates: zhOnly)).map(\.language) == [.decided(nil), .decided("ja")])
        #expect(try #require(Self.plan(hanWithStrayKana, audio, session: nil, candidates: zhOnly)).map(\.language) == [.decided(nil), .candidates(["zh", "ja"])])
        #expect(try #require(Self.plan(chineseWords, audio, session: nil, candidates: zhOnly)).map(\.language) == [.decided(nil), .decided("zh")])

        // Mirror — [en, ja] device: Chinese speech (pure Han, no kana) appends zh and is scored [ja, zh]
        // rather than forced to ja; real Japanese still short-circuits to ja.
        let jaOnly = CohereStretchPlanner.candidates(session: nil, preferred: ["en-US", "ja-JP"])
        #expect(try #require(Self.plan(chineseWords, audio, session: nil, candidates: jaOnly)).map(\.language) == [.decided(nil), .candidates(["ja", "zh"])])
        #expect(try #require(Self.plan(japaneseWords, audio, session: nil, candidates: jaOnly)).map(\.language) == [.decided(nil), .decided("ja")])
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
