import UIKit

/// What a `LivePageView` shows running: a page file an agent embedded, or the view of an MCP server's tool. They meet
/// here and in the shell (`LivePageHost`), and nowhere else.
@MainActor
protocol LivePageSubject {
    var page: LivePageID { get }
    var title: String { get }
    var icon: IconRole { get }
    /// The size its author wrote; nil: as tall as its content.
    var size: MarkdownEmbedSize? { get }
    func makeHost() async throws -> LivePageHost
    /// Whether it is another page than a running one was started from; nil: it can't say.
    func currentRevision() async -> Int?
    /// `host` shows in this place now, perhaps after another one.
    func took(_ host: LivePageHost)
}

extension LivePageSubject {
    func took(_ host: LivePageHost) {}
}

/// Why nothing runs yet: the person has to say yes first.
struct LivePageQuestion: Error {
    let title: String
    let message: String
    /// Whether the yes was given meanwhile, by the same question of another page.
    let isAllowed: @MainActor () -> Bool
    /// Yes: kept, and then it starts.
    let allow: @MainActor () -> Void
}

/// Why it doesn't run, in words made for the person.
struct LivePageRefusal: Error {
    let words: String
}

/// `![[page.html]]`.
struct EmbeddedPageSubject: LivePageSubject {
    let embed: MarkdownPageEmbed
    let load: LivePageProvider

    var page: LivePageID { LivePageID(embed) }
    var title: String { embed.displayLabel }
    var icon: IconRole { .fileCode }
    var size: MarkdownEmbedSize? { embed.size }

    func makeHost() async throws -> LivePageHost { LivePageHost(content: try await load(embed), title: title) }
    func currentRevision() async -> Int? { try? await load(embed).revision }
}
