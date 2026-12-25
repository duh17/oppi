import UIKit

// A plugin page's bar: its title's size, Edit, its server's pill, its own buttons, its holder's … menu, and Close.
extension PluginScreenViewController {
    /// A destination of its own that is a list has its title large over it. A page about one thing, a form, a
    /// document and one with a switcher under the bar keep it small.
    var hasLargeTitle: Bool {
        guard showsHost, !switcherInBand, !SystemVerticalBar.traitIsActive(traitCollection) else { return false }
        guard let content else { return true }
        return content.foot == nil && content.submit == nil && !content.sections.contains(where: isDocument)
    }

    /// Edit, or Done while editing; off while Done's order is on its way, and while a search
    /// shows only some of the items.
    func updatedEditItem() -> UIBarButtonItem {
        let editing = editOrder != nil
        editItem.title = editing ? String(localized: "Done") : String(localized: "Edit")
        editItem.style = editing ? .prominent : .plain
        editItem.isEnabled = sentOrder == nil && (editing || !isSearching)
        return editItem
    }

    /// The server menu's pill (on the Duo's rail, its symbol) for a page that is one of that
    /// menu's destinations: the shared switcher, with its servers and destinations. A route that
    /// owns the switcher for its pages gives its own.
    func serverPill() -> [UIBarButtonItem] {
        if let routed = (parent as? any PinnedServerRouting)?.hostSwitcherItem {
            switcher = nil
            return [routed]
        }
        guard let serverMenu, let server = hostServer else {
            switcher = nil
            return []
        }
        let joinsRail = SessionListBarItems.joinsRail(traitCollection)
        let model = HostSwitcherModel(
            coordinator: coordinator, serverStore: coordinator.serverStore, navigation: root.navigation,
            current: server, destination: serverMenu
        )
        if let switcher, switcher.joinsRail == joinsRail {
            switcher.update(model)
        } else {
            switcher = SessionListServerSwitcher(model: model, joinsRail: joinsRail)
        }
        guard let item = switcher?.item else { return [] }
        return [joinsRail ? SessionListBarItems.railItem(item, priority: .keep) : item]
    }

    /// One bar button per id, kept across passes so an open menu or a highlight survives.
    func barButton(_ item: PluginScreenPage.BarItem) -> UIBarButtonItem {
        let button = barButtons[item.id] ?? UIBarButtonItem()
        barButtons[item.id] = button
        button.title = item.title
        button.image = item.symbol.flatMap { UIImage(systemName: $0) }
        button.accessibilityLabel = item.title
        button.accessibilityIdentifier = "screen.\(entry).\(page).bar.\(item.id)"
        button.style = PageButtonMeaning(word: item.meaning, isDestructive: false) == .main ? .prominent : .plain
        button.isEnabled = item.disabled != true && !pending.contains(item.id) && content?.state == nil
        button.primaryAction = UIAction(title: item.title, image: button.image) { [weak self] _ in
            let about = self?.lockTarget(ofRow: nil)
            if let page = item.present { self?.present(page: page, about: about) }
            if let page = item.push { self?.open(page: page, about: about) }
            if let action = item.action { self?.act(action, row: item.id, section: nil) }
        }
        return button
    }

    /// The page's … menu: what its holder adds (`pinMenu`), read each time it opens.
    func moreButton() -> UIBarButtonItem {
        if let button = barButtons["\u{1}more"] { return button }
        let menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            MainActor.assumeIsolated { completion(self?.pinMenu?() ?? []) }
        }])
        let button = UIBarButtonItem(title: String(localized: "More"), image: .icon(.actionMore), menu: menu)
        button.accessibilityIdentifier = "screen.\(entry).\(page).more"
        barButtons["\u{1}more"] = button
        return button
    }

    func closeButton() -> UIBarButtonItem {
        let button = barButtons["\u{1}close"] ?? UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.close()
        })
        button.accessibilityIdentifier = "screen.\(entry).\(page).close"
        barButtons["\u{1}close"] = button
        return button
    }
}
