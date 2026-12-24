import Foundation

/// An answer for a single question in an ask request.
enum AskAnswer: Equatable, Sendable {
    case single(String)
    case multi(Set<String>)
    case custom(String)
    /// Picks with the person's words beside them.
    case remarked(Set<String>, remark: String)

    /// The answer that `picks` and `words` make together; nil for neither.
    init?(picks: Set<String>, words: String?, multiSelect: Bool) {
        let words = AskOption.nonBlank(words) == nil ? nil : words
        switch (picks.first, words) {
        case (nil, nil): return nil
        case (nil, let words?): self = .custom(words)
        case (let pick?, nil): self = multiSelect ? .multi(picks) : .single(pick)
        case (_?, let words?): self = .remarked(picks, remark: words)
        }
    }

    /// The values picked.
    var picks: Set<String> {
        switch self {
        case .single(let value): [value]
        case .multi(let values), .remarked(let values, _): values
        case .custom: []
        }
    }

    /// The person's words: an answer of their own, or a remark beside the picks.
    var words: String? {
        switch self {
        case .single, .multi: nil
        case .custom(let words), .remarked(_, let words): words
        }
    }
}

/// Encodes collected answers into the wire format for `extension_ui_response`.
///
/// `AskResponseEncoding` decides how that JSON
/// (or a raw confirm/select/input value) is wrapped in `ClientMessage`.
///
/// - Single-select: `{"questionId": "value"}`
/// - Multi-select: `{"questionId": ["a", "b"]}`
/// - Custom text: `{"questionId": "free text"}`
/// - Picks with a remark: `{"questionId": {"picked": ["a"], "remark": "words"}}` for a server that
///   takes one (`capabilities.askAnswers`); any other gets both as custom text, the picks by label
/// - Ignored questions: omitted from map
enum AskResponseEncoder {
    /// Encode answers to a JSON string. Questions without answers are omitted.
    static func encode(
        _ answers: [String: AskAnswer],
        questions: [AskQuestion] = [],
        takesRemarks: Bool = false
    ) -> String {
        var result: [String: Any] = [:]
        for (key, answer) in answers {
            switch answer {
            case .single(let value):
                result[key] = value
            case .multi(let values):
                result[key] = Array(values).sorted()
            case .custom(let text):
                result[key] = text.trimmingCharacters(in: .whitespacesAndNewlines)
            case .remarked(let values, let remark):
                let remark = remark.trimmingCharacters(in: .whitespacesAndNewlines)
                if takesRemarks {
                    result[key] = ["picked": values.sorted(), "remark": remark]
                } else {
                    result[key] = "\(labels(of: values, in: questions.first { $0.id == key })) (\u{201C}\(remark)\u{201D})"
                }
            }
        }

        guard let data = try? JSONSerialization.data(
            withJSONObject: result,
            options: [.sortedKeys]
        ) else {
            return "{}"
        }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    private static func labels(of values: Set<String>, in question: AskQuestion?) -> String {
        let labels = question?.options.filter { values.contains($0.value) }.map(\.label) ?? values.sorted()
        return labels.joined(separator: ", ")
    }

    /// Build answer map from raw answers dict.
    /// Returns nil values for questions that were not answered (ignored).
    static func answerMap(
        answers: [String: AskAnswer],
        questions: [AskQuestion]
    ) -> [(question: AskQuestion, answer: AskAnswer?)] {
        questions.map { q in
            (question: q, answer: answers[q.id])
        }
    }
}
