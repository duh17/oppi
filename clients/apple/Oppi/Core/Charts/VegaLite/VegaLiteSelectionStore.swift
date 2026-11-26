import UIKit

/// What the blocks of one Markdown document or chat message share (view
/// grammar §3, `VegaLiteLinking`): the scrub (a chart's x value, a shared
/// crosshair) and the highlight (a tapped item's categories). Every block
/// with a column of a shared name follows. Shared values are device-local
/// and never leave the app; they start empty whenever the document is shown
/// anew.
///
/// The scope is the nearest superview that is a `VegaLiteSelectionScope`
/// (a chat message's Markdown view, the full-screen Markdown reader); a
/// block with none keeps its own store, so two messages never link.
@MainActor
final class VegaLiteSelectionStore {
    /// Fields one block shares, and which block: it does not follow itself.
    struct Shared: Equatable {
        let fields: VegaLiteLinkFields
        let source: ObjectIdentifier
    }

    enum Change { case scrub, highlight }

    private(set) var scrub: Shared?
    private(set) var highlight: Shared?
    private let observers = NSHashTable<AnyObject>.weakObjects()

    /// Sets the scrub from `source`; nil (or no fields) clears it.
    func setScrub(_ fields: VegaLiteLinkFields?, from source: AnyObject) {
        let next = fields.flatMap { $0.isEmpty ? nil : Shared(fields: $0, source: ObjectIdentifier(source)) }
        guard next != scrub else { return }
        scrub = next
        notify(.scrub)
    }

    /// A tap's highlight from `source`: the same fields again, or none,
    /// clear it.
    func toggleHighlight(_ fields: VegaLiteLinkFields?, from source: AnyObject) {
        let next = fields.flatMap { $0.isEmpty || $0 == highlight?.fields ? nil : Shared(fields: $0, source: ObjectIdentifier(source)) }
        guard next != highlight else { return }
        highlight = next
        notify(.highlight)
    }

    /// Clears both: the document is showing different content.
    func reset() {
        let had = (scrub != nil, highlight != nil)
        scrub = nil
        highlight = nil
        if had.0 { notify(.scrub) }
        if had.1 { notify(.highlight) }
    }

    func addObserver(_ observer: VegaLiteSelectionObserver) {
        observers.add(observer)
    }

    func removeObserver(_ observer: VegaLiteSelectionObserver) {
        observers.remove(observer)
    }

    private func notify(_ change: Change) {
        for case let observer as VegaLiteSelectionObserver in observers.allObjects {
            observer.linkChanged(change)
        }
    }
}

/// One colour per category across the charts of one message or note, the
/// scope blocks link in: each category gets the next of the theme's
/// categorical colours (`RenderTheme.categoricalAccents`) the first time a
/// chart draws it, and keeps it for every chart after, so "opus" is one
/// colour wherever it appears. Device-local, like the selections.
@MainActor
final class VegaLiteCategoryColors {
    private var indices: [VegaLiteValue: Int] = [:]

    /// Each of `categories`' palette index, assigning the next free one to a
    /// category no chart drew yet.
    func assign(_ categories: [VegaLiteValue]) -> [VegaLiteValue: Int] {
        var assigned: [VegaLiteValue: Int] = [:]
        for category in categories {
            let index = indices[category] ?? indices.count
            indices[category] = index
            assigned[category] = index
        }
        return assigned
    }
}

@MainActor
protocol VegaLiteSelectionObserver: AnyObject {
    func linkChanged(_ change: VegaLiteSelectionStore.Change)
}

/// A view whose blocks link with each other.
@MainActor
protocol VegaLiteSelectionScope: AnyObject {
    var vegaLiteSelections: VegaLiteSelectionStore { get }
}

extension UIView {
    /// The store of the document this view is drawn in, if any.
    var enclosingVegaLiteSelections: VegaLiteSelectionStore? {
        var view = superview
        while let current = view {
            if let scope = current as? VegaLiteSelectionScope { return scope.vegaLiteSelections }
            view = current.superview
        }
        return nil
    }
}
