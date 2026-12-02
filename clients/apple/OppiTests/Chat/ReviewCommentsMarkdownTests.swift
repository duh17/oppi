import Foundation
import Testing
@testable import Oppi

/// The staged comments as the one Markdown block the app sends as text: the terminal pastes
/// it into the program in front, and the chat folds it into a message for an older server.
@Suite("Review comments Markdown block")
@MainActor
struct ReviewCommentsMarkdownTests {
    /// A comment staged on terminal output names the terminal it came from and quotes the
    /// selection as plain code, whatever its words look like.
    @Test func aTerminalCommentNamesItsHostAndPaneAndQuotesTheSelection() throws {
        let suite = "ReviewCommentsMarkdownTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let comments = ChatReviewCommentsController(store: ReviewCommentStore(defaults: defaults, keyPrefix: suite))
        let label = SSHTerminalCommentScope.label(host: "alex@mac-studio", paneTitle: "\u{03C0} - oppi", program: "pi")
        let request = ReviewCommentSelectionRequest(
            selectedText: "error: build failed\n  at main.swift:3",
            source: ReviewCommentSourceContext(sessionId: "screen", surface: .sshTerminal, sourceLabel: label)
        )
        #expect(comments.save(body: "Why does this fail?", request: request, localScopeId: ReviewCommentLocalScope.terminal, sessionId: "screen") == nil)

        let block = ReviewCommentsMarkdown.block(comments.contextItems())

        #expect(block == """
        ## Review comments

        Please address these review comments.

        ### Comment 1

        **Where:** alex@mac-studio \u{00B7} \u{03C0} - oppi (terminal output)

        **Selected text:**

        ```
        error: build failed
          at main.swift:3
        ```

        **Comment:**

        > Why does this fail?
        """)
    }

    /// Backticks in the selection get a longer fence, so the quote cannot end the block
    /// early, and every line of a comment stays inside its quote, CR line breaks included.
    @Test func backticksGetALongerFenceAndEveryCommentLineStaysQuoted() {
        let items = [
            PromptContextItem(
                source: .terminalOutput,
                label: "build box",
                quote: "run ```make``` then `ls`",
                note: "first\r\nsecond\r\rthird"
            ),
            PromptContextItem(source: .terminalOutput, label: "build box", quote: "ok", note: "Fine."),
        ]

        #expect(ReviewCommentsMarkdown.block(items) == """
        ## Review comments

        Please address these review comments.

        ### Comment 1

        **Where:** build box (terminal output)

        **Selected text:**

        ````
        run ```make``` then `ls`
        ````

        **Comment:**

        > first
        > second
        >
        > third

        ### Comment 2

        **Where:** build box (terminal output)

        **Selected text:**

        ```
        ok
        ```

        **Comment:**

        > Fine.
        """)
    }

    /// A long selection goes whole, as the server renders it; the block is the only copy
    /// the program gets.
    @Test func aLongSelectionIsQuotedWhole() {
        let lines = (1...30).map { "line \($0)" }
        let block = ReviewCommentsMarkdown.block([
            PromptContextItem(source: .terminalOutput, label: "host", quote: lines.joined(separator: "\n"), note: "All of it."),
        ])
        #expect(block.contains("line 1\n") && block.contains("line 30\n```"))
    }
}
