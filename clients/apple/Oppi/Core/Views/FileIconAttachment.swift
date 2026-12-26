import UIKit

/// The icon before a file's name in a line of text, from the table Files draws
/// its rows with (`FileIcon`): decoration, so nothing copies or speaks it.
///
/// `gap` follows it, a space no line breaks at, so the icon stays on the line
/// its name starts on. Neither carries the name's link (see
/// `MarkdownInlineRenderer.formulaAttachment`). Two icons that look the same
/// are equal: a streamed line is built again at each tick, and one whose icons
/// compared as new would be laid out again whole.
final class FileIconAttachment: NSTextAttachment {
    static let gap = "\u{00A0}"

    private struct Look: Hashable {
        let symbolName: String
        let assetName: String?
        let color: UIColor
        /// The box it is drawn in, a square on the text's cap height.
        let side: CGFloat
        /// Of a path in a code span.
        var link: URL?
        var path: PathLook?
    }

    private let icon: FileIcon
    private let capHeight: CGFloat
    private let look: Look?
    /// The path in a code span this icon leads, drawn or not.
    let path: PathRun?

    private static let drawn = LockedMemo<Look, UIImage?>(limit: 400)

    /// `icon` for text whose capitals are `capHeight` high; nil where it has no picture.
    init?(icon: FileIcon, capHeight: CGFloat) {
        self.icon = icon
        self.capHeight = capHeight
        path = nil
        let look = Look(
            symbolName: icon.symbolName, assetName: icon.assetName, color: icon.color, side: round(capHeight * 1.25)
        )
        self.look = look
        super.init(data: nil, ofType: nil)
        guard look.side > 0, let picture = Self.picture(look) else { return nil }
        draw(picture, side: look.side)
    }

    /// The icon before a path in a code span, of no width where the path has none.
    init(path: PathRun, capHeight: CGFloat) {
        let named = ResourceReferenceURL.parse(path.link)?.fileCandidatePath ?? ""
        let icon = path.look == .directory ? FileIcon.folder : .forPath(named)
        self.icon = icon
        self.capHeight = capHeight
        self.path = path
        let look = Look(
            symbolName: icon.symbolName, assetName: icon.assetName, color: icon.color, side: round(capHeight * 1.25)
        )
        self.look = Look(
            symbolName: look.symbolName, assetName: look.assetName, color: look.color, side: look.side, link: path.link, path: path.look
        )
        super.init(data: nil, ofType: nil)
        if path.look.hasIcon, let picture = Self.picture(look) {
            draw(picture, side: look.side)
        } else {
            image = Self.nothing
            bounds = CGRect(x: 0, y: 0, width: PathRun.noRoom, height: PathRun.noRoom)
        }
    }

    private func draw(_ picture: UIImage, side: CGFloat) {
        image = picture
        let fit = side / max(picture.size.width, picture.size.height, 1)
        let size = CGSize(width: picture.size.width * fit, height: picture.size.height * fit)
        bounds = CGRect(x: 0, y: (capHeight - size.height) / 2, width: size.width, height: size.height)
    }

    func showing(_ path: PathRun) -> FileIconAttachment {
        FileIconAttachment(path: path, capHeight: capHeight)
    }

    /// The same icon for text `scale` times the size.
    func scaled(by scale: CGFloat) -> FileIconAttachment? {
        if let path { return FileIconAttachment(path: path.scaled(by: scale), capHeight: capHeight * scale) }
        return FileIconAttachment(icon: icon, capHeight: capHeight * scale)
    }

    private static let nothing = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }

    private static func picture(_ look: Look) -> UIImage? {
        drawn.value(for: look) {
            let picture = look.assetName.flatMap(UIImage.init(named:)) ?? UIImage(
                systemName: look.symbolName,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: look.side * 0.72, weight: .medium)
            )
            return picture?.withTintColor(look.color, renderingMode: .alwaysOriginal)
        }
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? FileIconAttachment, let look else { return self === object as AnyObject? }
        return look == other.look
    }

    /// The name beside it says what it is.
    override var accessibilityLabel: String? {
        get { nil }
        set {}
    }

    override var hash: Int { look.hashValue }

    required init?(coder: NSCoder) {
        icon = FileIcon.forPath("")
        capHeight = 0
        look = nil
        path = nil
        super.init(coder: coder)
    }
}

extension NSAttributedString {
    /// This text without its file icons, or nil when it has none.
    func removingFileIcons() -> NSAttributedString? {
        var icons: [NSRange] = []
        enumerateAttribute(.attachment, in: NSRange(location: 0, length: length)) { value, range, _ in
            guard value is FileIconAttachment else { return }
            let after = NSRange(location: NSMaxRange(range), length: 1)
            let hasGap = NSMaxRange(after) <= length && (string as NSString).substring(with: after) == FileIconAttachment.gap
            icons.append(NSRange(location: range.location, length: range.length + (hasGap ? 1 : 0)))
        }
        guard !icons.isEmpty else { return nil }
        let text = NSMutableAttributedString(attributedString: self)
        for range in icons.reversed() { text.deleteCharacters(in: range) }
        return text
    }

    /// The words of `range`: what a person copies, quotes or hears.
    func words(in range: NSRange) -> String {
        let part = attributedSubstring(from: range)
        return (part.removingFileIcons() ?? part).string
    }
}

extension UITextView {
    /// Copies the selection without its file icons; false when it has none, for the system's own Copy.
    func copiesWithoutFileIcons() -> Bool {
        guard let text = attributedText, selectedRange.length > 0, NSMaxRange(selectedRange) <= text.length,
              let words = text.attributedSubstring(from: selectedRange).removingFileIcons() else { return false }
        UIPasteboard.general.setObjects([words])
        return true
    }
}
