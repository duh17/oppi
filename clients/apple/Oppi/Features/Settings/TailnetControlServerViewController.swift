import UIKit

/// Tailscale › Control Server: the address of the control server Oppi's own
/// Tailscale node registers with. Blank is Tailscale; anything else must be an
/// https address (`TailnetControlURL.parse`), and the footer says why one is
/// refused. The node's login belongs to one server, so a new address is applied
/// only after the person confirms: Oppi signs out of the current tailnet and
/// they sign in again on the new server. An unchanged address just closes the page.
/// While the node switches, Save and Back are off, so the page closes once.
final class TailnetControlServerViewController: ListScreenController<
    TailnetControlServerViewController.Section, TailnetControlServerViewController.Item
> {
    enum Section: Hashable, Sendable { case address, reset }
    enum Item: Hashable, Sendable { case address, useTailscale }

    /// What the field holds.
    private(set) var draft: String
    /// Why Save refused the address; editing it clears this.
    private(set) var error: TailnetControlURLError? { didSet { setNeedsUpdateProperties() } }
    private var saveItem: UIBarButtonItem?

    init() {
        // A saved address that does not parse (written outside Oppi) starts blank.
        if case .success(let url?) = AppPreferences.Tailnet.controlURL {
            draft = url.absoluteString
        } else {
            draft = ""
        }
        super.init(
            title: String(localized: "Control Server"),
            listIdentifier: "tailnet.controlServer.list",
            scope: .device,
            footers: true,
            dismissesKeyboardOnDrag: true
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let save = UIBarButtonItem(title: String(localized: "Save"), primaryAction: UIAction { [weak self] _ in
            self?.save()
        })
        save.style = .prominent
        save.accessibilityIdentifier = "tailnet.controlServer.save"
        navigationItem.rightBarButtonItem = save
        saveItem = save
    }

    func setDraft(_ text: String) {
        draft = text
        error = nil
    }

    func save() {
        submit(draft, anchor: nil)
    }

    /// Shows why `typed` is refused, closes the page when it names the saved
    /// server, and otherwise asks before switching. `anchor` is the row that
    /// asked; without one the question points at Save.
    private func submit(_ typed: String, anchor: UIView?) {
        let url: URL?
        switch TailnetControlURL.parse(typed) {
        case .failure(let failure):
            error = failure
            UIAccessibility.post(notification: .announcement, argument: failure.localizedDescription)
            return
        case .success(let parsed):
            url = parsed
        }
        error = nil
        guard AppPreferences.Tailnet.controlURL != .success(url) else {
            Router.finish(self)
            return
        }
        // Off, the node may still hold a login on disk, so only a running or
        // approval-waiting node is known to be signed in.
        let signedIn = switch TailnetNodeController.shared.state {
        case .running, .needsMachineAuth: true
        case .off, .starting, .needsLogin, .failed: false
        }
        Confirmation(
            title: String(localized: "Switch Control Server?"),
            message: signedIn
                ? String(localized: "Oppi signs out of the current tailnet, and you sign in again on the new server.")
                : String(localized: "You sign in again on the new server."),
            actionTitle: String(localized: "Switch"),
            actionIdentifier: "tailnet.controlServer.confirm"
        ).present(from: self, anchor: anchor, barItem: anchor == nil ? saveItem : nil) { [weak self] in
            self?.switchServer(to: url)
        }
    }

    /// Stopping the node can take a moment; the page (rows, Save and Back)
    /// stays off until the switch is done, and closes only if still shown.
    private func switchServer(to url: URL?) {
        view.endEditing(true)
        collectionView.isUserInteractionEnabled = false
        saveItem?.isEnabled = false
        navigationItem.hidesBackButton = true
        Task { [weak self] in
            await TailnetNodeController.shared.setControlURL(url)
            guard let self, navigationController != nil else { return }
            Router.finish(self)
        }
    }

    // MARK: - Rows

    override func sections() -> [ListSection<Section, Item>] {
        var sections = [ListSection<Section, Item>(
            .address,
            footer: error?.localizedDescription
                ?? String(localized: "The https address of a self-hosted control server, such as Headscale. Leave it blank to use Tailscale."),
            items: [.address]
        )]
        if case .success(.some) = AppPreferences.Tailnet.controlURL {
            sections.append(ListSection(.reset, items: [.useTailscale]))
        }
        return sections
    }

    /// The field keeps what the person is typing.
    override func inputs(of item: Item) -> AnyHashable { AnyHashable(0) }

    override func decorate(footer content: inout UIListContentConfiguration, section: Section) {
        if section == .address, error != nil {
            content.textProperties.color = SettingsStyle.current.destructive
        }
    }

    private lazy var fieldRow = UICollectionView.CellRegistration<SSHTerminalTextFieldCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        cell.configure(
            text: draft,
            placeholder: "https://headscale.example.com",
            identifier: "tailnet.controlServer.address",
            keyboard: .URL,
            contentType: .URL,
            textColor: SettingsStyle.current.title,
            returnKey: .done,
            onReturn: { [weak self] in self?.save() },
            onChange: { [weak self] in self?.setDraft($0) }
        )
    }

    private lazy var resetRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, _ in
        cell.configure(title: String(localized: "Use Tailscale"), identifier: "tailnet.controlServer.useTailscale") { [weak self, weak cell] in
            self?.submit("", anchor: cell)
        }
    }

    override func prepareRegistrations() {
        _ = (fieldRow, resetRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .address: collectionView.dequeueConfiguredReusableCell(using: fieldRow, for: indexPath, item: item)
        case .useTailscale: collectionView.dequeueConfiguredReusableCell(using: resetRow, for: indexPath, item: item)
        }
    }
}
