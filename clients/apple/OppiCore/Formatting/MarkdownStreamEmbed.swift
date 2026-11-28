import Foundation

/// A live stream a document shows in place: `![Simulator](stream:sim)` or `![[stream:sim]]`, by
/// the same rules as a file embed. A bang embeds; without one, `[Simulator](stream:sim)` and
/// `[[stream:sim]]` are links that open the stream's viewer (`oppi://stream/sim`). In a table
/// cell or a heading, an embed is a link too. The stream lives on the document's server.
struct MarkdownStreamEmbed: Hashable, Sendable {
    static let scheme = "stream"

    let name: String
    /// The alt text or wiki label; nil when the document gave none.
    let label: String?
    /// `|300` or `|300x200`: at most that wide, or fitted in that box.
    let size: MarkdownEmbedSize?
    /// The server the document came from; nil when its owner does not know it.
    let serverID: String?

    var displayLabel: String { label ?? name }

    /// What the stream's viewer opens at: the stream on the document's server.
    var link: String { Self.link(name) }

    /// The stream a `stream:<name>` target names, or nil for any other target and for a name
    /// the server would not take.
    static func name(fromTarget target: String) -> String? {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > scheme.count + 1,
              trimmed.prefix(scheme.count).lowercased() == scheme,
              trimmed.dropFirst(scheme.count).first == ":" else { return nil }
        let name = String(trimmed.dropFirst(scheme.count + 1))
        return LiveStreamWire.isValidName(name) ? name : nil
    }

    /// The `oppi://stream/<name>` link of a stream.
    static func link(_ name: String) -> String { "oppi://stream/\(name)" }
}
