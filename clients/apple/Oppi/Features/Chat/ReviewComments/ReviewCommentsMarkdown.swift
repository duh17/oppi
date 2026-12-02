import Foundation

/// Staged review comments as one Markdown block, in the layout the server gives a model
/// (`renderPromptContext` in `server/src/prompt-context.ts`) under a `## Review comments`
/// heading. The app's one renderer of that block: the chat folds it into the message for a
/// server that takes no context items (`ReviewCommentsTextFallback`), and the terminal pastes
/// it into the program in front.
enum ReviewCommentsMarkdown {
    static func block(_ items: [PromptContextItem]) -> String {
        var lines = ["## Review comments", "", "Please address these review comments.", ""]
        for (index, item) in items.enumerated() {
            let note = item.note.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            lines += ["### \(note == nil ? "Reference" : "Comment") \(index + 1)", "", "**Where:** \(place(item))"]
            if let url = item.url, item.path != nil || item.label != nil {
                lines.append("**URL:** \(url)")
            }
            if let quote = item.quote, !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // A fence longer than any backtick run in the quote, so the quote cannot close it.
                let fence = String(repeating: "`", count: max(3, longestBacktickRun(in: quote) + 1))
                let language = item.language ?? item.path.map { ($0 as NSString).pathExtension } ?? ""
                lines += ["", "**Selected text:**", "", fence + language, quote, fence]
            }
            if let anchor = item.anchor, !anchor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines += ["", anchor]
            }
            if let note {
                lines += ["", "**Comment:**", ""]
                // Every line break, CR included, starts a quoted line: none can escape the quote.
                lines += note.replacingOccurrences(of: "\r\n", with: "\n")
                    .split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" })
                    .map { $0.isEmpty ? ">" : "> \($0)" }
            }
            if index < items.count - 1 { lines.append("") }
        }
        return lines.joined(separator: "\n")
    }

    private static func place(_ item: PromptContextItem) -> String {
        let source = switch item.source {
        case .gitDiff: "git diff"
        case .file: "file"
        case .timelineText: "timeline text"
        case .toolOutput: "tool output"
        case .terminalOutput: "terminal output"
        case .image: "image"
        case .unknown: "unknown source"
        }
        guard let path = item.path else {
            if let label = item.label { return "\(label) (\(source))" }
            return item.url.map { "\($0) (\(source))" } ?? source
        }
        var title = "`\(path)`"
        if let start = item.startLine {
            title += item.endLine.map { $0 == start ? ":\(start)" : ":\(start)-\($0)" } ?? ":\(start)"
        }
        if let start = item.startPage {
            title += item.endPage.map { $0 == start ? " page \(start)" : " pages \(start)–\($0)" } ?? " page \(start)"
        }
        return title + (item.side.map { " (\($0), \(source))" } ?? " (\(source))")
    }

    private static func longestBacktickRun(in text: String) -> Int {
        var longest = 0
        var current = 0
        for character in text {
            current = character == "`" ? current + 1 : 0
            longest = max(longest, current)
        }
        return longest
    }
}
