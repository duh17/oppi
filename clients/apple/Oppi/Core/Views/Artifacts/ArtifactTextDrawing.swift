import UIKit

/// The beginning of a text, a table or a diff as a small square still, in the theme's colours over
/// nothing, so its owner's backing is the paper. Its type stays large enough to read however small the
/// square is: a smaller one shows fewer words, not smaller ones. Drawn off the main thread.
struct ArtifactTextDrawing: Sendable {
    /// The square's side in points.
    let side: CGFloat
    /// Pixels to a point.
    let scale: CGFloat
    let theme: ThemeID

    /// The size of body type.
    private var type: CGFloat { min(max(side * 0.08, 7), 11) }
    private var margin: CGFloat { (side * 0.07).rounded() }
    /// A table's or a diff's.
    private var rowHeight: CGFloat { (type * 1.7).rounded() }
    private var rowCount: Int { Int((side / rowHeight).rounded(.up)) }

    /// The text of a file's beginning; `isCut` when the file goes on, whose last line may then be half
    /// a line. Nil for bytes that are no text.
    static func text(_ data: Data, isCut: Bool) -> String? {
        guard !data.contains(0) else { return nil }
        guard isCut else { return String(data: data, encoding: .utf8) }
        if let end = data.lastIndex(of: UInt8(ascii: "\n")) { return String(data: data[..<end], encoding: .utf8) }
        // One long line, cut anywhere in a character.
        return (0..<4).lazy.compactMap { String(data: data.dropLast($0), encoding: .utf8) }.first
    }

    // MARK: Documents

    /// The first lines: Markdown and Org as their reader sets them, anything else as it is written.
    @concurrent
    func document(_ text: String, name: String) async -> UIImage? {
        document(text, name: name, theme.palette.ui)
    }

    private func document(_ text: String, name: String, _ palette: ThemeUIKitPalette) -> UIImage? {
        let kind = FileKind.detect(from: name)
        let words = switch kind {
        case .markdown, .orgMode: formatted(text, isOrg: kind == .orgMode, name: name, palette)
        case .plain: NSMutableAttributedString(string: String(text.prefix(PinPreviewStore.documentPrefix)))
        default: Self.code(String(text.prefix(PinPreviewStore.documentPrefix)), palette.fg)
        }
        let all = NSRange(location: 0, length: words.length)
        guard words.string.contains(where: { !$0.isWhitespace }), !Task.isCancelled else { return nil }
        for (key, value) in [.font: AppFont.messageBody, .foregroundColor: palette.fg] as [NSAttributedString.Key: Any] {
            words.enumerateAttribute(key, in: all) { set, range, _ in
                if set == nil { words.addAttribute(key, value: value, range: range) }
            }
        }
        // Set at the reader's sizes and shrunk as a whole, so headings, lists and code keep their proportions.
        let shrink = type / AppFont.messageBody.pointSize
        return image { context in
            context.scaleBy(x: shrink, y: shrink)
            words.draw(
                with: CGRect(
                    x: margin / shrink, y: margin / shrink,
                    width: (side - margin * 2) / shrink, height: (side - margin) / shrink
                ),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil
            )
        }
    }

    private func formatted(_ text: String, isOrg: Bool, name: String, _ palette: ThemeUIKitPalette) -> NSMutableAttributedString {
        let top = PinPreviewStore.documentTop(text, isOrg: isOrg).body
        let blocks = parseCommonMark(isOrg ? DocumentRenderPipeline.orgToMarkdown(top, documentPath: name) : top)
        let words = NSMutableAttributedString()
        for segment in FlatSegment.build(from: blocks, themeID: theme) {
            let next: NSAttributedString
            switch segment {
            case .text(let text): next = NSAttributedString(text)
            case .codeBlock(_, let code), .mermaidDiagram(let code), .latexBlock(let code): next = Self.code(code, palette.mdCodeBlock)
            case .table(let headers, let rows, _):
                next = NSAttributedString(string: ([headers] + rows).map { row in
                    row.map { plainText(from: $0) }.joined(separator: "  ")
                }.joined(separator: "\n"))
            default: continue
            }
            if words.length > 0 { words.append(NSAttributedString(string: "\n\n")) }
            words.append(next)
        }
        return words
    }

    private static func code(_ text: String, _ color: UIColor) -> NSMutableAttributedString {
        NSMutableAttributedString(string: text, attributes: [
            .font: AppFont.monoMedium.withSize(AppFont.messageBody.pointSize * 0.86), .foregroundColor: color,
        ])
    }

