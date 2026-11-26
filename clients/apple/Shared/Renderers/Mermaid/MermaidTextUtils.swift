import CoreGraphics
import CoreText
import Foundation
import os

/// Shared text utilities for Mermaid diagram renderers.
///
/// Handles HTML `<br>` tag normalization, label value formatting, and
/// multi-line CoreText measurement/drawing. All methods are
/// `nonisolated static`.
enum MermaidTextUtils {

    // MARK: - Text normalization

    /// Replace `<br>`, `<br/>`, `<br />` with `\n`.
    ///
    /// Mermaid uses HTML break tags for line breaks in node labels and
    /// message text. This normalizes them to newlines so renderers can
    /// handle multi-line text uniformly.
    static func normalizeBrTags(_ text: String) -> String {
        // Most labels have no tag: skip the regular expression for them.
        guard text.utf8.contains(UInt8(ascii: "<")) else { return text }
        // Match <br>, <br/>, <br />, case-insensitive
        return text.replacingOccurrences(
            of: #"<br\s*/?>"#,
            with: "\n",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    /// Result of inspecting a Mermaid label before drawing.
    struct LabelInspection: Equatable, Sendable {
        let text: String
        let isMarkdown: Bool
    }

    /// Normalize Mermaid label text from parsed delimiters.
    ///
    /// Official flowchart and mindmap syntax uses quoted strings for labels
    /// containing syntax characters, backtick-wrapped markdown strings, and
    /// entity codes such as `#quot;` and `#9829;`.
    static func normalizeLabel(_ text: String) -> String {
        inspectLabel(text).text
    }

    /// Detect official quoted+backtick markdown strings before stripping delimiters.
    ///
    /// `A["`**bold**`"]` is markdown. `A["text with *stars*"]` is not.
    static func inspectLabel(_ text: String) -> LabelInspection {
        var result = normalizeBrTags(text)
        result = stripWrappingDelimiter(result, delimiter: "\"")
        // Official markdown strings are the backtick-wrapped form, with or
        // without quotes: A["`**bold**`"] and A("`**bold**`").
        // Plain quoted text such as A["*stars*"] stays literal.
        let hadBackticks = result.count >= 2 && result.first == "`" && result.last == "`"
        result = stripWrappingDelimiter(result, delimiter: "`")
        return LabelInspection(
            text: decodeMermaidEntities(result),
            isMarkdown: hadBackticks
        )
    }

    /// One visible run after official-subset markdown parsing.
    struct LabelRun: Equatable, Sendable {
        let text: String
        let isBold: Bool
        let isItalic: Bool
    }

    /// Official flowchart markdown subset: `**bold**`, `*italic*`, `_italic_`.
    /// Unmatched markers stay literal. Nested spans are not parsed.
    static func markdownLabelRuns(_ text: String) -> [LabelRun] {
        var runs: [LabelRun] = []
        var literal = ""
        var index = text.startIndex

        func flushLiteral() {
            guard !literal.isEmpty else { return }
            runs.append(LabelRun(text: literal, isBold: false, isItalic: false))
            literal = ""
        }

        while index < text.endIndex {
            if text[index...].hasPrefix("**") {
                if let span = takeSpan(text, from: index, delimiter: "**") {
                    flushLiteral()
                    runs.append(LabelRun(text: span.text, isBold: true, isItalic: false))
                    index = span.end
                } else {
                    literal.append(contentsOf: "**")
                    index = text.index(index, offsetBy: 2)
                }
                continue
            }
            if text[index...].hasPrefix("*") {
                if let span = takeSpan(text, from: index, delimiter: "*") {
                    flushLiteral()
                    runs.append(LabelRun(text: span.text, isBold: false, isItalic: true))
                    index = span.end
                } else {
                    literal.append("*")
                    index = text.index(after: index)
                }
                continue
            }
            if text[index...].hasPrefix("_") {
                if let span = takeSpan(text, from: index, delimiter: "_") {
                    flushLiteral()
                    runs.append(LabelRun(text: span.text, isBold: false, isItalic: true))
                    index = span.end
                } else {
                    literal.append("_")
                    index = text.index(after: index)
                }
                continue
            }
            literal.append(text[index])
            index = text.index(after: index)
        }
        flushLiteral()
        return runs
    }

    /// Build an attributed label. Markdown formatting is applied only when `isMarkdown`.
    static func attributedLabel(
        _ text: String,
        font: CTFont,
        fontSize: CGFloat,
        foregroundColor: CGColor? = nil,
        isMarkdown: Bool
    ) -> NSAttributedString {
        if !isMarkdown {
            return attributedRun(text, font: font, foregroundColor: foregroundColor)
        }
        let result = NSMutableAttributedString()
        for run in markdownLabelRuns(text) {
            let runFont = styledFont(from: font, size: fontSize, bold: run.isBold, italic: run.isItalic)
            result.append(attributedRun(run.text, font: runFont, foregroundColor: foregroundColor))
        }
        return result
    }

    private static func takeSpan(
        _ text: String,
        from start: String.Index,
        delimiter: String
    ) -> (text: String, end: String.Index)? {
        guard text[start...].hasPrefix(delimiter) else { return nil }
        let innerStart = text.index(start, offsetBy: delimiter.count)
        guard innerStart < text.endIndex,
              let close = text[innerStart...].range(of: delimiter),
              close.lowerBound > innerStart
        else { return nil }
        return (String(text[innerStart..<close.lowerBound]), close.upperBound)
    }

    private static func attributedRun(
        _ text: String,
        font: CTFont,
        foregroundColor: CGColor?
    ) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text)
        let range = NSRange(location: 0, length: result.length)
        result.addAttribute(.font, value: font, range: range)
        if let foregroundColor {
            result.addAttribute(.foregroundColor, value: foregroundColor, range: range)
        }
        return result
    }

