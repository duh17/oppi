import Foundation
import os
import Testing
@testable import CohereKit

// MARK: - Test Doubles

private actor FakeLiveEngine: CohereLiveEngine {
    struct WindowCall: Sendable {
        let sampleCount: Int
        let language: String?
        let mode: String
        let maxNewTokens: Int?
        let captureActivations: Bool
        let scoring: Bool
        let suppressing: CohereSuppressedScripts
        let firstSample: Float?
    }

    var windowHandler: @Sendable (Int, [Float]) async throws -> CohereWindowResult
    var batchResult: Result<String, Error>
    var batchHandler: (@Sendable (Int, [Float]) async throws -> String)?
    private(set) var windowCalls: [WindowCall] = []
    private(set) var batchCalls: [(sampleCount: Int, language: String?, mode: String, suppressing: CohereSuppressedScripts)] = []

    init(
        batchResult: Result<String, Error> = .success("final batch text"),
        batchHandler: (@Sendable (Int, [Float]) async throws -> String)? = nil,
        windowHandler: @escaping @Sendable (Int, [Float]) async throws -> CohereWindowResult
    ) {
        self.batchResult = batchResult
        self.batchHandler = batchHandler
        self.windowHandler = windowHandler
    }

    func transcribe(
        samples: [Float],
        language: String?,
        mode: String,
        suppressing: CohereSuppressedScripts
    ) async throws -> String {
        let index = batchCalls.count
        batchCalls.append((samples.count, language, mode, suppressing))
        if let batchHandler { return try await batchHandler(index, samples) }
        return try batchResult.get()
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
        let index = windowCalls.count
        windowCalls.append(
            WindowCall(
                sampleCount: samples.count,
                language: language,
                mode: mode,
                maxNewTokens: maxNewTokens,
                captureActivations: captureActivations,
                scoring: scoring,
                suppressing: suppressing,
                firstSample: samples.first
            )
        )
        var result = try await windowHandler(index, samples)
        // As the engine: an unscored decode carries no token log-probabilities.
        if !scoring { result.tokenLogProbs = [] }
        return result
    }
}

private struct FakeWordTimer: CohereLiveWordTiming {
    let timeHandler: @Sendable (CohereWordTargets, CohereWindowActivations) -> CohereWordTimingResult
    var ctcBlankHandler: (@Sendable (String) -> CohereCTCBlankShare?)?

    init(
        ctcBlankHandler: (@Sendable (String) -> CohereCTCBlankShare?)? = nil,
        timeHandler: @escaping @Sendable (CohereWordTargets, CohereWindowActivations) -> CohereWordTimingResult
    ) {
        self.timeHandler = timeHandler
        self.ctcBlankHandler = ctcBlankHandler
    }

    func targets(
        _ text: String,
        language: String?,
        endingAt count: (String) -> Int
    ) -> (targets: CohereWordTargets, ends: [Int]) {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var targets: CohereWordTargets = []
        var ends: [Int] = []
        var running = 0
        for (idx, word) in words.enumerated() {
            let c = count(word)
            running += c
            targets.append((word: word, labels: c > 0 ? [idx + 1] : []))
            ends.append(running)
        }
        return (targets, ends)
    }

    func time(_ targets: CohereWordTargets, window: CohereWindowActivations) -> CohereWordTimingResult {
        timeHandler(targets, window)
    }

    func ctcBlankShare(
        text: String,
        language: String?,
        window: CohereWindowActivations?
    ) -> CohereCTCBlankShare? {
        ctcBlankHandler?(text)
    }
}

/// A deterministic 36 ms speech scorer: a frame carrying any audible sample is speech.
private final class ToneVoiceActivity: CohereLiveVoiceActivity, @unchecked Sendable {
    func reset() {}

    private let audible: Float

    init(audible: Float = 0.01) {
        self.audible = audible
    }

    func probability(for frame: [Float]) throws -> Float {
        frame.contains { abs($0) > audible } ? 1 : 0
    }
}

/// A scorer whose every prediction fails.
private final class FailingVoiceActivity: CohereLiveVoiceActivity, @unchecked Sendable {
    func reset() {}

    func probability(for frame: [Float]) throws -> Float {
        throw CohereSileroVADError.inferenceFailed
    }
}

/// Silero's measured lag in a stub: once a stream has heard speech and then silence, it
/// scores every later frame as silence until it is reset.
private final class LaggingVoiceActivity: CohereLiveVoiceActivity, @unchecked Sendable {
    private var heardSpeech = false
    private var lagging = false

    func reset() {
        heardSpeech = false
        lagging = false
    }

    func probability(for frame: [Float]) throws -> Float {
        guard frame.contains(where: { abs($0) > 0.01 }) else {
            if heardSpeech { lagging = true }
            return 0
        }
        heardSpeech = true
        return lagging ? 0 : 1
    }
}

/// Holds a batch decode until the test has queued resume audio behind it.
private actor PausePassGate {
    private var started = false
    private var opened = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        started = true
        startWaiters.forEach { $0.resume() }
        startWaiters = []
        guard !opened else { return }
        await withCheckedContinuation { openWaiters.append($0) }
    }

    func open() {
        opened = true
        openWaiters.forEach { $0.resume() }
        openWaiters = []
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }
}

private func makeToneSamples(count: Int, amplitude: Float) -> [Float] {
    guard count > 0 else { return [] }
    return (0 ..< count).map { i in
        amplitude * sin(2 * Float.pi * 440 * Float(i) / Float(CohereAudioFrontEnd.sampleRate))
    }
}

private struct PausePassFailure: Error {}

// MARK: - Silero VAD resource

@Suite("Cohere Silero VAD")
struct CohereSileroVADTests {
    @Test("The bundled model loads and scores a silent frame as non-speech")
    func bundledModelLoads() throws {
        let vad = try CohereSileroVAD().makeStream()
        let probability = try vad.probability(
            for: [Float](repeating: 0, count: CohereSileroVAD.frameSamples)
        )
        #expect(probability >= 0 && probability < 0.5)
    }
}

// MARK: - Suppressed scripts

@Suite("Cohere suppressed scripts")
struct CohereSuppressedScriptsTests {
    @Test("A take's CJK languages allow their own scripts; none configured allows every script")
    func allowedLanguagesPickTheScripts() {
        #expect(CohereSuppressedScripts(allowing: []) == [])
        #expect(CohereSuppressedScripts(allowing: ["zh"]) == [.kana, .hangul])
        #expect(CohereSuppressedScripts(allowing: ["zh", "ja"]) == [.hangul])
        #expect(CohereSuppressedScripts(allowing: ["ko"]) == [.kana])
        #expect(CohereSuppressedScripts(allowing: ["zh", "ja", "ko"]) == [])
    }

    @Test("Kana and Hangul tokens are suppressed; Han, Latin and byte-fallback tokens are not")
    func tokensByScript() {
        let scripts: CohereSuppressedScripts = [.kana, .hangul]
        #expect(scripts.suppresses("です"))
        #expect(scripts.suppresses("▁カ"))
        #expect(scripts.suppresses("한국"))
        #expect(!scripts.suppresses("中文"))
        #expect(!scripts.suppresses("▁hello"))
        #expect(!scripts.suppresses("<0xE3>"))
        #expect(!CohereSuppressedScripts.hangul.suppresses("です"))
    }
}

// MARK: - 1. CohereTextAgreement (ported Yuwp behavior)

