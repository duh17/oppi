import Foundation
import Testing
import UIKit
@testable import Oppi

@Suite("Dictation final-pass diff classification")
struct DictationFinalPassDiffTests {
    @Test("Mock sentence classifies word merge separately from case and punctuation")
    func mockSentenceClassifiesWordMergeAndCasePunctApart() throws {
        let live = "so the build failed because the sim pool was locked and i think we should retry it after lunch"
        let final = "So the build failed because the sim-pool was locked, and I think we should retry it after lunch."

        let diff = try #require(DictationFinalPassDiff.compute(live: live, final: final))
        #expect(diff.changedWordCount == 1)
        #expect(diff.showsNotice)
        #expect(diff.noticeSummary == "Final pass changed 1 word")

        #expect(diff.wordChanges.count == 1)
        #expect(diff.wordChanges[0].removedText == "sim pool")
        #expect(diff.wordChanges[0].insertedText == "sim-pool")
        #expect(diff.wordChanges[0].wordCount == 1)

        #expect(diff.marks().removed.map(\.text) == ["sim pool"])

        let caseFinalTokens = diff.caseOrPunctuationChanges.map(\.finalText)
        #expect(caseFinalTokens == ["So", "locked,", "I", "lunch."])

        let marks = diff.marks()
        let nsFinal = final as NSString
        #expect(marks.text == final)
        #expect(marks.wordRanges.map { nsFinal.substring(with: $0) } == ["sim-pool"])
        #expect(marks.quietRanges.map { nsFinal.substring(with: $0) } == ["S", ",", "I", "."])
    }

    @Test("Case and punctuation alone animate but do not count as changed words")
    func caseAndPunctuationAloneDoNotCount() throws {
        let live = "hello world how are you"
        let final = "Hello, world! How are you?"

        let diff = try #require(DictationFinalPassDiff.compute(live: live, final: final))
        #expect(diff.hasAnyVisualChange)
        #expect(diff.changedWordCount == 0)
        #expect(!diff.showsNotice)
        #expect(diff.wordChanges.isEmpty)
        #expect(diff.marks().removed.isEmpty)

        let marks = diff.marks()
        let nsFinal = final as NSString
        #expect(marks.wordRanges.isEmpty)
        #expect(marks.quietRanges.map { nsFinal.substring(with: $0) } == ["H", ",", "!", "H", "?"])
    }

    @Test("Only removed punctuation leaves nothing to mark, so no final pass")
    func onlyRemovedPunctuationIsNoVisualChange() {
        #expect(DictationFinalPassDiff.compute(live: "ship it now.", final: "ship it now") == nil)
    }

    @Test("Word splits count as 1 word change")
    func wordSplitCountsAsOneChange() throws {
        let live = "review the checkout flow"
        let final = "review the check out flow"

        let diff = try #require(DictationFinalPassDiff.compute(live: live, final: final))
        #expect(diff.changedWordCount == 1)
        #expect(diff.wordChanges.count == 1)
        #expect(diff.wordChanges[0].removedText == "checkout")
        #expect(diff.wordChanges[0].insertedText == "check out")
        #expect(diff.noticeSummary == "Final pass changed 1 word")
    }

    @Test("Multiple distinct word substitutions pluralize notice copy")
    func multipleSubstitutionsPluralizeNotice() throws {
        let live = "the red cat sat on the mat"
        let final = "the blue dog sat on the rug"

        let diff = try #require(DictationFinalPassDiff.compute(live: live, final: final))
        #expect(diff.changedWordCount == 3)
        #expect(diff.noticeSummary == "Final pass changed 3 words")
        #expect(diff.wordChanges.count == 2)
        #expect(diff.wordChanges[0].removedText == "red cat")
        #expect(diff.wordChanges[0].insertedText == "blue dog")
        #expect(diff.wordChanges[1].removedText == "mat")
        #expect(diff.wordChanges[1].insertedText == "rug")
    }

    @Test("Pure deletion creates a removal overlay with no inserted range")
    func pureDeletionCreatesOverlayOnly() throws {
        let live = "please um check this"
        let final = "please check this"

        let diff = try #require(DictationFinalPassDiff.compute(live: live, final: final))
        #expect(diff.changedWordCount == 1)
        #expect(diff.marks().wordRanges.isEmpty)
        let removed = diff.marks().removed
        #expect(removed.map(\.text) == ["um"])
        let expectedOffset = (final as NSString).range(of: "check").location
        #expect(removed.first?.anchorOffset == expectedOffset)
    }

    @Test("Pure insertion highlights inserted words with no removal overlay")
    func pureInsertionHighlightsWithoutOverlay() throws {
        let live = "check this"
        let final = "please check this now"

        let diff = try #require(DictationFinalPassDiff.compute(live: live, final: final))
        #expect(diff.changedWordCount == 2)
        #expect(diff.marks().removed.isEmpty)
        let nsFinal = final as NSString
        #expect(diff.marks().wordRanges.map { nsFinal.substring(with: $0) } == ["please", "now"])
    }