    private static func styledFont(
        from base: CTFont,
        size: CGFloat,
        bold: Bool,
        italic: Bool
    ) -> CTFont {
        if !bold && !italic { return base }
        var traits: CTFontSymbolicTraits = []
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        if let styled = CTFontCreateCopyWithSymbolicTraits(base, 0, nil, traits, traits) {
            return styled
        }
        let name: String
        switch (bold, italic) {
        case (true, true): name = "Helvetica-BoldOblique"
        case (true, false): name = "Helvetica-Bold"
        case (false, true): name = "Helvetica-Oblique"
        default: return base
        }
        return CTFontCreateWithName(name as CFString, size, nil)
    }

    private static func stripWrappingDelimiter(_ text: String, delimiter: Character) -> String {
        guard text.count >= 2,
              text.first == delimiter,
              text.last == delimiter
        else { return text }
        return String(text.dropFirst().dropLast())
    }

    private static func decodeMermaidEntities(_ text: String) -> String {
        var output = ""
        var index = text.startIndex

        while index < text.endIndex {
            let char = text[index]
            if char == "#" || char == "&" {
                let bodyStart = text.index(after: index)
                if bodyStart < text.endIndex,
                   let semicolon = text[bodyStart...].firstIndex(of: ";") {
                    let body = String(text[bodyStart..<semicolon])
                    if let decoded = decodedEntityBody(body) {
                        output.append(decoded)
                        index = text.index(after: semicolon)
                        continue
                    }
                }
            }

            output.append(char)
            index = text.index(after: index)
        }

        return output
    }

    private static func decodedEntityBody(_ body: String) -> String? {
        if body.hasPrefix("#") {
            return decodedEntityBody(String(body.dropFirst()))
        }

        let lower = body.lowercased()
        if lower.hasPrefix("x") {
            let hex = String(lower.dropFirst())
            if let value = UInt32(hex, radix: 16), let scalar = UnicodeScalar(value) {
                return String(scalar)
            }
            return nil
        }

        if let value = UInt32(body, radix: 10), let scalar = UnicodeScalar(value) {
            return String(scalar)
        }

        return namedEntities[lower]
    }

