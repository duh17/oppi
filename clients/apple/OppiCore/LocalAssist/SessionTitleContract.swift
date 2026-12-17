import Foundation

/// The `auto-name` plugin's session title contract, read from its `session-title.json` that the
/// app bundles: the instructions, the first-message prompt, and title normalization. Mirrors
/// `server/plugins/auto-name/core.ts`; `DeviceHostLocalAssistTests` checks it against the JSON's
/// fixtures.
struct SessionTitleContract: Decodable, Sendable {
    let instructions: String

    /// A first message shorter than this (after trimming, in UTF-16 units) gets no title.
    static let minMessageLength = 15
    private static let maxSourceCharacters = 600
    private static let maxTitleLength = 48
    private static let maximumResponseTokens = 30

    static let bundled: SessionTitleContract = LocalAssistContractFile.load("session-title")

    /// The side call for `firstMessage`, or nil when the message is too short to title.
    func request(firstMessage: String) -> LocalAssistRequest? {
        let trimmed = firstMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf16.count >= Self.minMessageLength else { return nil }
        return LocalAssistRequest(
            instructions: instructions,
            prompt: Self.prompt(firstMessage: firstMessage),
            maximumResponseTokens: Self.maximumResponseTokens
        )
    }

    /// The first message handed over as data to title, capped at 600 characters.
    static func prompt(firstMessage: String) -> String {
        let trimmed = firstMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        var source = String.UnicodeScalarView()
        source.append(contentsOf: trimmed.unicodeScalars.prefix(maxSourceCharacters))
        return """
        Create a concise session title from the first user message.

        <first_user_message>
        \(String(source))
        </first_user_message>
        """
    }

    /// The model's reply as a title: first line, no `Title:` prefix, quotes, brackets or edge
    /// punctuation, single spaces, at most 48 UTF-16 units cut at a word. Nil when nothing is left.
    static func normalize(_ raw: String?) -> String? {
        guard var title = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return nil
        }
        if let newline = title.firstIndex(where: \.isNewline) {
            title = String(title[..<newline])
        }
        title = title.replacing(/^title\s*:\s*/.ignoresCase(), with: "")
        title = title.replacing(/^[\s"'`\u{201C}\u{201D}\u{2018}\u{2019}\[\]()]+/, with: "")
        title = title.replacing(/[\s"'`\u{201C}\u{201D}\u{2018}\u{2019}\[\]()]+$/, with: "")
        title = title.replacing(/^[.,:;!?]+/, with: "").replacing(/[.,:;!?]+$/, with: "")
        title = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if title.utf16.count > maxTitleLength {
            // At most 48 UTF-16 units, cut between scalars so no surrogate pair is split.
            var kept = String.UnicodeScalarView()
            var units = 0
            for scalar in title.unicodeScalars {
                units += scalar.utf16.count
                guard units <= maxTitleLength else { break }
                kept.append(scalar)
            }
            title = String(kept)
            if let lastSpace = title.lastIndex(of: " "), lastSpace > title.startIndex {
                title = String(title[..<lastSpace])
            }
            title = title.replacing(/[.,:;!?\- ]+$/, with: "")
        }
        return title.isEmpty ? nil : title
    }
}

/// Reads a plugin contract JSON the app bundles from the server's plugin folder.
enum LocalAssistContractFile {
    static func load<T: Decodable>(_ name: String, bundle: Bundle = .main) -> T {
        guard let url = bundle.url(forResource: name, withExtension: "json") else {
            preconditionFailure("\(name).json is not in the app bundle (project.yml resources)")
        }
        do {
            return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
        } catch {
            preconditionFailure("\(name).json does not decode: \(error)")
        }
    }
}
