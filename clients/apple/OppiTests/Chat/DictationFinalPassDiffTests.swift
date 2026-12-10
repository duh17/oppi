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

        #expect(diff.removedOverlays.count == 1)
        #expect(diff.removedOverlays[0].text == "sim pool")

        let caseFinalTokens = diff.caseOrPunctuationChanges.map(\.finalText)
        #expect(caseFinalTokens == ["So", "locked,", "I", "lunch."])
        // Non-breaking spaces around the arrow keep each pair on one line.
        #expect(diff.caseOrPunctuationSummary == "so\u{00A0}→\u{00A0}So · locked\u{00A0}→\u{00A0}locked, · i\u{00A0}→\u{00A0}I · lunch\u{00A0}→\u{00A0}lunch.")

        let nsFinal = final as NSString
        let highlighted = diff.insertedHighlightRanges.map { nsFinal.substring(with: $0) }
        #expect(highlighted == ["So", "sim-pool", "locked,", "I", "lunch."])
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
        #expect(diff.removedOverlays.isEmpty)

        let nsFinal = final as NSString
        let highlighted = diff.insertedHighlightRanges.map { nsFinal.substring(with: $0) }
        #expect(highlighted == ["Hello,", "world!", "How", "you?"])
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
        #expect(diff.insertedHighlightRanges.isEmpty)
        #expect(diff.removedOverlays.count == 1)
        #expect(diff.removedOverlays[0].text == "um")
        let expectedOffset = (final as NSString).range(of: "check").location
        #expect(diff.removedOverlays[0].anchorOffset == expectedOffset)
    }

    @Test("Pure insertion highlights inserted words with no removal overlay")
    func pureInsertionHighlightsWithoutOverlay() throws {
        let live = "check this"
        let final = "please check this now"

        let diff = try #require(DictationFinalPassDiff.compute(live: live, final: final))
        #expect(diff.changedWordCount == 2)
        #expect(diff.removedOverlays.isEmpty)
        let nsFinal = final as NSString
        #expect(diff.insertedHighlightRanges.map { nsFinal.substring(with: $0) } == ["please", "now"])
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
        #expect(punctOnly.removedOverlays.isEmpty)
        let nsPunctFinal = "今天天气很好。" as NSString
        #expect(punctOnly.insertedHighlightRanges.map { nsPunctFinal.substring(with: $0) } == ["。"])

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
        AppPreferences.Voice.setEngineMode(.onDevice)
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

    @Test("Motion off (MotionPolicy) uses 600 ms correction underline without tint or removal overlay")
    func reduceMotionUsesCorrectionUnderline() async throws {
        let clock = ManualNoticeClock()
        clock.playsMotionMoments = false
        let manager = try await runScriptedTake(
            live: "the sim pool",
            final: "the sim-pool",
            clock: clock
        )

        let state = try #require(manager.currentComposerFinalPass)
        #expect(state.phase == .reduceMotionHighlight)
        #expect(ComposerShared.finalPassInsertionRanges(state).isEmpty)
        #expect(ComposerShared.finalPassRemovedOverlays(state).isEmpty)
        #expect(!ComposerShared.finalPassReduceMotionRanges(state).isEmpty)

        #expect(await clock.waitForSleepers(1))
        #expect(clock.requested == [VoiceInputManager.correctionHighlightDuration])

        clock.advance(by: VoiceInputManager.correctionHighlightDuration)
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
        let styling = DictationFinalPassStyling.resolve(
            phase: state.phase,
            colors: colors,
            traitCollection: host.traitCollection
        )
        let insertionRanges = ComposerShared.finalPassInsertionRanges(state)

        var currentText = final
        func applyDraft(_ text: String) {
            currentText = text
            textView.applyStyledText(
                text,
                font: UIFont.preferredFont(forTextStyle: .body),
                baseColor: colors.fg,
                volatileSuffixLength: 0,
                volatileColor: colors.blue,
                insertionHighlightRanges: text == final ? insertionRanges : [],
                insertionTintColor: text == final ? styling.insertionTintColor : .clear,
                insertionUnderlineColor: text == final ? styling.insertionUnderlineColor : .clear,
                insertionHighContrast: styling.isHighContrast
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

    @Test("Show popover lists case and punctuation changes as old -> new pairs separated by middle dots")
    func showPopoverListsCasePunctuationAsPairs() throws {
        let live = "so the build failed because the sim pool was locked and i think we should retry it after lunch"
        let final = "So the build failed because the sim-pool was locked, and I think we should retry it after lunch."
        let diff = try #require(DictationFinalPassDiff.compute(live: live, final: final))
        let colors = ComposerThemeColors(palette: ThemeRuntimeState.currentPalette())
        let controller = ComposerFinalPassChangesViewController(diff: diff, colors: colors, onUndo: {})
        controller.loadViewIfNeeded()

        let texts = allSubviews(of: controller.view).compactMap { ($0 as? UILabel)?.text }
        #expect(texts.contains("Case and punctuation: so\u{00A0}→\u{00A0}So · locked\u{00A0}→\u{00A0}locked, · i\u{00A0}→\u{00A0}I · lunch\u{00A0}→\u{00A0}lunch."))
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
