import UIKit

/// What the composer's primary button does: send, ignore the Ask, or stop.
enum ComposerPrimaryActionKind: Equatable {
    case send
    case ignoreAsk
    case stop
}

/// Owns inline-ask paging, draft answers, whether the card is folded to its bar,
/// and the submitted-request mark that keeps the composer empty after
/// submit/ignore until a different ask arrives.
///
/// A class: a request that settles calls back while this changes, and what it calls reads it.
/// A struct in the bar would trap there.
@MainActor
final class AskComposerClearingState {
    var currentPage = 0
    var draftAnswers: [String: AskAnswer] = [:]
    /// The card is folded to its one-line bar. A view choice, never an answer:
    /// it lives and dies with the pending ask, so a new ask arrives expanded.
    var isCollapsed = false
    /// The request the field was given to. Nil while the field holds the message draft.
    var fieldRequestID: String?
    var textRevision: UInt64 = 0
    let submission = AskResponseSubmission()
    var submittedRequestID: String? { submission.submittedRequestID }

    init(currentPage: Int = 0, draftAnswers: [String: AskAnswer] = [:]) {
        self.currentPage = currentPage
        self.draftAnswers = draftAnswers
    }

    /// Ask request id changed. Its page, answers and fold are those it was left with, if any
    /// (`AskDraft`). Keep the submitted mark unless a *different* ask id arrived. Clearing the pending
    /// request after a successful send must not drop the mark.
    func applyRequestIDChange(_ incomingRequestID: String?, draft: AskDraft? = nil) {
        currentPage = draft?.page ?? 0
        draftAnswers = draft?.answers ?? [:]
        isCollapsed = draft?.isCollapsed ?? false
        fieldRequestID = nil
        submission.applyRequestIDChange(incomingRequestID)
    }
}

/// The composer bar's decisions: what shows, what the field says, what the
/// primary button does, and how an inline Ask's answers advance. Pure values,
/// so `ComposerBarController` and its tests share them.
@MainActor
enum ComposerPolicy {
    /// A call's transcript left the field because the server sent it as the user's message:
    /// it cleared in the same update that brought a new sent turn. A transcript that only
    /// cleared (a cough's "…", the call ending) did not go to the timeline.
    static func liftsSentCallTranscript(
        previousTranscript: String?,
        transcript: String?,
        previousSentTurnID: String?,
        sentTurnID: String?
    ) -> Bool {
        previousTranscript != nil && transcript == nil
            && sentTurnID != nil && sentTurnID != previousSentTurnID
    }

    static func composerTextTrailingPadding(showsExpandButton: Bool) -> CGFloat {
        showsExpandButton ? 10 : 0
    }

    static func shouldShowExpandButton(
        allowsExpansion: Bool,
        visualLineCount: Int,
        threshold: Int,
        maxLines: Int
    ) -> Bool {
        allowsExpansion && visualLineCount >= min(threshold, maxLines)
    }

    static func inlineTextMaxLines(
        hasAskRequest: Bool,
        hasAttachments: Bool,
        hasRepoPointers: Bool
    ) -> Int {
        if hasAskRequest || hasAttachments || hasRepoPointers {
            return ComposerInputMetrics.inlineMaxLinesWithAttachments
        }
        return ComposerInputMetrics.inlineMaxLines
    }

    static func canSubmitMessage(
        allowsEmptySubmit: Bool,
        text: String,
        hasImages: Bool,
        hasFiles: Bool,
        hasReviewComments: Bool
    ) -> Bool {
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return allowsEmptySubmit || hasText || hasImages || hasFiles || hasReviewComments
    }

    static func allowKeyboardRestoreOnTap(voiceState _: VoiceInputManager.State) -> Bool {
        true
    }

    static func shouldShowComposerActionRow(
        alwaysShowActionRow: Bool,
        isBusy _: Bool,
        isInputFocused: Bool,
        isKeyboardSuppressed _: Bool,
        hasAttachments: Bool,
        hasRepoPointers: Bool
    ) -> Bool {
        alwaysShowActionRow
            || isInputFocused
            || hasAttachments
            || hasRepoPointers
    }

    static func suppressKeyboardAfterSend(
        voiceState: VoiceInputManager.State,
        wasSuppressed: Bool
    ) -> Bool {
        switch voiceState {
        case .recording, .preparingModel:
            return wasSuppressed
        case .idle, .processing, .error:
            return wasSuppressed
        }
    }

