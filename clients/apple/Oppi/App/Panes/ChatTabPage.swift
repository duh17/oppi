import UIKit

/// A page that at times waits for one button (an editor's Done, a form's Save). In a chat's tab, where no page has a
/// bar, the chat's own bar is the page's that long: Back, the page's name, its … and that button.
@MainActor
protocol EditsInTab: UIViewController {
    var isEditingInTab: Bool { get }
}

/// A bar's own way out (Back, Close, a form's Cancel), which the chat's Back stands for in a tab.
final class LeaveBarButtonItem: UIBarButtonItem {}

/// The page in front inside a chat's tab. It has no bar of its own there (`RouterNavigationController.isChatTab`), so
/// the chat's bar says its name, goes its way back, and lists its buttons.
@MainActor
struct ChatTabPage {
    /// One step back inside the tab.
    enum Step {
        /// The search in the page's bar ends.
        case search(UISearchController)
        /// The search in the page's own row ends.
        case rowSearch(any RowSearching)
        /// The page has a place of its own to go back to (`UINavigationItem.backAction`): a folder, a web page's last.
        case place(UIAction)
        /// The page leaves, for the one it was opened from.
        case page(UIViewController)
    }

    let stack: UINavigationController

    private var screen: UIViewController? { stack.topViewController }
    private var root: UIViewController? { stack.viewControllers.first }

    /// Behind a lock the page says nothing of itself.
    var isCovered: Bool { screen.map(Self.covers) ?? true }

    /// The first page's title, where it stands now.
    var rootName: String? { isCovered ? nil : root.flatMap(Self.title) }

    /// The page's title once it is deeper in the tab than where the tab opened.
    var deeperName: String? {
        guard !isCovered, let screen else { return nil }
        return screen !== root || screen.navigationItem.backAction != nil ? Self.title(of: screen) : nil
    }

    var step: Step? {
        guard let screen else { return nil }
        if let search = screen.navigationItem.searchController, search.isActive { return .search(search) }
        if let row = screen as? any RowSearching, row.isSearchingInRow { return .rowSearch(row) }
        if let place = screen.navigationItem.backAction { return .place(place) }
        return screen === root ? nil : stack.viewControllers.dropLast().last.map { .page($0) }
    }

    /// What VoiceOver says for Back while it goes one step back.
    var stepLabel: String? {
        switch step {
        case nil: nil
        case .search?, .rowSearch?: String(localized: "End Search")
        case .place(let action)?: Self.back(to: action.title)
        case .page(let below)?: Self.back(to: Self.covers(below) ? nil : Self.title(of: below))
        }
    }

    /// A search in the page's bar brings it for its field.
    var needsBar: Bool { screen?.navigationItem.searchController?.isActive == true }

    /// The page is being edited or waits for an answer: the chat's bar is this page's alone.
    var isEdited: Bool { !isCovered && screen.map(Self.isEdited) == true }

    /// The button that ends it: the page's prominent one, at its bar's end.
    var done: UIBarButtonItem? { isEdited ? allButtons.last { $0.style == .prominent } : nil }

    /// Tells two states of it apart.
    var doneKey: String? { isEdited ? "\(done?.title ?? ""), \(done?.isEnabled == true)" : nil }

    /// What the … offers while this page is shown.
    enum Actions {
        case none
        /// Its one button, which takes the …'s place.
        case only(UIAction)
        case menu

        /// Tells two of them apart.
        var key: String? {
            switch self {
            case .none: nil
            case .only(let action): "\(action.title), \(action.attributes.rawValue)"
            case .menu: ""
            }
        }
    }

    var actions: Actions {
        guard hasRows else { return .none }
        let rows = rows
        guard rows.count == 1, let only = rows.first as? UIAction, only.image != nil else { return rows.isEmpty ? .none : .menu }
        return .only(only)
    }

