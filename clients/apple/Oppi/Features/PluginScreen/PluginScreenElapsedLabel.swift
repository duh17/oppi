import UIKit

/// A running item's count from its `since` (`ElapsedCount`), in digits that keep their width so
/// the line does not shift as they change. The page's one clock advances it
/// (`PluginScreenViewController.tickElapsed`); the label keeps no timer of its own.
final class PluginScreenElapsedLabel: UILabel {
    let start: Date

    init(start: Date, color: UIColor) {
        self.start = start
        super.init(frame: .zero)
        font = UIFont.scaled(.footnote, .regular, monospacedDigits: true)
        adjustsFontForContentSizeCategory = true
        textColor = color
        numberOfLines = 1
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        // The row's element speaks the count; the label is only its picture.
        isAccessibilityElement = false
        refresh(at: Date())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The count at `now`.
    func refresh(at now: Date) {
        let text = ElapsedCount.text(since: start, at: now)
        if self.text != text { self.text = text }
    }
}