@Suite("Cohere text agreement")
struct CohereTextAgreementTests {
    @Test func commitsAnAgreedPrefixAndHoldsTheNewestWord() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        #expect(agreement.apply("And").isEmpty)
        #expect(agreement.apply("And so").isEmpty)
        #expect(agreement.apply("And so my") == "And")
        #expect(agreement.apply("And so my fellow") == "so")
        #expect(agreement.committedText == "And so")
        #expect(agreement.activeTail == "my fellow")
    }

    @Test func anchorsOnTheLastRunOfCommittedText() {
        #expect(
            CohereTextAgreement.anchor(
                committed: ["one", "two"],
                hypothesis: ["one", "two", "three", "one", "two", "four"]
            ) == 5
        )
        var agreement = CohereTextAgreement(holdback: 0, characterMode: false)
        #expect(agreement.apply("one two", forced: true) == "one two")
        #expect(agreement.apply("one two three one two four").isEmpty)
        #expect(agreement.activeTail == "four")
    }

    @Test func aRecurringSingleWordIsNoAnchor() {
        #expect(
            CohereTextAgreement.anchor(
                committed: ["I", "saw", "the"],
                hypothesis: ["cat", "sat", "on", "the", "mat"]
            ) == nil
        )
        var agreement = CohereTextAgreement(holdback: 0, characterMode: false)
        #expect(agreement.apply("I saw the", forced: true) == "I saw the")
        #expect(agreement.apply("cat sat on the mat").isEmpty)
        #expect(agreement.activeTail.isEmpty)
        #expect(agreement.apply("saw the cat sat on the mat").isEmpty)
        #expect(agreement.activeTail == "cat sat on the mat")
        #expect(CohereTextAgreement.anchor(committed: ["the"], hypothesis: ["the", "cat"]) == 1)
    }

    @Test func anchorsOnCommittedTextInsteadOfCommittingItTwice() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        #expect(agreement.apply("And so, my fellow", forced: true) == "And so, my")
        #expect(agreement.committedText == "And so, my")
        #expect(agreement.apply("so, my fellow Americans, ask").isEmpty)
        #expect(agreement.apply("so, my fellow Americans, ask") == "fellow Americans,")
        #expect(agreement.committedText == "And so, my fellow Americans,")
    }

    @Test func agreementsSurvivePunctuationAndCaseRewrites() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        #expect(agreement.apply("Ask not.", forced: true) == "Ask")
        #expect(agreement.apply("ask not!").isEmpty)
        #expect(agreement.apply("ask not! really").isEmpty)
        #expect(agreement.apply("ask not! really") == "not!")
        #expect(agreement.committedText == "Ask not!")
    }

    @Test func chineseAgreesOnCharactersAndHoldsOneCharacter() {
        #expect(CohereTextAgreement.charactersForLanguage("Chinese") == true)
        #expect(CohereTextAgreement.charactersForLanguage("zh") == true)
        #expect(CohereTextAgreement.charactersForLanguage("English") == false)
        var agreement = CohereTextAgreement(holdback: 1, characterMode: true)
        #expect(agreement.apply("甚至").isEmpty)
        #expect(agreement.apply("甚至出") == "甚")
        #expect(agreement.apply("甚至出现") == "至")
        #expect(agreement.committedText == "甚至")
        #expect(agreement.activeTail == "出现")
    }

    @Test func unhintedJapaneseAgreesOnKanaCharactersAndHoldsOneCharacter() {
        #expect(CohereTextAgreement.charactersForLanguage(nil) == nil)
        #expect(
            CohereTextAgreement.units("今日は良い天気です。", characterMode: false)
                == ["今", "日", "は", "良", "い", "天", "気", "で", "す。"]
        )
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        #expect(agreement.apply("おはよう").isEmpty)
        #expect(agreement.apply("おはようございます") == "おはよ")
        #expect(agreement.committedText == "おはよ")
    }

    @Test func chinesePunctuationSurvivesSlidingWindows() {
        #expect(CohereTextAgreement.units("你好，世界。", characterMode: true) == ["你", "好，", "世", "界。"])
        #expect(CohereTextAgreement.normalized(["好，", "界。"]) == ["好", "界"])

        var agreement = CohereTextAgreement(holdback: 1, characterMode: true)
        #expect(agreement.apply("你好，世界。", forced: true) == "你好，世")
        #expect(agreement.activeTail == "界。")
        #expect(agreement.apply("好，世界。但是，我不想去").isEmpty)
        #expect(agreement.apply("好，世界。但是，我不想去") == "界。但是，我不想")
        #expect(agreement.committedText == "你好，世界。但是，我不想")
        #expect(agreement.activeTail == "去")

        var comma = CohereTextAgreement(holdback: 0, characterMode: true)
        #expect(comma.apply("你好，", forced: true) == "你好，")
        #expect(comma.apply("你好世界").isEmpty)
        #expect(comma.apply("你好世界") == "世界")
        #expect(comma.committedText == "你好，世界")
    }

    /// A Chinese or Japanese session (the keyboard's language) still gets English speech:
    /// its words keep the spaces the decoder wrote, in committed, shown and tail text.
    @Test func englishInACharacterSessionKeepsItsSpaces() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: true)
        agreement.apply("hello there")
        agreement.apply("hello there how are")
        agreement.apply("hello there how are you doing")
        #expect(agreement.shownText == "hello there how are you doing")
        #expect(agreement.settledText == "hello there how are you doing")
        #expect(agreement.committedText + agreement.shownTail == "hello there how are you doing")
        #expect(agreement.committedText.hasPrefix("hello there how"))
    }

    @Test func aPauseCommitsOnlyTheAgreedHeldTail() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        #expect(agreement.apply("hello world") == "")
        #expect(agreement.apply("hello world") == "hello")
        #expect(agreement.hasAgreedUncommitted)
        #expect(agreement.activeTail == "world")
        #expect(agreement.commitAgreedTail(droppingRemainder: true) == "world")
        #expect(agreement.committedText == "hello world")
        #expect(agreement.shownText == "hello world")
        #expect(!agreement.hasAgreedUncommitted)
    }

    @Test func aHeldTailReappearingWithoutAnAnchorStillAgrees() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        #expect(agreement.apply("woman and bond.", forced: true) == "woman and")
        #expect(agreement.activeTail == "bond.")
        // The window now holds only "and", too little to anchor, but "bond." is back.
        #expect(agreement.apply("and bond.") == "")
        #expect(agreement.hasAgreedUncommitted)
        #expect(agreement.commitAgreedTail(droppingRemainder: true) == "bond.")
        #expect(agreement.committedText == "woman and bond.")
    }

    @Test func anUnanchoredDecodeKeepsTheAgreedHeldTail() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        #expect(agreement.apply("one two three") == "")
        #expect(agreement.apply("one two three") == "one two")
        #expect(agreement.hasAgreedUncommitted)
        // The window slid past "one": "two three" cannot anchor on two committed words.
        #expect(agreement.apply("two three") == "")
        #expect(agreement.hasAgreedUncommitted)
        #expect(agreement.commitAgreedTail(droppingRemainder: true) == "three")
        #expect(agreement.committedText == "one two three")
    }

    @Test func aPauseDropsAOneStepPreview() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        #expect(agreement.apply("hello world") == "")
        #expect(agreement.apply("hello world") == "hello")
        #expect(agreement.apply("hello world again") == "")
        #expect(agreement.activeTail == "world again")
        // Only "world" was agreed; "again" was a one-step preview.
        #expect(agreement.commitAgreedTail(droppingRemainder: true) == "world")
        #expect(agreement.committedText == "hello world")
        // The preview stays on screen, but stop would settle only the committed text.
        #expect(agreement.shownText == "hello world again")
        #expect(agreement.settledText == "hello world")
    }

    @Test func mixedChineseAndEnglishInACharacterSessionKeepsTheLatinSpaces() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: true)
        agreement.apply("我们 use")
        agreement.apply("我们 use the new")
        agreement.apply("我们 use the new build 好吗")
        #expect(agreement.shownText == "我们 use the new build 好吗")
        #expect(agreement.committedText == "我们 use the ne")
        #expect(CohereTextAgreement.units("我们 use", characterMode: true) == ["我", "们", "u", "s", "e"])
    }

    @Test("A live take in a Chinese session keeps an English phrase's spaces")
    func liveChineseSessionKeepsEnglishSpaces() async throws {
        let engine = FakeLiveEngine { _, _ in
            CohereWindowResult(text: "we ship the fix today", tokens: [1, 2, 3])
        }
        let session = CohereLiveSession(engine: engine, language: "zh", mode: "clean")
        let loud = makeToneSamples(count: 2_560, amplitude: 0.20)
        var last: String?
        for _ in 0 ..< 6 {
            session.enqueueAudio(loud)
            if let step = try await session.stepIfReady() { last = step.fullText }
        }
        #expect(last == "we ship the fix today")
        #expect(await session.finalText() == "we ship the fix today")
    }

    @Test("Auto language opening in English then switching to Chinese commits Han per character and keeps Latin spaces")
    func autoLanguageEnglishThenChineseCommitsHanPerCharacterAndKeepsLatinSpaces() async throws {
        // Steps 0..1: preview (< 0.5 s speech). Step 2: English decides word mode and commits.
        // Steps 3..6: switch to Chinese; sliding window overlaps >= 2 committed units and Han agrees per character.
        let windows = [
            "we ship",
            "we ship the fix",
            "we ship the fix today",
            "ship the fix today 很多人",
            "the fix today 很多人认为",
            "很多人认为它们并非",
            "人认为它们并非恐龙",
        ]
        let engine = FakeLiveEngine { index, _ in
            let text = windows[min(index, windows.count - 1)]
            return CohereWindowResult(text: text, tokens: [1, 2])
        }
        let session = CohereLiveSession(engine: engine, language: nil, mode: "clean")
        let loud = makeToneSamples(count: 2_560, amplitude: 0.20)
        // First chunk alone is below the 2-slice opening gate; feed 8 chunks so steps 0..6 decode.
        for _ in 0 ..< 8 {
            _ = try await session.processChunk(loud)
        }

        let calls = await engine.windowCalls
        #expect(calls.count == 7)
        #expect(calls.allSatisfy { $0.language == nil })
        let committed = await session.committedSegmentText()
        #expect(committed == "we ship the fix today 很多人认为它们并")
        #expect(await session.finalText() == "we ship the fix today 很多人认为它们并非恐龙")
    }

    @Test("Auto language opening in Chinese then switching to English keeps Latin spaces and agrees per word")
    func autoLanguageChineseThenEnglishKeepsLatinSpaces() async throws {
        // Steps 0..1: preview (< 0.5 s speech). Step 2: Chinese commits per character in word mode.
        // Steps 3..6: speech switches to English; Latin agrees per whole word with spaces kept.
        let windows = [
            "我们今天",
            "我们今天发布",
            "我们今天发布新版本",
            "天发布新版本 we ship",
            "新版本 we ship the",
            "本 we ship the fix",
            "we ship the fix today",
        ]
        let engine = FakeLiveEngine { index, _ in
            let text = windows[min(index, windows.count - 1)]
            return CohereWindowResult(text: text, tokens: [1, 2])
        }
        let session = CohereLiveSession(engine: engine, language: nil, mode: "clean")
        let loud = makeToneSamples(count: 2_560, amplitude: 0.20)
        var lastFullText = ""
        for _ in 0 ..< 8 {
            let step = try await session.processChunk(loud)
            if step.didDecode { lastFullText = step.fullText }
        }

        let calls = await engine.windowCalls
        #expect(calls.count == 7)
        #expect(calls.allSatisfy { $0.language == nil })
        #expect(await session.committedSegmentText() == "我们今天发布新版本 we ship the")
        #expect(lastFullText == "我们今天发布新版本 we ship the fix today")
        #expect(await session.finalText() == "我们今天发布新版本 we ship the fix today")
    }

    @Test("Auto language whose first commit-eligible window decodes kana then English keeps every space")
    func autoLanguageOpeningKanaHallucinationThenEnglishKeepsEverySpace() async throws {
        // Reproduces the LibriSpeech regression where step 2 (0.64 s) hallucinated "はい。".
        // Auto stays in word mode, so subsequent English never loses its inter-word spaces.
        let windows = [
            "Yeah.",
            "Yeah.",
            "はい。",
            "Hester",
            "Hester Prynne went",
            "Hester Prynne went one day",
            "Hester Prynne went one day to the mansion",
        ]
        let engine = FakeLiveEngine { index, _ in
            let text = windows[min(index, windows.count - 1)]
            return CohereWindowResult(text: text, tokens: [1, 2])
        }
        let session = CohereLiveSession(engine: engine, language: nil, mode: "clean")
        let loud = makeToneSamples(count: 2_560, amplitude: 0.20)
        var lastFullText = ""
        for _ in 0 ..< 8 {
            let step = try await session.processChunk(loud)
            if step.didDecode { lastFullText = step.fullText }
        }

        let calls = await engine.windowCalls
        #expect(calls.count == 7)
        #expect(calls.allSatisfy { $0.language == nil })
        #expect(await session.committedSegmentText() == "Hester Prynne went one")
        #expect(lastFullText == "Hester Prynne went one day to the mansion")
        #expect(await session.finalText() == "Hester Prynne went one day to the mansion")
    }

    @Test("Pure Chinese and pure Japanese under auto agree and display identically to explicit character mode")
    func autoLanguagePureChineseAndJapaneseMatchCharacterMode() async throws {
        let cases: [(language: String, windows: [String])] = [
            (
                "zh",
                [
                    "我们今天",
                    "我们今天发布",
                    "我们今天发布新版本",
                    "天发布新版本，准备好了",
                    "新版本，准备好了吗？",
                ]
            ),
            (
                "ja",
                [
                    "おはよう",
                    "おはようございます",
                    "おはようございます。今日は",
                    "ざいます。今日は良い天気",
                    "今日は良い天気ですね。",
                ]
            ),
        ]
        let loud = makeToneSamples(count: 2_560, amplitude: 0.20)

        for (explicitLanguage, windows) in cases {
            let autoEngine = FakeLiveEngine { index, _ in
                CohereWindowResult(text: windows[min(index, windows.count - 1)], tokens: [1, 2])
            }
            let explicitEngine = FakeLiveEngine { index, _ in
                CohereWindowResult(text: windows[min(index, windows.count - 1)], tokens: [1, 2])
            }
            let autoSession = CohereLiveSession(engine: autoEngine, language: nil, mode: "clean")
            let explicitSession = CohereLiveSession(engine: explicitEngine, language: explicitLanguage, mode: "clean")

            for _ in 0 ..< (windows.count + 1) {
                let autoStep = try await autoSession.processChunk(loud)
                let explicitStep = try await explicitSession.processChunk(loud)
                #expect(autoStep.committedText == explicitStep.committedText, "\(explicitLanguage) step \(autoStep.stepIndex)")
                #expect(autoStep.activeText == explicitStep.activeText, "\(explicitLanguage) step \(autoStep.stepIndex)")
                #expect(autoStep.fullText == explicitStep.fullText, "\(explicitLanguage) step \(autoStep.stepIndex)")
            }
            #expect(await autoSession.committedSegmentText() == explicitSession.committedSegmentText())
            #expect(await autoSession.finalText() == explicitSession.finalText())
        }
    }

    @Test func aChineseRunInAnEnglishTakeAnchorsPerCharacterAndIsNotCommittedTwice() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        agreement.apply("adult pornography. 很多人认为它们", forced: true, releasingHeld: true)
        // The window slid into the Chinese run: its decode starts mid-run.
        agreement.apply("认为它们并非恐龙", forced: true, releasingHeld: true)
        #expect(agreement.committedText == "adult pornography. 很多人认为它们并非恐龙")
    }

    @Test func mixedScriptUnitsKeepTheDecodersSpacing() {
        #expect(
            CohereTextAgreement.units("我用ChatGPT写代码。", characterMode: false)
                == ["我", "用", "ChatGPT", "写", "代", "码。"]
        )
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        #expect(agreement.apply("我用ChatGPT写代码", forced: true) == "我用ChatGPT写代")
        #expect(agreement.activeTail == "码")
        #expect(agreement.settledText == "我用ChatGPT写代码")
        #expect(agreement.apply("写代码 and ship it", commits: false).isEmpty)
        #expect(agreement.shownText == "我用ChatGPT写代码 and ship it")

        var spaced = CohereTextAgreement(holdback: 0, characterMode: false)
        #expect(spaced.apply("我用 ChatGPT 写代码", forced: true) == "我用 ChatGPT 写代码")
        // Two decodes meet without a gap the decoder wrote: Chinese joins Chinese unspaced.
        #expect(spaced.apply("测试", forced: true, spokenBefore: 0) == "测试")
        #expect(spaced.committedText == "我用 ChatGPT 写代码测试")
    }

    @Test func anExplicitLanguageDecidesTheScript() {
        #expect(CohereTextAgreement.charactersForLanguage(nil) == nil)
        #expect(CohereTextAgreement.charactersForLanguage("ja-JP") == true)
        #expect(CohereTextAgreement.charactersForLanguage("Chinese") == true)
        #expect(CohereTextAgreement.charactersForLanguage("EN") == false)
    }

    @Test func aDiscardedPreviewLeavesNoTail() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        #expect(agreement.apply("Yeah.", commits: false).isEmpty)
        #expect(agreement.activeTail == "Yeah.")
        #expect(!agreement.lastPreviewAnchored)
        agreement.discardActiveTail()
        #expect(agreement.activeTail.isEmpty)
        #expect(agreement.committedText.isEmpty)

        var anchored = CohereTextAgreement(holdback: 1, characterMode: false)
        #expect(anchored.apply("one two three", forced: true) == "one two")
        #expect(anchored.apply("one two three four", commits: false).isEmpty)
        #expect(anchored.lastPreviewAnchored)
        #expect(anchored.activeTail == "three four")
    }

    @Test func aReplacedSegmentSettlesNothingAgain() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        #expect(agreement.apply("hello", commits: false).isEmpty)
        #expect(agreement.settledText == "hello")

        // A batch pass substituted the segment on screen: the live word it replaced
        // must not settle again after the revision.
        agreement.clearReplacedTail()
        #expect(agreement.shownText.isEmpty)
        #expect(agreement.activeTail.isEmpty)
        #expect(agreement.settledText.isEmpty)

        // The next decode starts a new segment after the committed text.
        #expect(agreement.apply("again", commits: false).isEmpty)
        #expect(agreement.shownText == "again")
        #expect(agreement.settledText == "again")
    }

    @Test func forcedCommitDrainsTheWindowAndKeepsTheHeldWord() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        #expect(agreement.apply("one two three", forced: true) == "one two")
        #expect(agreement.committedText == "one two")
        #expect(agreement.activeTail == "three")
        #expect(agreement.apply("one two three four").isEmpty)
        #expect(agreement.apply("one two three four") == "three")
        #expect(agreement.committedText == "one two three")
        #expect(agreement.activeTail == "four")
    }

    @Test func anUnanchoredForcedCommitSkipsTheContextTimingPlaces() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        #expect(agreement.apply("his solo music didn't do", forced: true) == "his solo music didn't")
        #expect(agreement.apply("sic didn't do overly well", forced: true, spokenBefore: 2) == "do overly")
        #expect(agreement.lastOverlap == 2)
        #expect(agreement.committedText == "his solo music didn't do overly")
    }

    @Test func anUntimedLeadingUnitIsNotSkippedAsSpoken() {
        let committedMiddle = 1.0
        #expect(
            CohereLiveSession.spokenBefore(
                [nil, (start: 0.5, end: 0.7), (start: 1.2, end: 1.4)],
                committedMiddle: committedMiddle
            ) == 0
        )
        #expect(
            CohereLiveSession.spokenBefore(
                [(start: 0.5, end: 0.7), nil, (start: 0.8, end: 0.9)],
                committedMiddle: committedMiddle
            ) == 1
        )
        #expect(
            CohereLiveSession.spokenBefore(
                [(start: 0.5, end: 0.7), (start: 0.8, end: 0.9), (start: 1.2, end: 1.4)],
                committedMiddle: committedMiddle
            ) == 2
        )
    }

    @Test func aKeptTailNeverRepeatsTheCommittedEnd() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        #expect(agreement.apply("with real enthusiasm.", forced: true, releasingHeld: true) == "with real enthusiasm.")
        // A re-based window holds only the last committed word: the decode cannot anchor
        // on one word, so agreement takes it as new, but it is not shown a second time.
        #expect(agreement.apply("enthusiasm.", commits: false).isEmpty)
        #expect(agreement.activeTail == "enthusiasm.")
        #expect(agreement.shownTail.isEmpty)
        agreement.discardActiveTail()
        #expect(agreement.shownTail.isEmpty)
        #expect(agreement.apply("enthusiasm. And then", commits: false).isEmpty)
        #expect(agreement.shownTail == "And then")
        #expect(agreement.committedText == "with real enthusiasm.")
    }

    @Test func retractedUnitsCountShownWordsWithdrawnUncommitted() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        agreement.apply("Francis.", commits: false)
        agreement.apply("Francis Xavier.", commits: false)
        #expect(agreement.retractedUnits == 0, "a growing tail withdraws nothing")
        agreement.apply("Frances savior.", commits: false)
        #expect(agreement.retractedUnits == 2, "both shown words were replaced")
        agreement.apply("Frances savior went", commits: true)
        #expect(agreement.committedText == "Frances")
        #expect(agreement.retractedUnits == 2, "committing a shown word withdraws nothing")
    }

    @Test func aReleasedForcedCommitKeepsNothingBack() {
        var agreement = CohereTextAgreement(holdback: 1, characterMode: false)
        #expect(
            agreement.apply("And so, my fellow Americans,", forced: true, releasingHeld: true)
                == "And so, my fellow Americans,"
        )
        #expect(agreement.activeTail.isEmpty)
    }

    private static func starts(_ units: [String]) -> [Int] {
        CohereLiveSession.positions(units.map(CohereLiveSession.comparableCount))
    }

    private static func makeSplit(
        _ targets: CohereWordTargets,
        _ words: [CohereTimedWord],
        total: Int
    ) -> CohereLiveSession.TimedSplit? {
        let ends = starts(targets.map(\.word)).dropFirst()
        return CohereLiveSession.TimedSplit(targets: targets, ends: Array(ends), words: words, total: total)
    }

    @Test func theBoundaryIsTheEndOfTheLastCommittedWord() throws {
        let units = ["And", "so,", "my", "fellow", "Americans,", "—", "ask"]
        let targets: CohereWordTargets = units.map { ($0, $0 == "—" ? [] : [1]) }
        let timed = [
            CohereTimedWord(text: "And", start: 0.10, end: 0.20),
            CohereTimedWord(text: "so,", start: 0.20, end: 0.35),
            CohereTimedWord(text: "my", start: 0.40, end: 0.50),
            CohereTimedWord(text: "fellow", start: 0.50, end: 0.70),
            CohereTimedWord(text: "Americans,", start: 0.70, end: 0.95),
            CohereTimedWord(text: "ask", start: 1.00, end: 1.10),
        ]
        let unitStarts = Self.starts(units)
        let split = try #require(Self.makeSplit(targets, timed, total: unitStarts.last ?? 0))
        let placed = CohereLiveSession.placeCommit(
            unitStarts: unitStarts,
            committed: 2 ..< 6,
            split: split,
            timedFrom: 5
        )
        #expect(placed.last?.start == 0.70 && placed.last?.end == 0.95)
        #expect(placed.words.map(\.text) == ["my", "fellow", "Americans,"])
        #expect(placed.timedThrough == 22)
    }

    @Test func aSplitTokenPlacesTheBoundaryInsideItAndIsReportedWhole() throws {
        let unitStarts = Self.starts(["わ", "け", "で", "す。"])
        let split = try #require(
            Self.makeSplit(
                [("わけ", [1, 2]), ("です", [3, 4]), ("。", [])],
                [
                    CohereTimedWord(text: "わけ", start: 1.0, end: 1.5),
                    CohereTimedWord(text: "です", start: 2.0, end: 2.5),
                ],
                total: unitStarts.last ?? 0
            )
        )
        let first = CohereLiveSession.placeCommit(
            unitStarts: unitStarts,
            committed: 0 ..< 3,
            split: split,
            timedFrom: 0
        )
        #expect(first.last?.start == 2.0 && first.last?.end == 2.25)
        #expect(first.words.map(\.text) == ["わけ"])
        #expect(first.timedThrough == 2)

        let restStarts = Self.starts(["で", "す。"])
        let rest = CohereLiveSession.placeCommit(
            unitStarts: restStarts,
            committed: 1 ..< 2,
            split: try #require(
                Self.makeSplit(
                    [("です", [3, 4]), ("。", [])],
                    [CohereTimedWord(text: "です", start: 2.0, end: 2.5)],
                    total: restStarts.last ?? 0
                )
            ),
            timedFrom: 0
        )
        #expect(rest.last?.start == 2.0 && rest.last?.end == 2.5)
        #expect(rest.words.map(\.text) == ["です"])
    }

    @Test func unitsTakeTheirShareOfTheirWordsTimeAndMismatchedSplitsPlaceNothing() throws {
        let unitStarts = Self.starts(["わ", "け", "で", "す。", "「"])
        let split = try #require(
            Self.makeSplit(
                [("わけ", [1, 2]), ("です", [3, 4]), ("。「", [])],
                [
                    CohereTimedWord(text: "わけ", start: 1.0, end: 1.5),
                    CohereTimedWord(text: "です", start: 2.0, end: 2.5),
                ],
                total: unitStarts.last ?? 0
            )
        )
        let times = CohereLiveSession.unitTimes(unitStarts: unitStarts, split: split)
        #expect(times.map { $0?.start } == [1.0, 1.25, 2.0, 2.25, nil])
        #expect(times.map { $0?.end } == [1.25, 1.5, 2.25, 2.5, nil])

        #expect(Self.makeSplit([("one", [1])], [CohereTimedWord(text: "one", start: 0, end: 0.2)], total: 6) == nil)
        #expect(Self.makeSplit([("one", [1]), ("two", [2])], [], total: 6) == nil)
    }
}