    private static let namedEntities: [String: String] = [
        "amp": "&",
        "apos": "'",
        "gt": ">",
        "infin": "∞",
        "lt": "<",
        "nbsp": "\u{00A0}",
        "quot": "\"",
    ]

    // MARK: - Statement parsing

    /// If `text` starts with `keyword` (case-insensitive) as a whole token,
    /// return the trimmed rest. The keyword may be followed by whitespace, a
    /// quote (`title"Quoted"`), or one of `followers` (`[` for xychart axis
    /// lists, `:` for gitGraph options).
    static func consumingKeyword(
        _ text: String,
        _ keyword: String,
        followers: Set<Character> = []
    ) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let key = keyword.lowercased()
        guard trimmed.lowercased().hasPrefix(key) else { return nil }
        if trimmed.count == key.count { return "" }
        let nextIndex = trimmed.index(trimmed.startIndex, offsetBy: key.count)
        let next = trimmed[nextIndex]
        if next.isWhitespace || next == "\"" || next == "'" || followers.contains(next) {
            return String(trimmed[nextIndex...]).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// A `title` value: quotes are stripped when they wrap the whole value,
    /// and an empty unquoted value is no title.
    static func titleValue(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.first == "\"" || trimmed.first == "'",
           trimmed.count >= 2,
           trimmed.last == trimmed.first {
            return normalizeLabel(String(trimmed.dropFirst().dropLast()))
        }
        let normalized = normalizeLabel(trimmed)
        return normalized.isEmpty ? nil : normalized
    }

    /// Leading `"..."` or `'...'` (backslash escapes skipped), normalized,
    /// with the trimmed leftover after the closing quote.
    static func quotedPrefix(_ text: String) -> (String, String)? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let quote = trimmed.first, quote == "\"" || quote == "'" else { return nil }
        guard let close = closingQuoteIndex(in: trimmed, quote: quote) else { return nil }
        let inner = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
        let leftover = String(trimmed[trimmed.index(after: close)...])
            .trimmingCharacters(in: .whitespaces)
        return (normalizeLabel(inner), leftover)
    }

