import UIKit

/// A server's WireGuard choice: None, or one of this device's configurations,
/// which the server is then reached through. The choice is this device's and
/// is saved with the pairing (`ServerStore.setWireGuardProfile`); a save that
/// fails keeps the old mark and says why. A choice whose configuration is gone
/// shows as a marked Missing row that cannot be picked again. Add Configuration
/// takes a pasted `.conf` and chooses it.
///
/// Pinned to the server it was made for, like Badge Icon: Server Settings pushes
/// and tracks it, so a server switch closes it.
@MainActor
final class ServerWireGuardViewController: ListScreenController<ServerWireGuardViewController.Section, ServerWireGuardViewController.Item> {
    enum Section: Hashable, Sendable { case choices, add }
    enum Item: Hashable, Sendable { case none, missing, profile(String), add }

    let server: PairedServer
    private let root: AppRootEnvironment

    init(server: PairedServer, root: AppRootEnvironment) {
        self.server = server
        self.root = root
        super.init(
            title: String(localized: "WireGuard"),
            listIdentifier: "server.wireGuard.list",
            scope: .device,
            footers: true
        )
        traitOverrides.appRootEnvironment = root
    }

    private var coordinator: ConnectionCoordinator { root.coordinator }
    private var store: WireGuardProfileStore { coordinator.wireGuardProfiles }
    private var current: PairedServer { coordinator.serverStore.server(for: server.id) ?? server }

    // MARK: - Load

    override var loadPolicy: LoadPolicy { .eachAppearance }

    override func load() async throws {
        if loadTrigger == .ask || store.loadState != .loaded { store.load() }
        if store.loadState == .unavailable { throw LoadFailure(WireGuardSettingsViewController.unavailableMessage) }
    }

    override func stateSection() -> Section? { .choices }

    override func hasContent() -> Bool { store.loadState == .loaded }

    // MARK: - Rows

    override func sections() -> [ListSection<Section, Item>] {
        guard store.loadState == .loaded else { return [ListSection(.choices, items: [])] }
        let missing = isMissing
        let footer: String? = if missing {
            String(localized: "The configuration this server uses isn't available. Choose another or None.")
        } else if store.profiles.isEmpty {
            nil
        } else {
            String(localized: "Oppi reaches \(current.name) through the configuration you choose.")
        }
        return [
            ListSection(.choices, footer: footer, items: [.none] + (missing ? [.missing] : []) + store.profiles.map { .profile($0.id) }),
            ListSection(.add, items: [.add]),
        ]
    }

    /// The server names a configuration this device no longer has.
    private var isMissing: Bool {
        current.wireGuardProfileId.map { store.profile(id: $0) == nil } ?? false
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .none: AnyHashable([current.wireGuardProfileId == nil])
        case .missing, .add: AnyHashable(0)
        case .profile(let id): AnyHashable([AnyHashable(store.profile(id: id)?.name), AnyHashable(current.wireGuardProfileId == id)])
        }
    }

    private lazy var choiceRow = UICollectionView.CellRegistration<SettingsSelectionRowCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        switch item {
        case .none:
            cell.configure(
                title: String(localized: "None"),
                mark: .trailingCheck,
                isChosen: current.wireGuardProfileId == nil,
                identifier: "server.wireGuard.none"
            ) { [weak self] in self?.choose(nil) }
        case .missing:
            cell.configure(
                title: String(localized: "Missing"),
                mark: .trailingCheck,
                isChosen: true,
                isEnabled: false,
                identifier: "server.wireGuard.missing"
            ) {}
        case .profile(let id):
            guard let profile = store.profile(id: id) else { return }
            cell.configure(
                title: profile.name,
                subtitle: profile.configuration.peers.first?.endpoint.description,
                mark: .trailingCheck,
                isChosen: current.wireGuardProfileId == id,
                identifier: "server.wireGuard.profile.\(id)"
            ) { [weak self] in self?.choose(id) }
        case .add:
            return
        }
    }

    private lazy var addRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, _ in
        cell.configure(
            title: String(localized: "Add Configuration"),
            systemImage: "plus",
            identifier: "server.wireGuard.add"
        ) { [weak self] in self?.presentAdd() }
    }

    override func prepareRegistrations() {
        _ = (choiceRow, addRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        item == .add
            ? collectionView.dequeueConfiguredReusableCell(using: addRow, for: indexPath, item: item)
            : collectionView.dequeueConfiguredReusableCell(using: choiceRow, for: indexPath, item: item)
    }

    /// Add Configuration, which chooses the configuration it saves.
    private func presentAdd() {
        let add = WireGuardAddViewController(store: store) { [weak self] in self?.choose($0.id) }
        Router.present(add, presentation: .sheet.inNavigation(), from: self)
    }

    /// Saves the choice; the marks redraw from the store, so a failed save
    /// leaves the old one marked.
    func choose(_ profileId: String?) {
        do {
            try coordinator.serverStore.setWireGuardProfile(id: server.id, to: profileId)
        } catch {
            errorAlerts.show(
                title: String(localized: "Couldn\u{2019}t Save WireGuard Choice"),
                message: error.localizedDescription
            )
        }
        setNeedsUpdateProperties()
    }
}