    /// The page's rows as a menu of its own, headed by `name`: a reader's first few as pictures nearest the thumb, the
    /// rest as rows, the files before and after side by side, and last what the page keeps in its own ….
    func menu(titled name: String) -> [UIMenuElement] {
        let rows = taggedRows
        var pictures = [ReaderBarAction.edit, .find, .copy, .share].compactMap { action in
            rows.first { $0.action == action && ($0.element as? UIAction)?.image != nil }?.element
        }
        // Fewer than three are no row of pictures.
        if pictures.count < 3 { pictures = [] }
        var pair = rows.filter { $0.action == .previousFile || $0.action == .nextFile }.map(\.element)
        if pair.count < 2 { pair = [] }
        let customize = rows.map(\.element).filter { ($0 as? UIAction)?.accessibilityIdentifier == ReaderBar.customizeIdentifier }
        for case let action as UIAction in customize { action.title = ReaderBar.customizeInTab }
        let own = rows.map(\.element).filter { $0 is UIDeferredMenuElement }
        let placed = Set((pictures + pair + customize + own).map(ObjectIdentifier.init))
        let rest = rows.map(\.element).filter { !placed.contains(ObjectIdentifier($0)) }

        var sections: [UIMenu] = []
        func add(_ children: [UIMenuElement], size: UIMenu.ElementSize = .automatic) {
            guard !children.isEmpty else { return }
            let section = UIMenu(title: sections.isEmpty ? name : "", options: .displayInline, children: children)
            section.preferredElementSize = size
            if sections.isEmpty { section.accessibilityIdentifier = "chat.page.menu" }
            sections.append(section)
        }
        // The system names three in a row, and draws four without names.
        add(pictures, size: pictures.count == 3 ? .medium : .small)
        add(rest)
        add(pair, size: .medium)
        add(own + customize)
        return sections
    }

    /// The page's buttons as menu rows, leading to trailing, then its own … menu. None while they are on a bar.
    var rows: [UIMenuElement] { taggedRows.map(\.element) }

    private var taggedRows: [(element: UIMenuElement, action: ReaderBarAction?)] {
        guard !isCovered, !needsBar, let screen else { return [] }
        var rows: [(element: UIMenuElement, action: ReaderBarAction?)] = []
        if let search = screen.navigationItem.searchController {
            let begin = UIAction(title: String(localized: "Search"), image: .icon(.actionSearch)) { [weak screen] _ in
                if let screen { ScreenSearchController.begin(search, on: screen) }
            }
            begin.accessibilityIdentifier = "chat.page.search"
            rows.append((begin, nil))
        }
        for item in buttons {
            // The page's own … is this menu.
            if item.image == .icon(.actionMore), item.primaryAction == nil, let menu = item.menu {
                rows += menu.children.map { ($0, nil) }
            } else if let row = item.menuRow() {
                // A group in the group would cut it in two, each under the page's name.
                let group = (row as? UIMenu).flatMap { $0.options.contains(.displayInline) ? $0.children : nil }
                rows += (group ?? [row]).map { ($0, item.readerAction) }
            } else if let says = item.customView?.accessibilityLabel {
                // It only says something, such as an editor's save status.
                rows.append((UIAction(title: says, attributes: .disabled) { _ in }, nil))
            } else {
                ClientLog.error("ChatTabs", "A page's bar item has no menu row", metadata: ["item": item.accessibilityIdentifier ?? ""])
            }
        }
        return rows + items.compactMap(\.additionalOverflowItems).map { ($0, nil) }
    }

    /// Whether `rows` holds any, without building them.
    var hasRows: Bool {
        guard !isCovered, !needsBar, let screen else { return false }
        return screen.navigationItem.searchController != nil || !buttons.isEmpty
            || items.contains { $0.additionalOverflowItems != nil }
    }

    /// The stacks inside the page, a reader's own.
    var innerStacks: [UINavigationController] { screen.map(Self.innerStacks) ?? [] }

    /// The page's navigation item, then those of the stacks inside it.
    private var items: [UINavigationItem] {
        [screen?.navigationItem].compactMap(\.self) + innerStacks.compactMap(\.topViewController?.navigationItem)
    }

    /// Leading to trailing. A bar's items and its groups are two lists, and neither always holds the other's.
    private var buttons: [UIBarButtonItem] {
        let done = done
        return allButtons.filter { $0 !== done }
    }

    private var allButtons: [UIBarButtonItem] {
        var found: [UIBarButtonItem] = []
        for item in items {
            found += item.leftBarButtonItems ?? []
            found += item.leadingItemGroups.flatMap(\.barButtonItems)
            found += (item.rightBarButtonItems ?? []).reversed()
            found += item.trailingItemGroups.flatMap(\.barButtonItems)
            found += item.pinnedTrailingGroup?.barButtonItems ?? []
        }
        var seen: Set<ObjectIdentifier> = []
        return found.filter { button in
            !(button is LeaveBarButtonItem) && !button.isHidden && !button.isSpace
                && seen.insert(ObjectIdentifier(button)).inserted
        }
    }

