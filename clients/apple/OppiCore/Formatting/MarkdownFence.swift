/// The fence of a fenced code block, read from one line's UTF-8 bytes: three
/// or more backticks or tildes after any spaces and tabs. The Markdown glue
/// checks fences around cmark (the table repair skips fenced code, the
/// streaming driver asks whether a fence has closed, and code cleanup finds a
/// stray inner fence); this is the one scanner they share.
enum MarkdownFence {
    /// The fence `line` opens with: its byte, its length, and what follows it
    /// (an info string, or nothing).
    static func opening<Line: Collection<UInt8>>(
        _ line: Line
    ) -> (byte: UInt8, count: Int, rest: Line.SubSequence)? {
        let trimmed = line.drop { $0 == 0x20 || $0 == 0x09 }
        guard let first = trimmed.first, first == UInt8(ascii: "`") || first == UInt8(ascii: "~") else { return nil }
        let count = trimmed.prefix { $0 == first }.count
        guard count >= 3 else { return nil }
        return (first, count, trimmed.dropFirst(count))
    }

    /// Whether `line` closes a fence of `byte` at least `count` long: that
    /// fence and nothing after it but blanks.
    static func closes<Line: Collection<UInt8>>(_ line: Line, byte: UInt8, count: Int) -> Bool {
        guard let fence = opening(line), fence.byte == byte, fence.count >= count else { return false }
        return fence.rest.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
    }
}

/// A fence's info string read as the view grammar writes it: the language,
/// then space-separated `key=value` attributes (` ```csv src=laps.csv select=lap `).
/// GitHub and other viewers read only the language, so a document with
/// attributes still reads as text there. Every fence that takes attributes
/// (`csv`/`tsv` `id=`, `src=` and `select=`, `geojson` `select=`) reads them here.
struct MarkdownFenceInfo: Equatable, Hashable, Sendable {
    /// The first token, lowercased; empty when the info string is.
    let language: String
    /// `key=value` tokens after the language. A token without `=` or with an
    /// empty value is not an attribute; the first of two equal keys wins.
    let attributes: [String: String]

    init(_ info: String) {
        let tokens = info.split(whereSeparator: \.isWhitespace)
        language = tokens.first.map { $0.lowercased() } ?? ""
        var attributes: [String: String] = [:]
        for token in tokens.dropFirst() {
            guard let equals = token.firstIndex(of: "="), equals != token.startIndex else { continue }
            let value = token[token.index(after: equals)...]
            guard !value.isEmpty else { continue }
            let key = String(token[..<equals])
            if attributes[key] == nil { attributes[key] = String(value) }
        }
        self.attributes = attributes
    }

    subscript(key: String) -> String? { attributes[key] }
}
