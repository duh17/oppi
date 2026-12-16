import Foundation

/// Where a dictation take goes in the local home's text: at the cursor,
/// replacing a selection, with a space on either side where words would
/// otherwise run together.
struct LocalDictationInsertion: Equatable {
    /// The text before the insertion point; the take's prefix
    /// (`ComposerShared.dictationPrefix`) adds the space after it.
    let before: String
    /// The text after the insertion point (and after any selection).
    let after: String

    /// Splits `text` at `selection` (UTF-16, as `UITextView.selectedRange`),
    /// clamped to the text.
    init(text: String, selection: NSRange) {
        let string = text as NSString
        let start = min(max(0, selection.location), string.length)
        let end = min(start + max(0, selection.length), string.length)
        before = string.substring(to: start)
        after = string.substring(from: end)
    }

    /// `taken` is the take's text with its prefix (what `ComposerShared`
    /// hands its `setText`); the rest of the text follows it, a space apart
    /// unless it starts with whitespace or punctuation.
    func joined(_ taken: String) -> String {
        guard let first = after.unicodeScalars.first, !taken.isEmpty,
              taken.last?.isWhitespace == false,
              !CharacterSet.whitespacesAndNewlines.contains(first),
              !CharacterSet.punctuationCharacters.contains(first) else {
            return taken + after
        }
        return taken + " " + after
    }
}