// MARK: - 2. CohereLiveSession Behavior Tests

@Suite("Cohere live session")
struct CohereLiveSessionTests {
    @Test("RMS speech gate respects an injected threshold, and holds commits until 0.5 s speech")
    func speechGateAndMinimumSpeechDuration() async throws {
        let engine = FakeLiveEngine { _, _ in
            CohereWindowResult(text: "hello world", tokens: [1, 2])
        }
        let config = CohereLiveConfig(speechRMSThreshold: 0.05)
        let session = CohereLiveSession(engine: engine, config: config, language: "en", mode: "clean")
        let stepSamples = 2_560 // 160 ms

        // Below injectable threshold (RMS ~ 0.014 < 0.05): never decodes.
        let quiet = makeToneSamples(count: stepSamples, amplitude: 0.02)
        let quietStep = try await session.processChunk(quiet)
        #expect(!quietStep.didDecode)
        #expect(await session.decodeCount == 0)

        // Above threshold (RMS ~ 0.14 >= 0.05): one slice is too little to decode; two
        // chunks = 0.32 s (< 0.5 s) -> preview only, no commit.
        let loud = makeToneSamples(count: stepSamples, amplitude: 0.20)
        let s1 = try await session.processChunk(loud)
        #expect(!s1.didDecode)
        #expect(s1.fullText.isEmpty)

        let s2 = try await session.processChunk(loud)
        #expect(s2.didDecode)
        #expect(s2.committedText.isEmpty)
        #expect(s2.activeText == "hello world")

        // 3rd loud chunk = 0.48 s (7,680 < 8,000 samples): still preview.
        let s3 = try await session.processChunk(loud)
        #expect(s3.committedText.isEmpty)

        // 4th loud chunk = 0.64 s (>= 0.5 s = 8,000 samples): agrees with previous preview and commits "hello", holds "world".
        let s4 = try await session.processChunk(loud)
        #expect(s4.committedText == "hello")
        #expect(s4.activeText == "world")
        #expect(s4.fullText == "hello world")

        let metrics = await session.metricsSnapshot()
        #expect(metrics.decodeCount == 3)
        #expect(metrics.firstCommittedAudioSeconds != nil)
    }

    @Test("Step coalescing decodes all pending audio in one step when a step overruns cadence")
    func stepCoalescingAbsorbsBacklog() async throws {
        let engine = FakeLiveEngine { _, _ in
            CohereWindowResult(text: "one two three", tokens: [1, 2, 3])
        }
        let session = CohereLiveSession(engine: engine, language: "en", mode: "clean")
        let stepSamples = 2_560

        // Enqueue 3 full steps of speech before running `stepIfReady()`.
        let loud = makeToneSamples(count: stepSamples, amplitude: 0.20)
        session.enqueueAudio(loud)
        session.enqueueAudio(loud)
        session.enqueueAudio(loud)

        let result = try #require(try await session.stepIfReady())
        #expect(result.didDecode)
        #expect(result.audioEndSample == stepSamples * 3)
        #expect(result.coalescedSteps == 2)
        #expect(await session.decodeCount == 1)
        #expect(await session.stepsCoalesced == 2)
        #expect(await engine.windowCalls.count == 1)
        #expect(await engine.windowCalls.first?.sampleCount == stepSamples * 3)
    }

    @Test("Re-base with fake word timer trims window to committed boundary + 0.8 s context")
    func rebaseWithFakeWordTimer() async throws {
        let capturedWindows = OSAllocatedUnfairLock(initialState: 0)
        let engine = FakeLiveEngine { stepIdx, samples in
            let activations = CohereWindowActivations(
                timingHidden: [Float](repeating: 0.1, count: 16),
                boundaryHidden: [Float](repeating: 0.2, count: 16),
                encoderFrames: 4,
                hiddenSize: 4,
                features: [Float](repeating: 0, count: 32),
                melFrames: 4,
                melBins: 8,
                validFrames: 4
            )
            // After commit, next window reflects trimmed audio.
            let text = stepIdx < 4 ? "alpha beta gamma delta" : "beta gamma delta epsilon"
            _ = samples
            return CohereWindowResult(text: text, tokens: [1, 2, 3, 4], activations: activations)
        }

        let timer = FakeWordTimer { targets, _ in
            capturedWindows.withLock { $0 += 1 }
            // Place words late enough in the 2 s window so boundary - 0.8 s > 0:
            // alpha 0.4-0.7, beta 0.7-1.0, gamma 1.0-1.3, delta 1.3-1.5
            let slots: [(Double, Double)] = [(0.4, 0.7), (0.7, 1.0), (1.0, 1.3), (1.3, 1.5)]
            let words = targets.enumerated().compactMap { idx, item -> CohereTimedWord? in
                guard !item.labels.isEmpty, idx < slots.count else { return nil }
                return CohereTimedWord(text: item.word, start: slots[idx].0, end: slots[idx].1)
            }
            return CohereWordTimingResult(words: words, ctcWords: words, error: nil)
        }

        let session = CohereLiveSession(
            engine: engine,
            language: "en",
            mode: "clean",
            wordTimer: timer
        )
        let loud = makeToneSamples(count: 2_560, amplitude: 0.20)

        // Steps 0..2 accumulate 0.48 s (< 0.5 s, preview only).
        for _ in 0 ..< 3 {
            _ = try await session.processChunk(loud)
        }
        // Step 3 reaches 0.64 s (>= 0.5 s): commits "alpha beta gamma", holds "delta".
        // Fake timer places "gamma" ending at 1.3 s -> clamped to audio end (0.64 s).
        // Let's feed up to 1.60 s (10 steps) so boundary 1.3 s - 0.8 s = 0.5 s (8,000 samples) advances windowStart!
        let step3 = try await session.processChunk(loud)
        #expect(step3.committedText == "alpha beta gamma")
        #expect(step3.activeText == "delta")

        // Feed 6 more chunks (reaching 1.60 s = 25,600 samples) and commit "delta" (end = 1.5 s -> boundary = 24,000,
        // nextWindowStart = 24,000 - 12,800 = 11,200).
        var lastStep = step3
        for _ in 0 ..< 6 {
            lastStep = try await session.processChunk(loud)
        }
        #expect(capturedWindows.withLock { $0 } > 0)
        #expect(await engine.windowCalls.allSatisfy { $0.captureActivations })
        #expect(lastStep.boundarySample > 0)
        #expect(lastStep.windowStartSample > 0, "Expected windowStart to advance from timer boundary + 0.8 s context")
        #expect(await !session.committedWords.isEmpty)
    }

    @Test("Without word timer, window drains at 2 s cap and never exceeds windowSamples")
    func noTimerDrainsAtWindowCap() async throws {
        let engine = FakeLiveEngine { callIdx, _ in
            CohereWindowResult(text: "word\(callIdx) tail", tokens: [1, 2])
        }
        let session = CohereLiveSession(engine: engine, language: "en", mode: "clean", wordTimer: nil)
        let loud = makeToneSamples(count: 2_560, amplitude: 0.20)

        // Feed 3.2 s (20 steps of 160 ms), exceeding the 2.0 s cap (32,000 samples).
        for _ in 0 ..< 20 {
            _ = try await session.processChunk(loud)
        }

        let calls = await engine.windowCalls
        #expect(calls.allSatisfy { !$0.captureActivations })
        #expect(calls.allSatisfy { $0.sampleCount <= 32_000 })
        #expect(await !session.committedSegmentText().isEmpty)
    }

