import UIKit

/// Find and Outline: the bar items a file reader shows, and what they do. The
/// body owns both (its `findableContent`, `ReaderBody`); the reader only places
/// the buttons.
extension FullScreenCodeViewController: FindHosting {
    var findableContent: (any FindableContent)? { installedBodyView?.findableContent }

    override var canBecomeFirstResponder: Bool { true }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        syncContentPopGesture(onScreen: true)
        claimFindFocus()
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        canPerformFind(action) ?? super.canPerformAction(action, withSender: sender)
    }

    override func find(_ sender: Any?) { performFind(forward: nil) }
    override func findNext(_ sender: Any?) { performFind(forward: true) }
    override func findPrevious(_ sender: Any?) { performFind(forward: false) }

    /// Find and Outline for the reader's bar, or the embedding screen's
    /// (`barOffers`), where `available` (`ReaderBarAction.available`) says the
    /// content and the installed body offer them.
    func makeReaderNavigationItems(
        palette: ThemePalette,
        available: Set<ReaderBarAction>
    ) -> [ReaderBarAction: [UIBarButtonItem]] {
        var items: [ReaderBarAction: [UIBarButtonItem]] = [:]
        if available.contains(.find) {
            // One item for every bar pass: a pass that runs as the button is
            // touched (a pane taking focus) keeps the touched button and its tap.
            let find = findBarItem ?? railItem(symbol: "magnifyingglass", title: String(localized: "Find"), action: #selector(showFind))
            find.accessibilityIdentifier = "fileViewer.find.button"
            find.tintColor = palette.ui.fgDim
            findBarItem = find
            items[.find] = [find]
        }
        outlineBarItem = nil
        if available.contains(.outline) {
            let outline = railItem(symbol: "list.bullet.indent", title: String(localized: "Outline"), action: #selector(showOutline))
            outline.accessibilityIdentifier = "fileViewer.outline.button"
            outline.tintColor = palette.ui.fgDim
            // Folded into the "…", Outline keeps its identifier and its action.
            let menuAction = UIAction(title: String(localized: "Outline"), image: outline.image) { [weak self] _ in
                self?.showOutline()
            }
            menuAction.accessibilityIdentifier = "fileViewer.outline.button"
            outline.menuRepresentation = menuAction
            outlineBarItem = outline
            items[.outline] = [outline]
        }
        return items
    }

    /// A reader control as a bar item: Find, Outline, and the side rail's
    /// floating controls. Which ones a narrow bar keeps is the Reader Bar
    /// order's call (`ReaderBar.trailingItems`).
    func railItem(symbol: String, title: String, action: Selector) -> UIBarButtonItem {
        let item = UIBarButtonItem(image: UIImage(systemName: symbol), style: .plain, target: self, action: action)
        item.title = title
        item.accessibilityLabel = title
        return item
    }

    @objc private func showFind() {
        performFind(forward: nil)
    }

    @objc private func showOutline() {
        guard let item = outlineBarItem else { return }
        installedBodyView?.presentOutline(from: contentHostController ?? self, sourceItem: item)
    }
}