    /// The empty draft's placeholder. While this composer's dictation is starting or
    /// listening it says so, without an ellipsis that reads as words being typed.
    static func composerPlaceholder(
        askRequest: AskRequest?,
        askQuestion: AskQuestion? = nil,
        askPicks: Set<String> = [],
        isAskFolded: Bool = false,
        pendingReviewCommentCount: Int,
        isBusy: Bool,
        busyStreamingBehavior: StreamingBehavior,
        busyWords: BusySendWords = .followUp,
        isListening: Bool = false
    ) -> String {
        if isListening { return "Listening" }
        if pendingReviewCommentCount > 0 {
            return "Send \(pendingReviewCommentCount) review \(pendingReviewCommentCount == 1 ? "comment" : "comments")…"
        }
        if let askRequest {
            let question = askQuestion ?? askRequest.questions.first
            guard askRequest.allowCustom else {
                return question?.multiSelect == true ? "Select options…" : "Choose an option…"
            }
            if let remark = askRemarkTitle(question: question, picks: askPicks) {
                return "Add a remark to \(remark)…"
            }
            if let placeholder = AskOption.nonBlank(askRequest.customPlaceholder) { return placeholder }
            if isAskFolded { return "Answer…" }
            return question?.options.isEmpty == false ? "Or type an answer…" : "Type an answer…"
        }
        guard isBusy else { return "Message…" }
        return busyWords.placeholder(busyStreamingBehavior)
    }

    /// What typed words are a remark to: the pick by name, or how many there are. Nil without
    /// a pick, where they are the answer.
    static func askRemarkTitle(question: AskQuestion?, picks: Set<String>) -> String? {
        let labels = question?.options.filter { picks.contains($0.value) }.map(\.label) ?? []
        return labels.count > 1 ? "these \(labels.count)" : labels.first
    }

    static func primaryActionKind(
        isBusy: Bool,
        canSend: Bool,
        isSending: Bool,
        hasAskRequest: Bool
    ) -> ComposerPrimaryActionKind {
        if canSend || isSending {
            return .send
        }
        guard isBusy else { return .send }
        return hasAskRequest ? .ignoreAsk : .stop
    }

    static func showsBusyModeSelector(isBusy: Bool, hasAskRequest: Bool) -> Bool {
        isBusy && !hasAskRequest
    }

    static func shouldSubmitAskResponseImmediately(request: AskRequest?, currentPage: Int) -> Bool {
        guard let request else { return false }
        guard request.questions.count > 1 else { return true }
        return currentPage >= request.questions.count - 1
    }

    static func customAskText(answers: [String: AskAnswer], questionID: String?) -> String {
        questionID.flatMap { answers[$0]?.words } ?? ""
    }

    static func composerTextForActiveAskQuestion(
        request: AskRequest?,
        activeQuestionID: String?,
        draftAnswers: [String: AskAnswer],
        keepComposerClearedForSubmittedRequestID: String?
    ) -> String? {
        if let submittedRequestID = keepComposerClearedForSubmittedRequestID {
            if request == nil {
                return nil
            }
            if request?.id == submittedRequestID {
                return ""
            }
        }
        guard let request else { return nil }
        guard request.allowCustom else { return "" }
        return customAskText(answers: draftAnswers, questionID: activeQuestionID)
    }

    struct AskComposerSendTransition: Equatable {
        let nextPage: Int
        let answers: [String: AskAnswer]
        let nextComposerText: String
        let shouldSubmit: Bool
    }

    /// What Send does with `answers`: goes on to the next question, or submits on the last. Nil
    /// while the shown question has none.
    static func askComposerSendTransition(
        request: AskRequest?,
        currentPage: Int,
        answers: [String: AskAnswer]
    ) -> AskComposerSendTransition? {
        guard let request,
              request.questions.indices.contains(currentPage),
              answers[request.questions[currentPage].id] != nil else {
            return nil
        }

        if shouldSubmitAskResponseImmediately(request: request, currentPage: currentPage) {
            return AskComposerSendTransition(
                nextPage: currentPage,
                answers: answers,
                nextComposerText: "",
                shouldSubmit: true
            )
        }

        let nextPage = min(currentPage + 1, request.questions.count - 1)
        let nextQuestionID = request.questions[nextPage].id
        return AskComposerSendTransition(
            nextPage: nextPage,
            answers: answers,
            nextComposerText: customAskText(answers: answers, questionID: nextQuestionID),
            shouldSubmit: false
        )
    }
}
