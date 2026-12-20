import Foundation
import Testing
@testable import Oppi

@Suite("Composer suggestions")
@MainActor
struct ComposerSuggestionsTests {
    private static func makeAsk(
        id: String = "ask-1",
        allowCustom: Bool = true,
        questionCount: Int = 1
    ) -> AskRequest {
        let questions = (0..<questionCount).map { index in
            AskQuestion(
                id: index == 0 ? "db" : "q-\(index + 1)",
                question: index == 0 ? "Which database should we use?" : "Follow-up question \(index + 1)?",
                options: [AskOption(value: "pg", label: "Use PostgreSQL")],
                multiSelect: false
            )
        }
        return AskRequest(
            id: id,
            sessionId: "sess-1",
            questions: questions,
            allowCustom: allowCustom,
            timeout: nil
        )
    }

    @Test func turnScopedSuggestionsShowOnlyWhenIdleEmptyAndInMessageMode() {
        let turn = ComposerSuggestions(items: ["Run the tests", "Show me the diff"], requestId: nil)

        #expect(ChatViewController.resolvedComposerSuggestions(
            turn,
            isReadOnly: false,
            isBusy: false,
            composerMode: .message,
            activeAskRequest: nil,
            hasPendingExtensionDialog: false,
            draftTextIsEmpty: true,
            hasPendingAttachments: false,
            hasRepoPointers: false,
            isSubmissionInFlight: false
        ) == ["Run the tests", "Show me the diff"])

        // Hidden while busy, with an ask up, with draft text, attachments, pointers, dialog, or stopped.
        #expect(ChatViewController.resolvedComposerSuggestions(
            turn, isReadOnly: false, isBusy: true, composerMode: .message,
            activeAskRequest: nil, hasPendingExtensionDialog: false,
            draftTextIsEmpty: true, hasPendingAttachments: false, hasRepoPointers: false,
            isSubmissionInFlight: false
        ).isEmpty)
        #expect(ChatViewController.resolvedComposerSuggestions(
            turn, isReadOnly: false, isBusy: false, composerMode: .ask,
            activeAskRequest: Self.makeAsk(), hasPendingExtensionDialog: false,
            draftTextIsEmpty: true, hasPendingAttachments: false, hasRepoPointers: false,
            isSubmissionInFlight: false
        ).isEmpty)
        #expect(ChatViewController.resolvedComposerSuggestions(
            turn, isReadOnly: false, isBusy: false, composerMode: .message,
            activeAskRequest: nil, hasPendingExtensionDialog: false,
            draftTextIsEmpty: false, hasPendingAttachments: false, hasRepoPointers: false,
            isSubmissionInFlight: false
        ).isEmpty)
        #expect(ChatViewController.resolvedComposerSuggestions(
            turn, isReadOnly: false, isBusy: false, composerMode: .message,
            activeAskRequest: nil, hasPendingExtensionDialog: false,
            draftTextIsEmpty: true, hasPendingAttachments: true, hasRepoPointers: false,
            isSubmissionInFlight: false
        ).isEmpty)
        #expect(ChatViewController.resolvedComposerSuggestions(
            turn, isReadOnly: false, isBusy: false, composerMode: .message,
            activeAskRequest: nil, hasPendingExtensionDialog: true,
            draftTextIsEmpty: true, hasPendingAttachments: false, hasRepoPointers: false,
            isSubmissionInFlight: false
        ).isEmpty)
    }

    @Test func requestScopedSuggestionsShowWhileMatchingCustomAskIsUpAndComposerEmpty() {
        let askSuggestions = ComposerSuggestions(
            items: ["Use SQLite for local dev", "Skip this step"],
            requestId: "ask-1"
        )
        let matchingAsk = Self.makeAsk(id: "ask-1", allowCustom: true)

        // Turn is busy while the ask is pending, and saved message attachments do not block ask drafts.
        #expect(ChatViewController.resolvedComposerSuggestions(
            askSuggestions,
            isReadOnly: false,
            isBusy: true,
            composerMode: .ask,
            activeAskRequest: matchingAsk,
            hasPendingExtensionDialog: false,
            draftTextIsEmpty: true,
            hasPendingAttachments: true,
            hasRepoPointers: true,
            isSubmissionInFlight: false
        ) == ["Use SQLite for local dev", "Skip this step"])

        // Hidden when composer holds text (after tapping a chip or typing).
        #expect(ChatViewController.resolvedComposerSuggestions(
            askSuggestions,
            isReadOnly: false, isBusy: true, composerMode: .ask,
            activeAskRequest: matchingAsk, hasPendingExtensionDialog: false,
            draftTextIsEmpty: false, hasPendingAttachments: false, hasRepoPointers: false,
            isSubmissionInFlight: false
        ).isEmpty)

        // Hidden for a different ask id, fixed-option ask, multi-question ask, no ask,
        // review comment mode, submission in flight (Send/Ignore pressed), or another dialog.
        #expect(ChatViewController.resolvedComposerSuggestions(
            askSuggestions,
            isReadOnly: false, isBusy: true, composerMode: .ask,
            activeAskRequest: Self.makeAsk(id: "ask-2", allowCustom: true),
            hasPendingExtensionDialog: false, draftTextIsEmpty: true,
            hasPendingAttachments: false, hasRepoPointers: false, isSubmissionInFlight: false
        ).isEmpty)
        #expect(ChatViewController.resolvedComposerSuggestions(
            askSuggestions,
            isReadOnly: false, isBusy: true, composerMode: .ask,
            activeAskRequest: Self.makeAsk(id: "ask-1", allowCustom: false),
            hasPendingExtensionDialog: false, draftTextIsEmpty: true,
            hasPendingAttachments: false, hasRepoPointers: false, isSubmissionInFlight: false
        ).isEmpty)
        #expect(ChatViewController.resolvedComposerSuggestions(
            askSuggestions,
            isReadOnly: false, isBusy: true, composerMode: .ask,
            activeAskRequest: Self.makeAsk(id: "ask-1", allowCustom: true, questionCount: 2),
            hasPendingExtensionDialog: false, draftTextIsEmpty: true,
            hasPendingAttachments: false, hasRepoPointers: false, isSubmissionInFlight: false
        ).isEmpty)
        #expect(ChatViewController.resolvedComposerSuggestions(
            askSuggestions,
            isReadOnly: false, isBusy: false, composerMode: .message,
            activeAskRequest: nil, hasPendingExtensionDialog: false,
            draftTextIsEmpty: true, hasPendingAttachments: false, hasRepoPointers: false,
            isSubmissionInFlight: false
        ).isEmpty)
        #expect(ChatViewController.resolvedComposerSuggestions(
            askSuggestions,
            isReadOnly: false, isBusy: true, composerMode: .reviewComment,
            activeAskRequest: matchingAsk, hasPendingExtensionDialog: false,
            draftTextIsEmpty: true, hasPendingAttachments: false, hasRepoPointers: false,
            isSubmissionInFlight: false
        ).isEmpty)
        #expect(ChatViewController.resolvedComposerSuggestions(
            askSuggestions,
            isReadOnly: false, isBusy: true, composerMode: .ask,
            activeAskRequest: matchingAsk, hasPendingExtensionDialog: true,
            draftTextIsEmpty: true, hasPendingAttachments: false, hasRepoPointers: false,
            isSubmissionInFlight: false
        ).isEmpty)
        #expect(ChatViewController.resolvedComposerSuggestions(
            askSuggestions,
            isReadOnly: false, isBusy: true, composerMode: .ask,
            activeAskRequest: matchingAsk, hasPendingExtensionDialog: false,
            draftTextIsEmpty: true, hasPendingAttachments: false, hasRepoPointers: false,
            isSubmissionInFlight: true
        ).isEmpty)
    }

    @Test func driverDecodesTurnAndRequestScopedSuggestionsWithSiblingField() {
        let driver = ConversationStreamDriver()
        let reducer = TimelineReducer()
        _ = driver.attachRequest(fresh: false)

        let turnSnapshot = ConversationStreamServerMessage.snapshot(.init(
            conversationId: 1,
            head: 0,
            hasOlder: false,
            entries: [],
            docs: [
                "oppi.extension-ui": .object([
                    "requests": .object([:]),
                    "notifications": .object([:]),
                    "suggestions": .array([.object(["text": .string("Run the tests")])]),
                ]),
            ]
        ))
        #expect(driver.receive(turnSnapshot, into: reducer, presentationPaused: false) == .applied)
        #expect(driver.composerSuggestions == ComposerSuggestions(items: ["Run the tests"], requestId: nil))

        let askUpdate = ConversationStreamServerMessage.update(.init(
            conversationId: 1,
            docs: [
                "oppi.extension-ui": [
                    .set([.key("suggestions")], .array([.object(["text": .string("Use SQLite")])])),
                    .set([.key("suggestionsRequest")], .string("ask-42")),
                ],
            ]
        ))
        #expect(driver.receive(askUpdate, into: reducer, presentationPaused: false) == .applied)
        #expect(driver.composerSuggestions == ComposerSuggestions(items: ["Use SQLite"], requestId: "ask-42"))

        let clearUpdate = ConversationStreamServerMessage.update(.init(
            conversationId: 1,
            docs: [
                "oppi.extension-ui": [
                    .delete([.key("suggestions")]),
                    .delete([.key("suggestionsRequest")]),
                ],
            ]
        ))
        #expect(driver.receive(clearUpdate, into: reducer, presentationPaused: false) == .applied)
        #expect(driver.composerSuggestions.isEmpty)
    }
}
