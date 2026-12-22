import UIKit

/// How a tool row, cell or reader shows a command or script that can still be
/// streaming in: plain while it grows, then coloured once, in place.
extension UITextView {
    /// Shows `text` uncoloured. When the view already shows the start of it
    /// plain, only the new tail is appended, so what is painted, the scroll
    /// position and a selection stay.
    func showPlainCode(_ text: String, font: UIFont, color: UIColor) {
        let storage = textStorage
        let plain: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        guard showsPlainCode(font: font, color: color), text.utf16.starts(with: storage.string.utf16) else {
            attributedText = NSAttributedString(string: text, attributes: plain)
            return
        }
        let tail = (text as NSString).substring(from: storage.length)
        if !tail.isEmpty {
            storage.append(NSAttributedString(string: tail, attributes: plain))
        }
    }

    /// Shows a finished highlight. When the view already shows its text, only
    /// the colours change: nothing moves, and a selection stays.
    func showHighlightedCode(_ highlighted: NSAttributedString) {
        let storage = textStorage
        // Literal, not canonical: the ranges below are UTF-16 offsets.
        guard (storage.string as NSString).isEqual(to: highlighted.string) else {
            attributedText = highlighted
            return
        }
        storage.beginEditing()
        highlighted.enumerateAttribute(
            .foregroundColor, in: NSRange(location: 0, length: highlighted.length)
        ) { color, range, _ in
            if let color { storage.addAttribute(.foregroundColor, value: color, range: range) }
        }
        storage.endEditing()
    }

    /// Whether all the shown text is in `color`. Only its first character's font
    /// is compared: the system swaps in another font for emoji and symbols.
    private func showsPlainCode(font: UIFont, color: UIColor) -> Bool {
        let whole = NSRange(location: 0, length: textStorage.length)
        guard whole.length > 0,
              textStorage.attribute(.font, at: 0, effectiveRange: nil) as? UIFont == font else { return false }
        var plain = NSRange()
        let shown = textStorage.attribute(.foregroundColor, at: 0, longestEffectiveRange: &plain, in: whole)
        return shown as? UIColor == color && plain == whole
    }
}