    // MARK: Tables

    /// The first rows and columns under their heads.
    @concurrent
    func table(_ text: String, name: String) async -> UIImage? {
        guard let format = FileKindTable.row(forExtension: (name as NSString).pathExtension.lowercased())?.id,
              let table = FormatAdapters.table(for: format)?.adapt(
                  text, limits: DelimitedTable.Limits(maxRows: rowCount, maxColumns: 8, maxCellCharacters: 40)
              ), !table.headers.isEmpty, !Task.isCancelled else { return nil }
        let palette = theme.palette.ui
        let rows = [table.headers] + table.rows
        return image { context in
            palette.bgHighlight.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: rowHeight))
            palette.comment.withAlphaComponent(0.3).setFill()
            for row in 1...rows.count {
                context.fill(CGRect(x: 0, y: CGFloat(row) * rowHeight, width: side, height: 1 / scale))
            }
            var x = margin
            for column in 0..<table.columnCount where x < side {
                let cells = rows.enumerated().map { index, row in
                    line(
                        row.indices.contains(column) ? row[column] : "",
                        font: .systemFont(ofSize: type, weight: index == 0 ? .semibold : .regular), color: palette.fg
                    )
                }
                // A long first column leaves room for the second.
                let width = min(cells.map { $0.size().width.rounded(.up) }.max() ?? 0, side * 0.55)
                for (row, cell) in cells.enumerated() { draw(cell, row: row, x: x, width: width + 1) }
                x += width + type
            }
        }
    }

    // MARK: Diffs

    /// The first changes with a line around them, tinted as the diff reader tints them; a patch that
    /// changes no lines as it is written.
    @concurrent
    func diff(_ text: String, name: String) async -> UIImage? {
        let palette = theme.palette.ui
        let hunks = UnifiedPatchParser.parse(text, options: .lenient)?.files.flatMap(\.hunks) ?? []
        let lines = hunks.flatMap { hunk in
            guard let first = hunk.lines.firstIndex(where: { $0.kind != .context }),
                  let last = hunk.lines.lastIndex(where: { $0.kind != .context }) else { return ArraySlice<DiffLine>() }
            return hunk.lines[max(first - 1, 0)...min(last + 1, hunk.lines.count - 1)]
        }.prefix(rowCount)
        guard !lines.isEmpty else { return document(text, name: name, palette) }
        guard !Task.isCancelled else { return nil }
        // Deeply nested lines would show their indent alone.
        let indent = lines.filter { $0.text.contains { !$0.isWhitespace } }.map { $0.text.prefix(while: \.isWhitespace).count }.min() ?? 0
        let colors = DiffAttributedStringBuilder.painterColors()
        let bar = max(type * 0.25, 2)
        return image { context in
            for (row, line) in lines.enumerated() {
                let tints: [UIColor], edge: UIColor?
                switch line.kind {
                case .added: (tints, edge) = ([colors.addedText, colors.addedRow], colors.addedBar)
                case .removed: (tints, edge) = ([colors.removedText, colors.removedRow], colors.removedBar)
                case .context: (tints, edge) = ([], nil)
                }
                let place = CGRect(x: 0, y: CGFloat(row) * rowHeight, width: side, height: rowHeight)
                for tint in tints {
                    context.setFillColor(tint.cgColor)
                    context.fill(place)
                }
                if let edge {
                    context.setFillColor(edge.cgColor)
                    context.fill(CGRect(x: 0, y: place.minY, width: bar, height: rowHeight))
                }
                let words = self.line(
                    "\(line.kind.prefix) \(line.text.dropFirst(indent))",
                    font: AppFont.mono.withSize(type * 0.9), color: line.kind == .context ? palette.fgDim : palette.fg
                )
                draw(words, row: row, x: bar + margin / 2, width: side - bar - margin / 2)
            }
        }
    }

    // MARK: Drawing

    private func line(_ text: String, font: UIFont, color: UIColor) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        return NSAttributedString(
            string: text.split(whereSeparator: \.isNewline).joined(separator: " "),
            attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
        )
    }

    private func draw(_ text: NSAttributedString, row: Int, x: CGFloat, width: CGFloat) {
        let height = text.size().height
        text.draw(
            with: CGRect(x: x, y: CGFloat(row) * rowHeight + (rowHeight - height) / 2, width: width, height: height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil
        )
    }

    private func image(_ draw: (CGContext) -> Void) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { draw($0.cgContext) }
    }
}
