import UIKit

/// One WireGuard configuration: its name (editable), this device's public key
/// and addresses, each peer's endpoint and allowed IPs, the servers that
/// connect through it, and Delete Configuration. The private key is never
/// shown. Facts copy with a long press.
@MainActor
final class WireGuardProfileViewController: ListScreenController<WireGuardProfileViewController.Section, WireGuardProfileViewController.Item> {
    enum Section: Hashable, Sendable {
        case name, device
        case peer(Int)
        case servers, delete
    }

    enum Item: Hashable, Sendable {
        case name, publicKey, addresses
        case endpoint(Int), allowedIPs(Int)
        case server(String), noServers
        case delete
    }

    private let profileId: String
    private let coordinator: ConnectionCoordinator
    private var nameText: String?

    init(profileId: String, coordinator: ConnectionCoordinator) {
        self.profileId = profileId
        self.coordinator = coordinator
        super.init(
            title: coordinator.wireGuardProfiles.profile(id: profileId)?.name ?? String(localized: "WireGuard"),
            listIdentifier: "settings.wireGuard.detail.list",
            scope: .device,
            headers: true,
            footers: true,
            endsAtKeyboard: true,
            dismissesKeyboardOnDrag: true
        )
        navigationItem.largeTitleDisplayMode = .never
    }

    private var store: WireGuardProfileStore { coordinator.wireGuardProfiles }
    private var profile: WireGuardProfile? { store.profile(id: profileId) }

    /// The servers that connect through this profile.
    private var servers: [PairedServer] {
        coordinator.serverStore.servers.filter { $0.wireGuardProfileId == profileId }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        commitName()
    }

    override func updateProperties() {
        super.updateProperties()
        if let name = profile?.name, title != name { title = name }
    }

    // MARK: - Rows

