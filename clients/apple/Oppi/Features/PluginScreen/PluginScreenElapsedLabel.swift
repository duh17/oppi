import UIKit

/// A running item's count from its `since` (`ElapsedCount`), in digits that keep their width so
/// the line does not shift as they change; or how long ago an item's `at` was. The page's one clock advances it
/// (`PluginScreenViewController.tickElapsed`); the label keeps no timer of its own.
final class PluginScreenElapsedLabel: UILabel {
    let start: Date
    let isPast: Bool

    /// The time `row` shows; nil for one with none.
    convenience init?(_ row: PluginScreenRow, color: UIColor) {
        guard let time = row.since ?? row.at else { return nil }
        self.init(start: ElapsedCount.start(epochMilliseconds: time), isPast: row.since == nil, color: color)
    }

    init(start: Date, isPast: Bool = false, color: UIColor) {
        self.start = start
        self.isPast = isPast
        super.init(frame: .zero)
        font = isPast ? .scaled(.caption1) : .scaled(.footnote, .regular, monospacedDigits: true)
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
        let text = isPast ? start.relativeString(relativeTo: now) : ElapsedCount.text(since: start, at: now)
        if self.text != text { self.text = text }
    }
}

// The page's one clock moves these labels on (`updateClock`).
extension PluginScreenViewController {
    /// Whether the page's clock runs now.
    var isCounting: Bool { clock != nil }

    /// Advances every count the list shows to `now`, and what their rows say to VoiceOver: text
    /// only, no row is configured again.
    func tickElapsed(at now: Date) {
        for cell in collectionView.visibleCells {
            let labels = Self.elapsedLabels(in: cell)
            guard !labels.isEmpty else { continue }
            for label in labels { label.refresh(at: now) }
            if let cell = cell as? SidebarListCell,
               let path = collectionView.indexPath(for: cell),
               let id = dataSource?.itemIdentifier(for: path)?.pageItem,
               let row = locate(id)?.row {
                (cell.element.isHidden ? cell : cell.element).accessibilityValue = itemValue(row, at: now)
            }
        }
    }

    private static func elapsedLabels(in view: UIView) -> [PluginScreenElapsedLabel] {
        view.subviews.flatMap { subview in
            (subview as? PluginScreenElapsedLabel).map { [$0] } ?? elapsedLabels(in: subview)
        }
    }
}