    @Test("CJK without spaces detects word changes and ignores punctuation-only additions")
    func cjkWithoutSpacesDiffClassification() throws {
        // Punctuation-only addition in Chinese: animates, 0 word changes, no notice.
        let punctOnly = try #require(DictationFinalPassDiff.compute(
            live: "今天天气很好",
            final: "今天天气很好。"
        ))
        #expect(punctOnly.changedWordCount == 0)
        #expect(!punctOnly.showsNotice)
        #expect(punctOnly.hasAnyVisualChange)
        #expect(punctOnly.marks().removed.isEmpty)
        let nsPunctFinal = "今天天气很好。" as NSString
        #expect(punctOnly.marks().wordRanges.isEmpty)
        #expect(punctOnly.marks().quietRanges.map { nsPunctFinal.substring(with: $0) } == ["。"])

        // Real word substitution + punctuation in Chinese: counts changed words, keeps punctuation apart.
        let wordDiff = try #require(DictationFinalPassDiff.compute(
            live: "我们去测试这个功能",
            final: "我们去调试这个功能。"
        ))
        #expect(wordDiff.changedWordCount >= 1)
        #expect(wordDiff.showsNotice)
        #expect(wordDiff.wordChanges.count == 1)
        #expect(wordDiff.wordChanges[0].removedText == "测试")
        #expect(wordDiff.wordChanges[0].insertedText == "调试")
        #expect(wordDiff.caseOrPunctuationChanges.map(\.finalText) == ["。"])

        // Words separated only by punctuation still diff word by word.
        let punctSeparated = try #require(DictationFinalPassDiff.compute(
            live: "测试，调试",
            final: "测试，修复"
        ))
        #expect(punctSeparated.wordChanges.count == 1)
        #expect(punctSeparated.wordChanges[0].removedText == "调试")
        #expect(punctSeparated.wordChanges[0].insertedText == "修复")
    }

    @Test("Thai, Lao, and Khmer no-space runs route through .byWords")
    func unspacedSoutheastAsianScriptsDiffByWords() throws {
        // Thai: single word substitution inside a no-space sentence.
        let thai = try #require(DictationFinalPassDiff.compute(
            live: "วันนี้เราจะไปทดสอบระบบนี้",
            final: "วันนี้เราจะไปแก้ไขระบบนี้"
        ))
        #expect(thai.changedWordCount == 1)
        #expect(thai.wordChanges.count == 1)
        #expect(thai.wordChanges[0].removedText == "ทดสอบ")
        #expect(thai.wordChanges[0].insertedText == "แก้ไข")

        // Lao: second word changes while first word aligns.
        let lao = try #require(DictationFinalPassDiff.compute(
            live: "ສະບາຍດີທຸກຄົນ",
            final: "ສະບາຍດີເພື່ອນ"
        ))
        #expect(lao.changedWordCount == 1)
        #expect(lao.wordChanges.count == 1)
        #expect(lao.wordChanges[0].removedText == "ທຸກຄົນ")
        #expect(lao.wordChanges[0].insertedText == "ເພື່ອນ")

        // Khmer: shared greeting aligns while trailing phrase changes without inserting bogus spaces.
        let khmer = try #require(DictationFinalPassDiff.compute(
            live: "សួស្តីអ្នកទាំងអស់គ្នា",
            final: "សួស្តីមិត្តភក្តិ"
        ))
        #expect(khmer.changedWordCount >= 1)
        #expect(khmer.wordChanges.count == 1)
        #expect(!khmer.wordChanges[0].removedText.contains("សួស្តី"))
        #expect(!khmer.wordChanges[0].removedText.contains(" "))
        #expect(khmer.wordChanges[0].insertedText == "មិត្តភក្តិ")
    }

    @Test("Empty live text or identical text yields nil")
    func emptyOrIdenticalReturnsNil() {
        #expect(DictationFinalPassDiff.compute(live: "", final: "Hello world") == nil)
        #expect(DictationFinalPassDiff.compute(live: "   ", final: "Hello world") == nil)
        #expect(DictationFinalPassDiff.compute(live: "Hello world", final: "Hello world") == nil)
        #expect(DictationFinalPassDiff.compute(live: "Hello", final: "") == nil)
    }

    @Test("Live retention counts committed words and the longest run the final text lacks", arguments: [
        // Rewrites, case and punctuation are not runs of lost words.
        ("ship it tonight", "Ship it tomorrow.", 3, 1),
        ("Hello, world", "hello world.", 2, 0),
        // A dropped span in the middle, and the longer of two gaps.
        ("one two three four five six", "one two six", 6, 3),
        ("a b c d e f g", "a c g", 7, 3),
        // The final pass heard nothing, or there was nothing committed.
        ("a b c", "", 3, 3),
        ("", "anything at all", 0, 0),
        // CJK and kana count per character, whatever the word segmentation.
        ("我们今天去公园", "我们去公园。", 7, 2),
        ("きょうはいい天気", "きょうは天気", 8, 2),
    ])
    func liveRetention(committed: String, final: String, words: Int, missingRun: Int) {
        let retention = DictationFinalPassDiff.liveRetention(committed: committed, final: final)
        #expect(retention == DictationLiveRetention(committedWords: words, missingRunMax: missingRun))
    }

    @Test("Live retention over the alignment budget reports the word count without a run")
    func liveRetentionOverBudget() {
        let live = (0 ... 2_000).map { "live\($0)" }.joined(separator: " ")
        let final = (0 ... 2_000).map { "final\($0)" }.joined(separator: " ")
        let retention = DictationFinalPassDiff.liveRetention(committed: live, final: final)
        #expect(retention == DictationLiveRetention(committedWords: 2_001, missingRunMax: nil))
    }

    // MARK: Marks

    @Test("A case or punctuation change marks only the characters that changed", arguments: [
        ("so i then", "so I then", ["I"]),
        ("so twice. then", "so twice? then", ["?"]),
        ("so okay then", "so Okay, then", ["O", ","]),
        ("wait then", "wait — then", ["—"]),
    ])
    func changedCharacterRanges(live: String, final: String, marked: [String]) throws {
        let diff = try #require(DictationFinalPassDiff.compute(live: live, final: final))
        let change = try #require(diff.caseOrPunctuationChanges.first)
        #expect(diff.caseOrPunctuationChanges.count == 1)
        let text = final as NSString
        #expect(change.changedCharacterRanges.map { text.substring(with: $0) } == marked)
    }

    @Test("Removed punctuation has nothing left to mark")
    func removedPunctuationMarksNothing() {
        let standalone = DictationFinalPassDiff.CaseOrPunctuationChange(
            liveText: "—", finalText: "", finalRange: NSRange(location: 5, length: 0)
        )
        let trailing = DictationFinalPassDiff.CaseOrPunctuationChange(
            liveText: "now.", finalText: "now", finalRange: NSRange(location: 7, length: 3)
        )
        #expect(standalone.changedCharacterRanges.isEmpty)
        #expect(trailing.changedCharacterRanges.isEmpty)
    }

    /// `marks.text` with every "…" put back to the run it stands for.
    private func unfolded(_ marks: DictationFinalPassDiff.Marks, finalText: String) -> String {
        let text = NSMutableString(string: marks.text)
        for elision in marks.elisions.reversed() {
            text.replaceCharacters(in: elision.range, with: (finalText as NSString).substring(with: elision.hiddenRange))
        }
        return text as String
    }

    @Test("Show's excerpt keeps 6 words around each change, folds the rest, and moves every mark onto it")
    func excerptFoldsUnchangedRunsAndMovesMarks() throws {
        let diff = try #require(DictationFinalPassDiff.compute(live: LongTake.live, final: LongTake.final))
        #expect(diff.changedWordCount == 4)
        #expect(diff.caseOrPunctuationChanges.count == 16)

        let folded = diff.marks(caseAndPunctuation: false, context: 6)
        let text = folded.text as NSString
        #expect(folded.wordRanges.map { text.substring(with: $0) } == ["linker", "retry", "stale", "Priya."])
        #expect(folded.quietRanges.isEmpty)
        #expect(folded.removed.map(\.text) == ["blinker", "retreat", "stable", "Prius."])
        for (item, replacement) in zip(folded.removed, ["linker", "retry", "stale", "Priya."]) {
            #expect(text.substring(from: item.anchorOffset).hasPrefix(replacement), "\(item.text) sits before \(replacement)")
        }
        #expect(folded.text.hasPrefix("… the logs this morning and the linker"))
        #expect(folded.text.hasSuffix("Thanks, and ping me in the …"))
        #expect(folded.elisions.allSatisfy { $0.hiddenWordCount >= 4 })
        #expect(folded.elisions.map(\.hiddenWordCount).first == 14)
        #expect(unfolded(folded, finalText: diff.finalText) == diff.finalText)

        // Case and punctuation shown: the marks come back inline and fold less away.
        let expanded = diff.marks(caseAndPunctuation: true, context: 6)
        let expandedText = expanded.text as NSString
        #expect(expanded.quietRanges.count >= 16)
        #expect(expanded.quietRanges.allSatisfy { $0.length == 1 })
        #expect(expanded.quietRanges.map { expandedText.substring(with: $0) }.contains("?"))
        #expect(expanded.wordRanges.map { expandedText.substring(with: $0) } == ["linker", "retry", "stale", "Priya."])
        #expect(expanded.elisions.count < folded.elisions.count)
        #expect(unfolded(expanded, finalText: diff.finalText) == diff.finalText)

        // Unfolding a run shows its words in place.
        let first = try #require(folded.elisions.first)
        let opened = diff.marks(caseAndPunctuation: false, context: 6, unfolded: [first.hiddenRange])
        #expect(opened.text.hasPrefix("Okay, so the nightly build"))
        #expect(opened.elisions.count == folded.elisions.count - 1)
    }

    @Test("A change at either end keeps its context; a run under 4 words stays as text")
    func excerptAtTheEdgesAndShortRuns() throws {
        let edges = try #require(DictationFinalPassDiff.compute(
            live: "red a b c d e f g h i blue",
            final: "green a b c d e f g h i black"
        ))
        let marks = edges.marks(context: 2)
        #expect(marks.text == "green a b … h i black")
        let text = marks.text as NSString
        #expect(marks.wordRanges.map { text.substring(with: $0) } == ["green", "black"])
        #expect(marks.removed.map { text.substring(from: $0.anchorOffset) } == [marks.text, "black"])
        #expect(marks.elisions.map(\.hiddenWordCount) == [5])
        #expect(marks.spokenText == "changed red to green, a b, 5 unchanged words, h i, changed blue to black")

        let short = try #require(DictationFinalPassDiff.compute(
            live: "red a b c d e f blue",
            final: "green a b c d e f black"
        ))
        #expect(short.marks(context: 2).elisions.isEmpty, "c d: two words stay as text")
        #expect(short.marks(context: 2).text == short.finalText)
    }

    @Test("A CJK take folds by the diff's own word segments, with no spaces added")
    func cjkExcerptFoldsBySegments() throws {
        let tail = "今天天气很好我们一起去公园散步然后回家吃晚饭"
        let diff = try #require(DictationFinalPassDiff.compute(
            live: "我们去测试这个功能" + tail,
            final: "我们去调试这个功能" + tail
        ))
        let marks = diff.marks(context: 2)
        let text = marks.text as NSString
        #expect(marks.wordRanges.map { text.substring(with: $0) } == ["调试"])
        #expect(marks.removed.map(\.text) == ["测试"])
        #expect(text.substring(from: marks.removed[0].anchorOffset).hasPrefix("调试"))
        #expect(marks.elisions.count == 1)
        #expect(marks.text.hasSuffix(DictationFinalPassDiff.elisionMark))
        #expect(!marks.text.contains(" "))
        #expect(unfolded(marks, finalText: diff.finalText) == diff.finalText)
    }

    @Test("A take with no changes marks nothing and folds nothing")
    func noChangesMarkNothing() {
        let text = "the build is green and the tests pass on every simulator"
        let diff = DictationFinalPassDiff(liveText: text, finalText: text, wordChanges: [], caseOrPunctuationChanges: [])
        for marks in [diff.marks(), diff.marks(context: 2)] {
            #expect(marks.text == text)
            #expect(marks.wordRanges.isEmpty && marks.quietRanges.isEmpty && marks.removed.isEmpty && marks.elisions.isEmpty)
            #expect(marks.spokenText == text)
        }
    }

    @Test("VoiceOver reads a change, an insertion and a deletion in place", arguments: [
        ("please check the blinker now", "please check the linker now", "please check the, changed blinker to linker, now"),
        ("check this", "please check this", "added please, check this"),
        ("please um check this", "please check this", "please, removed um, check this"),
    ])
    func spokenTextReadsChangesInPlace(live: String, final: String, spoken: String) throws {
        let diff = try #require(DictationFinalPassDiff.compute(live: live, final: final))
        #expect(diff.marks().spokenText == spoken)
    }
}

/// The long synthetic take Show was designed on: 149 words of developer chat with 4 word
/// changes and 16 case and punctuation changes (the debug preview's `SCREENSHOT_TAKE_TEXT=long`).
enum LongTake {
    static let live = "okay so the nightly build broke again on the release branch. i looked at the logs this morning and the blinker is complaining about a duplicate symbol in the networking module. did someone merge the retreat patch twice. it looks like the same file got added to both targets which would explain it. can you check the project file and remove the extra reference. after that run the unit tests locally before you push because the cache on the build machine is stable and it will hide the problem. I would also bump the version number since the last tag was already uploaded to the store last week. if the tests pass open a pull request against main and tag me as a reviewer. Let's not touch the database migration today, that one needs a proper review from Prius. thanks and ping me in the channel when it's green"
    static let final = "Okay, so the nightly build broke again on the release branch. I looked at the logs this morning and the linker is complaining about a duplicate symbol in the networking module. Did someone merge the retry patch twice? It looks like the same file got added to both targets, which would explain it. Can you check the project file and remove the extra reference? After that, run the unit tests locally before you push, because the cache on the build machine is stale and it will hide the problem. I would also bump the version number since the last tag was already uploaded to the store last week. If the tests pass, open a pull request against main and tag me as a reviewer. Let's not touch the database migration today; that one needs a proper review from Priya. Thanks, and ping me in the channel when it's green."
}

extension DictationFinalPassTextMarks {
    /// Marks at the landing look in the default palette, for renderer tests.
    @MainActor
    static func landing(words: [NSRange], quiet: [NSRange] = []) -> Self {
        Self(
            wordRanges: words,
            quietRanges: quiet,
            styling: .resolve(
                phase: .landing,
                colors: ComposerThemeColors(palette: ThemeRuntimeState.currentPalette()),
                traitCollection: UITraitCollection(accessibilityContrast: .normal)
            )
        )
    }
}

