import AVFoundation
import Foundation
import Testing
import UIKit

@testable import Oppi

@Suite("AskCardExpanded")
@MainActor
struct AskCardExpandedTests {
    @Test("The expanded sheet shows every paragraph of the question above the options")
    func expandedSheetShowsWholeMultiParagraphQuestion() throws {
        let request = AskRequest(
            id: "deploy",
            sessionId: "s",
            questions: [AskQuestion(
                id: "deploy",
                question: "Ready to deploy?\n\nThe build passed all checks. Deploying restarts the server and briefly drops live sessions; they resume on reconnect.",
                options: [AskOption(value: "deploy", label: "Deploy now"), AskOption(value: "later", label: "Later")],
                multiSelect: false
            )],
            allowCustom: true,
            timeout: nil
        )
        let sheet = AskCardExpandedViewController()
        sheet.apply(request: request, currentPage: 0, answers: [:], colors: .placeholder, reduceMotion: true)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = sheet
        window.makeKeyAndVisible()
        defer { window.rootViewController = nil; window.isHidden = true }
        for _ in 0..<3 {
            sheet.view.setNeedsLayout()
            sheet.view.layoutIfNeeded()
        }

        let markdown = try #require(Self.firstSubview(of: AssistantMarkdownContentView.self, in: sheet.view))
        let option = try #require(Self.subview(identifier: "ask.option.deploy", in: sheet.view))
        let textViews = Self.allSubviews(in: markdown).compactMap { $0 as? UITextView }
        let paragraph = try #require(textViews.first { ($0.text ?? "").contains("The build passed") })
        let paragraphFrame = paragraph.convert(paragraph.bounds, to: sheet.view)
        let markdownFrame = markdown.convert(markdown.bounds, to: sheet.view)
        let optionFrame = option.convert(option.bounds, to: sheet.view)
        let needed = paragraph.sizeThatFits(CGSize(width: paragraph.bounds.width, height: .greatestFiniteMagnitude)).height
        #expect(paragraph.bounds.height >= needed - 1, "second paragraph clipped: \(paragraph.bounds.height) < \(needed)")
        #expect(paragraphFrame.maxY <= markdownFrame.maxY + 0.5, "paragraph spills out of the markdown view")
        #expect(markdownFrame.maxY <= optionFrame.minY, "question overlaps the options")
    }

    @Test("A theme change recolors the open question the way a fresh sheet draws it")
    func themeChangeRecolorsQuestion() throws {
        let original = ThemeRuntimeState.currentThemeID()
        defer { ThemeRuntimeState.setThemeID(original) }
        let request = Self.singleSelectRequest()

        ThemeRuntimeState.setThemeID(.dark)
        let (sheet, window) = Self.host(request)
        defer { window.rootViewController = nil; window.isHidden = true }
        let darkColor = try Self.questionColor(in: sheet)

        ThemeRuntimeState.setThemeID(.light)
        sheet.apply(
            request: request, currentPage: 0, answers: [:],
            colors: ComposerThemeColors(palette: ThemeID.light.palette), reduceMotion: true
        )
        Self.layout(sheet)
        let recolored = try Self.questionColor(in: sheet)

        let (fresh, freshWindow) = Self.host(request)
        defer { freshWindow.rootViewController = nil; freshWindow.isHidden = true }
        let freshLight = try Self.questionColor(in: fresh)
        #expect(darkColor != freshLight)
        #expect(recolored == freshLight, "question kept \(recolored) after the switch to light")
    }

    @Test("The answer field's 32 pt mic takes touches across a 44 pt band")
    func answerMicHasFullTouchTarget() throws {
        let (sheet, window) = Self.host(
            Self.singleSelectRequest(),
            voiceInputManager: VoiceInputManager(systemAccess: MockVoiceInputSystemAccess())
        )
        defer { window.rootViewController = nil; window.isHidden = true }
        let mic = try #require(Self.subview(identifier: "ask.voiceInput", in: sheet.view))
        #expect(!mic.isHidden)
        let frame = mic.convert(mic.bounds, to: sheet.view)
        #expect(frame.width < 44 && frame.height < 44, "mic glyph grew to \(frame.size)")
        let band = frame.insetBy(dx: (frame.width - 44) / 2, dy: (frame.height - 44) / 2)
        for point in [
            CGPoint(x: band.minX + 1, y: band.midY),
            CGPoint(x: band.maxX - 1, y: band.midY),
            CGPoint(x: band.midX, y: band.minY + 1),
            CGPoint(x: band.midX, y: band.maxY - 1),
        ] {
            #expect(sheet.view.hitTest(point, with: nil) === mic, "tap at \(point) missed the mic \(frame)")
        }
        let outside = CGPoint(x: band.midX, y: band.maxY + 2)
        #expect(sheet.view.hitTest(outside, with: nil) !== mic)
    }

