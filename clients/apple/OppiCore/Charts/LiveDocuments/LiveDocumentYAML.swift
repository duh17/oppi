import Foundation
import SwiftTreeSitter
import TreeSitterYAML

/// A document's `controls` as its front matter writes them, read from the tree
/// the app's tree-sitter YAML grammar parses: the same grammar that colours
/// YAML, so the app carries no second YAML reader.
///
/// Tree-sitter always returns a tree, so a block with any error or missing
/// node is refused whole (`hasError`), as is one over
/// `LiveDocumentGrammar.frontMatterBytes`, one with an alias that names no
/// anchor (a grammar cannot say so; a YAML reader does), and one that writes
/// `controls` twice. Other keys of the front matter may be any YAML and are
/// not read. Under `controls` only a stated part of
/// YAML is read, the part `server/src/view-check/controls.ts` reads from the text,
/// so the checker and the app refuse the same documents and keep every value
/// as written (`1.0` stays `1.0`; `protocol/live-documents.json` holds the
/// cases both are tested against):
///
/// - one control per entry, written as `{key: value}` on one line or as
///   indented `key: value` lines;
/// - a value is plain or quoted text on one line, or a list of them, `[a, b]`
///   or `- a` lines;
/// - keys are plain; a plain value holds none of YAML's indicators
///   (``: # , [ ] { } & * ! | > ' " % @ ` ``), so nothing is ever guessed at;
/// - no anchors, aliases, tags, block scalars, tabs, or nesting.
///
/// The walk is root → `controls` → each control → its fields → list items,
/// each a loop over one node's children, and the alias check steps a cursor
/// through the tree: nothing recurses, so no nesting a document writes can
/// deepen it.
enum LiveDocumentYAML {
    /// A control's field: text, or a list of text.
    enum Field: Equatable {
        case text(String)
        case list([String])
    }

    /// What stands under a control's name: its fields in order, or nil for
    /// anything that is not a mapping.
    struct Entry {
        let name: String
        let fields: [(key: String, value: Field)]?
    }

    enum Reading {
        case entries([Entry])
        /// `controls: {…}` on the key's own line.
        case inline
        /// A mapping written outside the YAML a live document reads.
        case outside
    }

    private struct Outside: Error {}

    private static let language = Language(language: tree_sitter_yaml())

    /// The controls of a front-matter block, or nil when the block is not YAML,
    /// its root is not a mapping written as lines, or it has no `controls`
    /// mapping: not a live document.
    static func controls(in yaml: String) -> Reading? {
        guard let (reader, root) = parse(yaml), reader.aliasesResolve(under: root),
              let mapping = reader.topMapping(root) else { return nil }
        let pairs = reader.children(mapping).filter(reader.isControlsPair)
        guard pairs.count == 1, let key = pairs[0].child(byFieldName: "key"),
              let value = pairs[0].child(byFieldName: "value") else { return nil }
        // What stands on the key's own line decides: a `{mapping}` there is a
        // mapping this does not read, and anything else is no mapping of controls.
        let keyRow = key.pointRange.lowerBound.row
        guard value.pointRange.lowerBound.row != keyRow else {
            return reader.text(value).hasPrefix("{") ? .inline : nil
        }
        let content = reader.children(value)
        guard value.nodeType == "block_node" else {
            return content.contains { $0.nodeType == "flow_mapping" } ? .outside : nil
        }
        guard let entries = content.first(where: { $0.nodeType == "block_mapping" }) else { return nil }
        do {
            guard content.count == 1, !reader.hasTab(fromRow: Int(keyRow)) else { throw Outside() }
            return .entries(try reader.children(entries).map(reader.entry))
        } catch {
            return .outside
        }
    }

    /// The one-line text a top-level `key` of a front-matter block holds, plain
    /// or quoted (`summary: …`); nil when the block is not YAML or the key holds
    /// anything else (a block scalar, a list, a mapping) or nothing.
    static func text(of key: String, in yaml: String) -> String? {
        guard let (reader, root) = parse(yaml), let mapping = reader.topMapping(root) else { return nil }
        for pair in reader.children(mapping) where pair.nodeType == "block_mapping_pair" {
            guard let name = pair.child(byFieldName: "key"), let scalar = reader.only(name, "plain_scalar"),
                  reader.text(scalar) == key else { continue }
            guard let value = pair.child(byFieldName: "value"), value.nodeType == "flow_node",
                  let text = reader.oneLineText(value), !text.isEmpty else { return nil }
            return text
        }
        return nil
    }

    /// The block's tree and a reader over it; nil when it is not YAML. A
    /// carriage return alone ends a line in YAML and in no editor: not read.
    private static func parse(_ yaml: String) -> (Reader, Node)? {
        guard yaml.utf8.count <= LiveDocumentGrammar.frontMatterBytes,
              yaml.range(of: "\r(?!\n)", options: .regularExpression) == nil else { return nil }
        let parser = Parser()
        guard (try? parser.setLanguage(language)) != nil,
              let root = parser.parse(yaml)?.rootNode, !root.hasError else { return nil }
        return (Reader(source: yaml as NSString), root)
    }