    @Test("finishOnStop decodes the audio no step has seen and settles the live text")
    func finishOnStopDecodesTheTail() async throws {
        let engine = FakeLiveEngine { index, _ in
            // Four chunks decode three times: the first slice alone is too little to decode.
            CohereWindowResult(text: index < 3 ? "hello world" : "hello world again", tokens: [1, 2])
        }
        let session = CohereLiveSession(engine: engine, language: "en", mode: "clean")
        let loud = makeToneSamples(count: 2_560, amplitude: 0.20)

        for _ in 0 ..< 4 {
            _ = try await session.processChunk(loud)
        }
        #expect(await session.committedSegmentText() == "hello")
        #expect(await session.activeSegmentText() == "world")

        // 100 ms more audio is less than a step: only stop decodes it.
        session.enqueueAudio(makeToneSamples(count: 1_600, amplitude: 0.20))
        let stop = try await session.finishOnStop()
        #expect(await engine.windowCalls.count == 4)
        #expect(await engine.windowCalls.last?.sampleCount == 2_560 * 4 + 1_600)
        #expect(stop.text == "hello world again")
        #expect(await session.committedSegmentText() == "hello world again")
        #expect(await session.activeSegmentText().isEmpty)
        #expect(await engine.batchCalls.isEmpty)
    }

    @Test("Evidence collection adds the timing heads' blank shares, and only then")
    func evidenceCarriesBlankShares() async throws {
        let activations = CohereWindowActivations(
            timingHidden: [Float](repeating: 0.1, count: 16),
            boundaryHidden: [Float](repeating: 0.2, count: 16),
            encoderFrames: 4,
            hiddenSize: 4,
            features: [Float](repeating: 0, count: 32),
            melFrames: 4,
            melBins: 8,
            validFrames: 4
        )
        let engine = FakeLiveEngine { _, _ in
            CohereWindowResult(
                text: "hello world", tokens: [1, 2], activations: activations,
                tokenLogProbs: [-0.1, -0.2]
            )
        }
        let timer = FakeWordTimer(ctcBlankHandler: { text in
            text == "hello world" ? CohereCTCBlankShare(fraction: 0.5, meanPosterior: 0.75) : nil
        }) { _, _ in
            CohereWordTimingResult(words: [], ctcWords: [], error: nil)
        }
        let loud = makeToneSamples(count: 2_560, amplitude: 0.20)

        let collected = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(collectStepEvidence: true),
            language: "en",
            wordTimer: timer
        )
        _ = try await collected.processChunk(loud)
        let step = try await collected.processChunk(loud)
        #expect(step.didDecode)
        #expect(step.tokenLogProbs == [-0.1, -0.2])
        #expect(step.ctcBlankFraction == 0.5)
        #expect(step.ctcBlankMean == 0.75)

