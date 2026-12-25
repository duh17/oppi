import Foundation

/// What a message's words say of the things sent with it: `@Title` for each, as its server keeps it (`ThingBlock` in
/// `protocol.ts`).
enum ThingMentions {
    /// The message as its server keeps it: the app sends things beside the words, and the names go after them.
    static func kept(_ words: String, with things: [ThingCard]) -> String {
        ([words] + things.map { "@\($0.title)" }).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The message without the names after it, which are cards below. Names that end a sentence stay, and so do words that
    /// name only some of the things: they were typed around them.
    static func withoutNamesAfter(_ text: String, of things: [ThingCard]) -> String {
        guard !things.isEmpty else { return text }
        let headers = [
            UserMessageTextProjection.attachedFilesHeader, UserMessageTextProjection.referenceBlockHeader,
            UserMessageTextProjection.selectedCommitHeader,
        ]
        guard let range = text.range(of: kept("", with: things), options: .backwards),
              range.lowerBound == text.startIndex || text[text.index(before: range.lowerBound)].isWhitespace else { return text }
        let words = text[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        if let last = words.last, !".!?\u{2026}\u{3002}\u{FF01}\u{FF1F}".contains(last) { return text }
        let rest = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.isEmpty { return words }
        guard headers.contains(where: rest.hasPrefix) else { return text }
        return words.isEmpty ? rest : "\(words)\n\n\(rest)"
    }

    /// `text` with `word` in place of each title of `hidden` that stands as a mention. The same words without their `@`
    /// were typed, and stay.
    static func hiding(_ hidden: Set<String>, of things: [ThingCard], in text: String, as word: String) -> String {
        guard !hidden.isEmpty else { return text }
        // The longest first: "@Garden plan" begins with "@Garden".
        let titles = things.map(\.title).filter { !$0.isEmpty }.sorted { $0.count > $1.count }
        var shown = "", rest = text[...]
        while let at = rest.firstIndex(of: "@") {
            shown += rest[...at]
            rest = rest[at...].dropFirst()
            guard let title = titles.first(where: { rest.hasPrefix($0) }) else { continue }
            shown += hidden.contains(title) ? word : title
            rest = rest.dropFirst(title.count)
        }
        return shown + rest
    }
}
