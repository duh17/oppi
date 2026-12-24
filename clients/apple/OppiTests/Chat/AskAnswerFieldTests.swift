import Foundation
import Testing
import UIKit

@testable import Oppi

/// The composer's field holds the answer while a question waits, folded or not, and the message
/// draft otherwise. These run the real composer over the chat's real draft controller.
@Suite("Ask answer and message draft")
@MainActor
struct AskAnswerFieldTests {
    /// What the chat gives its composer: the draft in its mode, the open question, and a place
    /// for half-made answers that outlives the screen.
    private final class Screen: UIViewController, ChatComposerSource {
        let draft: ChatComposerDraftController
        let store: AskRequestStore
        let composer = ChatComposerOwner()
        var submitted: [String: AskAnswer]?
        var declined = false
        var voice: VoiceInputManager?
        /// The chat shows something else for now (a comment on it), though the question is still open.
        var isAskAway = false
        /// How the answer comes in: at once, or when the test says.
        var answersLater = false
        private(set) var finish: AskResponseSubmission.Completion?
        private var prefix: String?

        init(draft: ChatComposerDraftController, store: AskRequestStore) {
            self.draft = draft
            self.store = store
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        var ask: AskRequest? { isAskAway ? nil : store.pending(for: "s") }

        override func viewDidLoad() {
            super.viewDidLoad()
            composer.source = self
            addChild(composer)
            composer.view.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(composer.view)
            composer.didMove(toParent: self)
            NSLayoutConstraint.activate([
                composer.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                composer.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                composer.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
        }

        func synchronizeMode() {
            draft.setMode(mode)
            composer.setNeedsUpdateProperties()
            composer.updatePropertiesIfNeeded()
        }

        private var mode: ChatComposerDraftController.Mode {
            ChatViewController.resolvedComposerMode(
                hasReviewComment: false, hasAskRequest: ask != nil
            )
        }

        var composerContent: ComposerBarContent {
            var content = ComposerBarContent.testDefault()
            content.text = draft.text
            content.askRequest = ask
            content.voiceInputManager = voice
            content.textBeforeRecording = prefix
            return content
        }
        func composerAskDraftDidChange(_ draft: AskDraft?, for requestID: String) { store.setDraft(draft, for: requestID) }
        func composerAskDraft(for requestID: String) -> AskDraft? { store.draft(for: requestID) }
        func composerSetText(_ text: String) { draft.updateVisibleText(text, for: mode) }
        func composerSubmitAsk(
            _ request: AskRequest, answers: [String: AskAnswer], completion: @escaping AskResponseSubmission.Completion
        ) {
            submitted = answers
            settle(request, completion)
        }
        func composerIgnoreAsk(_ request: AskRequest, completion: @escaping AskResponseSubmission.Completion) {
            declined = true
            settle(request, completion)
        }
        private func settle(_ request: AskRequest, _ completion: @escaping AskResponseSubmission.Completion) {
            if answersLater { finish = completion; return }
            draft.clearSubmittedAskAnswer()
            store.remove(id: request.id)
            completion(.completed)
            synchronizeMode()
        }

        var composerDraftStore: ComposerDraftStore? { nil }
        var composerMediaImportGate: ComposerMediaImportGate? { nil }
        func composerSetTextBeforeRecording(_ value: String?) { prefix = value }
        func composerSetPendingAttachments(_ value: [PendingAttachment]) {}
        func composerSetPendingRepoPointers(_ value: [PendingFileReference]) {}
        func composerSetBusyStreamingBehavior(_ value: StreamingBehavior) {}
        func composerSend() {}
        func composerStop() {}
        func composerExpand() {}
        func composerFileSuggestionQuery(_ query: String?) {}
        func composerPrepareVoiceInput(_ manager: VoiceInputManager) async throws {}
        var isComposerExpanded: Bool { false }
        func composerExpandedDidClose() {}
        func makeExpandedComposer() -> ExpandedComposerViewController {
            preconditionFailure("The test never expands the composer")
        }
        var expandedComposerLiveState: ExpandedComposerLiveState {
            preconditionFailure("The test never expands the composer")
        }
    }

    private static let request = AskRequest(
        id: "ask",
        sessionId: "s",
        questions: [
            AskQuestion(
                id: "seeds", question: "Which seeds?",
                options: [AskOption(value: "l", label: "Leeks"), AskOption(value: "b", label: "Beans")], multiSelect: true
            ),
            AskQuestion(id: "day", question: "Which day?", options: [AskOption(value: "2", label: "Jan 2")], multiSelect: false),
        ],
        allowCustom: true,
        timeout: nil
    )

    @MainActor
    private struct Mounted {
        let screen: Screen
        let window: UIWindow
        var bar: ComposerBarController { screen.composer.bar }

        func type(_ text: String) {
            bar.textView.text = text
            bar.textViewDidChange(bar.textView)
        }
        func tap(_ identifier: String) throws {
            func find(_ view: UIView) -> UIView? {
                view.accessibilityIdentifier == identifier ? view : view.subviews.lazy.compactMap(find).first
            }
            let control = try #require(find(bar.view) as? UIControl, "\(identifier) is missing")
            #expect(control.isEnabled, "\(identifier) is off")
            control.sendActions(for: .touchUpInside)
        }
        /// The field as the person sees it, once the pass that fills it has run.
        func shows(_ text: String) async -> Bool {
            await waitForMainActorCondition {
                screen.composer.updatePropertiesIfNeeded()
                return bar.textView.text == text
            }
        }
        func close() {
            hideTestWindow(window)
            window.rootViewController = nil
        }
    }

    private static func mount(
        draft: ChatComposerDraftController, store: AskRequestStore, voice: VoiceInputManager? = nil
    ) -> Mounted {
        let screen = Screen(draft: draft, store: store)
        screen.voice = voice
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = screen
        window.makeKeyAndVisible()
        screen.synchronizeMode()
        window.layoutIfNeeded()
        return Mounted(screen: screen, window: window)
    }

    private static func asked() -> AskRequestStore {
        let store = AskRequestStore()
        store.set(request, for: "s")
        return store
    }

    private static func ready(_ mounted: Mounted) async -> Bool {
        await waitForMainActorCondition { mounted.bar.askClearing.fieldRequestID == "ask" }
    }

    @Test("A folded question keeps the field: its answer goes on there, the message draft waits untouched")
    func foldKeepsAnsweringAndLeavesTheDraft() async throws {
        let draft = ChatComposerDraftController(initialText: "Also water the fern")
        let mounted = Self.mount(draft: draft, store: Self.asked())
        defer { mounted.close() }
        #expect(await Self.ready(mounted))
        #expect(await mounted.shows(""), "The answer starts empty")
        #expect(draft.messageText == "Also water the fern")

        try mounted.tap("ask.option.l")
        mounted.type("half")
        try mounted.tap("ask.collapse")
        #expect(await mounted.shows("half"))
        mounted.type("half each")
        #expect(draft.messageText == "Also water the fern")
        try mounted.tap("ask.collapsedBar")
        #expect(await mounted.shows("half each"))
        #expect(mounted.bar.askAnswersNow["seeds"] == .remarked(["l"], remark: "half each"))

        try mounted.tap("ask.decline")
        #expect(await mounted.shows("Also water the fern"))
        #expect(draft.messageText == "Also water the fern")
    }

    @Test("Skipping one question leaves what was typed for another")
    func skipLeavesOtherWords() async throws {
        let mounted = Self.mount(draft: ChatComposerDraftController(), store: Self.asked())
        defer { mounted.close() }
        #expect(await Self.ready(mounted))
        mounted.type("only leeks")
        try mounted.tap("ask.page.1")
        mounted.type("no idea")
        try mounted.tap("ask.ignore")
        #expect(mounted.screen.submitted == ["seeds": .custom("only leeks")])
    }

    @Test("Send without an answer never declines the question, whether the field is its own yet or not")
    func sendNeverDeclines() async throws {
        let draft = ChatComposerDraftController(initialText: "Also water the fern")
        let mounted = Self.mount(draft: draft, store: Self.asked())
        defer { mounted.close() }
        // The question just arrived under a Return meant for the message.
        mounted.bar.handleSend()
        #expect(await Self.ready(mounted))
        mounted.bar.handleSend()
        #expect(!mounted.screen.declined && mounted.screen.submitted == nil)
        #expect(mounted.screen.ask != nil)
        #expect(draft.messageText == "Also water the fern")
    }

    @Test("Going on, answering and declining leave the message draft as it was", arguments: [false, true])
    func settlingReturnsTheDraft(declines: Bool) async throws {
        let draft = ChatComposerDraftController(initialText: "Also water the fern")
        let mounted = Self.mount(draft: draft, store: Self.asked())
        defer { mounted.close() }
        #expect(await Self.ready(mounted))
        try mounted.tap("ask.option.l")
        mounted.type("half each")
        if declines {
            try mounted.tap("ask.decline")
            #expect(mounted.screen.declined && mounted.screen.submitted == nil)
        } else {
            try mounted.tap("chat.send")
            #expect(await mounted.shows(""), "The next question starts with its own words")
            mounted.type("the day after")
            try mounted.tap("ask.page.0")
            #expect(await mounted.shows("half each"))
            try mounted.tap("ask.page.1")
            #expect(await mounted.shows("the day after"))
            try mounted.tap("chat.send")
            #expect(mounted.screen.submitted == [
                "seeds": .remarked(["l"], remark: "half each"), "day": .custom("the day after"),
            ])
        }
        #expect(await mounted.shows("Also water the fern"))
        #expect(draft.messageText == "Also water the fern")
    }