    /// Index of the quote closing the one `text` starts with, skipping
    /// backslash escapes.
    static func closingQuoteIndex(in text: String, quote: Character) -> String.Index? {
        var index = text.index(after: text.startIndex)
        var escaped = false
        while index < text.endIndex {
            let character = text[index]
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == quote {
                return index
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// Remove a `%%` comment, ignoring `%%` inside double quotes. Unlike
    /// `MermaidSourceIndex.stripComment`, a `%%{` directive is cut too.
    static func stripLineComment(_ line: String) -> String {
        var inDoubleQuote = false
        let chars = Array(line)
        for i in 0..<chars.count {
            if chars[i] == "\"" { inDoubleQuote.toggle() }
            if !inDoubleQuote, i + 1 < chars.count, chars[i] == "%", chars[i + 1] == "%" {
                return String(chars[0..<i])
            }
        }
        return line
    }

    /// `key: value` pairs from a `@{ ... }` metadata body. Commas and colons
    /// inside double quotes stay in the value; keys are unquoted and lowercased.
    static func metadataProperties(_ body: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in splitMetadataPairs(body) {
            guard let colonIndex = firstUnquotedColon(in: pair) else { continue }
            let rawKey = String(pair[..<colonIndex])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let key = unquotedMetadataValue(rawKey).lowercased()
            let valueStart = pair.index(after: colonIndex)
            let value = String(pair[valueStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            result[key] = value
        }
        return result
    }

    /// A metadata value with one pair of wrapping double quotes removed.
    static func unquotedMetadataValue(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2,
              trimmed.first == "\"",
              trimmed.last == "\""
        else { return trimmed }
        return String(trimmed.dropFirst().dropLast())
    }

    private static func splitMetadataPairs(_ body: String) -> [String] {
        var pairs: [String] = []
        var current = ""
        var inDoubleQuote = false
        for char in body {
            if char == "\"" {
                inDoubleQuote.toggle()
                current.append(char)
            } else if char == ",", !inDoubleQuote {
                pairs.append(current)
                current = ""
            } else {
                current.append(char)
            }
        }
        pairs.append(current)
        return pairs
    }

    private static func firstUnquotedColon(in text: String) -> String.Index? {
        var inDoubleQuote = false
        for index in text.indices {
            let char = text[index]
            if char == "\"" {
                inDoubleQuote.toggle()
            } else if char == ":", !inDoubleQuote {
                return index
            }
        }
        return nil
    }

    // MARK: - Label values

    /// Format a data value for a label without narrowing to `Int`, which
    /// traps for finite Doubles above `Int.max` (e.g. 1e20).
    static func formatDataValue(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        let rounded = (value * 100).rounded() / 100
        if rounded == rounded.rounded() {
            return String(format: "%.0f", rounded)
        }
        var text = String(format: "%.2f", rounded)
        while text.contains("."), text.last == "0" {
            text.removeLast()
        }
        if text.last == "." {
            text.removeLast()
        }
        return text
    }

    // MARK: - Text wrapping

    /// Word-wrap `text` so each line fits `maxWidth`. Existing newlines are kept.
    static func wrapText(
        _ text: String,
        maxWidth: CGFloat,
        font: CTFont,
        fontSize: CGFloat
    ) -> String {
        let width = max(maxWidth, fontSize * 2)
        let paragraphs = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var wrapped: [String] = []
        for paragraph in paragraphs {
            wrapped.append(contentsOf: wrapParagraph(paragraph, maxWidth: width, font: font, fontSize: fontSize))
        }
        return wrapped.joined(separator: "\n")
    }

    private static func wrapParagraph(
        _ paragraph: String,
        maxWidth: CGFloat,
        font: CTFont,
        fontSize: CGFloat
    ) -> [String] {
        if paragraph.isEmpty { return [""] }
        if measureSingleLine(paragraph, font: font, fontSize: fontSize).width <= maxWidth {
            return [paragraph]
        }

        let words = paragraph.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return [paragraph] }

        var lines: [String] = []
        var current = ""
        for word in words {
            let candidate = current.isEmpty ? word : current + " " + word
            if measureSingleLine(candidate, font: font, fontSize: fontSize).width <= maxWidth {
                current = candidate
                continue
            }
            if !current.isEmpty {
                lines.append(current)
            }
            if measureSingleLine(word, font: font, fontSize: fontSize).width <= maxWidth {
                current = word
            } else {
                lines.append(contentsOf: wrapLongToken(word, maxWidth: maxWidth, font: font, fontSize: fontSize))
                current = ""
            }
        }
        if !current.isEmpty {
            lines.append(current)
        }
        return lines.isEmpty ? [paragraph] : lines
    }

    private static func wrapLongToken(
        _ token: String,
        maxWidth: CGFloat,
        font: CTFont,
        fontSize: CGFloat
    ) -> [String] {
        var lines: [String] = []
        var current = ""
        for character in token {
            let candidate = current + String(character)
            if !current.isEmpty,
               measureSingleLine(candidate, font: font, fontSize: fontSize).width > maxWidth {
                lines.append(current)
                current = String(character)
            } else {
                current = candidate
            }
        }
        if !current.isEmpty {
            lines.append(current)
        }
        return lines.isEmpty ? [token] : lines
    }

    /// Wrap with CoreText-suggested breaks, keep at most `maxLines`, and
    /// ellipsize what is dropped.
    ///
    /// Splits on `\n` first, keeping blank lines, so a `<br>` (normalized to
    /// `\n` before layout) stays a hard break. The truncated line backs off to
    /// its last space instead of dropping characters, and every kept line is
    /// clamped: CoreText breaks a single unbreakable token into a line wider
    /// than `maxWidth`.
    static func wrapTruncated(
        _ text: String,
        font: CTFont,
        maxWidth: CGFloat,
        maxLines: Int
    ) -> String {
        var lines: [String] = []
        for paragraph in text.split(separator: "\n", omittingEmptySubsequences: false) {
            guard !paragraph.isEmpty else {
                lines.append("")
                continue
            }
            lines.append(contentsOf: suggestLineBreaks(String(paragraph), font: font, maxWidth: maxWidth))
        }
        return truncate(lines, font: font, maxWidth: maxWidth, maxLines: maxLines, breaksOnWords: true)
    }

    /// `wrapText` then keep at most `maxLines`, ellipsizing the dropped tail.
    static func wrapTextTruncated(
        _ text: String,
        font: CTFont,
        fontSize: CGFloat,
        maxWidth: CGFloat,
        maxLines: Int
    ) -> String {
        let wrapped = wrapText(text, maxWidth: maxWidth, font: font, fontSize: fontSize)
        let lines = wrapped.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return truncate(lines, font: font, maxWidth: maxWidth, maxLines: maxLines, breaksOnWords: false)
    }

    /// Cap `lines` at `maxLines`, ellipsizing the last kept line.
    private static func truncate(
        _ lines: [String],
        font: CTFont,
        maxWidth: CGFloat,
        maxLines: Int,
        breaksOnWords: Bool
    ) -> String {
        var kept = lines
        if kept.count > maxLines {
            kept = Array(kept.prefix(maxLines))
            var last = kept[maxLines - 1]
            while !last.isEmpty, lineWidth(last + "…", font: font) > maxWidth {
                if breaksOnWords, let space = last.range(of: " ", options: .backwards) {
                    last = String(last[..<space.lowerBound])
                } else {
                    last.removeLast()
                }
            }
            kept[maxLines - 1] = last.isEmpty ? "…" : last + "…"
        }
        guard breaksOnWords else { return kept.joined(separator: "\n") }
        return kept
            .map { fitLine($0, font: font, maxWidth: maxWidth) }
            .joined(separator: "\n")
    }

    private static func fitLine(_ line: String, font: CTFont, maxWidth: CGFloat) -> String {
        guard lineWidth(line, font: font) > maxWidth else { return line }
        var text = line
        while !text.isEmpty, lineWidth(text + "…", font: font) > maxWidth {
            text.removeLast()
        }
        return text.isEmpty ? "…" : text + "…"
    }

    private static func suggestLineBreaks(
        _ text: String,
        font: CTFont,
        maxWidth: CGFloat
    ) -> [String] {
        guard !text.isEmpty else { return [] }
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        let nsText = text as NSString
        var lines: [String] = []
        var location = 0
        while location < nsText.length {
            let suggested = CTTypesetterSuggestLineBreak(typesetter, location, Double(maxWidth))
            let length = max(suggested, 1)
            let clamped = min(length, nsText.length - location)
            let piece = nsText
                .substring(with: NSRange(location: location, length: clamped))
                .trimmingCharacters(in: .whitespaces)
            if !piece.isEmpty { lines.append(piece) }
            location += length
        }
        return lines
    }

    // MARK: - Text measurement

    /// Typeset lines and their metrics, reused across wrap, layout, and draw.
    /// Lines take their color from the context fill color at draw time, so
    /// the line typeset while measuring in layout is the one drawn and the
    /// cache key is font + markdown + text only.
    private final class LineMetricsStore: @unchecked Sendable {
        let cache: NSCache<NSString, CachedLineMetrics> = {
            let cache = NSCache<NSString, CachedLineMetrics>()
            cache.countLimit = 4_096
            cache.name = "org.oppi.MermaidTextUtils.ctLineMetrics"
            return cache
        }()
    }

    private static let lineMetricsStore = LineMetricsStore()

    /// Immutable after init; CTLine is safe to draw from any thread.
    fileprivate final class CachedLineMetrics: @unchecked Sendable {
        let line: CTLine
        let paddedSize: CGSize
        let boundsWidth: CGFloat
        let boundsHeight: CGFloat

        init(line: CTLine, paddedSize: CGSize, boundsWidth: CGFloat, boundsHeight: CGFloat) {
            self.line = line
            self.paddedSize = paddedSize
            self.boundsWidth = boundsWidth
            self.boundsHeight = boundsHeight
        }
    }

    private static func lineMetricsKey(
        text: String,
        font: CTFont,
        fontSize: CGFloat,
        isMarkdown: Bool
    ) -> NSString {
        // Hundredths of a point as an integer: formatting a CGFloat into the
        // key cost more than the cache lookup it keys.
        "\(postScriptName(font))|\(Int((fontSize * 100).rounded()))|\(isMarkdown ? "1" : "0")|\(text)" as NSString
    }

    /// Each font's PostScript name, read once. An entry keeps its font alive,
    /// so no other font can take its address while the entry stands.
    private static let fontNames = OSAllocatedUnfairLock<[ObjectIdentifier: (font: CTFont, name: String)]>(uncheckedState: [:])

    private static func postScriptName(_ font: CTFont) -> String {
        fontNames.withLockUnchecked { names in
            if let known = names[ObjectIdentifier(font)] { return known.name }
            let name = (CTFontCopyPostScriptName(font) as String?) ?? ""
            if names.count >= 64 { names.removeAll() }
            names[ObjectIdentifier(font)] = (font, name)
            return name
        }
    }

    fileprivate static func lineMetrics(
        _ text: String,
        font: CTFont,
        fontSize: CGFloat,
        isMarkdown: Bool
    ) -> CachedLineMetrics {
        let key = lineMetricsKey(text: text, font: font, fontSize: fontSize, isMarkdown: isMarkdown)
        if let hit = lineMetricsStore.cache.object(forKey: key) {
            return hit
        }
        let attrStr = NSMutableAttributedString(
            attributedString: attributedLabel(text, font: font, fontSize: fontSize, isMarkdown: isMarkdown)
        )
        attrStr.addAttribute(
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String),
            value: true,
            range: NSRange(location: 0, length: attrStr.length)
        )
        let line = CTLineCreateWithAttributedString(attrStr)
        let bounds = CTLineGetBoundsWithOptions(line, [])
        let metrics = CachedLineMetrics(
            line: line,
            paddedSize: CGSize(
                width: max(bounds.width, fontSize * 2),
                height: max(bounds.height, fontSize * 1.4)
            ),
            boundsWidth: bounds.width,
            boundsHeight: bounds.height
        )
        lineMetricsStore.cache.setObject(metrics, forKey: key, cost: max(1, text.utf8.count))
        return metrics
    }

    /// Measure text size, supporting multi-line text (split on `\n`).
    ///
    /// Returns the bounding size of the full text block.
    /// Width = widest line; height = sum of line heights + inter-line spacing.
    static func measureText(
        _ text: String,
        font: CTFont,
        fontSize: CGFloat,
        lineSpacing: CGFloat? = nil,
        isMarkdown: Bool = false
    ) -> CGSize {
        let spacing = lineSpacing ?? fontSize * 0.3
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        if lines.count <= 1 {
            return measureSingleLine(text, font: font, fontSize: fontSize, isMarkdown: isMarkdown)
        }

        var maxWidth: CGFloat = 0
        var totalHeight: CGFloat = 0

        for (i, line) in lines.enumerated() {
            let size = measureSingleLine(line, font: font, fontSize: fontSize, isMarkdown: isMarkdown)
            maxWidth = max(maxWidth, size.width)
            totalHeight += size.height
            if i < lines.count - 1 {
                totalHeight += spacing
            }
        }

        return CGSize(
            width: max(maxWidth, fontSize * 2),
            height: max(totalHeight, fontSize * 1.4)
        )
    }

    /// Width of the widest whitespace-separated word. Wrapping to at least
    /// this never splits a word across lines.
    static func widestWord(_ text: String, font: CTFont, fontSize: CGFloat) -> CGFloat {
        text.split(whereSeparator: { $0.isWhitespace })
            .map { lineWidth(String($0), font: font, fontSize: fontSize) }
            .max() ?? 0
    }

    /// Ink width of one line of text, without the minimum-size padding
    /// `measureText` applies.
    static func lineWidth(_ text: String, font: CTFont, fontSize: CGFloat) -> CGFloat {
        lineMetrics(text, font: font, fontSize: fontSize, isMarkdown: false).boundsWidth
    }

    /// `lineWidth` for a caller that measures from a font alone; the metrics
    /// cache is keyed by that font's own point size.
    static func lineWidth(_ text: String, font: CTFont) -> CGFloat {
        lineWidth(text, font: font, fontSize: CTFontGetSize(font))
    }

    /// Measure a single line of text.
    private static func measureSingleLine(
        _ text: String,
        font: CTFont,
        fontSize: CGFloat,
        isMarkdown: Bool = false
    ) -> CGSize {
        lineMetrics(text, font: font, fontSize: fontSize, isMarkdown: isMarkdown).paddedSize
    }

    // MARK: - Text drawing

    /// Horizontal alignment for multi-line text drawing.
    enum TextAlignment {
        case left
        case center
        case right
    }

    /// Draw text centered in a rect, supporting multi-line text.
    static func drawText(
        _ text: String,
        centeredIn rect: CGRect,
        font: CTFont,
        fontSize: CGFloat,
        foregroundColor: CGColor,
        lineSpacing: CGFloat? = nil,
        isMarkdown: Bool = false,
        in ctx: CGContext
    ) {
        MermaidPreparedText(
            text, font: font, fontSize: fontSize, color: foregroundColor,
            isMarkdown: isMarkdown, lineSpacing: lineSpacing
        ).draw(centeredIn: rect, in: ctx)
    }

    /// Draw text at a position, supporting multi-line text.
    ///
    /// `at` is the top-left of the text block (in UIKit Y-down coordinates).
    /// If `width` is provided, alignment is applied relative to that width.
    static func drawText(
        _ text: String,
        at origin: CGPoint,
        width: CGFloat? = nil,
        font: CTFont,
        fontSize: CGFloat,
        foregroundColor: CGColor,
        alignment: TextAlignment = .left,
        lineSpacing: CGFloat? = nil,
        isMarkdown: Bool = false,
        in ctx: CGContext
    ) {
        MermaidPreparedText(
            text, font: font, fontSize: fontSize, color: foregroundColor,
            isMarkdown: isMarkdown, lineSpacing: lineSpacing
        ).draw(at: origin, width: width, alignment: alignment, in: ctx)
    }

    // MARK: - Single CTLine drawing

    /// Draw a CTLine at (x, y) in UIKit top-left (Y-down) coordinates.
    ///
    /// CTLineDraw uses CG coords (Y-up). This flips locally so text
    /// renders right-side-up in the UIKit coordinate space.
    static func drawCTLine(
        _ line: CTLine,
        at point: CGPoint,
        fontSize: CGFloat,
        in ctx: CGContext
    ) {
        ctx.saveGState()
        ctx.translateBy(x: point.x, y: point.y + fontSize)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}

/// Text measured and typeset once, then drawn as the cached CoreText lines
/// `MermaidTextUtils` measured it with.
///
/// The one text placement path for Mermaid: `MermaidTextUtils.drawText`
/// draws through it, and renderers that move typesetting out of draw build
/// it at layout time. Line height, spacing, and per-line alignment match
/// `measureText`, so `size` is exactly what `measureText` reports. Lines
/// take their color from the context fill, set here at draw time. CTLine is
/// immutable, so drawing from any thread is safe.
struct MermaidPreparedText: @unchecked Sendable {
    private struct Line {
        let metrics: MermaidTextUtils.CachedLineMetrics
        let top: CGFloat
    }

    private let lines: [Line]
    private let font: CTFont
    private let fontSize: CGFloat
    private let color: CGColor
    /// The size `MermaidTextUtils.measureText` reports for the same text.
    let size: CGSize

    private init(lines: [Line], font: CTFont, fontSize: CGFloat, color: CGColor, size: CGSize) {
        self.lines = lines
        self.font = font
        self.fontSize = fontSize
        self.color = color
        self.size = size
    }

    init(
        _ text: String,
        font: CTFont,
        fontSize: CGFloat,
        color: CGColor,
        isMarkdown: Bool = false,
        lineSpacing: CGFloat? = nil
    ) {
        let spacing = lineSpacing ?? fontSize * 0.3
        var top: CGFloat = 0
        var width: CGFloat = 0
        var lines: [Line] = []
        for piece in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let metrics = MermaidTextUtils.lineMetrics(
                String(piece), font: font, fontSize: fontSize, isMarkdown: isMarkdown
            )
            if !lines.isEmpty { top += spacing }
            lines.append(Line(metrics: metrics, top: top))
            top += metrics.paddedSize.height
            width = max(width, metrics.paddedSize.width)
        }
        self.lines = lines
        self.font = font
        self.fontSize = fontSize
        self.color = color
        size = lines.count <= 1
            ? (lines.first?.metrics.paddedSize ?? CGSize(width: fontSize * 2, height: fontSize * 1.4))
            : CGSize(width: max(width, fontSize * 2), height: max(top, fontSize * 1.4))
    }

    /// The same text with every line wider than `width` cut at the end with
    /// an ellipsis, so the block is at most `width` wide. Nil when not even
    /// the ellipsis fits.
    func truncated(toWidth width: CGFloat) -> Self? {
        guard lines.contains(where: { $0.metrics.paddedSize.width > width }) else { return self }
        let token = CTLineCreateWithAttributedString(NSAttributedString(
            string: "…",
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
            ]
        ))
        var cut: [Line] = []
        var widest: CGFloat = 0
        for line in lines {
            var metrics = line.metrics
            if metrics.paddedSize.width > width {
                guard let truncated = CTLineCreateTruncatedLine(metrics.line, Double(width), .end, token) else {
                    return nil
                }
                let bounds = CTLineGetBoundsWithOptions(truncated, [])
                metrics = MermaidTextUtils.CachedLineMetrics(
                    line: truncated,
                    paddedSize: CGSize(width: min(width, bounds.width), height: metrics.paddedSize.height),
                    boundsWidth: bounds.width,
                    boundsHeight: bounds.height
                )
            }
            widest = max(widest, metrics.paddedSize.width)
            cut.append(Line(metrics: metrics, top: line.top))
        }
        return Self(
            lines: cut,
            font: font,
            fontSize: fontSize,
            color: color,
            size: CGSize(width: min(width, widest), height: size.height)
        )
    }

    /// Lines aligned within `width` (each line's own width when nil);
    /// `origin` is the block's top-left.
    func draw(
        at origin: CGPoint,
        width: CGFloat? = nil,
        alignment: MermaidTextUtils.TextAlignment = .left,
        in ctx: CGContext
    ) {
        ctx.saveGState()
        ctx.setFillColor(color)
        for line in lines {
            let lineWidth = line.metrics.boundsWidth
            let x: CGFloat
            switch alignment {
            case .left: x = origin.x
            case .center: x = origin.x + ((width ?? lineWidth) - lineWidth) / 2
            case .right: x = origin.x + (width ?? lineWidth) - lineWidth
            }
            MermaidTextUtils.drawCTLine(
                line.metrics.line,
                at: CGPoint(x: x, y: origin.y + line.top),
                fontSize: fontSize,
                in: ctx
            )
        }
        ctx.restoreGState()
    }

    /// Lines centered on each other across `size.width`; `origin` is the block's top-left.
    func drawCentered(at origin: CGPoint, in ctx: CGContext) {
        draw(at: origin, width: size.width, alignment: .center, in: ctx)
    }

    /// The block centered in `rect`, lines centered on each other.
    func draw(centeredIn rect: CGRect, in ctx: CGContext) {
        drawCentered(
            at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
            in: ctx
        )
    }
}