@Suite("VoiceInputManager final-pass lifecycle", .serialized)
@MainActor
struct VoiceInputFinalPassLifecycleTests {
    private func runScriptedTake(
        live: String,
        final: String,
        textPrefix: String = "",
        clock: ManualNoticeClock,
        showsFinalPassChanges: Bool = true
    ) async throws -> VoiceInputManager {
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .apple))
        let systemAccess = MockVoiceInputSystemAccess()
        let session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        session.stopHandler = {
            session.yieldEvent(.replaceFinalTranscript(final, snap: true, committedText: final, activeText: ""))
            session.finishEvents()
        }

        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: systemAccess,
            noticeEnvironment: clock.environment,
            showsFinalPassChanges: { showsFinalPassChanges }
        )

        try await manager.startRecording(
            keyboardLanguage: "en-US",
            source: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            textPrefix: textPrefix
        )
        session.yieldEvent(.replaceFinalTranscript(live, snap: false, committedText: live, activeText: ""))
        #expect(await waitForMainActorCondition { manager.currentTranscript == live })

        let stoppedText = await manager.stopRecording()
        #expect(stoppedText == final)
        return manager
    }

    @Test("Transitions deterministically 0 ms -> 500 ms -> 1000 ms with notice and VoiceOver announcement")
    func transitionsDeterministicallyOnManualClock() async throws {
        let clock = ManualNoticeClock()
        let live = "the sim pool was locked"
        let final = "The sim-pool was locked."

        let manager = try await runScriptedTake(live: live, final: final, clock: clock)

        let landing = try #require(manager.currentComposerFinalPass)
        #expect(landing.phase == .landing)
        #expect(!landing.showsNotice)
        #expect(landing.diff.changedWordCount == 1)
        #expect(clock.announcements.isEmpty)

        // Wait for first 500 ms timer.
        #expect(await clock.waitForSleepers(1))
        #expect(clock.requested == [VoiceInputManager.finalPassLandingDuration])

        clock.advance(by: .milliseconds(500))
        #expect(await waitForMainActorCondition { manager.currentComposerFinalPass?.phase == .settling })
        #expect(manager.currentComposerFinalPass?.showsNotice == false)

        // Wait for second 500 ms timer.
        #expect(await clock.waitForSleepers(1))
        #expect(clock.requested == [
            VoiceInputManager.finalPassLandingDuration,
            VoiceInputManager.finalPassSettleDuration,
        ])

        clock.advance(by: .milliseconds(500))
        #expect(await waitForMainActorCondition { manager.currentComposerFinalPass?.phase == .settled })
        #expect(manager.currentComposerFinalPass?.showsNotice == true)
        #expect(clock.announcements == ["Final pass changed 1 word"])
    }

    @Test("Case and punctuation only animates then clears with no notice or announcement")
    func caseAndPunctuationOnlyClearsWithoutNotice() async throws {
        let clock = ManualNoticeClock()
        let manager = try await runScriptedTake(
            live: "hello world",
            final: "Hello, world!",
            clock: clock
        )

        #expect(manager.currentComposerFinalPass?.phase == .landing)
        #expect(await clock.waitForSleepers(1))
        clock.advance(by: .milliseconds(500))
        #expect(await waitForMainActorCondition { manager.currentComposerFinalPass?.phase == .settling })

        #expect(await clock.waitForSleepers(1))
        clock.advance(by: .milliseconds(500))
        #expect(await waitForMainActorCondition { manager.currentComposerFinalPass == nil })
        #expect(clock.announcements.isEmpty)
    }

    @Test("Motion off (MotionPolicy) holds the same green highlight still, with no removal overlay, then the notice")
    func motionOffHoldsTheGreenHighlightStill() async throws {
        let clock = ManualNoticeClock()
        clock.playsMotionMoments = false
        let manager = try await runScriptedTake(
            live: "the sim pool",
            final: "the sim-pool",
            clock: clock
        )

        let state = try #require(manager.currentComposerFinalPass)
        #expect(state.phase == .still)
        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        let traits = UITraitCollection(accessibilityContrast: .normal)
        let marks = try #require(ComposerShared.finalPassMarks(state, colors: colors, traitCollection: traits))
        #expect(!marks.wordRanges.isEmpty)
        #expect(ComposerShared.finalPassRemovedOverlays(state).isEmpty)
        let still = DictationFinalPassStyling.resolve(phase: .still, colors: colors, traitCollection: traits)
        let landing = DictationFinalPassStyling.resolve(phase: .landing, colors: colors, traitCollection: traits)
        #expect(still.insertionUnderlineColor == colors.green)
        #expect(still.insertionTintColor == landing.insertionTintColor)

        #expect(await clock.waitForSleepers(1))
        #expect(clock.requested == [VoiceInputManager.finalPassStillDuration])

        clock.advance(by: VoiceInputManager.finalPassStillDuration)
        #expect(await waitForMainActorCondition { manager.currentComposerFinalPass?.phase == .settled })
        #expect(manager.currentComposerFinalPass?.showsNotice == true)
        #expect(clock.announcements == ["Final pass changed 1 word"])
    }

    @Test("Default NoticeTimerEnvironment respects MotionPolicy Animations = Off")
    func defaultEnvironmentRespectsMotionPolicyAnimationsOff() {
        let key = AppPreferenceStore.Appearance.motionKey
        let savedRaw = UserDefaults.standard.object(forKey: key)
        defer {
            if let savedRaw {
                UserDefaults.standard.set(savedRaw, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        UserDefaults.standard.set(MotionSetting.off.rawValue, forKey: key)
        #expect(!NoticeTimerEnvironment().playsMotionMoments())
    }

    @Test("Setting off skips final-pass animation and notice")
    func settingOffSkipsFinalPass() async throws {
        let clock = ManualNoticeClock()
        let manager = try await runScriptedTake(
            live: "the sim pool",
            final: "the sim-pool",
            clock: clock,
            showsFinalPassChanges: false
        )

        #expect(manager.currentComposerFinalPass == nil)
        #expect(clock.requested.isEmpty)
        #expect(clock.announcements.isEmpty)
    }

    @Test("Snap during settle immediately clears animation and preserves notice; edit clears notice")
    func snapOnTapAndClearOnEdit() async throws {
        let clock = ManualNoticeClock()
        let manager = try await runScriptedTake(
            live: "the sim pool",
            final: "the sim-pool",
            clock: clock
        )
        #expect(manager.currentComposerFinalPass?.phase == .landing)
        #expect(await clock.waitForSleepers(1))

        manager.snapFinalPass()
        #expect(manager.currentComposerFinalPass?.phase == .settled)
        #expect(manager.currentComposerFinalPass?.showsNotice == true)
        #expect(clock.announcements == ["Final pass changed 1 word"])

        manager.clearFinalPass()
        #expect(manager.currentComposerFinalPass == nil)
    }

    @Test("Undo restores live text with pre-existing prefix and clears notice")
    func undoRestoresLiveTextWithPrefix() async throws {
        let clock = ManualNoticeClock()
        let manager = try await runScriptedTake(
            live: "the sim pool",
            final: "the sim-pool",
            textPrefix: "Note: ",
            clock: clock
        )
        manager.snapFinalPass()
        #expect(manager.currentComposerFinalPass?.showsNotice == true)

        let restored = manager.undoFinalPass()
        #expect(restored == "Note: the sim pool")
        #expect(manager.currentComposerFinalPass == nil)
    }

    private func startTake(clock: ManualNoticeClock) async throws -> (VoiceInputManager, MockVoiceSession) {
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice, onDeviceModel: .apple))
        let session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess(),
            noticeEnvironment: clock.environment,
            showsFinalPassChanges: { true }
        )
        try await manager.startRecording(
            keyboardLanguage: "en-US",
            source: ComposerShared.VoiceInputOwner.inlineComposer.rawValue
        )
        return (manager, session)
    }

    @Test("Stop keeps the live words on screen until the final text lands together with its diff")
    func stopHoldsLiveWordsUntilFinalLandsWithDiff() async throws {
        let (manager, session) = try await startTake(clock: ManualNoticeClock())
        let final = "The sim-pool was locked."
        session.yieldEvent(.replaceFinalTranscript(
            "the sim pool was locked",
            committedText: "the sim pool was",
            activeText: "locked"
        ))
        #expect(await waitForMainActorCondition { manager.currentTranscript == "the sim pool was locked" })
        #expect(manager.currentTranscriptVolatileSuffixLength == "locked".count)

        var shownWhileFinishing: (text: String, volatileLength: Int, hasDiff: Bool)?
        session.stopHandler = { @MainActor [weak session] in
            session?.yieldEvent(.replaceFinalTranscript(final, snap: true, committedText: final, activeText: ""))
            _ = await waitForMainActorCondition { manager.finalizedTranscript == final }
            shownWhileFinishing = (
                manager.currentTranscript,
                manager.currentTranscriptVolatileSuffixLength,
                manager.currentComposerFinalPass != nil
            )
            session?.finishEvents()
        }

        #expect(await manager.stopRecording() == final)
        let shown = try #require(shownWhileFinishing)
        #expect(shown.text == "the sim pool was locked", "No frame of plain final text before the diff")
        #expect(shown.volatileLength == "locked".count)
        #expect(!shown.hasDiff)
        #expect(manager.currentComposerFinalPass?.phase == .landing)
    }

    @Test("The final pass compares the final text with the words on screen at Stop, mid-reveal included")
    func finalPassComparesWithTheWordsShownAtStop() async throws {
        let (manager, session) = try await startTake(clock: ManualNoticeClock())
        let full = "Open the simulator and check Tintarat"
        session.yieldEvent(.replaceFinalTranscript("Open the"))
        #expect(await waitForMainActorCondition { manager.currentTranscript == "Open the" })
        session.yieldEvent(.replaceFinalTranscript(full))
        #expect(await waitForMainActorCondition { manager.finalizedTranscript == full })
        try #require(manager.typewriterAnimator.isAnimating, "The new words are still being revealed")
        let shown = manager.currentTranscript
        session.stopHandler = { @MainActor [weak session] in
            session?.yieldEvent(.replaceFinalTranscript(full, snap: true))
            session?.finishEvents()
        }

        #expect(await manager.stopRecording() == full)
        let finalPass = try #require(manager.currentComposerFinalPass)
        #expect(finalPass.diff.liveText == shown)
        #expect(finalPass.diff.finalText == full)
    }

    @Test("Motion off shows a long live update at once, with no typewriter reveal")
    func motionOffSkipsTypewriterReveal() async throws {
        let clock = ManualNoticeClock()
        clock.playsMotionMoments = false
        let (manager, session) = try await startTake(clock: clock)
        let full = "Open the simulator and check Tintarat"
        session.yieldEvent(.replaceFinalTranscript(full))
        #expect(await waitForMainActorCondition { manager.finalizedTranscript == full })
        #expect(!manager.typewriterAnimator.isAnimating)
        #expect(manager.currentTranscript == full)
        await manager.cancelRecording()
    }
}