    @Test("Leaving the chat and coming back keeps a half-made answer")
    func leavingKeepsTheAnswer() async throws {
        let store = Self.asked()
        let first = Self.mount(draft: ChatComposerDraftController(), store: store)
        #expect(await Self.ready(first))
        try first.tap("ask.option.b")
        first.type("only a few")
        first.bar.viewWillDisappear(false)
        first.close()

        let second = Self.mount(draft: ChatComposerDraftController(), store: store)
        defer { second.close() }
        #expect(await second.shows("only a few"))
        #expect(second.bar.askDraftAnswers["seeds"] == .remarked(["b"], remark: "only a few"))
    }

    @Test("A question settled before its answer's reply arrives leaves a working composer", arguments: [false, true])
    func settledBeforeTheReply(declines: Bool) async throws {
        let store = Self.asked()
        let mounted = Self.mount(draft: ChatComposerDraftController(initialText: "Also water the fern"), store: store)
        defer { mounted.close() }
        #expect(await Self.ready(mounted))
        mounted.screen.answersLater = true
        if declines {
            try mounted.tap("ask.decline")
        } else {
            try mounted.tap("ask.page.1")
            mounted.type("the day after")
            try mounted.tap("chat.send")
        }
        // The host's own news that it is settled comes first, as Pi Roam's does.
        store.remove(id: "ask")
        mounted.screen.synchronizeMode()
        #expect(await mounted.shows("Also water the fern"))
        mounted.screen.finish?(.completed)
        #expect(await mounted.shows("Also water the fern"))
    }

