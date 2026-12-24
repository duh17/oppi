import Foundation

/// Rules the composer's card and the expanded Ask sheet share.
@MainActor
enum AskCardShared {
    static func selectionModeHint(for question: AskQuestion) -> String? {
        question.multiSelect ? "Pick any number" : nil
    }

    enum TapOutcome: Equatable {
        /// The tap marked or unmarked an answer.
        case marked
        /// The tap is the question's answer: the caller sends it, or goes on to the next question.
        case answered
    }

    /// What a tap on `option` does to `answers`. It never touches typed words: beside a pick
    /// they are its remark. A second tap clears a pick that waits for Send; one that answers or
    /// goes on does so again. `clears`: false for Choose in the large view, which only picks.
    static func handleOptionTap(
        _ option: AskOption,
        question: AskQuestion,
        in request: AskRequest,
        clears: Bool = true,
        answers: inout [String: AskAnswer]
    ) -> TapOutcome {
        AppHaptics.selectionChanged()
        let answer = answers[question.id]
        let isTap = AskAnswerStyle.of(question, in: request, answer: answer) == .tap
        // One plain pick of several questions leaves nothing more to say there.
        let goesOn = request.questions.count > 1 && !question.multiSelect
            && answer?.words == nil && !question.options.contains { $0.file != nil }
        var picks = answer?.picks ?? []
        if question.multiSelect {
            picks.formSymmetricDifference([option.value])
        } else {
            picks = clears && picks.contains(option.value) && !isTap && !goesOn ? [] : [option.value]
        }
        answers[question.id] = AskAnswer(picks: picks, words: answer?.words, multiSelect: question.multiSelect)
        return isTap || goesOn ? .answered : .marked
    }
}