    override func sections() -> [ListSection<Section, Item>] {
        guard let profile else { return [] }
        let peers = profile.configuration.peers
        let peerSections = peers.indices.map { index in
            ListSection<Section, Item>(
                .peer(index),
                header: peers.count == 1 ? String(localized: "Peer") : String(localized: "Peer \(index + 1)"),
                items: [.endpoint(index), .allowedIPs(index)]
            )
        }
        let serverItems: [Item] = servers.isEmpty ? [.noServers] : servers.map { .server($0.id) }
        return [ListSection(.name, items: [.name]),
                ListSection(.device, header: String(localized: "This Device"), items: [.publicKey, .addresses])]
            + peerSections
            + [
                ListSection(
                    .servers,
                    header: String(localized: "Servers"),
                    footer: String(localized: "To reach a server through this configuration, choose it in that server\u{2019}s settings."),
                    items: serverItems
                ),
                ListSection(.delete, items: [.delete]),
            ]
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .name: AnyHashable(0)
        case .server(let id): AnyHashable(coordinator.serverStore.server(for: id)?.name ?? "")
        case .delete: AnyHashable([profile?.name ?? ""] + servers.map(\.name))
        default: AnyHashable(profile?.configuration)
        }
    }

    private lazy var nameRow = UICollectionView.CellRegistration<SSHTerminalTextFieldCell, Item> { [weak self] cell, _, _ in
        guard let self, let profile else { return }
        let color = SettingsStyle.current.title
        cell.configure(
            text: nameText ?? profile.name,
            placeholder: WireGuardProfile.defaultName(for: profile.configuration),
            identifier: "settings.wireGuard.detail.name",
            label: String(localized: "Name"),
            autocapitalization: .words,
            textColor: color,
            labelColor: color,
            returnKey: .done,
            onReturn: { [weak self] in self?.commitName() },
            onChange: { [weak self] in self?.nameText = $0 }
        )
    }

    private lazy var deleteRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, _ in
        guard let self, let profile else { return }
        cell.configure(
            title: String(localized: "Delete Configuration"),
            systemImage: "trash",
            tint: .destructive,
            identifier: "settings.wireGuard.detail.delete",
            confirmation: Self.deletion(name: profile.name, serverNames: servers.map(\.name))
        ) { [weak self] in self?.delete() }
    }

    override func prepareRegistrations() {
        _ = (nameRow, deleteRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .name: collectionView.dequeueConfiguredReusableCell(using: nameRow, for: indexPath, item: item)
        case .delete: collectionView.dequeueConfiguredReusableCell(using: deleteRow, for: indexPath, item: item)
        default: super.dequeue(item, at: indexPath)
        }
    }

    /// The read-only facts.
    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        guard let configuration = profile?.configuration else { return }
        var content = content(.info)
        switch item {
        case .publicKey:
            content = self.content(.subtitle)
            content.text = String(localized: "Public Key")
            content.secondaryText = configuration.publicKey.base64
            content.secondaryTextProperties.font = .scaledMonospaced(.footnote)
            cell.accessibilityIdentifier = "settings.wireGuard.detail.publicKey"
        case .addresses:
            content.text = String(localized: "Addresses")
            content.secondaryText = configuration.addresses.map(\.description).joined(separator: ", ")
            cell.accessibilityIdentifier = "settings.wireGuard.detail.addresses"
        case .endpoint(let index):
            content.text = String(localized: "Endpoint")
            content.secondaryText = configuration.peers[index].endpoint.description
            cell.accessibilityIdentifier = "settings.wireGuard.detail.endpoint.\(index)"
        case .allowedIPs(let index):
            content.text = String(localized: "Allowed IPs")
            content.secondaryText = allowedIPs(configuration.peers[index])
            cell.accessibilityIdentifier = "settings.wireGuard.detail.allowedIPs.\(index)"
        case .server(let id):
            content = self.content(.plain)
            content.text = coordinator.serverStore.server(for: id)?.name
            cell.accessibilityIdentifier = "settings.wireGuard.detail.server.\(id)"
        case .noServers:
            content = self.content(.plain)
            content.text = String(localized: "None")
            content.textProperties.color = SettingsStyle.current.value
            cell.accessibilityIdentifier = "settings.wireGuard.detail.noServers"
        case .name, .delete:
            return
        }
        cell.contentConfiguration = content
    }

    override func copyText(of item: Item) -> String? {
        guard let configuration = profile?.configuration else { return nil }
        return switch item {
        case .publicKey: configuration.publicKey.base64
        case .addresses: configuration.addresses.map(\.description).joined(separator: ", ")
        case .endpoint(let index): configuration.peers[index].endpoint.description
        case .allowedIPs(let index): allowedIPs(configuration.peers[index])
        default: nil
        }
    }

    private func allowedIPs(_ peer: WireGuardConfiguration.Peer) -> String {
        peer.allowedIPs.isEmpty ? String(localized: "None") : peer.allowedIPs.map(\.description).joined(separator: ", ")
    }

    // MARK: - Actions

    /// Saves a typed name; a blank one keeps the saved name.
    private func commitName() {
        guard let typed = nameText?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        nameText = nil
        guard !typed.isEmpty else {
            setNeedsUpdateProperties()
            return
        }
        do {
            try store.rename(id: profileId, to: typed)
        } catch {
            errorAlerts.show(
                title: String(localized: "Couldn\u{2019}t Rename Configuration"),
                message: error.localizedDescription
            )
        }
        setNeedsUpdateProperties()
    }

    /// What asks before Delete Configuration: the servers that use it stop
    /// connecting through it.
    static func deletion(name: String, serverNames: [String]) -> Confirmation {
        let keys = String(localized: "This deletes its keys from this \(UIDevice.current.model).")
        let message = serverNames.isEmpty
            ? keys
            : String(localized: "\(ListFormatter.localizedString(byJoining: serverNames)) will stop connecting through it. \(keys)")
        return Confirmation(
            title: String(localized: "Delete \u{201C}\(name)\u{201D}?"),
            message: message,
            actionTitle: String(localized: "Delete Configuration"),
            style: .actionSheet,
            actionIdentifier: "settings.wireGuard.detail.delete.confirm"
        )
    }

    private func delete() {
        nameText = nil
        do {
            try store.delete(id: profileId, unbinding: coordinator.serverStore)
        } catch {
            errorAlerts.show(
                title: String(localized: "Couldn\u{2019}t Delete Configuration"),
                message: error.localizedDescription
            )
            return
        }
        Router.finish(self)
    }
}
