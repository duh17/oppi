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
    /// The address a `confirm` asks the person to open, when the request carries one.
    let link: AskLink?
    /// The server keeps its project private: no notification says its words.
    let isPrivate: Bool

    init(
        id: String,
        sessionId: String,
        questions: [AskQuestion],
        allowCustom: Bool,
        timeout: Int?,
        workspaceId: String? = nil,
        customPlaceholder: String? = nil,
        responseEncoding: AskResponseEncoding = .ask,
        link: AskLink? = nil,
        isPrivate: Bool = false
    ) {
        self.id = id
        self.sessionId = sessionId
        self.questions = questions
        self.allowCustom = allowCustom
        self.timeout = timeout
        self.workspaceId = workspaceId
        self.customPlaceholder = customPlaceholder
        self.responseEncoding = responseEncoding
        self.link = link
        self.isPrivate = isPrivate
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
        // Built from an extension request rather than decoded: the wire carries no link.
        link = nil
        isPrivate = try c.decodeIfPresent(Bool.self, forKey: .isPrivate) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case id, sessionId, questions, allowCustom, timeout, workspaceId, customPlaceholder, isPrivate
    }
}

/// The address a `confirm` asks the person to open: an MCP server's URL-mode question.
///
/// The card names the host, shows the whole address, and warns when the host is written in a way
/// that can pass for another site (Punycode, or characters outside ASCII). Nothing here fetches
/// the address; the app opens it in a browser it cannot read, and only after a tap.
struct AskLink: Sendable, Equatable {
    let url: URL
    /// The address as it was sent, shown whole for the person to read.
    let address: String
    /// The host on its own, which is the part that decides where this goes.
    let host: String
    /// Why the host deserves a second look, when it does.
    let warning: String?

    init?(raw: String) {
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty,
              let url = URL(string: address),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host(), !host.isEmpty
        else { return nil }
        self.url = url
        self.address = address
        self.host = host
        self.warning = Self.lookAlike(host)
    }

    /// A host that can pass for another: a Punycode label, or anything outside ASCII.
    private static func lookAlike(_ host: String) -> String? {
        let punycode = host
            .lowercased()
            .split(separator: ".")
            .contains { $0.hasPrefix("xn--") }
        if punycode {
            return "This address uses Punycode, which can disguise a different site."
        }
        if !host.allSatisfy(\.isASCII) {
            return "This address has characters outside plain ASCII, which can look like another site."
        }
        return nil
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
    /// When it was asked; nil where the sender does not say.
    let askedAt: Date?

    init(
        id: String,
        question: String,
        options: [AskOption],
        multiSelect: Bool,
        title: String? = nil,
        context: String? = nil,
        askedAt: Date? = nil
    ) {
        self.id = id
        self.question = question
        self.context = context
        self.options = options
        self.multiSelect = multiSelect
        self.title = title
        self.askedAt = askedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        question = try c.decode(String.self, forKey: .question)
        context = try c.decodeIfPresent(String.self, forKey: .context)
        options = try c.decode([AskOption].self, forKey: .options)
        multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
        title = nil
        askedAt = try c.decodeIfPresent(Double.self, forKey: .at).map { Date(timeIntervalSince1970: $0 / 1000) }
    }

    private enum CodingKeys: String, CodingKey {
        case id, question, context, options, multiSelect, at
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
    /// The sender would take this one.
    let recommended: Bool
    /// What the option stands for: a picture or clip on the card, any other file as a row.
    let file: ArtifactFile?
    /// Why to take it, without what `recommended` and `file` say. A sender of those may
    /// say all three in `description` too, for an app that reads neither.
    let why: String?

    init(
        value: String,
        label: String,
        description: String? = nil,
        detail: String? = nil,
        recommended: Bool = false,
        file: ArtifactFile? = nil,
        why: String? = nil
    ) {
        self.value = value
        self.label = label
        self.description = description
        self.detail = detail
        self.recommended = recommended
        self.file = file
        self.why = why
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        value = try c.decode(String.self, forKey: .value)
        label = try c.decode(String.self, forKey: .label)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        recommended = try c.decodeIfPresent(Bool.self, forKey: .recommended) ?? false
        file = try c.decodeIfPresent(ArtifactFile.self, forKey: .file)
        why = try c.decodeIfPresent(String.self, forKey: .why)
    }

    private enum CodingKeys: String, CodingKey {
        case value, label, description, detail, recommended, file, why
    }

    /// The line under the label.
    var reason: String? {
        Self.nonBlank(why ?? description)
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