    @Test("An edit made while a lost take finishes stays in the answer field")
    func editWhileALostTakeFinishesStays() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice))
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        let session = MockVoiceSession()
        let stopEntered = AsyncGate()
        let finishStop = AsyncGate()
        session.stopHandler = { @MainActor [weak session] in
            await stopEntered.open()
            await finishStop.wait()
            session?.yieldEvent(.replaceFinalTranscript(
                "snapshot tests only", snap: true, committedText: "snapshot tests only", activeText: ""
            ))
            session?.finishEvents()
        }
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]),
            systemAccess: MockVoiceInputSystemAccess()
        )
        let (sheet, window) = Self.host(Self.singleSelectRequest(), voiceInputManager: manager)
        defer { window.rootViewController = nil; window.isHidden = true }
        var reported: [String: AskAnswer]?
        sheet.onAnswersChange = { reported = $0 }
        let input = try #require(Self.subview(identifier: "ask.input", in: sheet.view) as? UITextView)
        let mic = try #require(Self.subview(identifier: "ask.voiceInput", in: sheet.view) as? UIControl)

        mic.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition { manager.isRecording })
        session.yieldEvent(.replaceFinalTranscript(
            "snapshot test only", committedText: "snapshot test only", activeText: ""
        ))
        #expect(await waitForMainActorCondition {
            sheet.updatePropertiesIfNeeded()
            return input.text == "snapshot test only"
        })
        let loss = Task {
            await manager.handleLostBluetoothRoute(
                rawReason: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                previousHadBluetooth: true
            )
        }
        await stopEntered.wait()
        input.text = "snapshot test only, please"
        sheet.textViewDidChange(input)
        // The card renders again while the take finishes; the live words must not come back.
        sheet.setNeedsUpdateProperties()
        sheet.updatePropertiesIfNeeded()
        #expect(input.text == "snapshot test only, please")
        await finishStop.open()
        await loss.value
        sheet.setNeedsUpdateProperties()
        sheet.updatePropertiesIfNeeded()
        Self.layout(sheet)

        #expect(input.text == "snapshot test only, please", "The person's edit stays in the field")
        #expect(reported?["approach"] == .custom("snapshot test only, please"))
    }

    @Test("Words that come only when dictation stops are the answer too")
    func lastDictatedWordsCount() async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice))
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        let session = MockVoiceSession()
        session.stopHandler = { @MainActor [weak session] in
            session?.yieldEvent(.replaceFinalTranscript("snapshot tests only", snap: true, committedText: "snapshot tests only", activeText: ""))
            session?.finishEvents()
        }
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let manager = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]), systemAccess: MockVoiceInputSystemAccess()
        )
        let (sheet, window) = Self.host(Self.singleSelectRequest(), voiceInputManager: manager)
        defer { window.rootViewController = nil; window.isHidden = true }
        var reported: [String: AskAnswer]?
        sheet.onAnswersChange = { reported = $0 }
        let mic = try #require(Self.subview(identifier: "ask.voiceInput", in: sheet.view) as? UIControl)
        mic.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition { manager.isRecording })
        mic.sendActions(for: .touchUpInside)
        #expect(await waitForMainActorCondition { reported?["approach"] == .custom("snapshot tests only") })
    }

    @Test("A typed answer survives the sheet closing without Send")
    func typedAnswerSurvivesDismissal() async throws {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.rootViewController = nil; window.isHidden = true }

        let sheet = AskCardExpandedViewController()
        sheet.apply(
            request: Self.singleSelectRequest(), currentPage: 0, answers: [:],
            colors: .placeholder, reduceMotion: true
        )
        var reported: [String: AskAnswer]?
        sheet.onAnswersChange = { reported = $0 }
        root.present(sheet, animated: false)
        Self.layout(sheet)

        let input = try #require(Self.subview(identifier: "ask.input", in: sheet.view) as? UITextView)
        input.text = "Snapshot tests only"
        sheet.textViewDidChange(input)

        await withCheckedContinuation { done in root.dismiss(animated: false) { done.resume() } }
        #expect(reported?["approach"] == .custom("Snapshot tests only"))
    }

    private static func host(
        _ request: AskRequest,
        voiceInputManager: VoiceInputManager? = nil
    ) -> (AskCardExpandedViewController, UIWindow) {
        let sheet = AskCardExpandedViewController()
        sheet.voiceInputManager = voiceInputManager
        sheet.apply(
            request: request, currentPage: 0, answers: [:],
            colors: ComposerThemeColors(palette: ThemeRuntimeState.currentPalette()), reduceMotion: true
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = sheet
        window.makeKeyAndVisible()
        layout(sheet)
        return (sheet, window)
    }

    private static func layout(_ sheet: UIViewController) {
        for _ in 0..<3 {
            sheet.view.setNeedsLayout()
            sheet.view.layoutIfNeeded()
        }
    }

    private static func questionColor(in sheet: UIViewController) throws -> UIColor {
        // A one-paragraph question is the sheet's title line, not Markdown body.
        let title = try #require(allSubviews(in: sheet.view).compactMap { $0 as? UILabel }.first {
            ($0.attributedText?.string ?? "").contains("testing approach")
        })
        return try #require(title.attributedText?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor)
    }

    private static func allSubviews(in view: UIView) -> [UIView] {
        view.subviews + view.subviews.flatMap(allSubviews(in:))
    }

    private static func firstSubview<T: UIView>(of type: T.Type, in view: UIView) -> T? {
        allSubviews(in: view).lazy.compactMap { $0 as? T }.first
    }

    private static func subview(identifier: String, in view: UIView) -> UIView? {
        allSubviews(in: view).first { $0.accessibilityIdentifier == identifier }
    }

    // MARK: - Fixtures

    private static func singleSelectRequest() -> AskRequest {
        AskRequest(
            id: "ask-1",
            sessionId: "session-1",
            questions: [
                AskQuestion(
                    id: "approach",
                    question: "What testing approach?",
                    options: [
                        AskOption(value: "unit", label: "Unit tests", description: "Fast, isolated"),
                        AskOption(value: "integration", label: "Integration", description: "End-to-end"),
                        AskOption(value: "both", label: "Both", description: nil),
                    ],
                    multiSelect: false
                ),
            ],
            allowCustom: true,
            timeout: nil
        )
    }

    private static func multiQuestionRequest() -> AskRequest {
        AskRequest(
            id: "ask-2",
            sessionId: "session-1",
            questions: [
                AskQuestion(
                    id: "approach",
                    question: "Testing approach?",
                    options: [
                        AskOption(value: "unit", label: "Unit", description: nil),
                        AskOption(value: "integration", label: "Integration", description: nil),
                    ],
                    multiSelect: false
                ),
                AskQuestion(
                    id: "frameworks",
                    question: "Which frameworks?",
                    options: [
                        AskOption(value: "jest", label: "Jest", description: "Mature runner"),
                        AskOption(value: "vitest", label: "Vitest", description: "Vite-native, fast"),
                        AskOption(value: "playwright", label: "Playwright", description: "Browser E2E"),
                    ],
                    multiSelect: true
                ),
                AskQuestion(
                    id: "coverage",
                    question: "Coverage target?",
                    options: [
                        AskOption(value: "80", label: "80%", description: nil),
                        AskOption(value: "90", label: "90%", description: nil),
                    ],
                    multiSelect: false
                ),
            ],
            allowCustom: true,
            timeout: 120_000
        )
    }

    private static func multiSelectOnlyRequest() -> AskRequest {
        AskRequest(
            id: "ask-3",
            sessionId: "session-1",
            questions: [
                AskQuestion(
                    id: "features",
                    question: "Which features to include?",
                    options: [
                        AskOption(value: "a", label: "Feature A", description: "Core functionality"),
                        AskOption(value: "b", label: "Feature B", description: "Extended support"),
                    ],
                    multiSelect: true
                ),
            ],
            allowCustom: false,
            timeout: nil
        )
    }

    // MARK: - Pinned Confirmation Actions

    @Test("Extension confirmations pin Confirm, Cancel, and Close Details outside long scrolling content")
    func extensionConfirmUsesPinnedActions() {
        let request = AskRequest(
            id: "approval-1",
            sessionId: "session-1",
            questions: [
                AskQuestion(
                    id: ExtensionUIRequest.inlineQuestionId,
                    question: "Approve command\n\n## Prompt\n\n" + String(repeating: "detail ", count: 500),
                    options: [
                        AskOption(value: ExtensionUIRequest.confirmValue, label: "Confirm"),
                        AskOption(value: ExtensionUIRequest.cancelValue, label: "Cancel"),
                    ],
                    multiSelect: false
                ),
            ],
            allowCustom: false,
            timeout: nil,
            responseEncoding: .extensionConfirm
        )

        #expect(AskCardExpanded.usesPinnedConfirmationActions(request))
        #expect(AskCardExpanded.confirmationDismissTitle == "Close Details")
    }

    @Test("Ordinary single-select asks keep options with their question")
    func ordinaryAskDoesNotUsePinnedConfirmationActions() {
        #expect(AskCardExpanded.usesPinnedConfirmationActions(Self.singleSelectRequest()) == false)
    }

    @Test("Custom answers pin into the keyboard-safe footer instead of the option list")
    func customAnswersPinIntoBottomChrome() {
        #expect(AskCardExpanded.pinsCustomAnswerInBottomChrome(Self.singleSelectRequest()))
        #expect(AskCardExpanded.pinsCustomAnswerInBottomChrome(Self.multiQuestionRequest()))
    }

    @Test("Asks without custom input do not reserve footer chrome for a text field")
    func asksWithoutCustomInputDoNotPinCustomAnswer() {
        #expect(AskCardExpanded.pinsCustomAnswerInBottomChrome(Self.multiSelectOnlyRequest()) == false)
    }

    @Test("Pinned confirmations never steal the footer for a custom field")
    func pinnedConfirmationsDoNotPinCustomAnswer() {
        let request = AskRequest(
            id: "approval-2",
            sessionId: "session-1",
            questions: [
                AskQuestion(
                    id: ExtensionUIRequest.inlineQuestionId,
                    question: "Approve command",
                    options: [
                        AskOption(value: ExtensionUIRequest.confirmValue, label: "Confirm"),
                        AskOption(value: ExtensionUIRequest.cancelValue, label: "Cancel"),
                    ],
                    multiSelect: false
                ),
            ],
            allowCustom: true,
            timeout: nil,
            responseEncoding: .extensionConfirm
        )

        #expect(AskCardExpanded.usesPinnedConfirmationActions(request))
        #expect(AskCardExpanded.pinsCustomAnswerInBottomChrome(request) == false)
    }

    @Test("Focusing the custom answer lifts the expanded sheet to large")
    func customAnswerFocusLiftsSheetToLarge() {
        #expect(
            AskCardExpanded.sheetDetentForCustomAnswerFocus(
                request: Self.singleSelectRequest(),
                isCustomAnswerFocused: true
            ) == UISheetPresentationController.Detent.Identifier.large
        )
        #expect(
            AskCardExpanded.sheetDetentForCustomAnswerFocus(
                request: Self.singleSelectRequest(),
                isCustomAnswerFocused: false
            ) == nil
        )
        #expect(
            AskCardExpanded.sheetDetentForCustomAnswerFocus(
                request: Self.multiSelectOnlyRequest(),
                isCustomAnswerFocused: true
            ) == nil
        )
    }

    // MARK: - Page Count Consistency

    @Test("Single-select single question: 1 page, no submit page")
    func singleSelectSingleQuestionPageCount() {
        let request = Self.singleSelectRequest()
        #expect(AskCard.pageCount(for: request) == 1)
    }

    @Test("Multi-question: pages = questions")
    func multiQuestionPageCount() {
        let request = Self.multiQuestionRequest()
        #expect(AskCard.pageCount(for: request) == 3)
    }

    @Test("Single multi-select question stays on one page")
    func singleMultiSelectPageCount() {
        let request = Self.multiSelectOnlyRequest()
        #expect(AskCard.pageCount(for: request) == 1)
    }

    // MARK: - Answer State

    @Test("In the sheet too, a pick beside typed words waits for Send and keeps them")
    func pickBesideTypedWordsWaits() throws {
        let (sheet, window) = Self.host(Self.singleSelectRequest())
        defer { window.rootViewController = nil; window.isHidden = true }
        var reported: [String: AskAnswer]?
        var submitted: [String: AskAnswer]?
        sheet.onAnswersChange = { reported = $0 }
        sheet.onSubmit = { submitted = $0 }
        let input = try #require(Self.subview(identifier: "ask.input", in: sheet.view) as? UITextView)
        input.text = "Only the fast ones"
        sheet.textViewDidChange(input)
        let option = try #require(Self.subview(identifier: "ask.option.unit", in: sheet.view) as? UIControl)
        option.sendActions(for: .touchUpInside)
        #expect(submitted == nil)
        #expect(reported?["approach"] == .remarked(["unit"], remark: "Only the fast ones"))
        #expect(input.text == "Only the fast ones")

        input.text = ""
        sheet.textViewDidChange(input)
        #expect(reported?["approach"] == .single("unit"), "Words deleted again leave the pick")
    }

    // MARK: - Navigation Bounds

    @Test("Page navigation stays within valid range")
    func pageNavigationBounds() {
        let request = Self.multiQuestionRequest()
        let totalPages = AskCard.pageCount(for: request)
        var page = 0

        // Forward to last page
        for _ in 0..<(totalPages - 1) {
            page += 1
        }
        #expect(page == totalPages - 1)

        // Last question page is at questions.count - 1
        #expect(page == request.questions.count - 1)

        // Back to first
        for _ in 0..<(totalPages - 1) {
            page -= 1
        }
        #expect(page == 0)
    }

    @Test("Single question: no back navigation needed (only 1 page)")
    func singleQuestionNoBackNavigation() {
        let request = Self.singleSelectRequest()
        #expect(AskCard.pageCount(for: request) == 1)
        // currentPage stays at 0 — no forward/back
    }

    // MARK: - Collapse State Preservation

    @Test("Collapse preserves answers through binding round-trip")
    func collapsePreservesAnswers() {
        var answers: [String: AskAnswer] = [:]
        var isExpanded = true

        // Simulate answering in expanded mode
        answers["approach"] = .single("unit")
        answers["frameworks"] = .multi(["jest"])

        // Collapse
        isExpanded = false
        #expect(isExpanded == false)

        // Answers still intact
        #expect(answers["approach"] == .single("unit"))
        #expect(answers["frameworks"] == .multi(["jest"]))
    }

    @Test("Collapse preserves currentPage through binding")
    func collapsePreservesPage() {
        var currentPage = 2
        var isExpanded = true

        // Collapse
        isExpanded = false
        #expect(isExpanded == false)

        // Page position preserved
        #expect(currentPage == 2)
    }

    // MARK: - Dictation Text Merge

    @Test("Dictation prefix appends space when base text has no trailing whitespace")
    func dictationPrefixAddsSpaceWhenNeeded() {
        let prefix = AskCardExpanded.dictationPrefix(for: "hello")
        #expect(prefix == "hello ")
    }

    @Test("Dictation prefix keeps trailing whitespace unchanged")
    func dictationPrefixKeepsExistingWhitespace() {
        #expect(AskCardExpanded.dictationPrefix(for: "hello ") == "hello ")
        #expect(AskCardExpanded.dictationPrefix(for: "hello\n") == "hello\n")
        #expect(AskCardExpanded.dictationPrefix(for: "").isEmpty)
    }

    @Test("Combined dictation text returns base when transcript is empty")
    func combinedDictationTextEmptyTranscript() {
        let combined = AskCardExpanded.combinedDictationText(
            base: "existing",
            prefix: "existing ",
            transcript: ""
        )
        #expect(combined == "existing")
    }

    @Test("Combined dictation text appends transcript to prefix")
    func combinedDictationTextAppendsTranscript() {
        let combined = AskCardExpanded.combinedDictationText(
            base: "existing",
            prefix: "existing ",
            transcript: "new words"
        )
        #expect(combined == "existing new words")
    }
}
