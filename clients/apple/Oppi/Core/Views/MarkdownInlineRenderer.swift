import UIKit

/// The one renderer for inline Markdown. Paragraphs, headings and table cells
/// all draw through `append`; they differ only by `Style`. Formulas arrive as
/// `.math` nodes from the parser and become baseline-aligned attachments here,
/// so math renders wherever inline text does.
enum MarkdownInlineRenderer {
    struct Style {
        var font: UIFont
        var color: UIColor
        var linkColor: UIColor
        var codeFont: UIFont
        var codeColor: UIColor
        var codeBackground: UIColor
        /// Image alt text, raw HTML, and embeds that have no link.
        var mutedColor: UIColor
        /// Formula ink, badges and file icons.
        var palette: ThemePalette
        var paragraph: NSParagraphStyle?
        /// Table cells, which CoreText measures: emphasis as the font's own
        /// faces and a soft line break as a space. Prose leaves emphasis to the
        /// presentation intent TextKit applies.
        var faces: TableInlineText.Fonts?
        /// Traits every run starts with (a header cell is bold).
        var traits: Traits = []
    }

    struct Traits: OptionSet {
        let rawValue: Int
        static let bold = Self(rawValue: 1 << 0)
        static let italic = Self(rawValue: 1 << 1)
        static let strikethrough = Self(rawValue: 1 << 2)
        static let underline = Self(rawValue: 1 << 3)
        static let `subscript` = Self(rawValue: 1 << 4)
        static let superscript = Self(rawValue: 1 << 5)
        static let keyboard = Self(rawValue: 1 << 6)
        static let highlight = Self(rawValue: 1 << 7)

        init(rawValue: Int) {
            self.rawValue = rawValue
        }

        init(_ style: MarkdownInlineStyle) {
            switch style {
            case .underline: self = .underline
            case .subscript: self = .subscript
            case .superscript: self = .superscript
            case .keyboard: self = .keyboard
            case .highlight: self = .highlight
            }
        }
    }

    /// `<kbd>`'s keycap: a faint fill of the text's own ink, apart from inline
    /// code's chip, in every theme.
    static func keycapFill(_ palette: ThemePalette) -> UIColor {
        palette.ui.fg.withAlphaComponent(0.12)
    }

    /// `<mark>`'s highlighter, fainter than the reader's find highlight.
    static func highlightFill(_ palette: ThemePalette) -> UIColor {
        palette.ui.yellow.withAlphaComponent(0.3)
    }

    /// `<sub>` and `<sup>` set at this fraction of the text's size.
    private static let scriptScale: CGFloat = 0.75

    static func append(_ inlines: [MarkdownInline], to result: NSMutableAttributedString, style: Style) {
        Walker(style: style, result: result).append(inlines, Context(traits: style.traits))
    }

    static func attributedString(_ inlines: [MarkdownInline], style: Style) -> AttributedString {
        let result = NSMutableAttributedString()
        append(inlines, to: result, style: style)
        return AttributedString(result)
    }

    private struct Context {
        var traits: Traits
        /// Inside a link: its URL when it has one, and whether it is underlined.
        var isLink = false
        var url: URL?
        var underline = false

        func adding(_ trait: Traits) -> Self {
            var context = self
            context.traits.insert(trait)
            return context
        }
    }

    private struct Walker {
        let style: Style
        let result: NSMutableAttributedString

        func append(_ inlines: [MarkdownInline], _ context: Context) {
            // Badges written back to back join into one bar.
            var previousSegment: MarkdownBadge?
            for (index, inline) in inlines.enumerated() {
                guard style.faces == nil, case .html(let raw) = inline, let badge = MarkdownBadge(markup: raw) else {
                    previousSegment = nil
                    append(inline, context)
                    continue
                }
                let nextIsSegment: Bool = {
                    guard index + 1 < inlines.count, case .html(let next) = inlines[index + 1] else { return false }
                    return MarkdownBadge(markup: next)?.shape == .segment
                }()
                result.append(NSAttributedString(MarkdownBadgeAttachment.attributedString(
                    badge,
                    joiningAfter: badge.shape == .segment ? previousSegment : nil,
                    endsBar: badge.shape == .segment && !nextIsSegment,
                    palette: style.palette
                )))
                previousSegment = badge.shape == .segment ? badge : nil
            }
        }

