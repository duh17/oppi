import cmark_gfm

/// One line of a Pandoc fenced div: three or more colons, then attributes
/// that open a div (`::: {layout-ncol=2}`, `::: note`), or nothing, which
/// closes the innermost one. Pandoc's grammar (manual, "Divs and Spans"),
/// with Quarto's `layout-ncol` read from the braces.
///
/// The parser keeps each fence line as a block of its own, so the blocks
/// between two fences parse as they would without them. `FlatSegment` lays
/// the blocks of a top-level `layout-ncol` div out in columns; any other div,
/// and a div inside one, shows its blocks plainly with its fence lines hidden.
struct MarkdownDivFence: Equatable, Sendable {
    /// The line as written, from its first colon: what the serializer writes back.
    let markup: String
    /// What follows the colons of an opening fence (`{layout-ncol=2}`, `note`);
    /// nil for a closing fence.
    let attributes: String?

    var isOpening: Bool { attributes != nil }

    /// A fence line, or nil for any other: `line` starts at its first colon
    /// (the parser has taken up to three spaces of indent) and ends before
    /// its line break. An opening fence's attributes are one `{…}` group or
    /// one bare word (a class), optionally followed by more colons.
    init?(line: some StringProtocol) {
        let text = Substring(line)
        let colons = text.prefix { $0 == ":" }
        guard colons.count >= 3 else { return nil }
        let rest = text[colons.endIndex...].trimmingCharacters(in: .whitespaces)
        if rest.isEmpty {
            attributes = nil
        } else {
            // Trailing colons after the attributes are decoration (`::: note :::`).
            var body = Substring(rest)
            while body.last == ":" { body = body.dropLast() }
            body = Substring(body.trimmingCharacters(in: .whitespaces))
            if body.first == "{" {
                guard body.last == "}", body.dropFirst().dropLast().allSatisfy({ $0 != "{" && $0 != "}" }) else { return nil }
            } else {
                guard !body.isEmpty, !body.contains(where: { $0.isWhitespace || $0 == "{" || $0 == "}" || $0 == ":" }) else {
                    return nil
                }
            }
            attributes = String(body)
        }
        markup = text.trimmingCharacters(in: .whitespaces)
    }

    /// Whether the div is a stats one: `::: {.stats}`, or the bare class
    /// `::: stats`. Its tables draw as headline stats (`LiveDocumentStats`).
    var isStats: Bool { hasClass(LiveDocumentGrammar.statsClass) }

    /// Whether the div is a live one: `::: {.live}`, or `::: live`. Its embedded
    /// tables and maps ask their source again as the answer ages.
    var isLive: Bool { hasClass(LiveDocumentGrammar.liveClass) }

    private func hasClass(_ name: String) -> Bool {
        guard let attributes else { return false }
        guard attributes.first == "{" else { return attributes == name }
        return attributes.dropFirst().dropLast().split(whereSeparator: \.isWhitespace).contains { $0 == "." + name }
    }

    /// Quarto's `layout-ncol=N` among the braced attributes (`N` may be
    /// quoted): the number of columns the div's blocks sit in. Nil for a
    /// closing fence, a bare class, or no positive `N`.
    var layoutColumns: Int? {
        guard let attributes, attributes.first == "{" else { return nil }
        for token in attributes.dropFirst().dropLast().split(whereSeparator: \.isWhitespace) {
            guard token.hasPrefix("layout-ncol=") else { continue }
            var value = token.dropFirst("layout-ncol=".count)
            if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first {
                value = value.dropFirst().dropLast()
            }
            guard let columns = Int(value), columns > 0 else { return nil }
            return columns
        }
        return nil
    }
}

/// Fenced-div lines as a cmark-gfm block extension, so a fence line is a
/// block of its own wherever it starts a line: it ends a paragraph, list or
/// table above it, and the line after it starts fresh. Each node holds its
/// line; `fence(_:)` reads it back. The blocks between fences stay siblings,
/// which keeps every other reader of the tree (find, outline, export, a
/// streamed prefix) seeing ordinary top-level blocks.
///
/// Reads `cmark_node.content`, which is not stable API; swift-cmark is pinned
/// by revision, as `MarkdownMathExtension` notes.
enum MarkdownDivExtension {
    /// Attach to a new parser: after the math extension, before `table`, so a
    /// fence line under a table row ends the table instead of joining it.
    static func attach(to parser: UnsafeMutablePointer<cmark_parser>) {
        cmark_parser_attach_syntax_extension(parser, registered.ext)
    }

    /// The fence a block node holds, or nil when it is not a fence node.
    static func fence(_ node: UnsafeMutablePointer<cmark_node>) -> MarkdownDivFence? {
        guard cmark_node_get_type(node) == registered.type else { return nil }
        return MarkdownDivFence(line: String(cString: cmark_node_get_string_content(node)))
    }

    private struct Registered: @unchecked Sendable {
        let ext: UnsafeMutablePointer<cmark_syntax_extension>
        let type: cmark_node_type
    }

    /// Created once per process: node types are process-wide.
    private static let registered: Registered = {
        let ext = cmark_syntax_extension_new("oppi_div_fence")!
        let registered = Registered(ext: ext, type: cmark_syntax_extension_add_node(0))
        cmark_syntax_extension_set_open_block_func(ext, openBlock)
        // One line per fence: the next line never continues it.
        cmark_syntax_extension_set_match_block_func(ext) { _, _, _, _, _ in 0 }
        return registered
    }()

    private static let openBlock: cmark_open_block_func = { ext, indented, parser, parent, input, length in
        guard indented == 0, let ext, let parser, let parent, let input else { return nil }
        let start = Int(cmark_parser_get_first_nonspace(parser))
        var end = Int(length)
        while end > start, input[end - 1] == 0x0A || input[end - 1] == 0x0D { end -= 1 }
        // Cheap refusal for every other line: a fence starts with three colons.
        guard end - start >= 3, input[start] == 0x3A, input[start + 1] == 0x3A, input[start + 2] == 0x3A else { return nil }
        let line = String(decoding: UnsafeBufferPointer(start: input + start, count: end - start), as: UTF8.self)
        guard MarkdownDivFence(line: line) != nil,
              let node = cmark_parser_add_child(parser, parent, registered.type, cmark_parser_get_first_nonspace_column(parser))
        else { return nil }
        cmark_node_set_syntax_extension(node, ext)
        cmark_strbuf_put(&node.pointee.content, input + start, Int32(end - start))
        // Consume the line up to its ending: past it, cmark would open a paragraph.
        let count = Int32(end) - cmark_parser_get_offset(parser)
        if count > 0 {
            input.withMemoryRebound(to: CChar.self, capacity: end) { cmark_parser_advance_offset(parser, $0, count, 0) }
        }
        return node
    }
}
