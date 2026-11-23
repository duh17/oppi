import Foundation

/// How composer answers are converted back to Pi extension UI response payloads.
enum AskResponseEncoding: Equatable, Sendable {
    case ask
    case extensionSelect
    case extensionConfirm
    case extensionInput
}

/// A structured question request from the `ask` extension.
///
/// Agents use `ask` to pose clarifying questions with predefined options.
/// The iOS client renders these as an inline card in the chat input capsule.
struct AskRequest: Identifiable, Sendable, Equatable, Decodable {
    let id: String
    let sessionId: String
    let questions: [AskQuestion]
    let allowCustom: Bool
    let timeout: Int? // ms
    let workspaceId: String?
    let customPlaceholder: String?
    let responseEncoding: AskResponseEncoding

    init(
        id: String,
        sessionId: String,
        questions: [AskQuestion],
        allowCustom: Bool,
        timeout: Int?,
        workspaceId: String? = nil,
        customPlaceholder: String? = nil,
        responseEncoding: AskResponseEncoding = .ask
    ) {
        self.id = id
        self.sessionId = sessionId
        self.questions = questions
        self.allowCustom = allowCustom
        self.timeout = timeout
        self.workspaceId = workspaceId
        self.customPlaceholder = customPlaceholder
        self.responseEncoding = responseEncoding
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        questions = try c.decode([AskQuestion].self, forKey: .questions)
        allowCustom = try c.decodeIfPresent(Bool.self, forKey: .allowCustom) ?? true
        timeout = try c.decodeIfPresent(Int.self, forKey: .timeout)
        workspaceId = try c.decodeIfPresent(String.self, forKey: .workspaceId)
        customPlaceholder = try c.decodeIfPresent(String.self, forKey: .customPlaceholder)
        responseEncoding = .ask
    }

    private enum CodingKeys: String, CodingKey {
        case id, sessionId, questions, allowCustom, timeout, workspaceId, customPlaceholder
    }
}

/// A single question within an ask request.
struct AskQuestion: Identifiable, Sendable, Equatable, Decodable {
    let id: String
    /// The full question text, title included.
    let question: String
    /// Markdown on what the question is about, shown under it. Optional on the
    /// wire; an app that predates it ignores the key.
    let context: String?
    let options: [AskOption]
    let multiSelect: Bool
    /// A heading the sender wrote apart from the rest of `question` (an
    /// extension request's title). Local to the app: it is not on the wire, so a
    /// decoded question has none. When set, `question` starts with it verbatim.
    let title: String?

    init(
        id: String,
        question: String,
        options: [AskOption],
        multiSelect: Bool,
        title: String? = nil,
        context: String? = nil
    ) {
        self.id = id
        self.question = question
        self.context = context
        self.options = options
        self.multiSelect = multiSelect
        self.title = title
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        question = try c.decode(String.self, forKey: .question)
        context = try c.decodeIfPresent(String.self, forKey: .context)
        options = try c.decode([AskOption].self, forKey: .options)
        multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
        title = nil
    }

    private enum CodingKeys: String, CodingKey {
        case id, question, context, options, multiSelect
    }

    /// The context note when it has text.
    var contextMarkdown: String? {
        AskOption.nonBlank(context)
    }
}

/// A selectable option within an ask question.
struct AskOption: Sendable, Equatable, Decodable {
    let value: String
    let label: String
    let description: String?
    /// A Markdown page that explains the option (screenshots, mockup links,
    /// diffs). Optional on the wire; an app that predates it ignores the key.
    let detail: String?

    init(value: String, label: String, description: String? = nil, detail: String? = nil) {
        self.value = value
        self.label = label
        self.description = description
        self.detail = detail
    }

    /// The detail page when it has text; the card opens it on tap.
    var detailMarkdown: String? {
        Self.nonBlank(detail)
    }

    static func nonBlank(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