        let plain = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(stepCTCBlankVeto: nil),
            language: "en",
            wordTimer: timer
        )
        _ = try await plain.processChunk(loud)
        let plainStep = try await plain.processChunk(loud)
        #expect(plainStep.didDecode)
        #expect(plainStep.tokenLogProbs.isEmpty)
        #expect(plainStep.blankFraction == nil)
        #expect(plainStep.ctcBlankFraction == nil)
        #expect(plainStep.ctcBlankMean == nil)
        #expect(await engine.windowCalls.map(\.scoring) == [true, false])
    }

    @Test("A long take holds about two windows of audio, and each window decodes the right samples")
    func longTakeHoldsOnlyTheWindow() async throws {
        // Every sample carries its own position, so a window's first sample says where it starts.
        let engine = FakeLiveEngine { _, samples in
            CohereWindowResult(text: "\(samples.count)", tokens: [1])
        }
        let session = CohereLiveSession(engine: engine, language: "en", mode: "clean")
        let chunk = 2_560
        var maxHeld = 0
        for step in 0 ..< 250 { // 40 s
            let base = step * chunk
            let samples = (0 ..< chunk).map { 0.2 + Float(base + $0) * 1e-6 }
            let result = try await session.processChunk(samples)
            maxHeld = max(maxHeld, await session.heldAudioSampleCount)
            guard step > 0 else {
                #expect(!result.didDecode, "one slice of speech is too little to decode")
                continue
            }
            let expectedFirst = 0.2 + Float(result.windowStartSample) * 1e-6
            let window = try #require(await engine.windowCalls.last)
            #expect(window.sampleCount == result.audioEndSample - result.windowStartSample)
            #expect(abs((window.firstSample ?? -1) - expectedFirst) < 5e-7)
        }
        #expect(maxHeld <= 2 * 32_000 + chunk)
    }

    @Test("A 40 s silent take keeps the window bounded and drops old silence before speech arrives")
    func silentTakeBoundsHeldAudio() async throws {
        let engine = FakeLiveEngine { _, samples in
            CohereWindowResult(text: "hello \(samples.count)", tokens: [1, 2])
        }
        let session = CohereLiveSession(engine: engine, language: "en", mode: "clean")
        let chunk = 2_560
        let windowSamples = 32_000
        var maxHeld = 0

        for step in 0 ..< 250 { // 40 s below the RMS speech gate
            let level = Float(step) * 1e-5
            let samples = [Float](repeating: level, count: chunk)
            let result = try await session.processChunk(samples)
            #expect(!result.didDecode)
            #expect(result.windowEndSample - result.windowStartSample <= windowSamples)
            maxHeld = max(maxHeld, await session.heldAudioSampleCount)
        }

        #expect(await session.decodeCount == 0)
        #expect(await engine.windowCalls.isEmpty)
        #expect(maxHeld < 2 * windowSamples)

        // When speech finally arrives after 40 s of silence, its first slice is too little to
        // decode and re-bases the full window to its 0.8 s context; the first decode (on the
        // second slice) sees that context and both slices, aligned with the dropped prefix.
        let onset = try await session.processChunk(makeToneSamples(count: chunk, amplitude: 0.20))
        #expect(!onset.didDecode)
        let speechResult = try await session.processChunk(makeToneSamples(count: chunk, amplitude: 0.20))
        #expect(speechResult.didDecode)
        let contextAndSpeech = 12_800 + chunk
        #expect(speechResult.windowEndSample - speechResult.windowStartSample == contextAndSpeech)
        let window = try #require(await engine.windowCalls.last)
        #expect(window.sampleCount == contextAndSpeech)
        let expectedStep = speechResult.windowStartSample / chunk
        #expect(abs((window.firstSample ?? -1) - Float(expectedStep) * 1e-5) < 1e-6)
    }

    @Test("The RMS speech gate commits the same words whether the tap delivers 160 ms or 300 ms chunks")
    func speechGateMatchesAcrossTapChunkSizes() async throws {
        let quiet = [Float](repeating: 0.0005, count: 16_000)
        let audio = quiet + CohereLiveTimingFixture.speak(wordCount: 8) + quiet

        func run(chunk: Int) async throws -> (text: String, firstDecodeEnd: Int?) {
            let timer = try CohereLiveTimingFixture.timer()
            let engine = FakeLiveEngine { _, samples in CohereLiveTimingFixture.recognize(samples) }
            let session = CohereLiveSession(engine: engine, language: "en", mode: "verbatim", wordTimer: timer)
            var firstDecodeEnd: Int?
            var offset = 0
            while offset < audio.count {
                let end = min(offset + chunk, audio.count)
                let step = try await session.processChunk(Array(audio[offset ..< end]))
                if firstDecodeEnd == nil, step.didDecode { firstDecodeEnd = step.audioEndSample }
                offset = end
            }
            return (try await session.finishOnStop().text, firstDecodeEnd)
        }

        let yuwpSized = try await run(chunk: 2_560)
        let tapSized = try await run(chunk: 4_800)
        #expect(yuwpSized.text == "a b c d e f g h")
        #expect(tapSized.text == yuwpSized.text)
        // Neither decodes the leading second of room tone; both start within one tap chunk of
        // two slices of speech.
        for first in [yuwpSized.firstDecodeEnd, tapSized.firstDecodeEnd] {
            let end = try #require(first)
            #expect(end > 16_000 && end <= 16_000 + 4_800 + 2 * 2_560)
        }
    }

    // MARK: Shown text

    /// Runs `chunks` through a session whose decoder hears each 160 ms chunk's level:
    /// `transcript` turns the levels in a window into its text, the way the encoder and
    /// decoder would. Returns every step's result.
    private static func runScript(
        _ chunks: [Float],
        transcript: @escaping @Sendable ([Float]) -> String
    ) async throws -> [CohereLiveStepResult] {
        let engine = FakeLiveEngine { _, samples in
            let levels = stride(from: 0, to: samples.count, by: 2_560).map { samples[$0] }
            return CohereWindowResult(text: transcript(levels), tokens: [1])
        }
        let session = CohereLiveSession(engine: engine, language: "en", mode: "clean")
        var steps: [CohereLiveStepResult] = []
        for level in chunks {
            steps.append(try await session.processChunk([Float](repeating: level, count: 2_560)))
        }
        return steps
    }

    /// The words a level spells, grown with how many chunks of it the window holds.
    private static func phrase(_ levels: [Float], level: Float, _ growth: [String]) -> String? {
        let count = levels.filter { $0 == level }.count
        return count == 0 ? nil : growth[min(count, growth.count) - 1]
    }

    @Test("After a pause, a commit-eligible decode that cannot anchor keeps the shown words")
    func postPauseUnanchoredDecodeKeepsShownWords() async throws {
        // N3 Trace 1: "and bond tie.", a pause past the cap, then "So I returned." The
        // fourth chunk of new speech makes the window commit-eligible, but its decode
        // holds no committed words to anchor on.
        let chunks: [Float] = Array(repeating: 0.2, count: 6) + Array(repeating: 0, count: 9)
            + Array(repeating: 0.3, count: 6)
        let steps = try await Self.runScript(chunks) { levels in
            [
                Self.phrase(levels, level: 0.2, ["and bond tie."]),
                Self.phrase(levels, level: 0.3, ["So.", "So I...", "So I.", "So I returned."]),
            ].compactMap { $0 }.joined(separator: " ")
        }
        #expect(steps[12].committedText == "and bond")
        #expect(steps[17].activeText == "So I.")
        for index in 18 ... 19 {
            #expect(steps[index].committedText == "and bond")
            #expect(steps[index].activeText == "So I.", "step \(index) blanked the shown words")
            #expect(steps[index].fullText == "and bond So I.")
        }
        // The window cap commits them; the held word stays shown.
        #expect(steps[20].committedText == "and bond So I")
        #expect(steps[20].activeText == "returned.")
    }

    @Test("A decode that keeps only one committed word keeps the shown tail until a decode anchors")
    func singleWordOverlapKeepsShownWords() async throws {
        // N3 Trace 2: the window slides past "A great", so the decode reads "Saint Francis.":
        // one committed word, too few to anchor on.
        let growth = [
            "A great Saint, Saint Francis.", "A great Saint, Saint Francis.", "A great Saint, Saint Francis.",
            "A great Saint, Saint Francis.", "Saint Francis.", "Saint Francis Xavier.",
            "great Saint, Saint Francis Xavier.", "great Saint, Saint Francis Xavier.",
        ]
        let steps = try await Self.runScript(Array(repeating: 0.2, count: 8)) { levels in
            Self.phrase(levels, level: 0.2, growth) ?? ""
        }
        #expect(steps[3].committedText == "A great Saint, Saint")
        #expect(steps[3].activeText == "Francis.")
        for index in 4 ... 5 {
            #expect(steps[index].activeText == "Francis.", "step \(index) blanked the shown word")
            #expect(steps[index].fullText == "A great Saint, Saint Francis.")
        }
        #expect(steps[6].activeText == "Francis Xavier.")
        #expect(steps[7].committedText == "A great Saint, Saint Francis")
        #expect(steps[7].fullText == "A great Saint, Saint Francis Xavier.")
    }

    @Test("A silent window after previewed words keeps them shown; stop settles what agreement holds")
    func silentWindowKeepsPreviewedWords() async throws {
        // N3 Trace 3: quiet speech never fills 0.5 s, so it is only previewed; once the window
        // re-bases into silence, the words stay on screen instead of being wiped.
        let engine = FakeLiveEngine { _, samples in
            CohereWindowResult(text: samples.contains(0.2) ? "You will find me." : "", tokens: [1])
        }
        let session = CohereLiveSession(engine: engine, language: "en", mode: "clean")
        let chunks: [Float] = Array(repeating: 0.2, count: 3) + Array(repeating: 0, count: 20)
        var shownFrom: Int?
        for (index, level) in chunks.enumerated() {
            let step = try await session.processChunk([Float](repeating: level, count: 2_560))
            #expect(step.committedText.isEmpty)
            if shownFrom == nil, !step.activeText.isEmpty { shownFrom = index }
            if shownFrom != nil {
                #expect(step.fullText == "You will find me.", "step \(index) wiped the previewed words")
            }
            if index > 12 {
                #expect(step.settledText.isEmpty, "a stop at step \(index) would settle a dropped preview")
            }
        }
        #expect(shownFrom == 1, "the words should show once two slices of speech are in")
        #expect(await engine.windowCalls.count == 12, "the window should have re-based into silence")
        #expect(try await session.finishOnStop().text.isEmpty)
    }

    @Test("100 ms and 128 ms tap buffers still step every 160 ms on average", arguments: [1_600, 2_048])
    func tapBuffersKeepTheStepCadence(chunk: Int) async throws {
        let engine = FakeLiveEngine { _, _ in CohereWindowResult(text: "hello world", tokens: [1, 2]) }
        let session = CohereLiveSession(engine: engine, language: "en", mode: "clean")
        let loud = makeToneSamples(count: chunk, amplitude: 0.2)
        let buffers = 100
        for _ in 0 ..< buffers {
            _ = try await session.processChunk(loud)
        }
        // Every step decodes except the first, which holds too little speech.
        #expect(await session.decodeCount == buffers * chunk / 2_560 - 1)
        #expect(await session.stepsCoalesced == 0)
    }

    @Test("Stop decodes only audio no step has seen, not the remainder a step left pending")
    func stopSkipsAudioTheLastStepDecoded() async throws {
        let engine = FakeLiveEngine { _, _ in CohereWindowResult(text: "hello world", tokens: [1, 2]) }
        let session = CohereLiveSession(engine: engine, language: "en", mode: "clean")
        let onset = makeToneSamples(count: 2_560, amplitude: 0.2) // one slice: steps, too little to decode
        let loud = makeToneSamples(count: 1_600, amplitude: 0.2)
        _ = try await session.processChunk(onset)
        _ = try await session.processChunk(loud)
        let step = try await session.processChunk(loud) // 5,760 samples: steps, 640 pending
        #expect(step.didDecode && step.audioEndSample == 5_760)
        _ = try await session.finishOnStop()
        #expect(await engine.windowCalls.count == 1)

        let tail = CohereLiveSession(engine: engine, language: "en", mode: "clean")
        _ = try await tail.processChunk(onset)
        _ = try await tail.processChunk(loud)
        _ = try await tail.processChunk(loud)
        tail.enqueueAudio(loud) // arrives after the step: stop decodes it
        _ = try await tail.finishOnStop()
        #expect(await engine.windowCalls.count == 3)
        #expect(await engine.windowCalls.last?.sampleCount == 7_360)
    }

    @Test("Live metrics report the speech share, step p95 and max, and the shown words withdrawn")
    func liveMetricsReportSpeechShareStepTailAndRetractions() async throws {
        let engine = FakeLiveEngine { index, _ in
            CohereWindowResult(text: index == 0 ? "So I." : "Sew eye.", tokens: [1])
        }
        let session = CohereLiveSession(engine: engine, language: "en", mode: "clean")
        let silent = [Float](repeating: 0, count: 2_560)
        let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
        for chunk in Array(repeating: silent, count: 6) + Array(repeating: loud, count: 4) {
            _ = try await session.processChunk(chunk)
        }

        let metrics = await session.metricsSnapshot()
        #expect(metrics.speechRatio == 0.4, "4 of 10 slices passed the gate")
        #expect(metrics.decodeCount == 3)
        let latencies = metrics.decodeStepLatenciesMs
        #expect(metrics.stepMaxMs == latencies.max())
        #expect(metrics.stepP95Ms == CohereLiveMetrics.percentile(latencies, 0.95))
        let p50 = try #require(metrics.stepP50Ms)
        let p95 = try #require(metrics.stepP95Ms)
        let p99 = try #require(metrics.stepP99Ms)
        let slowest = try #require(metrics.stepMaxMs)
        #expect(p50 <= p95 && p95 <= p99 && p99 <= slowest)
        // "So I." showed, then "Sew eye." replaced both words; "Sew" then committed.
        #expect(await session.committedSegmentText() == "Sew")
        #expect(metrics.retractedWords == 2)

        let empty = await CohereLiveSession(engine: engine, language: "en", mode: "clean").metricsSnapshot()
        #expect(empty.speechRatio == nil && empty.stepP95Ms == nil && empty.stepMaxMs == nil)
    }

    @Test("One slice over the gate on near-silence (a click, the headset route switching) decodes and shows nothing")
    func oneLoudSliceShowsNothing() async throws {
        var audio = BandLimitedSpeech.roomTone(seconds: 3.2, rms: 0.0005)
        // A 3 ms click 40 ms into the take: its slice clears the 0.003 gate, not 0.010.
        for index in 0 ..< 48 {
            audio[640 + index] += index.isMultiple(of: 2) ? 0.06 : -0.06
        }
        let clickSlice = CohereLiveSession.rms(audio[0 ..< 2_560])
        #expect(clickSlice > CohereLiveConfig.defaultSpeechRMSThreshold && clickSlice < 0.010)

        let engine = FakeLiveEngine { _, _ in CohereWindowResult(text: "Thank you.", tokens: [1]) }
        let session = CohereLiveSession(engine: engine, language: "en", mode: "clean")
        var offset = 0
        while offset < audio.count {
            let step = try await session.processChunk(Array(audio[offset ..< offset + 2_560]))
            #expect(step.fullText.isEmpty, "words appeared at \(offset) with nobody speaking")
            offset += 2_560
        }
        #expect(try await session.finishOnStop().text.isEmpty)
        #expect(await engine.windowCalls.isEmpty)
    }

    @Test("Two loud slices apart on near-silence (a click, then a route-switch burst) decode nothing")
    func separateLoudSlicesAtTheOpeningDecodeNothing() async throws {
        let engine = FakeLiveEngine { _, _ in CohereWindowResult(text: "Thank you.", tokens: [1]) }
        let session = CohereLiveSession(engine: engine, language: "en", mode: "clean")
        let room = [Float](repeating: 0.0005, count: 2_560)
        let loud = makeToneSamples(count: 2_560, amplitude: 0.02)
        for chunk in [loud, room, room, loud] + Array(repeating: room, count: 12) {
            let step = try await session.processChunk(chunk)
            #expect(step.fullText.isEmpty)
        }
        #expect(await engine.windowCalls.isEmpty)
    }

    @Test("After the first commit, speech after a long pause decodes on its first slice")
    func speechAfterAPauseDecodesAtOnce() async throws {
        let engine = FakeLiveEngine { _, _ in CohereWindowResult(text: "hello world", tokens: [1, 2]) }
        let session = CohereLiveSession(engine: engine, language: "en", mode: "clean")
        let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
        let quiet = [Float](repeating: 0, count: 2_560)
        for chunk in Array(repeating: loud, count: 6) + Array(repeating: quiet, count: 20) {
            _ = try await session.processChunk(chunk)
        }
        #expect(await !session.committedSegmentText().isEmpty)
        let decodes = await engine.windowCalls.count
        let resumed = try await session.processChunk(loud)
        #expect(resumed.didDecode, "the opening rule held back speech mid-take")
        #expect(await engine.windowCalls.count == decodes + 1)
    }

    @Test("A mid-take pause commits the agreed held tail and decodes nothing while paused")
    func pauseCommitsAgreedTailAndStopsDecoding() async throws {
        let engine = FakeLiveEngine { _, _ in CohereWindowResult(text: "hello world", tokens: [1, 2]) }
        let session = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(pauseDetection: CoherePauseDetection(offFrames: 15)),
            language: "en",
            mode: "clean",
            voiceActivity: ToneVoiceActivity()
        )
        let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
        let quiet = [Float](repeating: 0, count: 2_560)
        for _ in 0 ..< 6 {
            _ = try await session.processChunk(loud)
        }
        #expect(await session.committedSegmentText() == "hello")
        #expect(await session.activeSegmentText() == "world")

        let decodesBeforePause = await engine.windowCalls.count
        var pausedStep: CohereLiveStepResult?
        for _ in 0 ..< 4 {
            let step = try await session.processChunk(quiet)
            if !step.didDecode, step.committedText == "hello world" { pausedStep = step }
        }
        let step = try #require(pausedStep, "the pause did not start after 540 ms of silence")
        #expect(step.activeText.isEmpty)
        #expect(await session.committedSegmentText() == "hello world")
        #expect(await engine.windowCalls.count == decodesBeforePause + 3)

        // More silence: the paused step stays cheap and decodes nothing.
        let pausedDecodes = await engine.windowCalls.count
        for _ in 0 ..< 6 {
            let quietStep = try await session.processChunk(quiet)
            #expect(!quietStep.didDecode)
        }
        #expect(await engine.windowCalls.count == pausedDecodes)

        // Stop while paused: no catch-up decode, and the settled tail is what was committed.
        let stop = try await session.finishOnStop()
        #expect(stop.text == "hello world")
        #expect(await engine.windowCalls.count == pausedDecodes)
    }

    @Test("A pause pass replaces only the finished segment, then later live words stay draft")
    func pausePassRevisesOnlyTheFinishedSegment() async throws {
        let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
        let quiet = [Float](repeating: 0, count: 2_560)
        let take = Array(repeating: loud, count: 6).flatMap { $0 } + Array(repeating: quiet, count: 8).flatMap { $0 }
        let resumed = OSAllocatedUnfairLock(initialState: false)
        let engine = FakeLiveEngine(
            batchHandler: { _, _ in "Hello, world." },
            windowHandler: { _, _ in
                resumed.withLock { $0 }
                    ? CohereWindowResult(text: "hello world again", tokens: [1, 2, 3])
                    : CohereWindowResult(text: "hello world", tokens: [1, 2])
            }
        )
        let session = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(
                pauseDetection: CoherePauseDetection(offFrames: 15)
            ),
            language: "en",
            mode: "clean",
            suppressedScripts: CohereSuppressedScripts(allowing: ["zh"]),
            voiceActivity: ToneVoiceActivity(),
            pauseAudio: { start, end in
                let lower = max(0, start)
                let upper = min(take.count, end)
                guard upper > lower else { return nil }
                return Array(take[lower ..< upper])
            }
        )
        for _ in 0 ..< 6 {
            _ = try await session.processChunk(loud)
        }
        #expect(await session.committedSegmentText() == "hello")

        var paused: CohereLiveStepResult?
        for _ in 0 ..< 5 where paused == nil {
            let step = try await session.processChunk(quiet)
            if step.pausePass != nil { paused = step }
        }
        let step = try #require(paused, "the pause pass did not run at pause entry")
        let pass = try #require(step.pausePass)
        #expect(pass.liveText == "hello world")
        #expect(pass.revisedText == "Hello, world.")
        #expect(pass.startOffset == 0)
        #expect(pass.settledPrefixLength == "Hello, world.".count)
        #expect(step.fullText == "Hello, world.")
        #expect(step.committedText == "Hello, world.")
        #expect(step.activeText.isEmpty)
        #expect(await engine.batchCalls.count == 1)
        #expect(await engine.batchCalls.first?.language == nil, "the pause pass uses auto language")
        #expect(await engine.batchCalls.first?.mode == "clean")
        #expect(await engine.batchCalls.first?.suppressing == [.kana, .hangul],
                "the pause pass writes no script the live steps may not")
        #expect(await engine.windowCalls.allSatisfy { $0.suppressing == [.kana, .hangul] })
        let metrics = await session.metricsSnapshot()
        #expect(metrics.pausePassCount == 1)
        #expect(metrics.pausePassFailures == 0)
        #expect(metrics.pausePassDurationsMs.count == 1)

        // Speech after the pause appends to the revised text; only the finished segment
        // is solid, so the new words stay after the settled prefix.
        resumed.withLock { $0 = true }
        var resumedStep: CohereLiveStepResult?
        for _ in 0 ..< 4 where resumedStep == nil {
            let next = try await session.processChunk(loud)
            if next.activeText == "again" { resumedStep = next }
        }
        let after = try #require(resumedStep, "the resume words did not reach the live text")
        #expect(after.fullText == "Hello, world. again")
        #expect(after.committedText == "Hello, world.")
        #expect(after.activeText == "again")
        #expect(await session.finalText() == "Hello, world. again")
    }

    @Test("A second pause pass appends its revision after the first, both solid")
    func twoPausePassesAccumulate() async throws {
        let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
        let quiet = [Float](repeating: 0, count: 2_560)
        let take = Array(repeating: loud, count: 14).flatMap { $0 } + Array(repeating: quiet, count: 16).flatMap { $0 }
        let resumed = OSAllocatedUnfairLock(initialState: false)
        let engine = FakeLiveEngine(
            batchHandler: { index, _ in index == 0 ? "Hello, world." : "Again, now." },
            windowHandler: { _, _ in
                resumed.withLock { $0 }
                    ? CohereWindowResult(text: "hello world again now", tokens: [1, 2, 3, 4])
                    : CohereWindowResult(text: "hello world", tokens: [1, 2])
            }
        )
        let session = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(
                pauseDetection: CoherePauseDetection(offFrames: 15)
            ),
            language: "en",
            mode: "clean",
            voiceActivity: ToneVoiceActivity(),
            pauseAudio: { start, end in
                let lower = max(0, start)
                let upper = min(take.count, end)
                guard upper > lower else { return nil }
                return Array(take[lower ..< upper])
            }
        )
        for _ in 0 ..< 6 {
            _ = try await session.processChunk(loud)
        }
        var first: CoherePausePassResult?
        for _ in 0 ..< 6 where first == nil {
            let step = try await session.processChunk(quiet)
            first = step.pausePass
        }
        #expect(first?.revisedText == "Hello, world.")
        #expect(await session.finalText() == "Hello, world.")

        resumed.withLock { $0 = true }
        for _ in 0 ..< 8 {
            _ = try await session.processChunk(loud)
        }
        var second: CoherePausePassResult?
        for _ in 0 ..< 8 where second == nil {
            let step = try await session.processChunk(quiet)
            second = step.pausePass
        }
        let pass = try #require(second, "the second pause pass did not run")
        #expect(pass.liveText == "again now")
        #expect(pass.revisedText == "Again, now.")
        #expect(pass.startOffset == "Hello, world. ".count)
        #expect(pass.settledPrefixLength == "Hello, world. Again, now.".count)
        #expect(await session.finalText() == "Hello, world. Again, now.")
        #expect(await engine.batchCalls.count == 2)
    }

    @Test("A pause pass starts at the resume, not at the pause before a long silence")
    func pausePassSkipsTheSilenceBeforeAResume() async throws {
        let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
        let quiet = [Float](repeating: 0, count: 2_560)
        let opening = Array(repeating: loud, count: 6).flatMap { $0 }
        let silence = Array(repeating: quiet, count: 40).flatMap { $0 }
        let resumedSpeech = Array(repeating: loud, count: 3).flatMap { $0 }
        let tail = Array(repeating: quiet, count: 8).flatMap { $0 }
        let take = opening + silence + resumedSpeech + tail
        let engine = FakeLiveEngine(
            batchHandler: { index, _ in index == 0 ? "Hello." : "World." },
            windowHandler: { _, _ in CohereWindowResult(text: "hello world", tokens: [1, 2]) }
        )
        let session = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(
                pauseDetection: CoherePauseDetection(offFrames: 15)
            ),
            language: "en",
            mode: "clean",
            voiceActivity: ToneVoiceActivity(),
            pauseAudio: { start, end in
                let lower = max(0, start)
                let upper = min(take.count, end)
                guard upper > lower else { return nil }
                return Array(take[lower ..< upper])
            }
        )
        for _ in 0 ..< 6 {
            _ = try await session.processChunk(loud)
        }
        var first: CoherePausePassResult?
        for _ in 0 ..< 6 where first == nil {
            first = try await session.processChunk(quiet).pausePass
        }
        let pause = try #require(first)
        for _ in 0 ..< 30 {
            _ = try await session.processChunk(quiet)
        }
        for _ in 0 ..< 3 {
            _ = try await session.processChunk(loud)
        }
        var second: CoherePausePassResult?
        for _ in 0 ..< 8 where second == nil {
            second = try await session.processChunk(quiet).pausePass
        }
        let resumed = try #require(second, "the second pause pass did not run")
        #expect(resumed.segmentStartSample > pause.segmentEndSample + 16_000,
                "the second segment started after the long silence")
        #expect(resumed.segmentEndSample - resumed.segmentStartSample < 5 * 16_000,
                "the pass decoded the speech segment, not the silence before it")
    }

    @Test("Without pause audio, a pause decodes nothing and the live text is unchanged")
    func noPauseAudioLeavesTheLiveTextAlone() async throws {
        let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
        let quiet = [Float](repeating: 0, count: 2_560)
        let engine = FakeLiveEngine { _, _ in CohereWindowResult(text: "hello world", tokens: [1, 2]) }
        let session = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(pauseDetection: CoherePauseDetection(offFrames: 15)),
            language: "en",
            mode: "clean",
            voiceActivity: ToneVoiceActivity()
        )
        for _ in 0 ..< 6 {
            _ = try await session.processChunk(loud)
        }
        let speaking = try await session.processChunk(quiet)
        #expect(speaking.committedText == "hello")
        #expect(speaking.activeText == "world", "no pass keeps agreement's shown tail")
        for _ in 0 ..< 4 {
            _ = try await session.processChunk(quiet)
        }
        #expect(await engine.batchCalls.isEmpty, "no pause audio must run no pause pass")
        #expect(await session.finalText() == "hello world")
        #expect(await session.committedSegmentText() == "hello world")
    }

    @Test("A pause and resume in one drain decode the paused segment, not the resume's pre-roll")
    func pauseAndResumeInOneDrainPassThePausedSegment() async throws {
        let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
        let opening = Array(repeating: loud, count: 6).flatMap { $0 }
        // One chunk: the 15 silent frames a pause needs, then speech that reopens the take.
        let silence = [Float](repeating: 0, count: 12_000)
        let resumedSpeech = Array(repeating: loud, count: 6).flatMap { $0 }
        let take = opening + silence + resumedSpeech
        let engine = FakeLiveEngine(
            batchHandler: { _, _ in "Hello, world." },
            windowHandler: { _, _ in CohereWindowResult(text: "hello world", tokens: [1, 2]) }
        )
        let session = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(
                pauseDetection: CoherePauseDetection(offFrames: 15)
            ),
            language: "en",
            mode: "clean",
            voiceActivity: ToneVoiceActivity(),
            pauseAudio: { start, end in
                let lower = max(0, start)
                let upper = min(take.count, end)
                guard upper > lower else { return nil }
                return Array(take[lower ..< upper])
            }
        )
        for _ in 0 ..< 6 {
            _ = try await session.processChunk(loud)
        }
        // The drain takes in the pause and the resume that follows it before any step runs.
        let step = try await session.processChunk(silence + resumedSpeech)
        let pass = try #require(step.pausePass, "the pause pass did not run in the resume's drain")
        #expect(pass.segmentStartSample == 0, "the pass starts at the take, not at the resume pre-roll")
        #expect(pass.segmentEndSample <= opening.count + silence.count,
                "the pass ends at the pause entry, before the resumed speech")
        #expect(pass.segmentEndSample - pass.segmentStartSample > 20_000,
                "the pass decoded the segment, not only the silence before the resume")
        #expect(await engine.batchCalls.first?.sampleCount == pass.segmentEndSample - pass.segmentStartSample)
        #expect(pass.liveText == "hello world")
        // The resumed decode shares this step, but the pass measures only its own revision.
        #expect(pass.settledText == "Hello, world.")
        #expect(pass.startOffset == pass.settledText.count - pass.revisedText.count)
        #expect(step.fullText.hasPrefix(pass.settledText))
    }

    @Test("A failed pause pass keeps its segment's words, and the next pass revises only the next segment")
    func failedPausePassKeepsItsSegmentForTheNextPass() async throws {
        let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
        let quietRun = [Float](repeating: 0, count: 12_000)
        let take = Array(repeating: loud, count: 40).flatMap { $0 }
            + Array(repeating: [Float](repeating: 0, count: 2_560), count: 30).flatMap { $0 }
        let resumed = OSAllocatedUnfairLock(initialState: false)
        let engine = FakeLiveEngine(
            batchHandler: { index, _ in
                if index == 0 { throw PausePassFailure() }
                return "Again, now."
            },
            windowHandler: { _, _ in
                resumed.withLock { $0 }
                    ? CohereWindowResult(text: "hello world again now", tokens: [1, 2, 3, 4])
                    : CohereWindowResult(text: "hello world", tokens: [1, 2])
            }
        )
        let session = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(
                pauseDetection: CoherePauseDetection(offFrames: 15)
            ),
            language: "en",
            mode: "clean",
            voiceActivity: ToneVoiceActivity(),
            pauseAudio: { start, end in
                let lower = max(0, start)
                let upper = min(take.count, end)
                guard upper > lower else { return nil }
                return Array(take[lower ..< upper])
            }
        )
        for _ in 0 ..< 6 {
            _ = try await session.processChunk(loud)
        }
        let failedStep = try await session.processChunk(quietRun)
        #expect(failedStep.pausePass == nil)
        #expect(failedStep.fullText == "hello world", "a failed pass keeps the segment's live words")
        #expect(failedStep.committedText == "hello world")
        let failedMetrics = await session.metricsSnapshot()
        #expect(failedMetrics.pausePassCount == 1)
        #expect(failedMetrics.pausePassFailures == 1)

        // The next segment's pass revises only itself; the failed segment stays its own.
        resumed.withLock { $0 = true }
        for _ in 0 ..< 8 {
            _ = try await session.processChunk(loud)
        }
        let secondStep = try await session.processChunk(quietRun)
        let second = try #require(secondStep.pausePass, "the second pause pass did not run")
        #expect(second.liveText == "again now", "the failed segment is not part of the next segment")
        #expect(second.revisedText == "Again, now.")
        #expect(second.settledText == "hello world Again, now.")
        #expect(second.startOffset == "hello world ".count)
        #expect(secondStep.fullText == "hello world Again, now.")
        #expect(secondStep.committedText == "hello world Again, now.")
        #expect(secondStep.activeText.isEmpty)
        let metrics = await session.metricsSnapshot()
        #expect(metrics.pausePassCount == 2)
        #expect(metrics.pausePassFailures == 1)
        #expect(await session.finalText() == "hello world Again, now.")
    }

    @Test("A pass skips the tentative tail by units, so a resume word starting with it keeps its letters")
    func pausePassSkipsTheTentativeTailByUnit() async throws {
        let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
        let quietRun = [Float](repeating: 0, count: 12_000)
        let take = Array(repeating: loud, count: 30).flatMap { $0 }
            + Array(repeating: [Float](repeating: 0, count: 2_560), count: 20).flatMap { $0 }
        let resumed = OSAllocatedUnfairLock(initialState: false)
        let tailWord = OSAllocatedUnfairLock(initialState: false)
        let engine = FakeLiveEngine(
            batchHandler: { _, _ in "Hello, world in." },
            windowHandler: { _, _ in
                if resumed.withLock({ $0 }) {
                    return CohereWindowResult(text: "hello world into the", tokens: [1, 2, 3, 4])
                }
                return CohereWindowResult(
                    text: tailWord.withLock { $0 } ? "hello world in" : "hello world",
                    tokens: [1, 2, 3]
                )
            }
        )
        let session = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(
                pauseDetection: CoherePauseDetection(offFrames: 15)
            ),
            language: "en",
            mode: "clean",
            voiceActivity: ToneVoiceActivity(),
            pauseAudio: { start, end in
                let lower = max(0, start)
                let upper = min(take.count, end)
                guard upper > lower else { return nil }
                return Array(take[lower ..< upper])
            }
        )
        for _ in 0 ..< 6 {
            _ = try await session.processChunk(loud)
        }
        // The last speech decode adds "in": at the pause it is shown but not agreed, so the
        // pass replaces it while agreement's shown tail still ends with it.
        tailWord.withLock { $0 = true }
        _ = try await session.processChunk(loud)
        let pauseStep = try await session.processChunk(quietRun)
        let pass = try #require(pauseStep.pausePass, "the pause pass did not run")
        #expect(pass.liveText == "hello world in")
        #expect(await session.finalText() == "Hello, world in.")

        resumed.withLock { $0 = true }
        var resumedStep: CohereLiveStepResult?
        for _ in 0 ..< 6 where resumedStep == nil {
            let step = try await session.processChunk(loud)
            if step.fullText.hasSuffix("into the") { resumedStep = step }
        }
        let step = try #require(resumedStep, "the resume words did not reach the live text")
        #expect(step.fullText == "Hello, world in. into the",
                "the tail \"in\" is a unit, not a character prefix of \"into\"")
        #expect(step.committedText == "Hello, world in.")
        #expect(step.activeText == "into the")
        #expect(step.fullText.hasPrefix(step.committedText))
    }

    @Test("A part of a multi-word tentative tail committed later keeps committed a prefix of full")
    func partialCommitOfATentativeTailKeepsCommittedAPrefixOfFull() async throws {
        let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
        let quietRun = [Float](repeating: 0, count: 12_000)
        let take = Array(repeating: loud, count: 40).flatMap { $0 }
            + Array(repeating: [Float](repeating: 0, count: 2_560), count: 20).flatMap { $0 }
        let resumed = OSAllocatedUnfairLock(initialState: false)
        let extended = OSAllocatedUnfairLock(initialState: false)
        let resumeDecodes = OSAllocatedUnfairLock(initialState: 0)
        let engine = FakeLiveEngine(
            batchHandler: { _, _ in "Alpha, beta, gamma, delta, epsilon." },
            windowHandler: { _, _ in
                if resumed.withLock({ $0 }) {
                    // Consecutive decodes share two of the three tail units, so whichever
                    // one commits agrees on a part of the replaced tail.
                    let even = resumeDecodes.withLock { value in
                        value += 1
                        return value % 2 == 0
                    }
                    return CohereWindowResult(
                        text: even
                            ? "alpha beta gamma delta epsilon omega"
                            : "alpha beta gamma delta epsilon zeta",
                        tokens: [1, 2, 3, 4, 5]
                    )
                }
                return CohereWindowResult(
                    text: extended.withLock { $0 }
                        ? "alpha beta gamma delta epsilon"
                        : "alpha beta gamma",
                    tokens: [1, 2, 3]
                )
            }
        )
        let session = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(
                pauseDetection: CoherePauseDetection(offFrames: 15)
            ),
            language: "en",
            mode: "clean",
            voiceActivity: ToneVoiceActivity(),
            pauseAudio: { start, end in
                let lower = max(0, start)
                let upper = min(take.count, end)
                guard upper > lower else { return nil }
                return Array(take[lower ..< upper])
            }
        )
        for _ in 0 ..< 6 {
            _ = try await session.processChunk(loud)
        }
        // The tail shown at the pause is two words the decode has not agreed: the pass
        // replaces them, and agreement keeps nothing at those units.
        extended.withLock { $0 = true }
        _ = try await session.processChunk(loud)
        let pauseStep = try await session.processChunk(quietRun)
        let pass = try #require(pauseStep.pausePass, "the pause pass did not run")
        #expect(pass.liveText == "alpha beta gamma delta epsilon")
        #expect(await session.finalText() == "Alpha, beta, gamma, delta, epsilon.")

        // The resume reads the replaced words again and commits part of them: the display
        // must keep the committed text a prefix of the full text, with no repeated segment.
        resumed.withLock { $0 = true }
        var committedPart: CohereLiveStepResult?
        for _ in 0 ..< 10 where committedPart == nil {
            let step = try await session.processChunk(loud)
            if step.committedText == "Alpha, beta, gamma, delta, epsilon. delta" {
                committedPart = step
            }
        }
        let step = try #require(committedPart, "the resume never committed part of the tentative tail")
        #expect(step.activeText == "epsilon omega" || step.activeText == "epsilon zeta")
        #expect(step.fullText == step.committedText + " " + step.activeText,
                "the full text is the committed text and the tail, with the segment once")
        #expect(step.fullText.hasPrefix(step.committedText))
    }

    @Test("Speech queued while a pause pass decodes waits and is not lost")
    func resumeAudioQueuedDuringAPausePassIsKept() async throws {
        let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
        let quiet = [Float](repeating: 0, count: 2_560)
        let take = Array(repeating: loud, count: 6).flatMap { $0 } + Array(repeating: quiet, count: 8).flatMap { $0 }
        let gate = PausePassGate()
        let resumed = OSAllocatedUnfairLock(initialState: false)
        let engine = FakeLiveEngine(
            batchHandler: { _, _ in
                await gate.wait()
                return "Hello, world."
            },
            windowHandler: { _, _ in
                resumed.withLock { $0 }
                    ? CohereWindowResult(text: "hello world again", tokens: [1, 2, 3])
                    : CohereWindowResult(text: "hello world", tokens: [1, 2])
            }
        )
        let session = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(
                pauseDetection: CoherePauseDetection(offFrames: 15)
            ),
            language: "en",
            mode: "clean",
            voiceActivity: ToneVoiceActivity(),
            pauseAudio: { start, end in
                let lower = max(0, start)
                let upper = min(take.count, end)
                guard upper > lower else { return nil }
                return Array(take[lower ..< upper])
            }
        )
        for _ in 0 ..< 6 {
            _ = try await session.processChunk(loud)
        }
        for _ in 0 ..< 3 {
            _ = try await session.processChunk(quiet)
        }

        let paused = Task { try await session.processChunk(quiet) }
        await gate.waitUntilStarted()
        resumed.withLock { $0 = true }
        session.enqueueAudio(loud)
        await gate.open()
        let pausedStep = try await paused.value
        #expect(pausedStep.pausePass?.revisedText == "Hello, world.")
        #expect(await session.hasEnoughPendingForStep(), "the resume audio stayed queued")

        let resumedStep = try await session.processChunk(loud)
        #expect(resumedStep.didDecode, "the queued resume audio was decoded, not dropped")
        #expect(resumedStep.fullText == "Hello, world. again")
    }

    @Test("A resume decodes from a 400 ms pre-roll before the detected onset")
    func resumePinsPreRollBeforeOnset() async throws {
        let engine = FakeLiveEngine { _, _ in CohereWindowResult(text: "hello world", tokens: [1, 2]) }
        let session = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(pauseDetection: CoherePauseDetection(offFrames: 15)),
            language: "en",
            mode: "clean",
            voiceActivity: ToneVoiceActivity()
        )
        let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
        let quiet = [Float](repeating: 0, count: 2_560)
        for _ in 0 ..< 6 {
            _ = try await session.processChunk(loud)
        }
        for _ in 0 ..< 8 {
            _ = try await session.processChunk(quiet)
        }

        // Speech starts at 35,840; the 576-sample frame holding its first sample starts
        // at 35,712, so the resume window starts 6,400 samples before that.
        let resumed = try await session.processChunk(loud)
        #expect(resumed.didDecode)
        #expect(resumed.audioEndSample == 38_400)
        #expect(resumed.windowStartSample == 35_712 - 6_400)
        #expect(await engine.windowCalls.last?.sampleCount == 38_400 - (35_712 - 6_400))
    }

    @Test("Speech after a pause that only the voice-activity model hears is decoded")
    func resumeDecodesSpeechUnderTheGate() async throws {
        let engine = FakeLiveEngine { _, _ in CohereWindowResult(text: "hello world", tokens: [1, 2]) }
        let session = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(pauseDetection: CoherePauseDetection(offFrames: 15)),
            language: "en",
            mode: "clean",
            voiceActivity: ToneVoiceActivity(audible: 0.001)
        )
        let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
        let silence = [Float](repeating: 0, count: 2_560)
        // RMS 0.0014: under the 0.003 gate, but the model hears it.
        let underGate = makeToneSamples(count: 2_560, amplitude: 0.002)
        for _ in 0 ..< 6 {
            _ = try await session.processChunk(loud)
        }
        for _ in 0 ..< 8 {
            _ = try await session.processChunk(silence)
        }
        let paused = await engine.windowCalls.count

        var decoded = 0
        for _ in 0 ..< 4 {
            let step = try await session.processChunk(underGate)
            if step.didDecode { decoded += 1 }
        }
        #expect(decoded == 4)
        #expect(await engine.windowCalls.count == paused + 4)
    }

    @Test("A pause commits a held word an anchored decode agreed on with its timing")
    func pauseCommitsHeldWordWithItsTiming() async throws {
        // The opening previews are unanchored; after the first commit, "hello there"
        // replaces the held "world", and the next decode agrees on "there" without
        // committing anything. The pause then commits "there" from that decode.
        let activations = CohereWindowActivations(
            timingHidden: [Float](repeating: 0.1, count: 16),
            boundaryHidden: [Float](repeating: 0.2, count: 16),
            encoderFrames: 4,
            hiddenSize: 4,
            features: [Float](repeating: 0, count: 32),
            melFrames: 4,
            melBins: 8,
            validFrames: 4
        )
        let engine = FakeLiveEngine { index, _ in
            CohereWindowResult(
                text: index < 3 ? "hello world" : "hello there",
                tokens: [1, 2],
                activations: activations
            )
        }
        let timer = FakeWordTimer { targets, _ in
            let slots: [(Double, Double)] = [(0.1, 0.3), (0.3, 0.5)]
            let words = targets.enumerated().compactMap { index, item -> CohereTimedWord? in
                guard !item.labels.isEmpty, index < slots.count else { return nil }
                return CohereTimedWord(text: item.word, start: slots[index].0, end: slots[index].1)
            }
            return CohereWordTimingResult(words: words, ctcWords: words, error: nil)
        }
        let session = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(pauseDetection: CoherePauseDetection(offFrames: 15)),
            language: "en",
            mode: "clean",
            wordTimer: timer,
            voiceActivity: ToneVoiceActivity()
        )
        let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
        let quiet = [Float](repeating: 0, count: 2_560)
        for _ in 0 ..< 6 {
            _ = try await session.processChunk(loud)
        }
        #expect(await session.committedSegmentText() == "hello")
        #expect(await session.activeSegmentText() == "there")

        var pauseWords: [CohereTimedWord] = []
        for _ in 0 ..< 6 {
            let step = try await session.processChunk(quiet)
            if !step.didDecode { pauseWords += step.timedWords }
        }
        #expect(await session.committedSegmentText() == "hello there")
        #expect(pauseWords.map(\.text) == ["there"])
        #expect(await session.committedWords.map(\.text) == ["hello", "there"])
    }

    @Test("A failed voice-activity score neither pauses the take nor counts as speech")
    func failedVoiceActivityScoreChangesNothing() async throws {
        func decodes(voiceActivity: (any CohereLiveVoiceActivity)?) async throws -> Int {
            let engine = FakeLiveEngine { _, _ in CohereWindowResult(text: "hello world", tokens: [1, 2]) }
            let session = CohereLiveSession(
                engine: engine,
                config: CohereLiveConfig(pauseDetection: CoherePauseDetection(offFrames: 15)),
                language: "en",
                mode: "clean",
                voiceActivity: voiceActivity
            )
            let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
            let quiet = [Float](repeating: 0, count: 2_560)
            for chunk in Array(repeating: loud, count: 6) + Array(repeating: quiet, count: 30) {
                _ = try await session.processChunk(chunk)
            }
            return await engine.windowCalls.count
        }
        // Scored frames as speech would keep the window decoding through the silence.
        #expect(try await decodes(voiceActivity: FailingVoiceActivity()) == decodes(voiceActivity: nil))
    }

    @Test("A resume is heard when the voice-activity stream lags speech after a silence")
    func resumeStartsTheVoiceActivityStreamAgain() async throws {
        let engine = FakeLiveEngine { _, _ in CohereWindowResult(text: "hello world", tokens: [1, 2]) }
        let session = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(pauseDetection: CoherePauseDetection(offFrames: 15)),
            language: "en",
            mode: "clean",
            voiceActivity: LaggingVoiceActivity()
        )
        let loud = makeToneSamples(count: 2_560, amplitude: 0.2)
        let quiet = [Float](repeating: 0, count: 2_560)
        for _ in 0 ..< 6 {
            _ = try await session.processChunk(loud)
        }
        for _ in 0 ..< 8 {
            _ = try await session.processChunk(quiet)
        }
        let paused = await engine.windowCalls.count

        let resumed = try await session.processChunk(loud)
        #expect(resumed.didDecode)
        #expect(await engine.windowCalls.count == paused + 1)
    }

    @Test("Quiet HFP speech over the gate for two slices shows its words, and they stay through the pause")
    func twoSlicesOfQuietSpeechShowWords() async throws {
        let room = BandLimitedSpeech.roomTone(seconds: 0.96, rms: 0.0005)
        let audio = room + BandLimitedSpeech.hfp(seconds: 0.32) + room
        let engine = FakeLiveEngine { _, _ in CohereWindowResult(text: "Testing.", tokens: [1]) }
        let session = CohereLiveSession(engine: engine, language: "en", mode: "clean")
        var shownAt: Int?
        var offset = 0
        while offset < audio.count {
            let step = try await session.processChunk(Array(audio[offset ..< offset + 2_560]))
            offset += 2_560
            if shownAt == nil, !step.fullText.isEmpty { shownAt = offset }
            if shownAt != nil {
                #expect(step.fullText == "Testing.", "the words left the screen at \(offset)")
            }
        }
        let shown = try #require(shownAt, "quiet speech never showed")
        #expect(shown <= room.count + 5_120, "the words should show by the second slice of speech")
    }

    @Test("Quiet Bluetooth HFP speech passes the default speech gate; -66 dBFS room tone never does")
    func defaultGateHearsQuietHeadsetSpeech() async throws {
        let hfp = BandLimitedSpeech.hfp(seconds: 3.2)
        #expect(CohereLiveSession.rms(hfp) < 0.010, "the fixture must be as quiet as an AirPods HFP mic")

        let engine = FakeLiveEngine { _, _ in CohereWindowResult(text: "testing my headset", tokens: [1, 2, 3]) }
        let session = CohereLiveSession(engine: engine, language: "en", mode: "clean")
        var offset = 0
        while offset < hfp.count {
            let step = try await session.processChunk(Array(hfp[offset ..< min(offset + 2_560, hfp.count)]))
            // The first slice alone is too little to decode; every later one decodes.
            #expect(step.didDecode == (offset > 0), "chunk at \(offset) missed the speech gate")
            offset += 2_560
        }
        #expect(await session.committedSegmentText() == "testing my")

        let roomEngine = FakeLiveEngine { _, _ in CohereWindowResult(text: "Thank you.", tokens: [1]) }
        let room = CohereLiveSession(engine: roomEngine, language: "en", mode: "clean")
        let tone = BandLimitedSpeech.roomTone(seconds: 8, rms: 0.0005)
        offset = 0
        while offset < tone.count {
            let step = try await room.processChunk(Array(tone[offset ..< offset + 2_560]))
            #expect(!step.didDecode && step.fullText.isEmpty)
            offset += 2_560
        }
        #expect(await roomEngine.windowCalls.isEmpty)
    }

    @Test("The real word timer re-bases the window past the cap without repeating or dropping words")
    func realWordTimerCommitsEachWordOnce() async throws {
        let timer = try CohereLiveTimingFixture.timer()
        let engine = FakeLiveEngine { _, samples in
            CohereLiveTimingFixture.recognize(samples)
        }
        let session = CohereLiveSession(engine: engine, language: "en", mode: "verbatim", wordTimer: timer)
        let audio = CohereLiveTimingFixture.speak(wordCount: 8)

        var offset = 0
        while offset < audio.count {
            let end = min(offset + 2_560, audio.count)
            _ = try await session.processChunk(Array(audio[offset ..< end]))
            offset = end
        }
        let stop = try await session.finishOnStop()

        // 5.76 s of speech is longer than the 2 s window, so the window is re-based on timed
        // boundaries mid-take. The 0.8 s context then holds one committed word, too few for
        // agreement to anchor on: timing must skip it as spoken (without a timer the take
        // reads "a b c d d e f"). Every word survives exactly once.
        let calls = await engine.windowCalls
        #expect(calls.allSatisfy { $0.sampleCount <= 32_000 && $0.captureActivations })
        #expect(stop.text == "a b c d e f g h")
        let words = await session.committedWords
        #expect(words.map(\.text) == Array("abcdefg").map(String.init))
        #expect(zip(words, words.dropFirst()).allSatisfy { $0.end <= $1.start })
    }
}