    private static func back(to name: String?) -> String {
        name.flatMap { $0.isEmpty ? nil : String(localized: "Back to \($0)") } ?? String(localized: "Back")
    }

    private static func title(of screen: UIViewController) -> String? {
        [screen.title, screen.navigationItem.title].compactMap(\.self).first { !$0.isEmpty }
    }

    private static func covers(_ screen: UIViewController) -> Bool {
        screen is ScopedLockCoverViewController || screen.children.contains(where: covers)
    }

    private static func isEdited(_ screen: UIViewController) -> Bool {
        screen.isEditing || (screen as? EditsInTab)?.isEditingInTab == true || screen.children.contains(where: isEdited)
    }

    private static func innerStacks(in screen: UIViewController) -> [UINavigationController] {
        screen.children.flatMap { child in
            (child as? UINavigationController).map { [$0] } ?? innerStacks(in: child)
        }
    }
}

extension UIViewController {
    /// The chat's tab this screen is in, on its stack or inside one of its pages.
    var chatTab: RouterNavigationController? {
        var next = parent
        while let current = next {
            if let stack = current as? RouterNavigationController { return stack.isChatTab ? stack : nil }
            next = current.parent
        }
        return nil
    }
}

extension UIBarButtonItem {
    fileprivate var isSpace: Bool {
        title == nil && image == nil && customView == nil && primaryAction == nil && action == nil && menu == nil
            && menuRepresentation == nil && accessibilityLabel == nil
    }

    /// The button as a menu row that does what it does: the row it brings for a crowded bar (`menuRepresentation`),
    /// else its menu as a submenu, else its action; one with both is a row of each. Nil for a view of its own that
    /// is no control.
    func menuRow(title: String? = nil, image: UIImage? = nil, identifier: String? = nil) -> UIMenuElement? {
        if let menuRepresentation { return menuRepresentation }
        let control = customView as? UIControl
        let button = customView as? UIButton
        let title = [title, self.title, primaryAction?.title, accessibilityLabel, control?.accessibilityLabel]
            .compactMap { $0 }.first { !$0.isEmpty } ?? ""
        let image = image ?? self.image ?? primaryAction?.image ?? button?.configuration?.image
        let identifier = identifier ?? accessibilityIdentifier ?? control?.accessibilityIdentifier
        let menu = (menu ?? button?.menu).map { menu in
            let submenu = UIMenu(title: title, image: image, children: menu.children)
            submenu.accessibilityIdentifier = identifier
            return submenu
        }
        let acts = primaryAction != nil || action != nil || (control != nil && button?.showsMenuAsPrimaryAction != true)
        guard acts else { return menu }
        let row = UIAction(
            title: title, image: image, attributes: isEnabled && control?.isEnabled != false ? [] : .disabled,
            state: isSelected ? .on : .off
        ) { _ in
            if let primary = self.primaryAction {
                primary.performWithSender(self, target: nil)
            } else if let action = self.action {
                UIApplication.shared.sendAction(action, to: self.target, from: self, for: nil)
            } else {
                control?.sendActions(for: button == nil ? .primaryActionTriggered : .touchUpInside)
            }
        }
        row.accessibilityIdentifier = identifier
        return menu.map { UIMenu(options: .displayInline, children: [row, $0]) } ?? row
    }
}

extension UIViewController {
    /// What a popover asked for by `item` points at: `item`, or in a chat's tab the … that holds it. Nil where neither
    /// is on screen (a bar item crowded into its bar's own …, a row that scrolled away).
    func shownAnchor(for item: (any UIPopoverPresentationControllerSourceItem)?) -> (any UIPopoverPresentationControllerSourceItem)? {
        guard let view = viewIfLoaded else { return nil }
        return [item, chatTab?.menuAnchor?()].compactMap(\.self).first { item in
            if let anchor = item as? UIView { return anchor.window != nil }
            guard let frame = item.frame(in: view) else { return false }
            return !frame.isNull && !frame.isEmpty
        }
    }
}
