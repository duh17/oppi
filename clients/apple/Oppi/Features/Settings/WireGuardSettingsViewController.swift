import UIKit

/// Settings › WireGuard: the WireGuard configurations on this device, each
/// opening its detail, and Add Configuration, which takes a pasted `.conf`.
/// A server connects through one when its settings choose it
/// (`ServerWireGuardViewController`).
///
/// The list is read from the Keychain each time the page shows until a read
/// succeeds; a read that fails (the device is locked) says so with Retry and
/// never shows the list as empty.
@MainActor
final class WireGuardSettingsViewController: ListScreenController<WireGuardSettingsViewController.Section, WireGuardSettingsViewController.Item> {
    enum Section: Hashable, Sendable { case profiles, add }
    enum Item: Hashable, Sendable { case profile(String), add }

    private let coordinator: ConnectionCoordinator
    private var store: WireGuardProfileStore { coordinator.wireGuardProfiles }

    init(coordinator: ConnectionCoordinator) {
        self.coordinator = coordinator
        // The profiles are this device's own.
        super.init(
            title: String(localized: "WireGuard"),
            listIdentifier: "settings.wireGuard.list",
            scope: .device,
            headers: true,
            footers: true
        )
        navigationItem.largeTitleDisplayMode = .never
    }

    // MARK: - Load

    override var loadPolicy: LoadPolicy { .eachAppearance }

    /// Reads the list until a read succeeds; then the store is the list, and
    /// only a pull reads it again.
    override func load() async throws {
        if loadTrigger == .ask || store.loadState != .loaded { store.load() }
        if store.loadState == .unavailable { throw LoadFailure(Self.unavailableMessage) }
    }

    static var unavailableMessage: String {
        String(localized: "Couldn\u{2019}t read WireGuard configurations. Unlock this \(UIDevice.current.model) and try again.")
    }

    override func stateSection() -> Section? { .profiles }

    override func hasContent() -> Bool { store.loadState == .loaded && !store.profiles.isEmpty }

    override func emptyState() -> LoadState? {
        guard store.loadState == .loaded else { return nil }
        return .empty(title: String(localized: "No Configurations"), systemImage: "network.badge.shield.half.filled")
    }

    // MARK: - Rows

    override func sections() -> [ListSection<Section, Item>] {
        guard store.loadState == .loaded else {
            return [ListSection(.profiles, header: String(localized: "Configurations"), items: [])]
        }
        return [
            ListSection(.profiles, header: String(localized: "Configurations"), items: store.profiles.map { .profile($0.id) }),
            ListSection(
                .add,
                footer: String(localized: "Paste a configuration from your WireGuard server or VPN provider. To reach a server through it, choose it in that server\u{2019}s settings."),
                items: [.add]
            ),
        ]
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .profile(let id):
            AnyHashable([store.profile(id: id)?.name ?? "", usage(of: id) ?? ""])
        case .add:
            AnyHashable(0)
        }
    }

    /// The servers that use a profile, as its row's value: one by name, more by count.
    private func usage(of id: String) -> String? {
        let names = coordinator.serverStore.servers.filter { $0.wireGuardProfileId == id }.map(\.name)
        switch names.count {
        case 0: return nil
        case 1: return names[0]
        default: return String(localized: "\(names.count) Servers")
        }
    }

    private lazy var profileRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, item in
        guard let self, case .profile(let id) = item, let profile = store.profile(id: id) else { return }
        cell.configure(
            title: profile.name,
            image: nil,
            value: usage(of: id),
            identifier: "settings.wireGuard.profile.\(id)"
        ) { [weak self] in self?.open(id) }
    }

    private lazy var addRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, _ in
        cell.configure(
            title: String(localized: "Add Configuration"),
            systemImage: "plus",
            identifier: "settings.wireGuard.add"
        ) { [weak self] in self?.presentAdd() }
    }

    override func prepareRegistrations() {
        _ = (profileRow, addRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .profile:
            collectionView.dequeueConfiguredReusableCell(using: profileRow, for: indexPath, item: item)
        case .add:
            collectionView.dequeueConfiguredReusableCell(using: addRow, for: indexPath, item: item)
        }
    }

    // MARK: - Actions

    private func open(_ id: String) {
        Router.push(WireGuardProfileViewController(profileId: id, coordinator: coordinator), from: self)
    }

    private func presentAdd() {
        Router.present(WireGuardAddViewController(store: store), presentation: .sheet.inNavigation(), from: self)
    }
}