/// Deterministic stand-ins for a headset microphone over Bluetooth HFP, and the room tone
/// between sentences.
private enum BandLimitedSpeech {
    static let sampleRate = Float(CohereAudioFrontEnd.sampleRate)

    /// A voiced vowel (140 Hz and its harmonics, four syllables a second) at a studio
    /// level (RMS 0.05), band-limited to the 300–3400 Hz HFP band and 10 dB quieter.
    static func hfp(seconds: Float) -> [Float] {
        let count = Int(seconds * sampleRate)
        var voice = (0 ..< count).map { index -> Float in
            let t = Float(index) / sampleRate
            let harmonics = (1 ... 28).reduce(Float(0)) { sum, k in
                sum + sin(2 * Float.pi * 140 * Float(k) * t) / Float(k)
            }
            return harmonics * (0.4 + 0.6 * abs(sin(Float.pi * 4 * t)))
        }
        let scale = 0.05 / CohereLiveSession.rms(voice)
        voice = voice.map { $0 * scale }
        let band = biquad(biquad(voice, highPassAt: 300), lowPassAt: 3_400)
        let gain = pow(10, Float(-10) / 20)
        return band.map { $0 * gain }
    }

    /// White noise at a fixed RMS from a fixed seed.
    static func roomTone(seconds: Float, rms: Float) -> [Float] {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        let noise = (0 ..< Int(seconds * sampleRate)).map { _ -> Float in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(Int64(bitPattern: state >> 11) - (1 << 52)) / Float(1 << 52)
        }
        let scale = rms / CohereLiveSession.rms(noise)
        return noise.map { $0 * scale }
    }

