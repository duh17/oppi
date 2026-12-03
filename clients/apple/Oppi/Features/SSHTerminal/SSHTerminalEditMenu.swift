import UIKit

/// The grid's edit menus (`SSHTerminalGridView.editMenuInteraction`): what a
/// dragged selection and a held cell offer, built from what they hold.
extension SSHTerminalGridView {
    /// A dragged selection's menu: the mic and Comment, then Copy.
    static func selectionMenu(comment: [UIMenuElement], copy: @escaping () -> Void) -> UIMenu {
        UIMenu(children: comment + [UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in copy() }])
    }

    /// The items a hold menu shows, in order: Select Text while a program takes
    /// the mouse (`selectText`), first since a phone's menu shows only its first
    /// few and a drag goes to that program; Open, the pane choices, Copy Link,
    /// the mic and Comment (`comment`, on the held word), Copy (not repeated
    /// when the text is the address), and Paste. A cell with nothing to open
    /// or copy keeps the system's menu, unless it offers Select Text.
    static func holdMenu(
        held: SSHTerminalHeldCell?,
        target: SSHTerminalOpenTarget?,
        paneItems: UIMenu? = nil,
        comment: [UIMenuElement] = [],
        canPaste: Bool,
        open: @escaping (SSHTerminalOpenTarget) -> Void,
        copy: @escaping () -> Void,
        copyLink: @escaping () -> Void,
        paste: @escaping () -> Void,
        selectText: (() -> Void)? = nil
    ) -> UIMenu? {
        var items: [UIMenuElement] = []
        if let selectText {
            items.append(UIAction(title: "Select Text", image: UIImage(systemName: "selection.pin.in.out")) { _ in selectText() })
        }
        if let target {
            items.append(UIAction(
                title: openTitle(for: target),
                image: UIImage(systemName: "arrow.up.forward.app")
            ) { _ in open(target) })
            if let paneItems { items.append(paneItems) }
        }
        if let held, let link = linkText(for: held) {
            items.append(UIAction(title: copyLinkTitle(for: link), image: UIImage(systemName: "link")) { _ in copyLink() })
        }
        if let held, copyText(for: held) != nil { items += comment }
        if let held, let text = copyText(for: held), text != held.hyperlink {
            items.append(UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in copy() })
        }
        guard !items.isEmpty else { return nil }
        if canPaste {
            items.append(UIAction(title: "Paste", image: UIImage(systemName: "doc.on.clipboard")) { _ in paste() })
        }
        return UIMenu(children: items)
    }

    /// The item names where Open goes: the site for a page, the file for a
    /// path, so the destination is visible before the tap.
    static func openTitle(for target: SSHTerminalOpenTarget) -> String {
        switch target {
        case .web(_, let host): return host.isEmpty ? "Open Link" : "Open \(host)"
        case .path(let path, _):
            let name = path.split(separator: "/").last.map(String.init) ?? ""
            return name.isEmpty ? "Open" : "Open \(name)"
        }
    }

    /// What Copy puts on this device's clipboard: the word the cell shows.
    static func copyText(for held: SSHTerminalHeldCell) -> String? {
        held.text.isEmpty ? nil : held.text
    }

    /// What Copy Link puts there: the OSC 8 address the cell carries.
    static func linkText(for held: SSHTerminalHeldCell) -> String? {
        guard let hyperlink = held.hyperlink, !hyperlink.isEmpty else { return nil }
        return hyperlink
    }

    /// The item names the link's site, like Open, so what is copied is visible.
    static func copyLinkTitle(for link: String) -> String {
        guard let host = URL(string: link)?.host, !host.isEmpty else { return "Copy Link" }
        return "Copy Link to \(host)"
    }
}
