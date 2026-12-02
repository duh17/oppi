import Foundation

// TEMPORARY: delete this file and its one call in `ChatViewController.sendPrompt` in the next
// release, when servers without `capabilities.promptContext` no longer need support. Such a
// server drops context items, so the chat folds the staged comments into the message text as
// the app did before the server rendered them (`ReviewCommentsMarkdown`, which stays).
enum ReviewCommentsTextFallback {
    /// The text and context items a chat message sends: unchanged when the server takes context
    /// items, or while its capabilities are unknown (the send's refusal covers that); else the
    /// comments as a Markdown block after the typed text, and no items.
    static func prompt(
        text: String,
        context: [PromptContextItem],
        capabilities: ServerInfo.Capabilities?
    ) -> (text: String, context: [PromptContextItem]) {
        guard !context.isEmpty, let capabilities, capabilities.promptContext?.version ?? 0 < 1 else {
            return (text, context)
        }
        let block = ReviewCommentsMarkdown.block(context)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed.isEmpty ? block : "\(trimmed)\n\n\(block)", [])
    }
}