    private static func biquad(_ input: [Float], highPassAt frequency: Float) -> [Float] {
        let (cosw, alpha) = coefficients(frequency)
        return filter(input, b: [(1 + cosw) / 2, -(1 + cosw), (1 + cosw) / 2], a: [1 + alpha, -2 * cosw, 1 - alpha])
    }

    private static func biquad(_ input: [Float], lowPassAt frequency: Float) -> [Float] {
        let (cosw, alpha) = coefficients(frequency)
        return filter(input, b: [(1 - cosw) / 2, 1 - cosw, (1 - cosw) / 2], a: [1 + alpha, -2 * cosw, 1 - alpha])
    }

    /// A 2-pole Butterworth section: alpha = sin(w) / 2Q with Q = 1/√2.
    private static func coefficients(_ frequency: Float) -> (cosw: Float, alpha: Float) {
        let w = 2 * Float.pi * frequency / sampleRate
        return (cos(w), sin(w) / Float(2).squareRoot())
    }

    private static func filter(_ x: [Float], b: [Float], a: [Float]) -> [Float] {
        var y = [Float](repeating: 0, count: x.count)
        for n in x.indices {
            let x1 = n >= 1 ? x[n - 1] : 0, x2 = n >= 2 ? x[n - 2] : 0
            let y1 = n >= 1 ? y[n - 1] : 0, y2 = n >= 2 ? y[n - 2] : 0
            y[n] = (b[0] * x[n] + b[1] * x1 + b[2] * x2 - a[1] * y1 - a[2] * y2) / a[0]
        }
        return y
    }
}

