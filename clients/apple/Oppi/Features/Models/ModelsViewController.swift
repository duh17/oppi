import UIKit

/// Models for the visible server (route `.models`): which model does each job on that host, in
/// the sections and words the host sends (`GET /model-jobs`), then this device's own Dictation
/// row. A row opens its job's picker; a save goes to the host (`PUT /model-jobs/{id}`), which
/// answers with the job as it now reads or refuses with its reason. The page never names a job
/// or a vendor: every title, value and destination is the host's.
///
/// Each section folds, and the fold is kept on this device for every server alike
/// (`ListFoldMemory`, page `models`). The host switcher in the bar changes the server; the page
/// follows it and reloads, as Providers does.
@MainActor
final class ModelsViewController: ListScreenController<ModelsViewController.Section, ModelsViewController.Item> {
    enum Section: Hashable, Sendable {
        case state
        /// A host section, by its id.
        case jobs(String)
        /// This device's own row.
        case device
    }

    enum Item: Hashable, Sendable {
        case job(String)
        case dictation
    }

    /// The fold key of the device's own section, beside the host's section ids.
    static let deviceSectionID = "thisDevice"

    let target: ModelsNavTarget
    let root: AppRootEnvironment
    let store = ModelJobsStore()
    private let folds: ListFoldMemory
    private var switcher: SessionListServerSwitcher?
    /// The picker this page pushed, closed when the server changes under it.
    private weak var picker: ModelJobPickerViewController?

    init(target: ModelsNavTarget, root: AppRootEnvironment, folds: ListFoldMemory = ListFoldMemory(page: "models")) {
        self.target = target
        self.root = root
        self.folds = folds
        super.init(
            title: HostSwitcherDestination.models.title,
            listIdentifier: "server.models.list",
            headers: true
        )
        traitOverrides.appRootEnvironment = root
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var coordinator: ConnectionCoordinator { root.coordinator }

    /// The visible host: the active server, else the one this route opened for.
    var server: PairedServer? {
        ServerSelection.resolveVisible(
            activeId: root.windowServerId,
            frozenId: target.serverId,
            from: coordinator.serverStore.servers
        )
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        // The bar's switcher joins the Duo's rail, so the bar is laid out again
        // when the size classes change.
        registerForTraitChanges([UITraitHorizontalSizeClass.self, UITraitVerticalSizeClass.self]) { (screen: Self, _) in
            screen.setNeedsUpdateProperties()
        }
    }

    override func updateProperties() {
        installSwitcher(server)
        super.updateProperties()
    }

    private func installSwitcher(_ server: PairedServer?) {
        guard let server else {
            switcher = nil
            ListScreen.setBarItems(trailing: [], leading: [], on: navigationItem)
            return
        }
        let joinsRail = SessionListBarItems.joinsRail(traitCollection)
        let model = HostSwitcherModel(
            coordinator: coordinator,
            serverStore: coordinator.serverStore,
            navigation: root.navigation,
            current: server,
            destination: .models
        )
        if let switcher, switcher.joinsRail == joinsRail {
            switcher.update(model)
        } else {
            let made = SessionListServerSwitcher(model: model, joinsRail: joinsRail)
            switcher = made
            let item = joinsRail ? SessionListBarItems.railItem(made.item, priority: .keep) : made.item
            ListScreen.setBarItems(trailing: [item], leading: [], on: navigationItem)
        }
    }

    // MARK: - Load

    override var loadPolicy: LoadPolicy { .eachAppearance }

    override func loadSubject() -> AnyHashable? { AnyHashable(server?.id) }

    /// The window's connection: the page follows the window's server, as its host switcher does.
    override func loadConnection() -> ServerConnection? {
        root.windowConnection
    }

    /// The jobs belong to one host: a switch drops them, and the picker showing one of them.
    override func subjectDidChange() {
        store.reset()
        // A picker whose save outlived it is off its stack already: only one still shown closes.
        if let picker, picker.isOnStack { Router.finish(picker) }
    }

    override func load() async throws {
        guard let server else { return }
        guard let client = await coordinator.apiClientReady(for: server.id) else {
            throw noConnectionFailure()
        }
        // A host that does not serve the jobs (one the switcher moved to) says so, not a 404.
        if let connection = loadConnection(), connection.serverCapabilities != nil, !connection.offersModelJobs {
            throw LoadFailure(String(localized: "\(server.name) doesn\u{2019}t list its models here. Update its Oppi server to choose them in the app."))
        }
        let read = store.beginRead()
        let response = try await client.listModelJobs()
        guard !Task.isCancelled else { return }
        store.replace(with: response, from: read)
    }

    override func stateSection() -> Section? { .state }

    override func hasContent() -> Bool { store.sections != nil }

    override func loadingCaption() -> String? { String(localized: "Loading models…") }

    override func failureTitle() -> String? { String(localized: "Couldn\u{2019}t Load Models") }

    override func wholeScreenState() -> LoadState? {
        server == nil ? .serverUnavailable : nil
    }

    // MARK: - Sections

    override func sections() -> [ListSection<Section, Item>] {
        guard server != nil else { return [] }
        var sections: [ListSection<Section, Item>] = [ListSection(.state, items: [])]
        if loadFailure == nil, let jobSections = store.sections {
            for section in jobSections {
                let folded = folds.isFolded(section.id)
                sections.append(ListSection(
                    .jobs(section.id),
                    header: section.title,
                    items: folded ? [] : section.jobs.map { .job($0.id) },
                    fold: fold(section.id, folded: folded)
                ))
            }
        }
        let deviceFolded = folds.isFolded(Self.deviceSectionID)
        sections.append(ListSection(
            .device,
            header: String(localized: "This \(PlatformCapabilities.deviceName)"),
            items: deviceFolded ? [] : [.dictation],
            fold: fold(Self.deviceSectionID, folded: deviceFolded)
        ))
        return sections
    }

    private func fold(_ id: String, folded: Bool) -> ListFold {
        ListFold(isFolded: folded, identifier: "server.models.section.\(id)") { [weak self] in
            guard let self else { return }
            folds.setFolded(!folds.isFolded(id), for: id)
            setNeedsUpdateProperties()
        }
    }

    override func showsHeader(for section: Section) -> Bool { section != .state }

    // MARK: - Rows

    /// Every row is the kit's index row: its title keeps its line, and a value too long to sit
    /// beside it moves under it.
    private lazy var row = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, item in
        self?.fill(cell, item: item)
    }