    @Test("Nothing is typed into an answer that is on its way")
    func answerOnItsWay() async throws {
        let mounted = Self.mount(draft: ChatComposerDraftController(), store: Self.asked())
        defer { mounted.close() }
        #expect(await Self.ready(mounted))
        func takesWords() -> Bool {
            mounted.bar.textView(mounted.bar.textView, shouldChangeTextIn: NSRange(location: 0, length: 0), replacementText: "x")
        }
        try mounted.tap("ask.page.1")
        mounted.type("the day after")
        mounted.screen.answersLater = true
        #expect(takesWords())
        try mounted.tap("chat.send")
        #expect(!takesWords())
        mounted.screen.finish?(.retryableFailure)
        #expect(takesWords())
        #expect(await mounted.shows("the day after"))
    }

    @Test("Typed words are there again when the question comes back")
    func wordsComeBack() async throws {
        let mounted = Self.mount(draft: ChatComposerDraftController(initialText: "Also water the fern"), store: Self.asked())
        defer { mounted.close() }
        #expect(await Self.ready(mounted))
        mounted.type("only a few")
        mounted.screen.isAskAway = true
        mounted.screen.synchronizeMode()
        #expect(await mounted.shows("Also water the fern"))
        mounted.screen.isAskAway = false
        mounted.screen.synchronizeMode()
        #expect(await mounted.shows("only a few"))
    }

    @Test("Dictation ends with its question: its words stay there, and nothing it hears later goes elsewhere", arguments: ["ask.page.1", "ask.decline"])
    func dictationEndsWithItsQuestion(_ control: String) async throws {
        let savedEngine = AppPreferences.Voice.engineSelection
        AppPreferences.Voice.setEngineSelection(.init(mode: .onDevice))
        defer { AppPreferences.Voice.setEngineSelection(savedEngine) }
        let session = MockVoiceSession()
        let provider = MockVoiceProvider(id: .appleClassicDictation, engine: .classicDictation)
        provider.makeSessionHandler = { _, _ in session }
        let voice = VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [provider]), systemAccess: MockVoiceInputSystemAccess()
        )
        let draft = ChatComposerDraftController(initialText: "Also water the fern")
        let mounted = Self.mount(draft: draft, store: Self.asked(), voice: voice)
        defer { mounted.close() }
        #expect(await Self.ready(mounted))
        mounted.bar.handleMicTap()
        #expect(await waitForMainActorCondition { voice.isRecording })
        session.yieldEvent(.replaceFinalTranscript("only leeks", committedText: "only leeks", activeText: ""))
        #expect(await mounted.shows("only leeks"))

        try mounted.tap(control)
        #expect(await waitForMainActorCondition { !voice.isRecording && !voice.isProcessing })
        #expect(session.cancelCallCount == 1)
        if control == "ask.decline" {
            #expect(await mounted.shows("Also water the fern"))
            #expect(draft.messageText == "Also water the fern")
        } else {
            #expect(await mounted.shows(""))
            try mounted.tap("ask.page.0")
            #expect(await mounted.shows("only leeks"))
        }
    }
}