/// A real `CohereWordTimer` on tiny heads and tokenizers, and a recognizer that "hears" it.
///
/// Speech is word `k` (letter `a` + k) held for 8 encoder frames (640 ms) at level
/// `0.1 + 0.05 k`, then one 80 ms frame at 0.02 (still speech to the RMS gate, but a
/// blank to the timer). `recognize` decodes any window of that audio the way the
/// encoder + decoder would: one word per run of a level, cut words included, with
/// timing activations whose timestamp head picks the frame's word (or blank).
enum CohereLiveTimingFixture {
    static let letters = Array("abcdefgh").map(String.init)
    static let framesPerWord = 9
    static let samplesPerFrame = CohereAudioFrontEnd.hopLength * 8

    static func speak(wordCount: Int) -> [Float] {
        var audio: [Float] = []
        for word in 0 ..< wordCount {
            audio += [Float](repeating: 0.1 + 0.05 * Float(word), count: samplesPerFrame * (framesPerWord - 1))
            audio += [Float](repeating: 0.02, count: samplesPerFrame)
        }
        return audio
    }

    static func recognize(_ samples: [Float]) -> CohereWindowResult {
        let blank = letters.count
        let classes = blank + 1
        let validFrames = samples.count / CohereAudioFrontEnd.hopLength
        let encoderFrames = (validFrames + 7) / 8
        var hidden = [Float](repeating: 0, count: encoderFrames * classes)
        var words: [String] = []
        var previous = blank
        for frame in 0 ..< encoderFrames {
            let level = samples[min(frame * samplesPerFrame + samplesPerFrame / 2, samples.count - 1)]
            let word = level < 0.05 ? blank : Int(((level - 0.1) / 0.05).rounded())
            hidden[frame * classes + word] = 1
            if word != blank, word != previous { words.append(letters[word]) }
            previous = word
        }
        let activations = CohereWindowActivations(
            timingHidden: hidden,
            boundaryHidden: hidden,
            encoderFrames: encoderFrames,
            hiddenSize: classes,
            features: [Float](repeating: 0, count: validFrames + 1),
            melFrames: validFrames + 1,
            melBins: 1,
            validFrames: validFrames
        )
        return CohereWindowResult(text: words.joined(separator: " "), tokens: words.indices.map { $0 }, activations: activations)
    }

    static func timer() throws -> CohereWordTimer {
        let classes = letters.count + 1
        let boundaryHidden = 2
        let config = CohereConfig.AlignmentHead(
            wordTimestampLayer: 0,
            vocabSize: classes,
            wordBoundaryLayer: 0,
            hiddenSize: boundaryHidden,
            kernelSize: 3,
            wordBoundaryDilations: []
        )
        var timestampWeight = [Float](repeating: 0, count: classes * classes)
        for c in 0 ..< classes { timestampWeight[c * classes + c] = 10 }
        // A flat boundary head: word edges come from the timestamp head's CTC anchors.
        let metal = try CohereTestMetal.context()
        let heads = try CohereAlignmentHeads(
            config: config,
            encoderHiddenSize: classes,
            melBins: 1,
            subframes: 8,
            timestampWeight: timestampWeight,
            timestampBias: [Float](repeating: 0, count: classes),
            encProjWeight: [Float](repeating: 0, count: boundaryHidden * classes),
            encProjBias: [Float](repeating: 0, count: boundaryHidden),
            subframeEmbeddings: [Float](repeating: 0, count: 8 * boundaryHidden),
            melProjWeight: [Float](repeating: 0, count: 3 * boundaryHidden),
            melProjBias: [Float](repeating: 0, count: boundaryHidden),
            blocks: [],
            classifierWeight: [Float](repeating: 0, count: 2 * boundaryHidden),
            classifierBias: [0, 0],
            device: metal.device,
            library: metal.library,
            commandQueue: metal.commandQueue
        )
        var mainVocab: [String: Int] = ["<unk>": 0, "▁": 1]
        var merges: [[String]] = []
        var alignmentVocab: [String: Int] = ["▁": letters.count]
        for (index, letter) in letters.enumerated() {
            mainVocab[letter] = 10 + index
            mainVocab["▁" + letter] = 30 + index
            merges.append(["▁", letter])
            alignmentVocab[letter] = index
        }
        return try CohereWordTimer(
            heads: heads,
            tokenizer: tokenizer(vocab: mainVocab, merges: merges),
            alignmentTokenizer: tokenizer(vocab: alignmentVocab, merges: []),
            parameters: CohereWordTimer.Parameters()
        )
    }

    private static func tokenizer(vocab: [String: Int], merges: [[String]]) throws -> CohereTokenizer {
        let root: [String: Any] = [
            "normalizer": [
                "type": "Sequence",
                "normalizers": [
                    ["type": "Prepend", "prepend": "▁"],
                    ["type": "Replace", "pattern": ["String": " "], "content": "▁"],
                ],
            ],
            "model": ["type": "BPE", "vocab": vocab, "merges": merges],
        ]
        return try CohereTokenizer(
            tokenizerJSON: JSONSerialization.data(withJSONObject: root),
            processorConfigJSON: nil
        )
    }
}

// MARK: - Veto rules

private struct AlwaysVeto: CohereLiveStepVeto {
    func vetoes(windowStartSample: Int, windowEndSample: Int) -> Bool { true }
}

/// Vetoes one decode step by its 1-based call number, counting only steps that decode.
private final class VetoDecodeNumber: CohereLiveStepVeto, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: 0)
    private let vetoed: Int

    init(vetoed: Int) {
        self.vetoed = vetoed
    }

    func vetoes(windowStartSample: Int, windowEndSample: Int) -> Bool {
        lock.withLock { count in
            count += 1
            return count == vetoed
        }
    }
}

private func fakeTiming(
    _ targets: CohereWordTargets,
    _ window: CohereWindowActivations
) -> CohereWordTimingResult {
    let words = targets.filter { !$0.labels.isEmpty }.enumerated().map { index, item in
        CohereTimedWord(text: item.word, start: Double(index) * 0.2, end: Double(index + 1) * 0.2)
    }
    return CohereWordTimingResult(words: words, ctcWords: words, error: nil)
}

@Suite("Cohere live veto rules")
struct CohereLiveVetoTests {
    @Test("The whole-window blank share is not fooled by a silent tail")
    func wholeWindowBlankShareIgnoresTrailingPause() throws {
        let timer = try CohereLiveTimingFixture.timer()
        let silence = [Float](
            repeating: 0,
            count: CohereLiveTimingFixture.samplesPerFrame * 8
        )
        let decoded = CohereLiveTimingFixture.recognize(
            CohereLiveTimingFixture.speak(wordCount: 2) + silence
        )
        let window = try #require(decoded.activations)
        let tail = try #require(timer.blankFraction(window: window, lastSeconds: 0.5))
        let whole = try #require(timer.ctcBlankShare(
            text: decoded.text, language: "en", window: window
        ))
        #expect(tail == 1)
        #expect(whole.meanPosterior < 0.9)
    }

    @Test("Step CTC veto suppresses every decode and leaves committed and active text empty")
    func stepCTCVetoLeavesAgreementUnchanged() async throws {
        let engine = FakeLiveEngine { _, _ in
            CohereWindowResult(text: "hello world", tokens: [1, 2])
        }
        let timer = FakeWordTimer(ctcBlankHandler: { _ in
            CohereCTCBlankShare(fraction: 1, meanPosterior: 0.97)
        }, timeHandler: fakeTiming)
        let loud = makeToneSamples(count: 2_560, amplitude: 0.20)

        let plain = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(stepCTCBlankVeto: nil),
            language: "en",
            wordTimer: timer
        )
        var plainLast: CohereLiveStepResult?
        for _ in 0 ..< 4 {
            plainLast = try await plain.processChunk(loud)
        }
        #expect(plainLast?.committedText == "hello")
        #expect(plainLast?.activeText == "world")
        #expect(plainLast?.vetoed == false)

        // The default threshold is 0.8; a 0.97 measurement is over it.
        let vetoed = CohereLiveSession(engine: engine, language: "en", wordTimer: timer)
        var vetoedLast: CohereLiveStepResult?
        for _ in 0 ..< 4 {
            vetoedLast = try await vetoed.processChunk(loud)
        }
        #expect(vetoedLast?.vetoed == true)
        #expect(vetoedLast?.committedText == "")
        #expect(vetoedLast?.activeText == "")
        #expect(vetoedLast?.boundarySample == 0)
        #expect(await vetoed.finalText() == "")
        let vetoedMetrics = await vetoed.metricsSnapshot()
        #expect(vetoedMetrics.vetoedSteps == vetoedMetrics.decodeCount)
        #expect(vetoedMetrics.vetoedSteps > 0)

        // A threshold above the measurement is a no-op: the same text commits.
        let below = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(stepCTCBlankVeto: 0.99),
            language: "en",
            wordTimer: timer
        )
        var belowLast: CohereLiveStepResult?
        for _ in 0 ..< 4 {
            belowLast = try await below.processChunk(loud)
        }
        #expect(belowLast?.vetoed == false)
        #expect(belowLast?.committedText == "hello")
        #expect(belowLast?.activeText == "world")
        #expect(await below.metricsSnapshot().vetoedSteps == 0)
    }

    @Test("The real word timer drops every aligned word at threshold 0 and none at 1")
    func realWordTimerDropsBlankDominatedWords() throws {
        let timer = try CohereLiveTimingFixture.timer()
        let decoded = CohereLiveTimingFixture.recognize(CohereLiveTimingFixture.speak(wordCount: 3))
        let window = try #require(decoded.activations)
        #expect(decoded.text == "a b c")
        #expect(timer.droppingBlankWords(text: "a b c", language: "en", window: window, threshold: 1) == "a b c")
        #expect(timer.droppingBlankWords(text: "a b c", language: "en", window: window, threshold: 0) == "")
    }

    @Test("Blank-word means skip words that have no labels")
    func blankWordMeansSkipUnlabeledWords() throws {
        let timer = try CohereLiveTimingFixture.timer()
        let decoded = CohereLiveTimingFixture.recognize(CohereLiveTimingFixture.speak(wordCount: 3))
        let window = try #require(decoded.activations)
        let targets: CohereWordTargets = [
            (word: "a", labels: [0]),
            (word: ".", labels: []),
            (word: "b", labels: [1]),
        ]
        let means = try #require(timer.wordBlankMeans(targets: targets, window: window))
        #expect(means.count == 2)
        #expect(means.allSatisfy { $0 < 0.5 })
    }

    @Test("A veto drops the active tail so the next accepted step cannot commit across it")
    func vetoDropsTheActiveTail() async throws {
        let engine = FakeLiveEngine { _, _ in
            CohereWindowResult(text: "hello world", tokens: [1, 2])
        }
        let session = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(holdback: 0),
            language: "en",
            externalStepVeto: VetoDecodeNumber(vetoed: 2)
        )
        let loud = makeToneSamples(count: 2_560, amplitude: 0.20)

        // The opening needs two steps of speech; the first step only fills the gate.
        _ = try await session.processChunk(loud)
        let accepted = try await session.processChunk(loud)
        #expect(accepted.vetoed == false)
        #expect(accepted.committedText == "")
        #expect(accepted.activeText == "hello world")

        let vetoed = try await session.processChunk(loud)
        #expect(vetoed.vetoed == true)
        #expect(vetoed.committedText == "")
        #expect(vetoed.activeText == "hello world")
        #expect(vetoed.settledText == "")

        let next = try await session.processChunk(loud)
        #expect(next.vetoed == false)
        #expect(next.committedText == "")
        #expect(next.activeText == "hello world")
    }

    @Test("An external window veto leaves the session as if the step decoded nothing")
    func externalVetoSuppressesTheStep() async throws {
        let engine = FakeLiveEngine { _, _ in
            CohereWindowResult(text: "hello world", tokens: [1, 2])
        }
        let session = CohereLiveSession(
            engine: engine,
            config: CohereLiveConfig(),
            language: "en",
            externalStepVeto: AlwaysVeto()
        )
        let loud = makeToneSamples(count: 2_560, amplitude: 0.20)
        var last: CohereLiveStepResult?
        for _ in 0 ..< 4 {
            last = try await session.processChunk(loud)
        }
        #expect(last?.vetoed == true)
        #expect(last?.committedText == "")
        #expect(last?.activeText == "")
        #expect(await engine.windowCalls.count > 0)
    }
}