@Suite("Final-pass composer rendering and undo manager", .serialized)
@MainActor
struct ComposerFinalPassRenderingTests {
    @Test("Overlay renders removed words without inserting them into UITextView text; undo manager restores live text")
    func overlayAndUndoManagerWorkInComposer() throws {
        let manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
        let textView = PastableUITextView()
        let overlay = DictationFinalPassRemovalOverlayView()
        let undoController = DictationFinalPassUndoController()

        let live = "the sim pool was locked"
        let final = "The sim-pool was locked."
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            liveText: live,
            finalText: final,
            phase: .landing
        )

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 360, height: 200)
        let host = UIViewController()
        host.view.frame = window.bounds
        textView.frame = CGRect(x: 16, y: 40, width: 328, height: 100)
        overlay.frame = host.view.bounds
        host.view.addSubview(textView)
        host.view.addSubview(overlay)
        overlay.attach(to: textView)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        let state = try #require(ComposerShared.finalPass(manager, owner: .inlineComposer, currentText: final))
        let marks = ComposerShared.finalPassMarks(state, colors: colors, traitCollection: host.traitCollection)

        var currentText = final
        func applyDraft(_ text: String) {
            currentText = text
            textView.applyStyledText(
                text,
                font: UIFont.preferredFont(forTextStyle: .body),
                baseColor: colors.fg,
                volatileSuffixLength: 0,
                volatileColor: colors.blue,
                finalPassMarks: text == final ? marks : nil
            )
        }

        applyDraft(final)
        overlay.apply(
            take: state.take,
            phase: state.phase,
            items: ComposerShared.finalPassRemovedOverlays(state),
            colors: colors
        )
        host.view.layoutIfNeeded()

        // UITextView text MUST only ever contain the clean final text.
        #expect(textView.text == final)
        #expect(!textView.text.contains("sim pool"))
        #expect(overlay.chipTexts == ["sim pool"])
        #expect(overlay.visibleChipCount == 1)

        // Green tint + underline applied to changed words.
        let simPoolRange = (final as NSString).range(of: "sim-pool")
        let bgColor = textView.textStorage.attribute(.backgroundColor, at: simPoolRange.location, effectiveRange: nil) as? UIColor
        let underline = textView.textStorage.attribute(.underlineStyle, at: simPoolRange.location, effectiveRange: nil) as? Int
        #expect(bgColor != nil)
        #expect(underline == NSUnderlineStyle.single.rawValue || underline == NSUnderlineStyle.thick.rawValue)
        // Case and punctuation: the quiet mark on the changed character, no fill.
        let capital = textView.textStorage.attribute(.underlineStyle, at: 0, effectiveRange: nil) as? Int
        #expect(capital.map { NSUnderlineStyle(rawValue: $0).contains(.patternDot) } == true)
        #expect(textView.textStorage.attribute(.backgroundColor, at: 0, effectiveRange: nil) == nil)
        #expect(textView.textStorage.attribute(.underlineStyle, at: 1, effectiveRange: nil) == nil, "Only the capital is marked")

        // Register single undo step on textView.undoManager and verify Undo button restores live text.
        undoController.registerIfNeeded(
            state: state,
            textView: textView,
            manager: manager,
            applyText: applyDraft
        )
        let undoManager = try #require(textView.undoManager)
        try #require(undoManager.canUndo)
        #expect(undoManager.undoActionName == DictationFinalPassUndoController.actionName)

        undoController.performUndoButton(
            textView: textView,
            manager: manager,
            applyText: applyDraft
        )

        #expect(currentText == live)
        #expect(textView.text == live)
        #expect(manager.currentComposerFinalPass == nil)

        // Redo restores final text cleanly via textView.undoManager.
        try #require(undoManager.canRedo)
        undoManager.redo()
        #expect(currentText == final)
        #expect(textView.text == final)
    }

    @Test("Undo after clearFinalPass does nothing and text guards protect undo/redo closures")
    func undoAfterClearFinalPassDoesNothing() throws {
        let manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
        let textView = PastableUITextView()
        let undoController = DictationFinalPassUndoController()

        let live = "the sim pool was locked"
        let final = "The sim-pool was locked."
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            liveText: live,
            finalText: final,
            phase: .settled
        )

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 360, height: 200)
        let host = UIViewController()
        host.view.frame = window.bounds
        textView.frame = CGRect(x: 16, y: 40, width: 328, height: 100)
        host.view.addSubview(textView)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        var currentText = final
        func applyDraft(_ text: String) {
            currentText = text
            textView.applyStyledText(
                text,
                font: UIFont.preferredFont(forTextStyle: .body),
                baseColor: colors.fg,
                volatileSuffixLength: 0,
                volatileColor: colors.blue
            )
        }
        applyDraft(final)

        let state = try #require(ComposerShared.finalPass(manager, owner: .inlineComposer, currentText: final))
        undoController.registerIfNeeded(
            state: state,
            textView: textView,
            manager: manager,
            currentText: { currentText },
            applyText: applyDraft
        )
        let undoManager = try #require(textView.undoManager)
        try #require(undoManager.canUndo)

        // Clearing final pass + re-registering nil removes our undo actions from the undo manager.
        manager.clearFinalPass()
        undoController.registerIfNeeded(
            state: nil,
            textView: textView,
            manager: manager,
            currentText: { currentText },
            applyText: applyDraft
        )
        #expect(!undoManager.canUndo)
        undoManager.undo()
        #expect(currentText == final)
        #expect(textView.text == final)

        // Even if clearFinalPass() runs without a subsequent registerIfNeeded(state: nil, ...),
        // invoking undo directly is a no-op.
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            liveText: live,
            finalText: final,
            phase: .settled
        )
        let state2 = try #require(ComposerShared.finalPass(manager, owner: .inlineComposer, currentText: final))
        undoController.registerIfNeeded(
            state: state2,
            textView: textView,
            manager: manager,
            currentText: { currentText },
            applyText: applyDraft
        )
        try #require(undoManager.canUndo)
        manager.clearFinalPass()
        undoManager.undo()
        #expect(currentText == final)
        #expect(textView.text == final)

        // If the composer text diverges from expected finalText/liveText, undo and redo closures no-op.
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            liveText: live,
            finalText: final,
            phase: .settled
        )
        let state3 = try #require(ComposerShared.finalPass(manager, owner: .inlineComposer, currentText: final))
        undoController.registerIfNeeded(
            state: state3,
            textView: textView,
            manager: manager,
            currentText: { currentText },
            applyText: applyDraft
        )
        currentText = final + " edited"
        try #require(undoManager.canUndo)
        undoManager.undo()
        #expect(currentText == final + " edited")
        #expect(textView.text == final)

        // After undoing to live text, if the composer text diverges from liveText, redo closure no-ops.
        applyDraft(final)
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            liveText: live,
            finalText: final,
            phase: .settled
        )
        let state4 = try #require(ComposerShared.finalPass(manager, owner: .inlineComposer, currentText: final))
        undoController.registerIfNeeded(
            state: state4,
            textView: textView,
            manager: manager,
            currentText: { currentText },
            applyText: applyDraft
        )
        try #require(undoManager.canUndo)
        undoController.performUndoButton(
            textView: textView,
            manager: manager,
            currentText: { currentText },
            applyText: applyDraft
        )
        #expect(currentText == live)
        currentText = live + " typed"
        try #require(undoManager.canRedo)
        undoManager.redo()
        #expect(currentText == live + " typed")
        #expect(textView.text == live)
    }

    @Test("Settling keeps the removed words' full-width exclusion slot and fades only; text reflows once at settle")
    func settlingKeepsFullWidthSlotUntilSettle() throws {
        let manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
        let textView = PastableUITextView()
        let overlay = DictationFinalPassRemovalOverlayView()

        let live = "the sim pool was locked"
        let final = "The sim-pool was locked."
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            liveText: live,
            finalText: final,
            phase: .landing
        )

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 360, height: 200)
        let host = UIViewController()
        host.view.frame = window.bounds
        textView.frame = CGRect(x: 16, y: 40, width: 328, height: 100)
        overlay.frame = host.view.bounds
        host.view.addSubview(textView)
        host.view.addSubview(overlay)
        overlay.attach(to: textView)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        textView.font = UIFont.preferredFont(forTextStyle: .body)
        textView.text = final
        let state = try #require(ComposerShared.finalPass(manager, owner: .inlineComposer, currentText: final))
        let items = ComposerShared.finalPassRemovedOverlays(state)

        let landingChanged = overlay.apply(take: state.take, phase: .landing, items: items, colors: colors)
        #expect(landingChanged)
        let landingBounds = textView.textContainer.exclusionPaths.map(\.bounds)
        #expect(landingBounds.count == 1)

        // Transitioning to settling must NOT recompute exclusionPaths (no mid-settle reflow).
        let settlingChanged = overlay.apply(take: state.take, phase: .settling, items: items, colors: colors)
        #expect(!settlingChanged)
        #expect(textView.textContainer.exclusionPaths.map(\.bounds) == landingBounds)

        // Transitioning to settled clears exclusions once.
        let settledChanged = overlay.apply(take: state.take, phase: .settled, items: items, colors: colors)
        #expect(settledChanged)
        #expect(textView.textContainer.exclusionPaths.isEmpty)
    }

    /// A text view and overlay in a visible window, as the composer lays them out.
    private func makeOverlayHost() throws -> (UIWindow, PastableUITextView, DictationFinalPassRemovalOverlayView) {
        let textView = PastableUITextView()
        let overlay = DictationFinalPassRemovalOverlayView()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 360, height: 300)
        let host = UIViewController()
        host.view.frame = window.bounds
        textView.frame = CGRect(x: 16, y: 40, width: 328, height: 200)
        textView.font = UIFont.preferredFont(forTextStyle: .body)
        overlay.frame = host.view.bounds
        host.view.addSubview(textView)
        host.view.addSubview(overlay)
        overlay.attach(to: textView)
        window.rootViewController = host
        window.makeKeyAndVisible()
        return (window, textView, overlay)
    }

    @Test("A same-phase redraw during settling leaves the removed words' fade running")
    func samePhaseRedrawKeepsSettleFade() throws {
        let manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
        let (window, textView, overlay) = try makeOverlayHost()
        defer { hideTestWindow(window) }
        let final = "The sim-pool was locked."
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            liveText: "the sim pool was locked",
            finalText: final,
            phase: .landing
        )
        textView.text = final
        let state = try #require(ComposerShared.finalPass(manager, owner: .inlineComposer, currentText: final))
        let items = ComposerShared.finalPassRemovedOverlays(state)
        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())

        overlay.apply(take: state.take, phase: .landing, items: items, colors: colors)
        overlay.apply(take: state.take, phase: .settling, items: items, colors: colors)
        let chips = textView.subviews.compactMap { $0 as? UILabel }
        try #require(!chips.isEmpty)
        #expect(chips.allSatisfy { $0.layer.animationKeys()?.isEmpty == false }, "Settling starts the fade")

        overlay.apply(take: state.take, phase: .settling, items: items, colors: colors)
        #expect(chips.allSatisfy { $0.layer.animationKeys()?.isEmpty == false }, "A redraw must not cut the fade")
    }

    /// Removals the diff anchors in different places: after a space (a substitution),
    /// right after the last word (a dropped word at the end of the take), and after a
    /// CJK character with no space at all.
    enum RemovedWordSpacingCase: CaseIterable, Sendable {
        case substitution, trailingDeletion, cjkSubstitution

        var live: String {
            switch self {
            case .substitution: "Open the simulator and check Tintarat, then push."
            case .trailingDeletion: "push it now"
            case .cjkSubstitution: "我们去测试这个功能"
            }
        }

        var final: String {
            switch self {
            case .substitution: "Open the sim-pool and check Tintoret, then push."
            case .trailingDeletion: "push it"
            case .cjkSubstitution: "我们去调试这个功能"
            }
        }
    }

    /// TextKit 1 is the inline composer's (it reads `layoutManager`), TextKit 2 the expanded one's.
    @Test(
        "A removed word sits one space after the word before it and one space before its replacement",
        arguments: [true, false], RemovedWordSpacingCase.allCases
    )
    func removedWordIsOneSpaceFromItsNeighbours(textKit1: Bool, spacing: RemovedWordSpacingCase) throws {
        let manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
        let (window, textView, overlay) = try makeOverlayHost()
        defer { hideTestWindow(window) }
        if textKit1 { _ = textView.layoutManager }
        let final = spacing.final
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            liveText: spacing.live,
            finalText: final,
            phase: .landing
        )
        textView.text = final
        let state = try #require(ComposerShared.finalPass(manager, owner: .inlineComposer, currentText: final))
        let items = ComposerShared.finalPassRemovedOverlays(state)
        try #require(!items.isEmpty)
        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        let font = try #require(textView.font)
        let space = (" " as NSString).size(withAttributes: [.font: font]).width
        let lineHeight = ceil(font.lineHeight)
        let text = final as NSString
        let sameLine = { (a: CGRect, b: CGRect) in abs(a.midY - b.midY) < lineHeight / 2 }
        let isSpace = { (offset: Int) in
            text.substring(with: NSRange(location: offset, length: 1)).rangeOfCharacter(from: .whitespaces) != nil
        }

        var measuredBefore = 0
        for phase in [DictationFinalPassPhase.landing, .settling] {
            overlay.apply(take: state.take, phase: phase, items: items, colors: colors)
            textView.layoutIfNeeded()
            let chips = textView.subviews.compactMap { $0 as? UILabel }.filter { !$0.isHidden }
            try #require(chips.count == items.count)
            for (item, chip) in zip(items, chips) {
                let textWidth = (item.text as NSString).size(withAttributes: [.font: font]).width
                // The end of the text before the removed word, its spaces left out.
                var end = item.anchorOffset
                while end > 0, isSpace(end - 1) { end -= 1 }
                if end > 0 {
                    // The last character before it, and where that character ends: the caret
                    // at `end` itself can sit past the slot, where the line resumes.
                    let last = try #require(DictationFinalPassRemovalOverlayView.anchorRect(
                        forUTF16Offset: end - 1, in: textView, fallbackLineHeight: lineHeight
                    ))
                    let lastWidth = (text.substring(with: NSRange(location: end - 1, length: 1)) as NSString)
                        .size(withAttributes: [.font: font]).width
                    // A removed word that starts a line has no word before it on that line.
                    if sameLine(last, chip.frame) {
                        measuredBefore += 1
                        let gapBefore = chip.frame.minX - (last.minX + lastWidth)
                        #expect(
                            abs(gapBefore - space) <= 1,
                            "\(phase) \(item.text): the text before ends \(gapBefore) pt left of it, one space is \(space)"
                        )
                    }
                }
                // The replacement, or the next word; none after a word dropped at the end.
                var next = item.anchorOffset
                while next < text.length, isSpace(next) { next += 1 }
                guard next < text.length else { continue }
                let replacement = try #require(DictationFinalPassRemovalOverlayView.anchorRect(
                    forUTF16Offset: next, in: textView, fallbackLineHeight: lineHeight
                ))
                let gapAfter = replacement.minX - (chip.frame.minX + textWidth)
                #expect(abs(gapAfter - space) <= 1, "\(phase) \(item.text): \(gapAfter) pt after, one space is \(space)")
                #expect(
                    sameLine(chip.frame, replacement),
                    "\(item.text) at \(chip.frame) sits on its replacement's line, at \(replacement)"
                )
            }
        }
        #expect(measuredBefore > 0, "At least one removed word has text before it on its line")
    }

    /// `count` substitutions, English and CJK, each its own hunk, with steady words between
    /// them; 32 is as many struck words as a long mixed-language take gives.
    private static func removedWordsTake(_ count: Int) -> (live: String, final: String) {
        let pairs = [
            ("tea", "tee"), ("map", "mop"), ("pin", "pen"), ("cup", "cap"), ("bed", "bad"),
            ("测试", "调试"), ("北京", "南京"), ("今天", "明天"), ("功能", "性能"),
        ]
        let steady = ["so the build", "x", "and then we", "x", "check it"]
        var live: [String] = []
        var final: [String] = []
        for index in 0..<count {
            let pair = pairs[index % pairs.count]
            live.append(pair.0)
            final.append(pair.1)
            if index < count - 1 {
                let between = steady[index % steady.count]
                live.append(between)
                final.append(between)
            }
        }
        return (live.joined(separator: " "), final.joined(separator: " "))
    }

    private static let manyRemovedWords = removedWordsTake(32)


    @Test(
        "Removed words around the expand threshold settle in one layout pass and stay put on the next",
        arguments: [3, 6, 12, 32]
    )
    func manyRemovedWordsSettleInOneLayoutPass(removedCount: Int) throws {
        let manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
        let (live, final) = Self.removedWordsTake(removedCount)
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            liveText: live,
            finalText: final,
            phase: .landing
        )
        let state = try #require(ComposerShared.finalPass(manager, owner: .inlineComposer, currentText: final))
        try #require(ComposerShared.finalPassRemovedOverlays(state).count >= removedCount * 9 / 10)

        var content = ComposerBarContent.testDefault()
        content.text = final
        content.voiceInputManager = manager
        // The chat's own bar: outer padding, as in a conversation.
        content.appliesOuterPadding = true
        let screen = ComposerOwnerTestScreen(content: content)
        let window = makeSceneWindow()
        window.rootViewController = screen
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        let textView = screen.composer.bar.textView

        // Every width from a phone to a narrow iPad column: each take crosses the expand
        // threshold (four lines) somewhere in here.
        let watchdog = HangWatchdog()
        defer { watchdog.stop() }
        for width in stride(from: 300.0, through: 560.0, by: 2.0) {
            try watchdog.watch("inline composer at \(width) pt") {
                window.frame.size.width = width
                screen.composer.setNeedsUpdateProperties()
                screen.composer.updatePropertiesIfNeeded()
                window.layoutIfNeeded()
            }
            let paths = textView.textContainer.exclusionPaths.map(\.bounds)
            let height = screen.composer.view.bounds.height
            let firstGeometry = "text view \(textView.bounds.size) inset \(textView.textContainerInset)"
            #expect(!paths.isEmpty, "The struck words show at \(width) pt")
            try expectChipsRightBeforeTheirReplacements(in: textView, items: ComposerShared.finalPassRemovedOverlays(state))

            try watchdog.watch("second pass at \(width) pt") {
                screen.composer.view.setNeedsLayout()
                screen.composer.bar.view.setNeedsLayout()
                window.layoutIfNeeded()
            }
            #expect(
                textView.textContainer.exclusionPaths.map(\.bounds) == paths,
                "A second pass moves no slot at \(width) pt: \(firstGeometry) → text view \(textView.bounds.size) inset \(textView.textContainerInset); \(paths.count) → \(textView.textContainer.exclusionPaths.count) paths, first \(paths.first.map { "\($0)" } ?? "-") → \(textView.textContainer.exclusionPaths.first.map { "\($0.bounds)" } ?? "-")"
            )
            #expect(screen.composer.view.bounds.height == height, "A second pass leaves the bar's height at \(width) pt")
        }
    }

    @Test("Many removed words settle in one layout pass in the expanded composer")
    func manyRemovedWordsSettleInTheExpandedComposer() throws {
        let manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
        let (live, final) = Self.manyRemovedWords
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.expandedComposer.rawValue,
            liveText: live,
            finalText: final,
            phase: .landing
        )
        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        let controller = ExpandedComposerViewController(
            configuration: ExpandedComposerConfiguration(voiceInputManager: manager, onSend: {}, onTextChange: { _ in }),
            live: ExpandedComposerLiveState(text: final, colors: colors, thinkingTint: colors.blue)
        )
        let window = makeSceneWindow()
        window.rootViewController = UINavigationController(rootViewController: controller)
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        let watchdog = HangWatchdog()
        defer { watchdog.stop() }
        try watchdog.watch("expanded composer") { window.layoutIfNeeded() }
        let textView = try #require(allSubviews(of: controller.view).compactMap { $0 as? PastableUITextView }.first)
        let paths = textView.textContainer.exclusionPaths.map(\.bounds)
        #expect(!paths.isEmpty)
        try watchdog.watch("expanded composer, second pass") {
            controller.view.setNeedsLayout()
            window.layoutIfNeeded()
        }
        #expect(textView.textContainer.exclusionPaths.map(\.bounds) == paths)
        // The slots are measured in a private TextKit 1 layout; this text view draws with
        // TextKit 2. Each struck word must still read right before its replacement.
        let state = try #require(manager.currentComposerFinalPass)
        try expectChipsRightBeforeTheirReplacements(
            in: textView,
            items: ComposerShared.finalPassRemovedOverlays(state, usesCommandPrefixMode: false)
        )
    }

    /// Each struck word reads right before the word the text view draws after its anchor (its
    /// replacement, or the next word): left of it on its line, or ending the line above it.
    private func expectChipsRightBeforeTheirReplacements(
        in textView: UITextView,
        items: [DictationFinalPassDiff.RemovedOverlayItem]
    ) throws {
        let chips = textView.subviews.compactMap { $0 as? UILabel }
        try #require(chips.count == items.count)
        try #require(chips.allSatisfy { !$0.isHidden })
        let text = textView.textStorage.string as NSString
        let lineHeight = ceil(try #require(textView.font).lineHeight)
        var checked = 0
        for (item, chip) in zip(items, chips) {
            var next = item.anchorOffset
            while next < text.length,
                  text.substring(with: NSRange(location: next, length: 1)).rangeOfCharacter(from: .whitespaces) != nil {
                next += 1
            }
            guard next < text.length else { continue }
            let replacement = try #require(DictationFinalPassRemovalOverlayView.anchorRect(
                forUTF16Offset: next, in: textView, fallbackLineHeight: lineHeight
            ))
            let lines = (replacement.midY - chip.frame.midY) / lineHeight
            let sameLine = abs(lines) < 0.5
            #expect(
                sameLine ? replacement.minX >= chip.frame.maxX - 1 : lines > 0.5 && lines < 1.6,
                "\(item.text) at \(chip.frame) reads right before its replacement, at \(replacement)"
            )
            checked += 1
        }
        #expect(checked > 0)
    }

    @Test("Removed words stay in their slots when the text view scrolls")
    func removedWordsScrollWithTheText() throws {
        let manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
        let (window, textView, overlay) = try makeOverlayHost()
        defer { hideTestWindow(window) }
        textView.frame.size.height = 60
        let filler = String(repeating: "and then some more words ", count: 8)
        let live = "\(filler)the sim pool was locked"
        let final = "\(filler)The sim-pool was locked."
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            liveText: live,
            finalText: final,
            phase: .landing
        )
        textView.text = final
        let state = try #require(ComposerShared.finalPass(manager, owner: .inlineComposer, currentText: final))
        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        overlay.apply(take: state.take, phase: .landing, items: ComposerShared.finalPassRemovedOverlays(state), colors: colors)
        let slot = try #require(textView.textContainer.exclusionPaths.first?.bounds)
        let chip = try #require(textView.subviews.compactMap { $0 as? UILabel }.first { !$0.isHidden })

        // Scroll so the slot's line is in view, as layout or the caret would.
        textView.contentOffset = CGPoint(x: 0, y: max(0, slot.minY - 10))
        window.layoutIfNeeded()

        let inset = textView.textContainerInset
        let slotOnScreen = textView.convert(slot.offsetBy(dx: inset.left, dy: inset.top), to: nil)
        let chipOnScreen = chip.convert(chip.bounds, to: nil)
        #expect(chipOnScreen.midY >= slotOnScreen.minY - 1 && chipOnScreen.midY <= slotOnScreen.maxY + 1)
    }

    @Test("A removed word's slot never splits the next word across lines")
    func removedWordSlotNeverSplitsTheNextWord() throws {
        let (window, textView, overlay) = try makeOverlayHost()
        defer { hideTestWindow(window) }
        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        let lineHeight = ceil(textView.font!.lineHeight)
        var reservedRestOfLine = 0

        // Slide the removed word across every position on a line.
        for padding in 0..<36 {
            let filler = String(repeating: "a ", count: padding)
            let live = "\(filler)Holbein, and Tintarat, in almost the same terms."
            let final = "\(filler)Holbein, and Tintoret, in almost the same terms."
            let manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
            manager.debugPublishFinalPass(
                owner: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
                liveText: live,
                finalText: final,
                phase: .landing
            )
            textView.text = final
            let state = try #require(ComposerShared.finalPass(manager, owner: .inlineComposer, currentText: final))
            let items = ComposerShared.finalPassRemovedOverlays(state)
            try #require(items.map(\.text) == ["Tintarat,"])
            overlay.clear()
            overlay.apply(take: state.take, phase: .landing, items: items, colors: colors)
            textView.layoutIfNeeded()

            // The word right after the removed word's slot.
            let text = final as NSString
            let start = text.rangeOfCharacter(
                from: .whitespaces.inverted,
                range: NSRange(location: items[0].anchorOffset, length: text.length - items[0].anchorOffset)
            ).location
            let end = text.rangeOfCharacter(
                from: .whitespaces,
                range: NSRange(location: start, length: text.length - start)
            ).location
            let word = NSRange(location: start, length: end - start)
            let first = try #require(DictationFinalPassRemovalOverlayView.anchorRect(
                forUTF16Offset: word.location, in: textView, fallbackLineHeight: lineHeight
            ))
            let last = try #require(DictationFinalPassRemovalOverlayView.anchorRect(
                forUTF16Offset: NSMaxRange(word) - 1, in: textView, fallbackLineHeight: lineHeight
            ))
            #expect(
                abs(first.minY - last.minY) < 1,
                "\"\(text.substring(with: word))\" split across lines with \(padding) filler words"
            )

            let containerWidth = textView.bounds.width - textView.textContainerInset.left - textView.textContainerInset.right
            if textView.textContainer.exclusionPaths.contains(where: { abs($0.bounds.maxX - containerWidth) < 0.5 }) {
                reservedRestOfLine += 1
            }
        }
        #expect(reservedRestOfLine > 0, "Some position must leave a sliver too narrow for the next word")
    }

    @Test("repositionChips reports when exclusions change after the overlay gains a real width")
    func repositionChipsReportsExclusionChangeOnFirstRealWidth() throws {
        let manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
        let textView = PastableUITextView()
        let overlay = DictationFinalPassRemovalOverlayView()

        let live = "the sim pool was locked"
        let final = "The sim-pool was locked."
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            liveText: live,
            finalText: final,
            phase: .landing
        )
        let state = try #require(ComposerShared.finalPass(manager, owner: .inlineComposer, currentText: final))
        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        textView.font = UIFont.preferredFont(forTextStyle: .body)
        textView.text = final
        overlay.attach(to: textView)

        // Applied while zero-sized: cannot reserve exclusions yet.
        let initialChanged = overlay.apply(
            take: state.take,
            phase: .landing,
            items: ComposerShared.finalPassRemovedOverlays(state),
            colors: colors
        )
        #expect(!initialChanged)
        #expect(textView.textContainer.exclusionPaths.isEmpty)

        // Once given a real frame, repositionChips computes exclusions and returns true,
        // then returns false on a repeat call at the same width.
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 360, height: 200)
        let host = UIViewController()
        host.view.frame = window.bounds
        textView.frame = CGRect(x: 16, y: 40, width: 328, height: 100)
        overlay.frame = host.view.bounds
        host.view.addSubview(textView)
        host.view.addSubview(overlay)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        #expect(overlay.repositionChips())
        #expect(!textView.textContainer.exclusionPaths.isEmpty)
        #expect(!overlay.repositionChips())
    }

    @Test("Final-pass notice exposes scoped identifiers and 44pt tap targets for Show and Undo")
    func noticeSlotExposesScopedIdentifiers() throws {
        let notice = ComposerDictationFailureView()
        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        var didShow = false
        var didUndo = false
        notice.onShowFinalPass = { _ in didShow = true }
        notice.onUndoFinalPass = { didUndo = true }

        notice.applyFinalPassNotice(summary: "Final pass changed 1 word", colors: colors)

        #expect(notice.accessibilityIdentifier == "composer.dictation.finalPass")
        #expect(notice.finalPassShowButton.accessibilityIdentifier == "composer.dictation.finalPass.show")
        #expect(notice.finalPassUndoButton.accessibilityIdentifier == "composer.dictation.finalPass.undo")

        let fitted = notice.systemLayoutSizeFitting(
            CGSize(width: 360, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        notice.frame = CGRect(origin: .zero, size: fitted)
        notice.layoutIfNeeded()
        #expect(notice.finalPassShowButton.bounds.height >= 44)
        #expect(notice.finalPassUndoButton.bounds.height >= 44)

        notice.finalPassShowButton.sendActions(for: .touchUpInside)
        notice.finalPassUndoButton.sendActions(for: .touchUpInside)
        #expect(didShow)
        #expect(didUndo)
    }

    @Test("The composer's landing highlight fills changed words and marks case and punctuation quietly")
    func composerLandingMarksCaseAndPunctuationQuietly() throws {
        let manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
        let final = "So the build failed because the sim-pool was locked, and I think so."
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            liveText: "so the build failed because the sim pool was locked and i think so",
            finalText: final,
            phase: .landing
        )
        var content = ComposerBarContent.testDefault()
        content.text = final
        content.voiceInputManager = manager
        let screen = ComposerOwnerTestScreen(content: content)
        let window = makeSceneWindow()
        window.rootViewController = screen
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        screen.composer.setNeedsUpdateProperties()
        screen.composer.updatePropertiesIfNeeded()
        window.layoutIfNeeded()

        let storage = screen.composer.bar.textView.textStorage
        let text = final as NSString
        func isDotted(_ offset: Int) -> Bool {
            (storage.attribute(.underlineStyle, at: offset, effectiveRange: nil) as? Int)
                .map { NSUnderlineStyle(rawValue: $0).contains(.patternDot) } ?? false
        }
        func isFilled(_ offset: Int) -> Bool {
            storage.attribute(.backgroundColor, at: offset, effectiveRange: nil) != nil
        }
        try #require(storage.string == final)
        for quiet in [0, text.range(of: ",").location, text.range(of: " I ").location + 1, text.length - 1] {
            #expect(isDotted(quiet) && !isFilled(quiet), "\"\(text.substring(with: NSRange(location: quiet, length: 1)))\" is a quiet mark")
        }
        let word = text.range(of: "sim-pool").location
        #expect(isFilled(word) && !isDotted(word), "A changed word keeps the green fill")
        #expect(!isFilled(1) && !isDotted(1), "The rest of a capitalised word stays plain")
    }

    @Test("Struck words drop after three width reversals and come back on a new take")
    func layoutLoopDropsStruckWordsUntilANewTake() throws {
        let manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
        let (window, textView, overlay) = try makeOverlayHost()
        defer { hideTestWindow(window) }
        let final = "The sim-pool was locked."
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            liveText: "the sim pool was locked",
            finalText: final,
            phase: .landing
        )
        textView.text = final
        let state = try #require(ComposerShared.finalPass(manager, owner: .inlineComposer, currentText: final))
        let items = ComposerShared.finalPassRemovedOverlays(state)
        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        overlay.apply(take: state.take, phase: .landing, items: items, colors: colors)
        try #require(overlay.visibleChipCount == 1)

        // Measured at the text view's 328 pt; then A → B → A until the third reversal.
        let reversals = DictationFinalPassRemovalOverlayView.maximumWidthReversals
        for (index, width) in [300.0, 328, 300, 328].enumerated() {
            overlay.textViewWidth = width
            overlay.repositionChips()
            if index < reversals {
                #expect(overlay.visibleChipCount == 1, "Still shown after \(index) reversals")
            }
        }
        #expect(overlay.visibleChipCount == 0)
        #expect(textView.textContainer.exclusionPaths.isEmpty, "The text shows plain")
        overlay.textViewWidth = 300
        overlay.repositionChips()
        #expect(overlay.visibleChipCount == 0, "The dropped take stays plain")

        let next = VoiceCaptureTakeIdentity(requestID: state.take.requestID + 1, composerGeneration: state.take.composerGeneration)
        overlay.apply(take: next, phase: .landing, items: items, colors: colors)
        #expect(overlay.visibleChipCount == 1)
        #expect(!textView.textContainer.exclusionPaths.isEmpty)
    }

    // MARK: Show

    private func showController(
        live: String = LongTake.live,
        final: String = LongTake.final,
        onUndo: @escaping () -> Void = {}
    ) throws -> (UIWindow, ComposerFinalPassChangesViewController, VoiceFinalPassState) {
        let manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            liveText: live,
            finalText: final,
            phase: .settled
        )
        let state = try #require(manager.currentComposerFinalPass)
        let controller = ComposerFinalPassChangesViewController(
            finalPass: state,
            colors: ComposerThemeColors(palette: ThemeRuntimeState.currentPalette()),
            onUndo: onUndo
        )
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return (window, controller, state)
    }

    private func dottedRanges(in textView: UITextView) -> [NSRange] {
        var ranges: [NSRange] = []
        let storage = textView.textStorage
        storage.enumerateAttribute(.underlineStyle, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if let raw = value as? Int, NSUnderlineStyle(rawValue: raw).contains(.patternDot) { ranges.append(range) }
        }
        return ranges
    }

    @Test("Show draws the folded diff with the composer's renderer; the toggle shows and hides case and punctuation")
    func showDrawsTheFoldedDiff() throws {
        let (window, controller, state) = try showController()
        defer { hideTestWindow(window) }
        let context = ComposerFinalPassChangesViewController.context
        let folded = state.diff.marks(caseAndPunctuation: false, context: context)
        let expanded = state.diff.marks(caseAndPunctuation: true, context: context)

        #expect(controller.textView.text == folded.text)
        #expect(controller.removalOverlay.chipTexts == ["blinker", "retreat", "stable", "Prius."])
        #expect(controller.removalOverlay.visibleChipCount == 4)
        #expect(dottedRanges(in: controller.textView).isEmpty, "Case and punctuation start folded")
        #expect(!controller.showsCaseAndPunctuation)
        #expect(controller.caseToggle.configuration?.title == "+16 case and punctuation")
        #expect(controller.caseToggle.accessibilityLabel == "Show 16 case and punctuation changes")

        controller.caseToggle.sendActions(for: .touchUpInside)
        #expect(controller.showsCaseAndPunctuation)
        #expect(controller.textView.text == expanded.text)
        #expect(dottedRanges(in: controller.textView) == expanded.quietRanges)
        #expect(controller.removalOverlay.visibleChipCount == 4)
        #expect(controller.caseToggle.configuration?.title == "Hide case and punctuation")
        #expect(controller.caseToggle.accessibilityLabel == "Hide case and punctuation changes")

        controller.caseToggle.sendActions(for: .touchUpInside)
        #expect(!controller.showsCaseAndPunctuation)
        #expect(controller.textView.text == folded.text)
        #expect(dottedRanges(in: controller.textView).isEmpty)
    }

    @Test("A … opens its run in place, and Show all text opens every run")
    func showUnfoldsRuns() throws {
        let (window, controller, state) = try showController()
        defer { hideTestWindow(window) }
        let first = try #require(controller.marks.elisions.first)
        let hidden = (state.diff.finalText as NSString).substring(with: first.hiddenRange)
        let folds = controller.marks.elisions.count

        controller.unfold(first)
        #expect(controller.textView.text.contains(hidden))
        #expect(controller.marks.elisions.count == folds - 1)

        let showAll = try #require(controller.textView.accessibilityCustomActions?.first { $0.name == "Show all text" })
        #expect(showAll.actionHandler?(showAll) == true)
        #expect(controller.textView.text == state.diff.finalText)
        #expect(controller.removalOverlay.visibleChipCount == 4)
        #expect(controller.textView.accessibilityCustomActions?.isEmpty ?? true, "Nothing left to show")
    }

    @Test("A changed word and a dropped full stop give no case and punctuation toggle")
    func showHidesTheToggleWithNothingToMark() throws {
        let (window, controller, state) = try showController(live: "ship the blinker now.", final: "ship the linker now")
        defer { hideTestWindow(window) }
        try #require(state.diff.caseOrPunctuationChanges.count == 1, "The dropped full stop is a change")
        #expect(state.diff.markedCaseOrPunctuationCount == 0)
        var ancestor: UIView? = controller.caseToggle
        var hidden = false
        while let view = ancestor {
            hidden = hidden || view.isHidden
            ancestor = view.superview
        }
        #expect(hidden, "Nothing to show: no toggle")
    }

    @Test("A text size change while Show is open measures the struck words again")
    func showRemeasuresOnTextSizeChange() throws {
        let (window, controller, _) = try showController()
        defer { hideTestWindow(window) }
        controller.traitOverrides.preferredContentSizeCategory = .large
        window.layoutIfNeeded()
        let textView = controller.textView
        let before = textView.textContainer.exclusionPaths.map(\.bounds)
        let fontBefore = try #require(textView.font).pointSize
        try #require(!before.isEmpty)

        controller.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        window.layoutIfNeeded()
        #expect(try #require(textView.font).pointSize > fontBefore)
        let after = textView.textContainer.exclusionPaths.map(\.bounds)
        #expect(!after.isEmpty)
        #expect(after != before, "The slots follow the larger text")
        #expect(controller.removalOverlay.visibleChipCount == controller.marks.removed.count)
        try expectChipsRightBeforeTheirReplacements(in: textView, items: controller.marks.removed)
    }

    @Test("The Changes rotor stops at each changed word inside the one text element")
    func showChangesRotorStopsAtEachChange() throws {
        let (window, controller, _) = try showController()
        defer { hideTestWindow(window) }
        let textView = controller.textView
        let rotor = try #require(textView.accessibilityCustomRotors?.first { $0.name == "Changes" })
        let predicate = UIAccessibilityCustomRotorSearchPredicate()
        predicate.searchDirection = .next
        predicate.currentItem = UIAccessibilityCustomRotorItemResult(targetElement: textView, targetRange: nil)

        var stops: [String] = []
        while let result = rotor.itemSearchBlock(predicate) {
            #expect(result.targetElement === textView)
            let range = try #require(result.targetRange)
            stops.append(try #require(textView.text(in: range)))
            predicate.currentItem = result
            try #require(stops.count <= 4)
        }
        #expect(stops == ["linker", "retry", "stale", "Priya."])

        predicate.searchDirection = .previous
        let back = try #require(rotor.itemSearchBlock(predicate)?.targetRange)
        #expect(textView.text(in: back) == "stale")
        #expect(textView.accessibilityLabel == controller.marks.spokenText, "Still one reading")
    }

    @Test("A … opens from anywhere in a 44 pt square around it")
    func showElisionHitAreaIsAtLeast44Points() throws {
        let (window, controller, _) = try showController()
        defer { hideTestWindow(window) }
        let textView = controller.textView
        let elision = try #require(controller.marks.elisions.last)
        let start = try #require(textView.position(from: textView.beginningOfDocument, offset: elision.range.location))
        let end = try #require(textView.position(from: start, offset: elision.range.length))
        let glyph = textView.firstRect(for: try #require(textView.textRange(from: start, to: end)))
        try #require(glyph.width < 44 && glyph.height < 44)

        for corner in [CGPoint(x: -21, y: -21), CGPoint(x: 21, y: -21), CGPoint(x: -21, y: 21), CGPoint(x: 21, y: 21)] {
            let point = CGPoint(x: glyph.midX + corner.x, y: glyph.midY + corner.y)
            #expect(controller.elision(at: point) == elision, "A tap at \(point) opens the … at \(glyph)")
        }
        #expect(controller.elision(at: CGPoint(x: glyph.midX + 40, y: glyph.midY)) == nil)
    }

    @Test("When two … 44 pt hit squares overlap, a tap picks the one whose glyph centre is nearest")
    func showOverlappingElisionHitAreasPickNearestCentre() throws {
        // Short words between two folded runs fit on one wide line; narrowing the window wraps
        // the trailing "…" onto the start of line 2 directly under the leading "…", so their
        // 44 pt hit squares overlap vertically.
        let lead = "a a a a a a a a a a"
        let tail = "a a a a a a a a a a"
        let (window, controller, _) = try showController(
            live: "\(lead) b \(tail)",
            final: "\(lead) c \(tail)"
        )
        defer { hideTestWindow(window) }
        try #require(controller.marks.elisions.count == 2)
        let first = controller.marks.elisions[0]
        let second = controller.marks.elisions[1]
        let textView = controller.textView

        func glyphRect(for elision: DictationFinalPassDiff.Elision) throws -> CGRect {
            let start = try #require(textView.position(from: textView.beginningOfDocument, offset: elision.range.location))
            let end = try #require(textView.position(from: start, offset: elision.range.length))
            return textView.firstRect(for: try #require(textView.textRange(from: start, to: end)))
        }

        func hitSquare(for glyph: CGRect) -> CGRect {
            let minimum: CGFloat = 44
            return glyph.insetBy(
                dx: min(0, (glyph.width - minimum) / 2),
                dy: min(0, (glyph.height - minimum) / 2)
            )
        }

        var firstGlyph = try glyphRect(for: first)
        var secondGlyph = try glyphRect(for: second)
        var width: CGFloat = 390
        while !hitSquare(for: firstGlyph).intersects(hitSquare(for: secondGlyph)) && width > 120 {
            width -= 6
            window.frame.size.width = width
            window.layoutIfNeeded()
            firstGlyph = try glyphRect(for: first)
            secondGlyph = try glyphRect(for: second)
        }

        let firstHit = hitSquare(for: firstGlyph)
        let secondHit = hitSquare(for: secondGlyph)
        let overlap = firstHit.intersection(secondHit)
        try #require(!overlap.isNull && !overlap.isEmpty, "The two 44 pt squares must overlap (first=\(firstGlyph), second=\(secondGlyph))")

        // Pick two points inside the overlap: one strictly closer to the first centre, one
        // strictly closer to the second centre.
        let midX = overlap.midX
        let nearFirst = CGPoint(x: midX, y: overlap.minY + 1)
        let nearSecond = CGPoint(x: midX, y: overlap.maxY - 1)
        try #require(firstHit.contains(nearFirst) && secondHit.contains(nearFirst))
        try #require(firstHit.contains(nearSecond) && secondHit.contains(nearSecond))

        let dist1ToFirst = hypot(nearFirst.x - firstGlyph.midX, nearFirst.y - firstGlyph.midY)
        let dist2ToFirst = hypot(nearFirst.x - secondGlyph.midX, nearFirst.y - secondGlyph.midY)
        let dist1ToSecond = hypot(nearSecond.x - firstGlyph.midX, nearSecond.y - firstGlyph.midY)
        let dist2ToSecond = hypot(nearSecond.x - secondGlyph.midX, nearSecond.y - secondGlyph.midY)
        try #require(dist1ToFirst < dist2ToFirst)
        try #require(dist2ToSecond < dist1ToSecond)

        #expect(controller.elision(at: nearFirst) == first)
        #expect(controller.elision(at: nearSecond) == second)
    }

    @Test("Undo to live text dismisses Show, then restores the live text")
    func showUndoCallsBack() async throws {
        var undone = false
        let manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.inlineComposer.rawValue,
            liveText: "the sim pool was locked",
            finalText: "The sim-pool was locked.",
            phase: .settled
        )
        let state = try #require(manager.currentComposerFinalPass)
        let controller = ComposerFinalPassChangesViewController(
            finalPass: state,
            colors: ComposerThemeColors(palette: ThemeRuntimeState.currentPalette()),
            onUndo: { undone = true }
        )
        let window = makeSceneWindow()
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        host.present(controller, animated: false)

        controller.undoButton.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition { undone })
        #expect(host.presentedViewController == nil)
    }

    @Test("VoiceOver reads Show's diff exactly once: changes in place and folds as their size")
    func showReadsTheDiffOnce() throws {
        let (window, controller, _) = try showController()
        defer { hideTestWindow(window) }

        // What VoiceOver visits: elements outside hidden subtrees, never inside another element.
        func elements(in view: UIView) -> [NSObject] {
            guard !view.isHidden, !view.accessibilityElementsHidden else { return [] }
            if view.isAccessibilityElement { return [view] }
            return view.subviews.flatMap { elements(in: $0) }
        }
        let readings = elements(in: controller.view).map { element in
            [element.accessibilityLabel, element.accessibilityValue].compactMap { $0 }.joined(separator: " ")
        }
        #expect(readings.joined(separator: " | ").components(separatedBy: "duplicate symbol").count == 2, "\(readings)")

        let diffText = controller.textView
        #expect(diffText.accessibilityIdentifier == "composer.dictation.finalPass.diffText")
        #expect(diffText.accessibilityValue == nil, "The plain text is not read a second time")
        let spoken = try #require(diffText.accessibilityLabel)
        #expect(spoken == controller.marks.spokenText)
        #expect(spoken.hasPrefix("14 unchanged words, the logs this morning and the, changed blinker to linker, is complaining"))
        #expect(spoken.contains("merge the, changed retreat to retry, patch twice?"))
        #expect(spoken.hasSuffix("changed Prius. to Priya. Thanks, and ping me in the, 4 unchanged words"))
        #expect(!spoken.contains(DictationFinalPassDiff.elisionMark))
    }

    @Test("Show settles in one layout pass with 32 struck words, English and CJK")
    func showSettlesInOneLayoutPass() throws {
        let (live, final) = Self.manyRemovedWords
        let watchdog = HangWatchdog()
        defer { watchdog.stop() }
        let (window, controller, state) = try watchdog.watch("Show, first layout") {
            try showController(live: live, final: final)
        }
        defer { hideTestWindow(window) }
        let items = controller.marks.removed
        try #require(items.count >= 30)

        for width in stride(from: 300.0, through: 560.0, by: 4.0) {
            try watchdog.watch("Show at \(width) pt") {
                window.frame.size.width = width
                window.layoutIfNeeded()
            }
            let textView = controller.textView
            let paths = textView.textContainer.exclusionPaths.map(\.bounds)
            let height = textView.bounds.height
            let preferred = controller.preferredContentSize
            #expect(!paths.isEmpty, "The struck words show at \(width) pt")
            #expect(controller.removalOverlay.visibleChipCount == items.count, "Every struck word has a slot at \(width) pt")

            try watchdog.watch("Show, second pass at \(width) pt") {
                controller.view.setNeedsLayout()
                window.layoutIfNeeded()
            }
            #expect(textView.textContainer.exclusionPaths.map(\.bounds) == paths, "A second pass moves no slot at \(width) pt")
            #expect(textView.bounds.height == height, "A second pass leaves the text's height at \(width) pt")
            #expect(controller.preferredContentSize == preferred)
        }
        #expect(controller.textView.text == state.diff.marks(caseAndPunctuation: false, context: 6).text)
        try expectChipsRightBeforeTheirReplacements(in: controller.textView, items: items)
    }

    @Test("Show's struck words stay in their slots when the sheet scrolls")
    func showChipsScrollWithTheText() throws {
        let (window, controller, _) = try showController()
        defer { hideTestWindow(window) }
        window.frame.size.height = 260
        window.layoutIfNeeded()
        let scrollView = try #require(allSubviews(of: controller.view).compactMap { $0 as? UIScrollView }.first { !($0 is UITextView) })
        try #require(scrollView.contentSize.height > scrollView.bounds.height, "The diff is taller than the sheet")
        scrollView.contentOffset = CGPoint(x: 0, y: scrollView.contentSize.height - scrollView.bounds.height)
        window.layoutIfNeeded()

        // Scrolled, each struck word still reads right before its replacement on screen.
        try expectChipsRightBeforeTheirReplacements(in: controller.textView, items: controller.marks.removed)
        let chips = controller.textView.subviews.compactMap { $0 as? UILabel }
        let visible = scrollView.convert(scrollView.bounds, to: nil)
        #expect(chips.contains { visible.intersects($0.convert($0.bounds, to: nil)) }, "The last struck word scrolled into view")
    }

    @Test("ExpandedComposerViewController displays final-pass notice and restores live text on Undo")
    func expandedComposerShowsNoticeAndUndoes() throws {
        let manager = VoiceInputManager(noticeEnvironment: .neverExpiring)
        let live = "the sim pool was locked"
        let final = "The sim-pool was locked."
        manager.debugPublishFinalPass(
            owner: ComposerShared.VoiceInputOwner.expandedComposer.rawValue,
            liveText: live,
            finalText: final,
            phase: .settled
        )

        var storedText = final
        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        let controller = ExpandedComposerViewController(
            configuration: ExpandedComposerConfiguration(
                voiceInputManager: manager,
                onSend: {},
                onTextChange: { storedText = $0 }
            ),
            live: ExpandedComposerLiveState(
                text: final,
                colors: colors,
                thinkingTint: colors.blue
            )
        )

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: controller)
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        controller.view.layoutIfNeeded()

        let undoButton = allSubviews(of: controller.view)
            .compactMap { $0 as? UIButton }
            .first { $0.accessibilityIdentifier == "composer.dictation.finalPass.undo" }
        let button = try #require(undoButton)
        #expect(!button.isHidden)

        button.sendActions(for: .touchUpInside)
        #expect(storedText == live)
        #expect(manager.currentComposerFinalPass == nil)
    }

    private func allSubviews(of root: UIView) -> [UIView] {
        root.subviews.flatMap { [$0] + allSubviews(of: $0) }
    }
}