    override func prepareRegistrations() {
        _ = row
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueConfiguredReusableCell(using: row, for: indexPath, item: item)
    }

    private func fill(_ cell: SettingsIndexRowCell, item: Item) {
        let title: String
        let value: String
        let detail: String?
        let identifier: String
        switch item {
        case .job(let id):
            guard let job = store.job(id) else { return }
            title = job.title
            let lines = Self.detailLines(of: job, opens: isSelectable(item), refusal: store.refusals[id])
            detail = lines.isEmpty ? nil : lines.joined(separator: "\n")
            value = store.pending[id] != nil ? String(localized: "Saving…") : job.valueLabel
            identifier = "server.models.job.\(id)"
        case .dictation:
            title = String(localized: "Dictation")
            let route = AppPreferences.Voice.engineSelection.route(serverDictationAvailable: serverDictation != false)
            detail = route == .server
                ? root.windowServerName
                : String(localized: "On this \(PlatformCapabilities.deviceName)")
            value = SettingsVoiceViewController.dictatingEngineName(
                serverDictation: serverDictation,
                appleName: String(localized: "Apple on-device")
            )
            identifier = "server.models.dictation"
        }
        cell.configure(
            title: title, image: nil, value: value, detail: detail,
            identifier: identifier, isEnabled: isSelectable(item)
        ) { [weak self] in self?.select(item) }
    }

    /// The lines under a job's title: where its data goes, what the job is when the row has no
    /// picker to explain it, the host's note, a restart hint, and the host's reason for the
    /// job's last refused save.
    static func detailLines(of job: ModelJob, opens: Bool, refusal: String?) -> [String] {
        [
            job.destination,
            opens ? nil : job.detail,
            job.note,
            job.restartRequired == true ? String(localized: "Applies after a restart.") : nil,
            refusal.map { String(localized: "Couldn\u{2019}t save: \($0)") },
        ].compactMap { $0 }.filter { !$0.isEmpty }
    }

    /// Whether the window's server takes dictation, as Settings reads it for its Voice row.
    private var serverDictation: Bool? {
        SettingsVoiceViewController.serverTakesDictation(root.windowConnection)
    }

    /// A job opens its picker, or its list when it only lists what is available; a list with
    /// nothing in it has nothing to open.
    override func isSelectable(_ item: Item) -> Bool {
        switch item {
        case .job(let id):
            guard let job = store.job(id) else { return false }
            return !(job.kind == .info && job.options.isEmpty)
        case .dictation:
            return true
        }
    }

    override func select(_ item: Item) {
        switch item {
        case .job(let id):
            guard store.job(id) != nil else { return }
            let picker = ModelJobPickerViewController(jobId: id, store: store) { [weak self] value in
                guard let self else { return }
                let client = try requireAPIClient()
                try await store.save(value, for: id) { try await client.setModelJob(id: id, value: $0) }
                // A save can change other jobs' text (Live Voice follows Read Aloud and
                // Speech to Text), and the answer carries only this job: read them all again.
                setNeedsLoad()
            }
            self.picker = picker
            Router.push(picker, from: self)
        case .dictation:
            Router.push(SettingsVoiceViewController(root: root), from: self)
        }
    }
}