        private func append(_ inline: MarkdownInline, _ context: Context) {
            switch inline {
            case .text(let text):
                appendText(text, context)
            case .emphasis(let children):
                append(children, context.adding(.italic))
            case .strong(let children):
                append(children, context.adding(.bold))
            case .strikethrough(let children):
                append(children, context.adding(.strikethrough))
            case .styled(let style, let children):
                append(children, context.adding(Traits(style)))
            case .code(let code):
                var attributes = attributes(context)
                attributes[.font] = style.codeFont
                attributes[.foregroundColor] = context.isLink ? style.linkColor : style.codeColor
                attributes[.backgroundColor] = style.codeBackground
                attributes[.obliqueness] = nil
                result.append(NSAttributedString(string: code, attributes: attributes))
            case .link(let children, let destination):
                let file = MarkdownInlineRenderer.fileLink(for: destination)
                if let look = file?.look, let url = file?.url, case .code(let code)? = children.first {
                    appendPath(code, url, look: look, context)
                    return
                }
                if let icon = file?.icon,
                   let attachment = FileIconAttachment(icon: icon, capHeight: (style.faces?.body ?? style.font).capHeight) {
                    // The line's own attributes: a paragraph takes its style from its first character.
                    let drawn = NSMutableAttributedString(attachment: attachment)
                    drawn.addAttributes(attributes(context), range: NSRange(location: 0, length: drawn.length))
                    result.append(drawn)
                    appendText(FileIconAttachment.gap, context)
                }
                var link = context
                link.isLink = true
                link.url = file?.url ?? destination.flatMap(URL.init(string:)).flatMap { $0.scheme == nil ? nil : $0 }
                // Prose underlines web links alone: an underline breaks around a file name's `_`.
                link.underline = file == nil
                append(children, link)
            case .image(let alt, _, _):
                let trimmed = alt.trimmingCharacters(in: .whitespacesAndNewlines)
                appendText(trimmed.isEmpty ? "[image]" : "[\(trimmed)]", context, color: style.mutedColor)
            case .videoEmbed(let embed):
                appendEmbed(embed.displayLabel, embed.reference, context)
            case .audioEmbed(let embed):
                appendEmbed(embed.displayLabel, embed.reference, context)
            case .usdzEmbed(let embed):
                appendEmbed(embed.displayLabel, embed.reference, context)
            case .dataEmbed(let embed):
                appendEmbed(embed.displayLabel, embed.reference, context)
            case .pageEmbed(let embed):
                appendEmbed(embed.displayLabel, embed.reference, context)
            case .streamEmbed(let embed):
                var link = context
                link.isLink = true
                link.url = URL(string: embed.link)
                link.underline = false
                appendText(embed.displayLabel, link)
            case .softBreak:
                appendText(style.faces == nil ? "\n" : " ", context)
            case .hardBreak:
                // In a cell only `<br>` makes one, and a cell that holds one
                // draws in the wrapping grid, never in one-line clip text.
                appendText("\n", context)
            case .html(let raw):
                appendText(raw, context, color: style.mutedColor)
            case .math(let math):
                if let formula = MarkdownInlineRenderer.formulaAttachment(
                    latex: math.latex,
                    font: style.faces?.body ?? style.font,
                    theme: style.palette.renderTheme
                ) {
                    result.append(NSAttributedString(attachment: formula))
                } else {
                    appendText(math.source, context)
                }
            }
        }

        /// A path in a code span: the characters are the same in every look, so an answer that comes later moves none.
        private func appendPath(_ code: String, _ link: URL, look: PathLook, _ context: Context) {
            let font = style.faces?.body ?? style.font
            let run = PathRun(
                link: link, look: look, length: (code as NSString).length, gapFont: font,
                linkColor: style.linkColor, codeColor: style.codeColor
            )
            // The line's own attributes: a paragraph takes its style from its first character.
            let icon = NSMutableAttributedString(attachment: FileIconAttachment(path: run, capHeight: font.capHeight))
            icon.append(NSAttributedString(string: FileIconAttachment.gap))
            let whole = NSRange(location: 0, length: icon.length)
            icon.addAttributes(attributes(context), range: whole)
            icon.addAttribute(.font, value: run.font, range: whole)
            result.append(icon)
            var words = context
            words.isLink = look.opens
            words.url = look.opens ? link : nil
            append(.code(code), words)
        }