    /// The text of a double-quoted value between its quotes, or nil for an
    /// escape YAML has not.
    static func unescapeDoubleQuoted(_ inner: String) -> String? {
        var out = String.UnicodeScalarView()
        var scalars = inner.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            guard scalar == "\\" else {
                out.append(scalar)
                continue
            }
            guard let escape = scalars.next() else { return nil }
            if let digits = escapedDigits[escape] {
                var code: UInt32 = 0
                for _ in 0 ..< digits {
                    guard let digit = scalars.next(), let value = Character(digit).hexDigitValue, digit.isASCII else { return nil }
                    code = code * 16 + UInt32(value)
                }
                guard let decoded = Unicode.Scalar(code) else { return nil }
                out.append(decoded)
            } else if let plain = escapes[escape] {
                out.append(plain)
            } else {
                return nil
            }
        }
        return String(out)
    }

    private static let escapedDigits: [Unicode.Scalar: Int] = ["x": 2, "u": 4, "U": 8]
    private static let escapes: [Unicode.Scalar: Unicode.Scalar] = [
        "0": "\0", "a": "\u{07}", "b": "\u{08}", "t": "\t", "n": "\n", "v": "\u{0B}", "f": "\u{0C}", "r": "\r",
        "e": "\u{1B}", " ": " ", "\"": "\"", "/": "/", "\\": "\\", "N": "\u{85}", "_": "\u{A0}", "L": "\u{2028}",
        "P": "\u{2029}",
    ]

    /// Characters a plain value never holds: YAML's indicators.
    private static let indicators = Set(":#,[]{}&*!|>'\"%@`".unicodeScalars)

    private struct Reader {
        let source: NSString

        func text(_ node: Node) -> String { source.substring(with: node.range) }

        /// A node's named children, comments apart.
        func children(_ node: Node) -> [Node] {
            (0 ..< node.namedChildCount).compactMap { node.namedChild(at: $0) }.filter { $0.nodeType != "comment" }
        }

        /// The node's one child, when it is of `type`.
        func only(_ node: Node, _ type: String) -> Node? {
            let all = children(node)
            return all.count == 1 && all[0].nodeType == type ? all[0] : nil
        }

        /// The mapping written as lines at the block's root.
        func topMapping(_ root: Node) -> Node? {
            guard let document = only(root, "document"), let top = only(document, "block_node") else { return nil }
            return only(top, "block_mapping")
        }

        /// A `flow_node`'s one scalar on one line: a plain one as written (any
        /// text YAML reads as plain), a quoted one unquoted. Nil for anything else.
        func oneLineText(_ node: Node) -> String? {
            let all = children(node)
            guard all.count == 1, isOneRow(all[0]) else { return nil }
            let written = text(all[0])
            switch all[0].nodeType {
            case "plain_scalar":
                return written
            case "double_quote_scalar":
                return LiveDocumentYAML.unescapeDoubleQuoted(String(written.dropFirst().dropLast()))
            case "single_quote_scalar":
                return written.dropFirst().dropLast().replacingOccurrences(of: "''", with: "'")
            default:
                return nil
            }
        }

        private func isOneRow(_ node: Node) -> Bool {
            node.pointRange.lowerBound.row == node.pointRange.upperBound.row
        }

        /// `controls:` at the start of a line: a plain key, with only spaces before its colon.
        func isControlsPair(_ pair: Node) -> Bool {
            guard pair.nodeType == "block_mapping_pair", pair.pointRange.lowerBound.column == 0,
                  let key = pair.child(byFieldName: "key"), pair.child(at: 0)?.id == key.id,
                  let scalar = only(key, "plain_scalar"), text(scalar) == LiveDocumentGrammar.controlsKey,
                  let colon = (0 ..< pair.childCount).compactMap({ pair.child(at: $0) }).first(where: { $0.nodeType == ":" })
            else { return false }
            let gap = NSRange(location: NSMaxRange(key.range), length: colon.range.location - NSMaxRange(key.range))
            return source.substring(with: gap).allSatisfy { $0 == " " }
        }

        /// Whether a tab stands on the `controls` line or the lines under it, up
        /// to the next key of the document.
        func hasTab(fromRow row: Int) -> Bool {
            // By line feed alone: Swift reads a carriage return and line feed as one character.
            let lines = source.components(separatedBy: "\n")
            var end = row + 1
            while end < lines.count, lines[end].hasPrefix(" ") || isSkipped(lines[end]) { end += 1 }
            return lines[row ..< min(end, lines.count)].contains { $0.contains("\t") }
        }

        /// A blank line or a comment's.
        private func isSkipped(_ line: String) -> Bool {
            let content = line.unicodeScalars.drop { $0 == " " || $0 == "\t" }
            return content.isEmpty || content.first == "\r" || content.first == "#"
        }

        /// Whether every alias names an anchor written before it, as a YAML
        /// reader requires. A cursor's steps, not a recursion.
        func aliasesResolve(under root: Node) -> Bool {
            let cursor = root.treeCursor
            var anchors = Set<String>()
            var isArriving = true
            while true {
                if isArriving, let node = cursor.currentNode {
                    if node.nodeType == "anchor_name" { anchors.insert(text(node)) }
                    if node.nodeType == "alias_name", !anchors.contains(text(node)) { return false }
                    if cursor.goToFirstChild() { continue }
                }
                if cursor.gotoNextSibling() {
                    isArriving = true
                } else if cursor.gotoParent() {
                    isArriving = false
                } else {
                    return true
                }
            }
        }

        // MARK: A control

        func entry(_ pair: Node) throws(Outside) -> Entry {
            let (name, key) = try self.key(of: pair, "block_mapping_pair")
            guard let value = pair.child(byFieldName: "value") else { return Entry(name: name, fields: nil) }
            let onKeyLine = value.pointRange.lowerBound.row == key.pointRange.lowerBound.row
            switch value.nodeType {
            case "flow_node" where onKeyLine:
                guard let mapping = only(value, "flow_mapping") else {
                    // Text or a list: within what is read, and not a control.
                    _ = try field(value)
                    return Entry(name: name, fields: nil)
                }
                guard isOneRow(mapping) else { throw Outside() }
                return Entry(name: name, fields: try children(mapping).map { pair throws(Outside) in
                    let (key, _) = try self.key(of: pair, "flow_pair")
                    guard let value = pair.child(byFieldName: "value") else { throw Outside() }
                    return (key, try field(value))
                })
            case "block_node" where !onKeyLine:
                guard let mapping = only(value, "block_mapping") else { throw Outside() }
                return Entry(name: name, fields: try children(mapping).map(blockField))
            default:
                throw Outside()
            }
        }

        /// A pair's plain key, written first on its own (`? key` is not read).
        private func key(of pair: Node, _ type: String) throws(Outside) -> (text: String, node: Node) {
            guard pair.nodeType == type, let key = pair.child(byFieldName: "key"), pair.child(at: 0)?.id == key.id,
                  let scalar = only(key, "plain_scalar") else { throw Outside() }
            return (try plain(scalar), key)
        }

        /// One `key: value` line of a control written as lines, or a key and the
        /// `- item` lines under it.
        private func blockField(_ pair: Node) throws(Outside) -> (key: String, value: Field) {
            let (name, key) = try self.key(of: pair, "block_mapping_pair")
            guard let value = pair.child(byFieldName: "value") else { throw Outside() }
            let onKeyLine = value.pointRange.lowerBound.row == key.pointRange.lowerBound.row
            switch value.nodeType {
            case "flow_node" where onKeyLine:
                return (name, try field(value))
            case "block_node" where !onKeyLine:
                guard let sequence = only(value, "block_sequence") else { throw Outside() }
                return (name, .list(try children(sequence).map { item throws(Outside) in
                    guard item.nodeType == "block_sequence_item", let node = only(item, "flow_node"),
                          node.pointRange.lowerBound.row == item.pointRange.lowerBound.row else { throw Outside() }
                    return try scalar(node)
                }))
            default:
                throw Outside()
            }
        }

        /// Text, or a `[list, of, text]` on one line.
        private func field(_ node: Node) throws(Outside) -> Field {
            guard let sequence = only(node, "flow_sequence") else { return .text(try scalar(node)) }
            guard isOneRow(sequence) else { throw Outside() }
            return .list(try children(sequence).map(scalar))
        }

        /// A `flow_node` holding one plain or quoted scalar on one line, and
        /// nothing else: an anchor or a tag beside it, or an alias in its
        /// place, is not read.
        private func scalar(_ node: Node) throws(Outside) -> String {
            let all = children(node)
            guard node.nodeType == "flow_node", all.count == 1, isOneRow(all[0]) else { throw Outside() }
            let written = text(all[0])
            switch all[0].nodeType {
            case "plain_scalar":
                return try plain(all[0])
            case "double_quote_scalar":
                guard let value = LiveDocumentYAML.unescapeDoubleQuoted(String(written.dropFirst().dropLast())) else {
                    throw Outside()
                }
                return value
            case "single_quote_scalar":
                return written.dropFirst().dropLast().replacingOccurrences(of: "''", with: "'")
            default:
                throw Outside()
            }
        }

        /// A plain scalar's text as written, whatever YAML would make of it
        /// (`1.0`, `true`, `~`), when it holds no indicator.
        private func plain(_ node: Node) throws(Outside) -> String {
            let written = text(node)
            let scalars = written.unicodeScalars
            guard isOneRow(node), let first = scalars.first, first != "?",
                  !(first == "-" && (scalars.count == 1 || scalars.dropFirst().first == " ")),
                  !scalars.contains(where: { LiveDocumentYAML.indicators.contains($0) || isControl($0) }) else {
                throw Outside()
            }
            return written
        }

        private func isControl(_ scalar: Unicode.Scalar) -> Bool {
            scalar.value < 0x20 || (0x7F ... 0x9F).contains(scalar.value)
                || scalar.value == 0x2028 || scalar.value == 0x2029 || scalar.value == 0xFEFF
        }
    }
}
