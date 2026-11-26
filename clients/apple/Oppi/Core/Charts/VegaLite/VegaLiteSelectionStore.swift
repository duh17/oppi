import UIKit

/// The selections of one Markdown document or chat message (view grammar
/// §3): a param name is shared by every Vega-Lite block of the document, so
/// a scrub on the pace chart moves the HR chart's cursor. Selections are
/// device-local and never leave the app; they start empty whenever the
/// document is shown anew.
///
/// The scope is the nearest superview that is a `VegaLiteSelectionScope`
/// (a chat message's Markdown view, the full-screen Markdown reader); a
/// block with none keeps its own store.
@MainActor
final class VegaLiteSelectionStore {
    private(set) var selections: VegaLiteSelections = [:]
    private let observers = NSHashTable<AnyObject>.weakObjects()

    /// Sets each named selection (nil empties it) and tells every block once.
    func update(_ changes: [String: VegaLiteSelection?]) {
        var changed = Set<String>()
        for (name, value) in changes where selections[name] != value {
            selections[name] = value
            changed.insert(name)
        }
        notify(changed)
    }

    /// Empties every selection: the document is showing different content.
    func reset() {
        let names = Set(selections.keys)
        selections = [:]
        notify(names)
    }

    func addObserver(_ observer: VegaLiteSelectionObserver) {
        observers.add(observer)
    }

    func removeObserver(_ observer: VegaLiteSelectionObserver) {
        observers.remove(observer)
    }

    private func notify(_ names: Set<String>) {
        guard !names.isEmpty else { return }
        for case let observer as VegaLiteSelectionObserver in observers.allObjects {
            observer.selectionsChanged(names)
        }
    }
}

@MainActor
protocol VegaLiteSelectionObserver: AnyObject {
    func selectionsChanged(_ names: Set<String>)
}

/// A view whose Vega-Lite blocks share selections by param name.
@MainActor
protocol VegaLiteSelectionScope: AnyObject {
    var vegaLiteSelections: VegaLiteSelectionStore { get }
}

extension UIView {
    /// The selections of the document this view is drawn in, if any.
    var enclosingVegaLiteSelections: VegaLiteSelectionStore? {
        var view = superview
        while let current = view {
            if let scope = current as? VegaLiteSelectionScope { return scope.vegaLiteSelections }
            view = current.superview
        }
        return nil
    }
}