        private func appendText(_ text: String, _ context: Context, color: UIColor? = nil) {
            result.append(NSAttributedString(string: text, attributes: attributes(context, color: color)))
        }

        private func appendEmbed(_ label: String, _ reference: ResourceReference, _ context: Context) {
            var embed = context
            embed.isLink = true
            embed.url = ResourceReferenceURL.make(reference)
            embed.underline = false
            appendText(label, embed, color: embed.url == nil ? style.mutedColor : nil)
        }

        private func attributes(_ context: Context, color: UIColor? = nil) -> [NSAttributedString.Key: Any] {
            var attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: color ?? (context.isLink ? style.linkColor : style.color),
            ]
            if let paragraph = style.paragraph { attributes[.paragraphStyle] = paragraph }
            let traits = context.traits
            if let faces = style.faces {
                let face: UIFont? = switch (traits.contains(.bold), traits.contains(.italic)) {
                case (true, true): faces.boldItalic ?? faces.bold
                case (true, false): faces.bold
                case (false, true): faces.italic
                case (false, false): faces.body
                }
                attributes[.font] = face ?? faces.body
                // A family without an italic face slants the upright one.
                if traits.contains(.italic), (traits.contains(.bold) ? faces.boldItalic : faces.italic) == nil {
                    attributes[.obliqueness] = 0.2
                }
            } else {
                attributes[.font] = style.font
                var intent: InlinePresentationIntent = []
                if traits.contains(.bold) { intent.insert(.stronglyEmphasized) }
                if traits.contains(.italic) { intent.insert(.emphasized) }
                if intent == [.stronglyEmphasized, .emphasized] {
                    // UIKit draws a run with both intents in the regular face
                    // (it resolves either one alone), so bold italic is the
                    // font's own face, or bold slanted when it has none.
                    let descriptor = style.font.fontDescriptor
                    if let face = descriptor.withSymbolicTraits(descriptor.symbolicTraits.union([.traitBold, .traitItalic])) {
                        attributes[.font] = UIFont(descriptor: face, size: style.font.pointSize)
                        intent = []
                    } else {
                        intent = .stronglyEmphasized
                        attributes[.obliqueness] = 0.2
                    }
                }
                if !intent.isEmpty { attributes[.inlinePresentationIntent] = NSNumber(value: intent.rawValue) }
            }
            if traits.contains(.keyboard) {
                attributes[.font] = style.codeFont
                attributes[.obliqueness] = nil
                attributes[.backgroundColor] = MarkdownInlineRenderer.keycapFill(style.palette)
            } else if traits.contains(.highlight) {
                attributes[.backgroundColor] = MarkdownInlineRenderer.highlightFill(style.palette)
            }
            if traits.contains(.subscript) || traits.contains(.superscript), let font = attributes[.font] as? UIFont {
                attributes[.font] = font.withSize(font.pointSize * MarkdownInlineRenderer.scriptScale)
                attributes[.baselineOffset] = traits.contains(.superscript) ? font.pointSize * 0.35 : -font.pointSize * 0.15
            }
            if traits.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if context.underline || traits.contains(.underline) {
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            if let url = context.url { attributes[.link] = url }
            return attributes
        }
    }

    /// One inline formula drawn for a line of `font`: math set in TeX's text
    /// style at the size whose x-height matches the font's, its baseline on
    /// the text's. Nil when the formula does not render.
    ///
    /// No `.link` on an attachment: UIKit's long-press text drag removes an
    /// attachment inside a link twice and aborts with `NSRangeException`.
    static func formulaAttachment(latex: String, font: UIFont, theme: RenderTheme) -> InlineLatexTextAttachment? {
        guard let rendered = DocumentRenderPipeline.renderInlineLatexImage(
            text: latex,
            config: RenderConfiguration(
                fontSize: MathFont.shared.fontSize(matchingXHeightOf: font as CTFont),
                maxWidth: 1_000,
                theme: theme,
                displayMode: .inline
            )
        ) else { return nil }
        let attachment = InlineLatexTextAttachment(
            formulaLabel: FlatSegment.formulaAccessibilityLabel(for: latex),
            source: .init(latex: latex, font: font, theme: theme)
        )
        attachment.image = rendered.image
        attachment.bounds = CGRect(
            x: 0,
            y: -(rendered.size.height - rendered.baseline),
            width: rendered.size.width,
            height: rendered.size.height
        )
        return attachment
    }

