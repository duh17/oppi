import UIKit

/// Settings › WireGuard: the WireGuard configurations on this device, each
/// opening its detail, and Add Configuration, which takes a pasted `.conf`,
/// a scanned QR code, or a picked `.conf` file. A server connects through one
/// when its settings choose it (`ServerWireGuardViewController`).
///
/// The list is read from the Keychain each time the page shows until a read
/// succeeds; a read that fails (the device is locked) says so with Retry and
/// never shows the list as empty.
@MainActor
final class WireGuardSettingsViewController: ListScreenController<WireGuardSettingsViewController.Section, WireGuardSettingsViewController.Item>,
    UIDocumentPickerDelegate {
    enum Section: Hashable, Sendable { case profiles, add }
    enum Item: Hashable, Sendable { case profile(String), add }

    private let coordinator: ConnectionCoordinator
    private let canScan: Bool
    private var store: WireGuardProfileStore { coordinator.wireGuardProfiles }

    /// `canScan` defaults to whether this device supports VisionKit scanning
    /// (`QRScannerViewController.isSupported`, which stays true when camera
    /// permission is denied so the scanner sheet can show its recovery state).
    /// Previews and tests can override it because the simulator has no camera.
    init(coordinator: ConnectionCoordinator, canScan: Bool? = nil) {
        self.coordinator = coordinator
        self.canScan = canScan ?? QRScannerViewController.isSupported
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
                footer: canScan
                    ? String(localized: "Add a configuration by pasting it, scanning a QR code, or choosing a .conf file. To reach a server through it, choose it in that server\u{2019}s settings.")
                    : String(localized: "Add a configuration by pasting it or choosing a .conf file. To reach a server through it, choose it in that server\u{2019}s settings."),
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
            identifier: "settings.wireGuard.add",
            menu: self?.makeAddMenu()
        )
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

    func makeAddMenu() -> UIMenu {
        let paste = UIAction(
            title: String(localized: "Paste"),
            image: UIImage(systemName: "doc.on.clipboard")
        ) { [weak self] _ in
            self?.presentAdd()
        }
        paste.accessibilityIdentifier = "settings.wireGuard.add.paste"

        var actions: [UIAction] = [paste]
        if canScan {
            let scanQR = UIAction(
                title: String(localized: "Scan QR Code"),
                image: UIImage(systemName: "qrcode.viewfinder")
            ) { [weak self] _ in
                self?.presentQRScanner()
            }
            scanQR.accessibilityIdentifier = "settings.wireGuard.add.scanQR"
            actions.append(scanQR)
        }

        let chooseFile = UIAction(
            title: String(localized: "Choose File"),
            image: UIImage(systemName: "doc")
        ) { [weak self] _ in
            self?.presentFilePicker()
        }
        chooseFile.accessibilityIdentifier = "settings.wireGuard.add.chooseFile"
        actions.append(chooseFile)

        return UIMenu(children: actions)
    }

    func presentAdd(text: String = "") {
        Router.present(WireGuardAddViewController(store: store, text: text), presentation: .sheet.inNavigation(), from: self)
    }

    private func presentQRScanner() {
        let scanner = makeQRScanner()
        Router.present(scanner, presentation: .sheet.inNavigation(), from: self)
    }

    /// Builds the WireGuard QR scanner. Exposed internally so unit tests can
    /// verify valid and invalid scanned payloads directly without a camera.
    func makeQRScanner(availabilityOverride: QRScannerViewController.Availability? = nil) -> QRScannerViewController {
        QRScannerViewController(
            identifierPrefix: "settings.wireGuard.qr",
            availabilityOverride: availabilityOverride,
            unsupportedMessage: String(localized: "This \(UIDevice.current.model) can\u{2019}t scan QR codes here. Paste the configuration or choose a .conf file instead.")
        ) { [weak self] scanner, payload in
            do {
                let text = try WireGuardConfigurationImport.validateQRPayload(payload)
                let container = scanner.navigationController ?? scanner
                if container.presentingViewController != nil {
                    container.dismiss(animated: true) { [weak self] in
                        self?.presentAdd(text: text)
                    }
                } else {
                    self?.presentAdd(text: text)
                }
                return .accept
            } catch {
                return .reject(error.localizedDescription)
            }
        }
    }

    private func presentFilePicker() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: WireGuardConfigurationImport.supportedContentTypes)
        picker.allowsMultipleSelection = false
        picker.delegate = self
        present(picker, animated: true)
    }

    /// Reads a picked `.conf` file in place (never copying it) and opens Add
    /// Configuration pre-filled, or shows an error alert if the file cannot be used.
    @discardableResult
    func importFile(at url: URL) -> Result<String, WireGuardConfigurationImport.ImportError> {
        do {
            let text = try WireGuardConfigurationImport.readFile(at: url)
            presentAdd(text: text)
            return .success(text)
        } catch {
            errorAlerts.show(
                title: String(localized: "Couldn\u{2019}t Import Configuration"),
                message: error.localizedDescription
            )
            return .failure(error)
        }
    }

    // MARK: - UIDocumentPickerDelegate

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        importFile(at: url)
    }
}
