import Foundation

/// The `composer-suggestions` plugin's turn side-call contract, read from its
/// `composer-suggestions-contract.json` that the app bundles: the instructions, the prompt built
/// from a turn, and reading the reply. Mirrors `server/plugins/composer-suggestions/core.ts`;
/// `DeviceHostLocalAssistTests` checks it against the JSON's fixtures.
struct ComposerSuggestionContract: Decodable, Sendable {
    let instructions: String
    /// The end of the user's last message the side call sees, in characters.
    let maxUserChars: Int
    /// The end of the assistant's reply the side call sees, in characters.
    let maxReplyChars: Int

    private static let minWords = 2
    private static let maxWords = 12
    /// `COMPOSER_SUGGESTION_MAX_CHARS` and `COMPOSER_SUGGESTIONS_MAX` of `server/src/durable-ui.ts`.
    private static let maxChars = 100
    private static let maxSuggestions = 3
    private static let maximumResponseTokens = 160

    static let bundled: ComposerSuggestionContract = LocalAssistContractFile.load("composer-suggestions-contract")

    func request(for turn: ComposerSuggestionTurn) -> LocalAssistRequest {
        LocalAssistRequest(
            instructions: instructions,
            prompt: prompt(for: turn),
            maximumResponseTokens: Self.maximumResponseTokens
        )
    }

    /// The side call's user message: the turn, trimmed to its ends, as data to read.
    func prompt(for turn: ComposerSuggestionTurn) -> String {
        """
        <last_user_message>
        \(Self.tail(turn.user, max: maxUserChars))
        </last_user_message>

        <assistant_reply>
        \(Self.tail(turn.reply, max: maxReplyChars))
        </assistant_reply>
        """
    }

    /// The last `max` characters (code points) of `text`, marked when cut.
    private static func tail(_ text: String, max: Int) -> String {
        let scalars = text.unicodeScalars
        guard scalars.count > max else { return text }
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: scalars.suffix(max))
        return "…" + String(kept)
    }

    /// The side call's reply as suggestions: one per line, without list marks or wrapping quotes;
    /// `NONE`, repeats, and lines outside 2 to 12 words or over 100 characters dropped; at most 3.
    static func parse(_ raw: String) -> [String] {
        var suggestions: [String] = []
        var seen: Set<String> = []
        for line in raw.split(whereSeparator: \.isNewline) {
            let text = line
                .trimmingCharacters(in: .whitespaces)
                .replacing(/^(?:[-*•]|\d+[.)])\s+/, with: "")
                .replacing(/^["'`\u{201C}\u{2018}]+|["'`\u{201D}\u{2019}]+$/, with: "")
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            guard !text.isEmpty, text.wholeMatch(of: /none\.?/.ignoresCase()) == nil else { continue }
            let words = wordCount(text)
            guard words >= minWords, words <= maxWords, text.unicodeScalars.count <= maxChars else { continue }
            guard seen.insert(text.lowercased()).inserted else { continue }
            suggestions.append(text)
            if suggestions.count == maxSuggestions { break }
        }
        return suggestions
    }

    /// Words in any script: a Chinese line has no spaces.
    private static func wordCount(_ text: String) -> Int {
        var count = 0
        text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, _ in
            count += 1
        }
        return count
    }
}

/// What one finished turn gives the suggestion side call.
struct ComposerSuggestionTurn: Equatable, Sendable {
    /// The person's last message.
    var user: String
    /// The assistant's final reply text.
    var reply: String

    /// The turn that ended the conversation, or nil when it gets no suggestions: the conversation
    /// ends on a tool round rather than a reply, the reply failed, was aborted or has no text, or
    /// the tool round right before the reply asked the person something through `ask`. Mirrors
    /// `readTurn` of the plugin's `core.ts`.
    static func read(_ entries: [ConversationEntryView]) -> ComposerSuggestionTurn? {
        guard let answerEntry = entries.last,
              let answer = message(in: answerEntry, role: "assistant"),
              !hasToolCall(answer) else { return nil }
        let stopReason = answer["stopReason"]?.stringValue
        guard stopReason != "error", stopReason != "aborted" else { return nil }
        let reply = text(of: answer["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.isEmpty else { return nil }

        var user: [String: JSONValue]?
        var lastRound: [String: JSONValue]?
        for entry in entries.dropLast().reversed() where entry.kind != "pi.compaction" {
            if let found = message(in: entry, role: "user") {
                user = found
                break
            }
            if lastRound == nil { lastRound = message(in: entry, role: "assistant") }
        }
        if let lastRound, hasToolCall(lastRound, named: "ask") { return nil }
        return ComposerSuggestionTurn(
            user: text(of: user?["content"], separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines),
            reply: reply
        )
    }

    private static func message(in entry: ConversationEntryView, role: String) -> [String: JSONValue]? {
        entry.model?.lazy.compactMap(\.objectValue).first { $0["role"]?.stringValue == role }
    }

    private static func hasToolCall(_ message: [String: JSONValue], named name: String? = nil) -> Bool {
        (message["content"]?.arrayValue ?? []).contains { part in
            guard let part = part.objectValue, part["type"]?.stringValue == "toolCall" else { return false }
            return name == nil || part["name"]?.stringValue == name
        }
    }

    private static func text(of content: JSONValue?, separator: String = "") -> String {
        switch content {
        case .string(let text):
            return text
        case .array(let parts):
            return parts.compactMap { part -> String? in
                guard let part = part.objectValue, part["type"]?.stringValue == "text" else { return nil }
                return part["text"]?.stringValue
            }.joined(separator: separator)
        default:
            return ""
        }
    }
}