    /// A link to a file or folder of the server, and the icon it leads with.
    private struct FileLink: Sendable {
        let url: URL
        /// Nil for a wiki link without an extension: it may name a session.
        let icon: FileIcon?
        /// Of a path in a code span.
        let look: PathLook?
    }

    private static let fileLinks = LockedMemo<String, FileLink?>(limit: 2_000)

    private static func fileLink(for destination: String?) -> FileLink? {
        guard let destination, destination.hasPrefix(ResourceReferenceURL.scheme) else { return nil }
        return fileLinks.value(for: destination) {
            guard let url = URL(string: destination), let reference = ResourceReferenceURL.parse(url) else { return nil }
            let path = reference.fileCandidatePath ?? reference.target
            let icon: FileIcon? = if reference.target.hasSuffix("/") {
                .folder
            } else if !(path as NSString).pathExtension.isEmpty {
                .forPath(path)
            } else {
                nil
            }
            return FileLink(url: url, icon: icon, look: reference.isWrittenPath ? ResourceReferenceURL.look(in: url) : nil)
        }
    }
}

/// An inline LaTeX image with a VoiceOver label fixed at creation.
///
/// Segments build off the main actor, where `accessibilityLabel`'s setter is
/// unavailable. UIKit reads the label on the main actor through this override.
final class InlineLatexTextAttachment: NSTextAttachment {
    /// What drew the image, so a reader that scales its text can draw the
    /// formula again at the new size. Not archived.
    struct Source {
        let latex: String
        let font: UIFont
        let theme: RenderTheme
    }

    private static let formulaLabelKey = "oppi.formulaLabel"
    private var formulaLabel: String
    private(set) var source: Source?

    override class var supportsSecureCoding: Bool { true }

    init(formulaLabel: String, source: Source? = nil) {
        self.formulaLabel = formulaLabel
        self.source = source
        super.init(data: nil, ofType: nil)
    }

    /// This formula drawn again for text `scale` times its size, or nil when
    /// it has no source or no longer renders.
    func scaled(by scale: CGFloat) -> InlineLatexTextAttachment? {
        guard let source else { return nil }
        return MarkdownInlineRenderer.formulaAttachment(
            latex: source.latex,
            font: source.font.withSize(source.font.pointSize * scale),
            theme: source.theme
        )
    }

    required init?(coder: NSCoder) {
        formulaLabel = coder.decodeObject(of: NSString.self, forKey: Self.formulaLabelKey) as String? ?? ""
        super.init(coder: coder)
    }

    override func encode(with coder: NSCoder) {
        super.encode(with: coder)
        coder.encode(formulaLabel as NSString, forKey: Self.formulaLabelKey)
    }

    override var accessibilityLabel: String? {
        get { formulaLabel }
        set { formulaLabel = newValue ?? "" }
    }

    // A formula cannot wrap. One wider than the line shrinks to fit it rather
    // than running past the text's edge, where it would be cut off.

    override func attachmentBounds(
        for textContainer: NSTextContainer?,
        proposedLineFragment lineFrag: CGRect,
        glyphPosition position: CGPoint,
        characterIndex charIndex: Int
    ) -> CGRect {
        fitted(to: lineFrag, in: textContainer)
    }

    override func attachmentBounds(
        for attributes: [NSAttributedString.Key: Any],
        location: any NSTextLocation,
        textContainer: NSTextContainer?,
        proposedLineFragment: CGRect,
        position: CGPoint
    ) -> CGRect {
        fitted(to: proposedLineFragment, in: textContainer)
    }

    private func fitted(to lineFragment: CGRect, in container: NSTextContainer?) -> CGRect {
        let available = lineFragment.width - 2 * (container?.lineFragmentPadding ?? 0)
        guard available > 0, bounds.width > available else { return bounds }
        let scale = available / bounds.width
        return CGRect(x: bounds.minX, y: bounds.minY * scale, width: available, height: bounds.height * scale)
    }
}