/// One watchdog thread per test: `watch` runs its body on the main thread and aborts the
/// test process if the body has not returned in time. A layout loop never returns, and a
/// crash names it where a hang would stall the whole run.
private final class HangWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var deadline: Date?
    private var what = ""
    private var stopped = false

    init() {
        Thread.detachNewThread { [self] in
            while true {
                Thread.sleep(forTimeInterval: 0.25)
                let (stopped, expired, what) = lock.withLock {
                    (self.stopped, deadline.map { Date() > $0 } ?? false, self.what)
                }
                if stopped { return }
                if expired {
                    print("Layout did not return in time: \(what)")
                    abort()
                }
            }
        }
    }

    func watch<T>(_ what: String, seconds: Double = 20, _ body: () throws -> T) rethrows -> T {
        lock.withLock {
            deadline = Date().addingTimeInterval(seconds)
            self.what = what
        }
        defer { lock.withLock { deadline = nil } }
        return try body()
    }

    func stop() {
        lock.withLock { stopped = true }
    }
}

extension DictationFinalPassRemovalOverlayView {
    /// Where the text view itself draws the insertion point at a UTF-16 offset (a zero-width,
    /// line-high rect in its content coordinates): what the person sees, to check the
    /// overlay's own measurement against. The caret follows exclusion paths in TextKit 1 and 2.
    static func anchorRect(forUTF16Offset offset: Int, in textView: UITextView, fallbackLineHeight: CGFloat) -> CGRect? {
        let clampedOffset = max(0, min(offset, textView.textStorage.length))
        guard let position = textView.position(from: textView.beginningOfDocument, offset: clampedOffset) else {
            return nil
        }
        let caret = textView.caretRect(for: position)
        guard !caret.isNull, !caret.isInfinite, caret.origin.x.isFinite, caret.origin.y.isFinite else { return nil }
        // The caret straddles the insertion point; the point is its middle.
        return CGRect(x: caret.midX, y: caret.origin.y, width: 0, height: max(caret.height, fallbackLineHeight))
    }
}
