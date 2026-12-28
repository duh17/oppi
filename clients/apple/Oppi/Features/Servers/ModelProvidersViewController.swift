import UIKit

/// Providers for the visible server (route `.modelProviders`): the connected
/// providers with their usage and what each offers; Add Provider right under
/// them, a sheet of every provider not connected yet; and what runs on the
/// host's own machine ("On this Mac": its loopback providers and local voice
/// services, when the host says so). Sign-in flows and API keys run from here.
/// The host switcher in the bar changes the server; this screen follows it and
/// reloads. A live sign-in stays with the server that started it. Every section
/// with a heading folds, and stays folded on this device (`ListFoldMemory`).
///
/// A server with Provider Sign-In off (`ServerFeature.providerAuth`) sets its
/// providers up outside Oppi: the page lists the connected ones with their usage,
/// offers no Add Provider, sign-in or sign-out, and says why in one line.
///
/// A server that has each sign-in signed for (`capabilities.providerSignIn`) says what each provider can be
/// signed in to again as, and what Add Provider offers, where: the place shows there and in every sheet.
/// Opened for a project (`ModelProvidersNavTarget.placeId`), the page has the providers in effect there, and
/// while that project is locked it shows the lock's cover alone: no sheet of its stays, and nothing loads or starts.
///
/// Usage reloads on appearance, pull to refresh, a return to the foreground,
/// and after a credential change, so the even-pace tick on each bar reflects
/// the current time.
///
/// A `ListScreenController`: the base owns the list, the section headings and
/// footer, and the load on appearance and pull to refresh. This page keeps the
/// rows, the bar's host switcher, and the sign-in and API key sheets it opens.
@MainActor
final class ModelProvidersViewController: ListScreenController<ModelProvidersViewController.Section, ModelProvidersViewController.Item> {
    let target: ModelProvidersNavTarget

    enum Section: String, Hashable, Sendable {
        case signInAttempt, state, connected, local, addProvider, signInOff, error
    }

    enum Item: Hashable, Sendable {
        case signInAttempt
        case onboarding
        case provider(String)
        /// A voice service on the host's own machine (`local.services`), by its id.
        case localService(String)
        /// Opens Add Provider.
        case addProvider
        /// Provider Sign-In is off on this server: the one line that says so.
        case signInOff
        case error
    }

    /// The page's provider rows and Add Provider's: the connected providers, each under
    /// Connected, or under the host's own machine (`local`) when their destination is the
    /// host and the host names that section; the local voice services after them; and the
    /// ids of the providers not connected yet. Providers sort by name.
    static func providerGroups(
        statuses: [ProviderAuthProviderStatus],
        local: ProviderLocalSection?
    ) -> (connected: [Item], local: [Item], addable: [String]) {
        let sorted = statuses
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        func onHost(_ destination: ModelDestination?) -> Bool {
            local != nil && destination?.kind == .host
        }
        let providers = sorted.filter(\.authenticated)
        let connected = providers.filter { !onHost($0.destination) }.map { Item.provider($0.id) }
        let onMachine = providers.filter { onHost($0.destination) }.map { Item.provider($0.id) }
            + (local?.services ?? []).map { Item.localService($0.id) }
        return (connected, onMachine, sorted.filter { !$0.authenticated }.map(\.id))
    }

    let root: AppRootEnvironment
    let aiConsent: AISharingConsent
    private var lockCover: ScopedLockCoverViewController?
    private var switcher: SessionListServerSwitcher?
    private var foregroundObserver: NSObjectProtocol?

    // Host-local state, reset when the visible server changes.
    private var statuses: [ProviderAuthProviderStatus] = [] {
        didSet { setNeedsUpdateProperties() }
    }
    /// What runs on the host's own machine, as the host words it; nil from an older host.
    private(set) var local: ProviderLocalSection? {
        didSet { setNeedsUpdateProperties() }
    }
    /// What Add Provider offers and where, as such a server says it; nil from every other.
    private var adding: ProviderAdding? {
        didSet { setNeedsUpdateProperties() }
    }
    private var setupState: ProviderSetupState = .unknown {
        didSet { setNeedsUpdateProperties() }
    }
    private var quotas: ProviderQuotasInfo? {
        didSet { setNeedsUpdateProperties() }
    }
    /// The last usage read failed. With usage on screen it stays; without, the
    /// rows say the read failed instead of loading forever.
    private var quotaReadFailed = false {
        didSet { setNeedsUpdateProperties() }
    }
    /// A failure of something the page did (a credential change, a sign-in). A
    /// failed load is the base's `loadFailure`.
    var errorMessage: String? {
        didSet { setNeedsUpdateProperties() }
    }
    /// The usage read that outlives the load: cancelled by the next load and by a server switch.
    private var quotaTask: Task<Void, Never>?
    /// One reload shortly after a load that found an endpoint still being checked, for its result.
    private var endpointRecheckTask: Task<Void, Never>?
    var actionInFlightId: String? {
        didSet { setNeedsUpdateProperties() }
    }

    /// Retained after its sheet closes, so a live sign-in stays reachable.
    private var flowAttempt: ProviderAuthFlowAttempt? {
        didSet { setNeedsUpdateProperties() }
    }
    private weak var flowSheet: ProviderSignInViewController? {
        didSet { setNeedsUpdateProperties() }
    }
    private weak var apiKeySheet: ProviderAPIKeyViewController?
    private weak var addSheet: ModelProviderAddViewController?
    /// The sections the person folded, on this device.
    private let folds: ListFoldMemory
    /// The attempt's last settled state, so settling reloads the providers once.
    private var attemptWasSettled = false

    init(
        target: ModelProvidersNavTarget,
        root: AppRootEnvironment,
        aiConsent: AISharingConsent = .device,
        folds: ListFoldMemory = ListFoldMemory(page: "providers")
    ) {
        self.target = target
        self.root = root
        self.aiConsent = aiConsent
        self.folds = folds
        super.init(
            title: HostSwitcherDestination.modelProviders.title,
            listIdentifier: "server.modelProviders.list",
            headers: true, footers: true
        )
        traitOverrides.appRootEnvironment = root
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var coordinator: ConnectionCoordinator { root.coordinator }
    private var palette: ThemePalette { root.themeStore.activeThemeID.palette }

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

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Usage drifts while the screen is away; the base loads it on the way back.
        resumeFlowPollingIfLive()
        // A cancelled interactive pop appears again without disappearing.
        guard foregroundObserver == nil else { return }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.server != nil else { return }
                self.resumeFlowPollingIfLive()
                self.setNeedsLoad()
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        foregroundObserver = nil
        endpointRecheckTask?.cancel()
        flowAttempt?.stopPolling()
        super.viewDidDisappear(animated)
    }

    override func updateProperties() {
        let server = server
        installSwitcher(server)
        // A sign-in that settles changes what the server has; show it.
        let settled = flowAttempt?.isSettled ?? false
        if settled, !attemptWasSettled, let attempt = flowAttempt {
            reloadIfVisible(serverId: attempt.serverId)
        }
        attemptWasSettled = settled
        let locked = isLocked
        if locked, lockCover == nil {
            // Its sheet sits over the cover. A sign-in already started stays the server's, unwatched, and can be
            // returned to after the unlock; the other sheets go with the page's rows.
            flowAttempt?.stopPolling()
            if let flowSheet { Router.finish(flowSheet) }
        }
        let isUnlocked = !locked && lockCover != nil && viewIfLoaded?.window != nil
        addSheet?.refresh()
        super.updateProperties()
        lockCover = ScopedLockCoverViewController.sync(
            lockCover, locked: locked, over: self, target: lockTarget, title: placeTitle ?? navigationItem.subtitle ?? String(localized: "Project")
        )
        if isUnlocked { resumeFlowPollingIfLive() }
    }

    // MARK: - Lock

    private var lockTarget: ScopedLockTarget { .workspace(serverId: target.serverId, workspaceId: target.placeId ?? "") }

    /// The project the page is for is locked now.
    private var isLocked: Bool { placeId != nil && ScopedLockService.shared.isLocked(lockTarget) }

    /// The project's name, as the server's tree has it: it is all a locked one shows.
    private var placeTitle: String? { placeId.flatMap { loadConnection()?.heldPlaceTree?.value?[$0]?.title } }

    override var loadPolicy: LoadPolicy { .eachAppearance }

    /// The visible server: it owns the providers and the usage. A lock drops them, and its end loads them again.
    override func loadSubject() -> AnyHashable? { AnyHashable([AnyHashable(server?.id), AnyHashable(isLocked)]) }

    /// The visible server's connection: the base reloads the page by itself when it
    /// installs an API client again after a rebuild.
    override func loadConnection() -> ServerConnection? {
        server.flatMap { coordinator.connection(for: $0.id) }
    }

    /// Host-local state belongs to one server: a switch starts that server's
    /// rows from nothing and loads them again. A live sign-in stays: it is bound
    /// to its own server's client and keeps polling.
    override func subjectDidChange() {
        statuses = []
        local = nil
        adding = nil
        setupState = .unknown
        quotas = nil
        quotaReadFailed = false
        quotaTask?.cancel()
        endpointRecheckTask?.cancel()
        errorMessage = nil
        if let apiKeySheet { Router.finish(apiKeySheet) }
        if let addSheet { Router.finish(addSheet) }
    }

    // MARK: - Bar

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
            destination: .modelProviders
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

    // MARK: - Data

    /// The visible server's providers and usage: the base runs it on every
    /// appearance, on pull to refresh, when the app becomes active, and when the
    /// server changes; a credential change or a settled sign-in asks for it
    /// through `setNeedsLoad()`. A load that cannot run throws, and the base's
    /// failed row says so with a Retry; a load this page cancelled (it left, or
    /// a newer one replaced it) leaves the providers it had, which are hidden
    /// with the failure and kept for the retry.
    override func load() async throws {
        guard let serverId = server?.id, !isLocked else { return }
        quotaTask?.cancel()
        guard let client = await coordinator.apiClientReady(for: serverId) else {
            throw noConnectionFailure()
        }
        guard !isLocked else { return }
        // Usage is provider round-trips on the server, often seconds: it loads
        // beside the providers and fills in when it lands, so the load (and a
        // pull to refresh) ends with the providers. A read that fails keeps the
        // usage already on screen.
        let usage = Task { try? await client.fetchProviderQuotas() }
        let page: ProviderAuthStatusResponse
        do {
            page = try await client.providersPageStatus(placeId: placeId)
        } catch {
            usage.cancel()
            throw error
        }
        guard !Task.isCancelled, !isLocked else {
            usage.cancel()
            return
        }
        let loaded = page.providers
        statuses = loaded
        local = page.local
        adding = page.adding
        navigationItem.subtitle = placeId.flatMap { _ in page.adding?.place.title ?? placeTitle }
        setupState = ProviderSetupState(providerStatuses: loaded)
        // The host answers `checking` rather than hold the list for a slow endpoint; its probe
        // ends within seconds, so one reload then shows the result.
        endpointRecheckTask?.cancel()
        if loaded.contains(where: { $0.endpointStatus?.isChecking == true }) {
            endpointRecheckTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, self.server?.id == serverId else { return }
                self.setNeedsLoad()
            }
        }
        errorMessage = nil
        // A retry shows "Loading usage…", not the last failure.
        quotaReadFailed = false
        quotaTask = Task { [weak self] in
            let fetched = await withTaskCancellationHandler {
                await usage.value
            } onCancel: {
                usage.cancel()
            }
            guard !Task.isCancelled, let self, self.server?.id == serverId else { return }
            if let fetched { quotas = fetched }
            quotaReadFailed = fetched == nil
        }
    }

    private func reloadIfVisible(serverId: String) {
        guard serverId == server?.id else { return }
        setNeedsLoad()
    }

    // MARK: - List

    private var connectedProviders: [ProviderAuthProviderStatus] {
        statuses
            .filter(\.authenticated)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var groups: (connected: [Item], local: [Item], addable: [String]) {
        Self.providerGroups(statuses: statuses, local: local)
    }

    /// The project whose providers the page shows; nil for the whole server, and once another server is visible.
    private var placeId: String? { server?.id == target.serverId ? target.placeId : nil }

    /// The providers Add Provider lists: those not connected yet, or what the server says can be added.
    private var addableProviders: [ProviderAuthProviderStatus] {
        if signsSignIn { return adding?.providers ?? [] }
        let ids = Set(groups.addable)
        return statuses.filter { ids.contains($0.id) }
    }

    /// Every connected provider says something about its usage, even when
    /// the server has none for it; a provider that is not connected has none.
    private func usage(for provider: ProviderAuthProviderStatus) -> ProviderUsage? {
        guard provider.authenticated else { return nil }
        guard let quotas else { return quotaReadFailed ? .unavailable : .loading }
        guard let quota = quotas.quota(forProviderId: provider.id) else { return .notReported(note: quotas.note) }
        return .reported(quota)
    }

    private var hasLiveSignIn: Bool {
        flowAttempt.map { !$0.isSettled } ?? false
    }

    /// The visible server takes sign-ins and keys; on until its capabilities load.
    var signInOn: Bool { signsSignIn || signOutOn }

    /// Add Provider has something to offer. A server that has sign-ins signed for says what; nothing, where this
    /// person may add none.
    private var offersAdding: Bool { signsSignIn ? adding != nil : signInOn }

    /// Each sign-in there is signed for by this device (`capabilities.providerSignIn`).
    private var signsSignIn: Bool { loadConnection()?.signsProviderSignIn ?? false }

    /// The server takes sign-ins, keys and sign-outs by this device's access alone (`ServerFeature.providerAuth`).
    private var signOutOn: Bool { loadConnection()?.offers(.providerAuth) ?? true }

    override func sections() -> [ListSection<Section, Item>] {
        // Without a server there is nothing to list: the page is its state. Locked, it is the cover.
        guard server != nil, !isLocked else { return [] }
        var sections: [ListSection<Section, Item>] = []
        if flowAttempt != nil, flowSheet == nil {
            sections.append(ListSection(.signInAttempt, items: [.signInAttempt]))
        }
        // The load's own state, and its Retry: the base draws it in this place.
        sections.append(ListSection(.state, items: []))
        // A failure hides the provider groups: what they would list is the load
        // that failed, and the row says so above them.
        if loadFailure == nil, ProviderConfigurationPresentation(state: setupState).showsProviderSections {
            let groups = groups
            // A voice service on the host is not a model provider: it leaves the first step in place.
            let connectsModels = !groups.connected.isEmpty || groups.local.contains {
                if case .localService = $0 { false } else { true }
            }
            if !groups.connected.isEmpty {
                sections.append(folding(.connected, header: String(localized: "Connected"), footer: connectedFooterText, items: groups.connected))
            } else if offersAdding, !connectsModels {
                // No model provider connected anywhere: the first step, in place of the group.
                sections.append(ListSection(.connected, header: String(localized: "Connected"), items: [.onboarding]))
            }
            // Add Provider right under what is connected, before the host's machine.
            sections.append(offersAdding
                ? ListSection(.addProvider, items: [.addProvider])
                : ListSection(.signInOff, items: [.signInOff]))
            if let local, !groups.local.isEmpty {
                sections.append(folding(.local, header: local.title, items: groups.local))
            }
        }
        // A credential change or a sign-in that failed is the page's own error,
        // not the load's: it is a line of its own, with nothing to retry.
        if errorMessage != nil {
            sections.append(ListSection(.error, items: [.error]))
        }
        return sections
    }

    /// A section with a heading that folds: folded, its heading alone, with neither rows nor footer.
    /// The fold is kept on this device by the section's id.
    private func folding(
        _ section: Section, header: String, footer: String? = nil, items: [Item]
    ) -> ListSection<Section, Item> {
        let id = section.rawValue
        let folded = folds.isFolded(id)
        return ListSection(
            section,
            header: header,
            footer: folded ? nil : footer,
            items: folded ? [] : items,
            fold: ListFold(isFolded: folded, identifier: "server.modelProviders.section.\(id)") { [weak self] in
                guard let self else { return }
                folds.setFolded(!folded, for: id)
                setNeedsUpdateProperties()
            }
        )
    }

    /// Connected and the host's own machine carry headings; the sign-in attempt,
    /// state, Add Provider, sign-in-off, and error rows do not.
    override func showsHeader(for section: Section) -> Bool {
        switch section {
        case .connected, .local:
            true
        case .signInAttempt, .state, .addProvider, .signInOff, .error:
            false
        }
    }

    /// The load's own state, in the list: a compact loading row until the
    /// providers are here, and one failed row with Retry.
    override func stateSection() -> Section? { .state }

    /// Nothing loaded yet: the page does not know what the server has.
    override func hasContent() -> Bool { setupState != .unknown }

    override func loadingCaption() -> String? { String(localized: "Loading providers…") }

    override func failureTitle() -> String? { String(localized: "Couldn't Load Providers") }

    /// A page with no server says so over the whole screen instead of in a row.
    override func wholeScreenState() -> LoadState? {
        server == nil ? .serverUnavailable : nil
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .signInAttempt:
            guard let attempt = flowAttempt else { return AnyHashable(0) }
            return AnyHashable([
                AnyHashable(ObjectIdentifier(attempt)), AnyHashable(attempt.flow.status.rawValue),
                AnyHashable(attempt.isGone), AnyHashable(attempt.isSettled), AnyHashable(server?.id),
            ])
        case .provider(let id):
            guard let provider = statuses.first(where: { $0.id == id }) else { return AnyHashable(0) }
            return AnyHashable([
                AnyHashable(provider.name), AnyHashable(provider.authenticated),
                AnyHashable(provider.credentialType?.rawValue), AnyHashable(provider.expiresAt),
                AnyHashable(provider.maskedKey), AnyHashable(provider.supportsApiKey), AnyHashable(provider.oauth != nil),
                AnyHashable(provider.destination),
                AnyHashable(provider.configuredAuth), AnyHashable(provider.endpointStatus),
                AnyHashable(provider.capabilities),
                AnyHashable(hostLabel),
                AnyHashable(local != nil),
                AnyHashable(usage(for: provider)),
                AnyHashable(actionInFlightId == id), AnyHashable(hasLiveSignIn), AnyHashable(actionInFlightId != nil),
                AnyHashable(signInOn), AnyHashable(provider.signIn), AnyHashable(provider.needsSignIn), AnyHashable(provider.signInNote),
            ])
        case .localService(let id):
            return AnyHashable(local?.services.first { $0.id == id })
        case .addProvider:
            return AnyHashable([AnyHashable(addableProviders.count), AnyHashable(adding?.place)])
        case .error:
            return AnyHashable([AnyHashable(errorMessage)])
        case .onboarding:
            return AnyHashable(0)
        case .signInOff:
            return AnyHashable(signInOffMessage)
        }
    }

    /// Where this server's providers are set up: a server with places does it itself, by its own name.
    private var signInOffMessage: String {
        if signsSignIn { return String(localized: "Your role here doesn\u{2019}t let you add a provider.") }
        guard let connection = loadConnection(), connection.hasPlaces else {
            return String(localized: "Provider sign-in is off on this server. Its providers are set up outside Oppi.")
        }
        if let software = connection.connectedServerName {
            return String(localized: "Provider sign-in is off on this server. Its providers are set up in \(software).")
        }
        return String(localized: "Provider sign-in is off on this server. Its providers are set up on this server.")
    }

    /// When the oldest usage on screen was read, so a stale bar is
    /// recognizable: a cached reading can be older than the request that
    /// brought it. It is the connected group's footer, rebuilt on every pass.
    private var connectedFooterText: String? {
        let shown = connectedProviders.compactMap { usage(for: $0)?.quota }
            .filter { $0.authenticated && !$0.isLoading }
        guard let fetchedAt = shown.map(\.fetchedAt).min() else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(fetchedAt) / 1000)
        let hasTick = shown.contains { $0.windows.contains { $0.evenPaceRemainingFraction(at: Date()) != nil } }
        // A reading served from the cache after a long idle can be days old.
        let day: Date.FormatStyle.DateStyle = Calendar.current.isDateInToday(date) ? .omitted : .abbreviated
        return "Usage as of \(date.formatted(date: day, time: .shortened))."
            + (hasTick ? " The tick on each bar marks an even pace." : "")
    }

    // MARK: - Rows

    /// The page's rows are the kit's theme cards, filled by
    /// `configureCard(_:item:)`.
    override var rowStyle: ListRowStyle { .card }

    override func configureCard(_ cell: SidebarListCell, item: Item) {
        let palette = palette
        switch item {
        case .signInAttempt:
            configureAttemptRow(cell, palette: palette)
        case .onboarding:
            ListScreen.staticRow(cell, identifier: "server.modelProviders.onboarding")
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 12, leading: 0, bottom: 12, trailing: 0)) {
                ControlRowViews.stack([
                    ControlRowViews.symbolLabel(
                        "Connect a model provider",
                        systemImage: "key.fill",
                        style: .headline,
                        color: palette.ui.fg
                    ),
                    ControlRowViews.label(
                        "Finish setup in Add Provider by signing in or adding an API key. This unlocks model selection for sessions on this server.",
                        style: .footnote,
                        color: palette.ui.comment
                    ),
                ], spacing: 8)
            }
        case .provider(let id):
            ListScreen.staticRow(cell)
            guard let provider = statuses.first(where: { $0.id == id }) else { return }
            cell.contentConfiguration = ProviderRowConfiguration(
                provider: provider,
                usage: usage(for: provider),
                action: rowAction(for: provider),
                themeID: root.themeStore.activeThemeID,
                now: Date(),
                hostLabel: hostLabel,
                inHostSection: local != nil,
                place: placeId == nil ? nil : provider.signIn?.place.title
            )
        case .localService(let id):
            configureLocalServiceRow(cell, id: id, palette: palette)
        case .addProvider:
            configureAddProviderRow(cell, palette: palette)
        case .signInOff:
            ListScreen.staticRow(cell, identifier: "server.modelProviders.signInOff")
            var content = UIListContentConfiguration.cell()
            content.text = signInOffMessage
            content.textProperties.color = palette.ui.comment
            cell.contentConfiguration = content
        case .error:
            ListScreen.staticRow(cell, identifier: "server.modelProviders.error")
            let message = errorMessage
            cell.contentConfiguration = ControlViewContent {
                ControlRowViews.label(message, style: .body, color: palette.ui.red)
            }
        }
    }

    private func configureAttemptRow(_ cell: SidebarListCell, palette: ThemePalette) {
        guard let attempt = flowAttempt else { return }
        let status = attempt.isGone
            ? "No longer on the server"
            : ProviderAuthFlowPresentation.statusText(attempt.flow.status)
        let summary = attempt.serverId == server?.id ? status : "\(status) \u{00B7} \(attempt.serverName)"
        let title = "Sign in to \(attempt.providerName)"
        let trailing = attempt.isSettled ? "View" : "Return"
        ListScreen.buttonRow(
            cell,
            identifier: "server.modelProviders.signInAttempt",
            label: title,
            value: summary
        ) { [weak self] in
            self?.presentFlowSheet()
        }
        let providerId = attempt.flow.providerId
        cell.contentConfiguration = ControlViewContent {
            let icon = UIImageView(image: EntityIcon.image(.providerNamed(providerId, attempt.providerName), size: 18))
            icon.contentMode = .scaleAspectFit
            NSLayoutConstraint.activate([
                icon.widthAnchor.constraint(equalToConstant: 18),
                icon.heightAnchor.constraint(equalToConstant: 18),
            ])
            let text = ControlRowViews.stack([
                ControlRowViews.label(title, style: .body, color: palette.ui.fg),
                ControlRowViews.label(summary, style: .caption1, color: palette.ui.comment),
            ], spacing: 2)
            let action = ControlRowViews.label(trailing, style: .subheadline, color: palette.ui.blue, lines: 1)
            action.setContentCompressionResistancePriority(.required, for: .horizontal)
            action.setContentHuggingPriority(.required, for: .horizontal)
            return ControlRowViews.stack([icon, text, ControlRowViews.spacer(), action], axis: .horizontal, spacing: 12, alignment: .center)
        }
    }

    // MARK: - Row actions

    /// A provider row's trailing control. `perform` runs a chosen action: at once on this page, or
    /// after Add Provider closes, so the sign-in or key sheet opens over this page.
    private func rowAction(
        for provider: ProviderAuthProviderStatus,
        perform: @escaping (@escaping @MainActor () -> Void) -> Void = { $0() }
    ) -> ProviderRowAction {
        guard signInOn else { return .noAction }
        if actionInFlightId == provider.id { return .busy }
        // A provider's sign-in program may name its own action ("Continue with ChatGPT").
        let signInTitle = provider.oauth?.presentation?.actionTitle
            ?? (provider.authenticated ? "Sign In Again" : "Sign In")
        let signIn = UIAction(
            title: signInTitle,
            attributes: hasLiveSignIn ? .disabled : []
        ) { [weak self] _ in perform { self?.askWhereToSignIn(provider) } }
        // A key that is signed for is a sign-in like any other, one at a time: the server asks for it, and for
        // whatever else that provider wants to know.
        let asksForKey = signsSignIn
        let setKey: @MainActor () -> Void = { [weak self] in
            guard asksForKey else { self?.presentAPIKeyEditor(for: provider); return }
            self?.startFlow(provider, launchMode: .phoneBrowser, method: .apiKey)
        }
        let apiKey = UIAction(
            title: provider.apiKeyActionTitle,
            attributes: asksForKey && hasLiveSignIn ? .disabled : []
        ) { _ in perform(setKey) }
        if provider.authenticated, provider.needsSignIn != true {
            var items: [UIMenuElement] = []
            if provider.oauth != nil { items.append(signIn) }
            if provider.supportsApiKey { items.append(apiKey) }
            if provider.credentialType == .oauth, let usageURL = provider.oauth?.presentation?.manageUsageURL {
                items.append(UIAction(title: "Manage usage", image: UIImage(systemName: "gauge.with.dots.needle.33percent")) { [weak self] _ in
                    self?.root.opener.follow(.webLink(usageURL))
                })
            }
            // Only a stored credential can be removed; a key from the host's configuration stays there.
            if signOutOn, provider.credentialType != nil {
                items.append(UIAction(title: "Sign Out", image: UIImage(systemName: "rectangle.portrait.and.arrow.right"), attributes: .destructive) { [weak self] _ in
                    self?.confirmSignOut(provider)
                })
            }
            return items.isEmpty ? .noAction : .menu(UIMenu(children: items))
        }
        let idle = actionInFlightId == nil
        // The button opens a choice, so it says Connect; a sign-in program's own title is for the action that
        // starts its sign-in (the menu item here, the button below).
        if provider.oauth != nil, provider.supportsApiKey {
            return .connect(title: "Connect", enabled: idle, menu: UIMenu(children: [signIn, apiKey]), action: nil)
        }
        if provider.oauth != nil {
            return .connect(title: signInTitle, enabled: idle && !hasLiveSignIn, menu: nil) { [weak self] in
                perform { self?.askWhereToSignIn(provider) }
            }
        }
        if provider.supportsApiKey {
            return .connect(title: apiKey.title, enabled: idle && !(asksForKey && hasLiveSignIn), menu: nil) { perform(setKey) }
        }
        if signsSignIn { return .noAction }
        return .connect(title: "Connect", enabled: false, menu: nil, action: nil)
    }

    // MARK: - Add Provider

    private func configureAddProviderRow(_ cell: SidebarListCell, palette: ThemePalette) {
        let title = String(localized: "Add Provider")
        let count = addableProviders.count
        let providersText = count == 1 ? String(localized: "1 provider") : String(localized: "\(count) providers")
        let detail = adding.map { String(localized: "\(providersText) for \($0.place.title)") } ?? providersText
        ListScreen.buttonRow(cell, identifier: "server.modelProviders.addProvider", label: title, value: detail) { [weak self] in
            self?.presentAddProvider()
        }
        cell.contentConfiguration = ModelProviderAddViewController.addRow(title: title, detail: detail, palette: palette)
    }

    /// Add Provider over this page: a provider's action there closes the sheet, then runs here.
    func presentAddProvider() {
        guard !isLocked else { return }
        guard addSheet?.navigationController?.presentingViewController == nil else { return }
        let sheet = ModelProviderAddViewController(
            root: root,
            model: { [weak self] in
                guard let self else { return .init(providers: [], hostLabel: "") }
                return .init(providers: addableProviders, hostLabel: hostLabel, place: adding?.place)
            },
            action: { [weak self] provider, sheet in
                self?.rowAction(for: provider) { [weak sheet] run in
                    guard let sheet else { return run() }
                    Router.finish(sheet, completion: run)
                } ?? .noAction
            }
        )
        addSheet = sheet
        Router.present(sheet, presentation: .sheet.inNavigation(), from: self)
    }

    // MARK: - On this machine

    /// A voice service on the host's machine: its name, how it is and what it serves, why it is not
    /// ready, and what it offers.
    private func configureLocalServiceRow(_ cell: SidebarListCell, id: String, palette: ThemePalette) {
        guard let service = local?.services.first(where: { $0.id == id }) else {
            ListScreen.staticRow(cell)
            return
        }
        let status = Self.localServiceStatus(service)
        let statusColor: UIColor = switch service.state {
        case "ready": palette.green
        case "checking": palette.comment
        default: palette.ui.orange
        }
        ListScreen.staticRow(cell, identifier: "server.modelProviders.local.\(service.name)")
        cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 12, trailing: 0)) {
            let icon = UIImageView(image: UIImage(systemName: "waveform"))
            icon.tintColor = palette.ui.blue
            icon.contentMode = .scaleAspectFit
            NSLayoutConstraint.activate([
                icon.widthAnchor.constraint(equalToConstant: 18),
                icon.heightAnchor.constraint(equalToConstant: 18),
            ])
            var lines: [UIView] = [
                ControlRowViews.label(service.name, style: .body, color: palette.ui.fg),
                ControlRowViews.label(status, style: .caption1, color: statusColor),
            ]
            if let detail = service.detail {
                lines.append(ControlRowViews.label(detail, style: .caption1, color: palette.ui.comment))
            }
            let text = ControlRowViews.stack(lines, spacing: 2)
            if let tags = service.capabilities, !tags.isEmpty {
                let row = ProviderCapabilityTagsView()
                row.apply(tags, palette: palette, identifier: "server.modelProviders.local.\(service.name).capabilities")
                text.setCustomSpacing(6, after: lines[lines.count - 1])
                text.addArrangedSubview(row)
            }
            return ControlRowViews.stack([icon, text], axis: .horizontal, spacing: 12, alignment: .top)
        }
    }

    /// "Running · Dictation, Read aloud": the service's state in words, then what it serves.
    static func localServiceStatus(_ service: ProviderLocalService) -> String {
        let state = switch service.state {
        case "ready": String(localized: "Running")
        case "checking": String(localized: "Checking…")
        case "unreachable": String(localized: "Not reachable")
        case "needs_credentials": String(localized: "Needs credentials")
        case "not_configured": String(localized: "Not set up")
        default: service.state
        }
        return service.serves.isEmpty ? state : "\(state) · \(service.serves.joined(separator: ", "))"
    }

    /// The row's cell, to anchor a sheet that pops over on iPad.
    private func anchor(for provider: ProviderAuthProviderStatus) -> UIView? {
        indexPath(for: .provider(provider.id)).flatMap(collectionView.cellForItem(at:))
    }

    /// Where the sign-in page opens, asked before any flow starts.
    private func askWhereToSignIn(_ provider: ProviderAuthProviderStatus) {
        guard !hasLiveSignIn else { return }
        // A host with one place to open the page asks nothing.
        if let oauth = provider.oauth, oauth.supportsServerBrowserLaunch != oauth.supportsPhoneBrowserLaunch {
            startFlow(provider, launchMode: oauth.supportsPhoneBrowserLaunch ? .phoneBrowser : .serverBrowser)
            return
        }
        let sheet = UIAlertController(
            title: "Sign in to \(provider.name)",
            message: "Choose where the sign-in page opens. On server opens a browser on the server's own desktop.",
            preferredStyle: .actionSheet
        )
        let phone = UIAlertAction(title: "On this \(ThisDevice.kind)", style: .default) { [weak self] _ in
            self?.startFlow(provider, launchMode: .phoneBrowser)
        }
        sheet.addAction(phone)
        sheet.addAction(UIAlertAction(title: "On server", style: .default) { [weak self] _ in
            self?.startFlow(provider, launchMode: .serverBrowser)
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        sheet.preferredAction = phone
        AlertAnchor.present(sheet, from: self, anchor: anchor(for: provider))
    }

    private func confirmSignOut(_ provider: ProviderAuthProviderStatus) {
        Confirmation(
            title: "Sign out of \(provider.name)?",
            message: "This removes the server's saved key or sign-in for \(provider.name). You will need to sign in again to use it.",
            actionTitle: "Sign Out"
        ).present(from: self, anchor: anchor(for: provider)) { [weak self] in
            self?.signOut(provider)
        }
    }

    func presentAPIKeyEditor(for provider: ProviderAuthProviderStatus) {
        let editor = ProviderAPIKeyViewController(provider: provider, root: root) { [weak self] key in
            self?.saveAPIKey(key, for: provider)
        }
        apiKeySheet = editor
        Router.present(editor, presentation: .sheet.inNavigation(), from: self)
    }

    var hostLabel: String {
        loadConnection()?.shownServerName ?? String(localized: "This server")
    }

    // MARK: - Credential changes

    func apiClient() -> APIClient? {
        guard let serverId = server?.id else { return nil }
        return coordinator.apiClient(for: serverId)
    }

    private func saveAPIKey(_ key: String, for provider: ProviderAuthProviderStatus) {
        guard let api = apiClient(), let editor = apiKeySheet else {
            apiKeySheet?.errorMessage = "Invalid server address"
            return
        }
        actionInFlightId = provider.id
        editor.isSaving = true
        editor.errorMessage = nil
        Task { [weak self, weak editor] in
            defer {
                self?.actionInFlightId = nil
                editor?.isSaving = false
            }
            guard await AppLockService.shared.authorizeProtectedAction(
                reason: String(localized: "Save the \(provider.name) API key")
            ) else { return }
            do {
                try await api.setProviderAPIKey(providerId: provider.id, key: key)
                if let editor { Router.finish(editor) }
                self?.setNeedsLoad()
            } catch {
                editor?.errorMessage = "Failed to save API key: \(error.localizedDescription)"
            }
        }
    }

    private func signOut(_ provider: ProviderAuthProviderStatus) {
        guard let api = apiClient() else {
            errorMessage = "Invalid server address"
            return
        }
        actionInFlightId = provider.id
        Task { [weak self] in
            defer { self?.actionInFlightId = nil }
            guard await AppLockService.shared.authorizeProtectedAction(
                reason: String(localized: "Remove the \(provider.name) credential")
            ) else { return }
            do {
                try await api.removeProviderCredential(providerId: provider.id)
                self?.errorMessage = nil
                self?.setNeedsLoad()
            } catch {
                self?.errorMessage = "Failed to remove credential: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Sign-in flow

    private func startFlow(
        _ provider: ProviderAuthProviderStatus,
        launchMode: ProviderAuthFlowSnapshot.LaunchMode,
        method: ProviderSignInMethod = .oauth
    ) {
        guard !isLocked else { return }
        guard !hasLiveSignIn, let server, let api = apiClient() else {
            if !hasLiveSignIn { errorMessage = "Invalid server address" }
            return
        }
        let target = signsSignIn ? provider.signIn : nil
        let signer = target == nil ? nil : loadConnection()?.deviceSigner
        if signsSignIn, signer == nil {
            errorMessage = String(localized: "This device can\u{2019}t sign in to providers there. Pair it again.")
            return
        }
        actionInFlightId = provider.id
        Task { [weak self] in
            defer { self?.actionInFlightId = nil }
            guard await AppLockService.shared.authorizeProtectedAction(
                reason: String(localized: "Sign in to \(provider.name)")
            ), self?.isLocked == false else { return }
            do {
                let flow = if let target, let signer {
                    try await api.startProviderAuthFlow(for: target, method: method, as: signer)
                } else {
                    try await api.startProviderAuthFlow(providerId: provider.id, launchMode: launchMode)
                }
                guard let self else { return }
                flowAttempt?.stopPolling()
                let attempt = ProviderAuthFlowAttempt(
                    flow: flow,
                    client: api,
                    serverId: server.id,
                    serverName: server.name,
                    providerName: provider.name,
                    oauth: provider.oauth,
                    title: method == .apiKey ? provider.apiKeyActionTitle : nil,
                    target: target
                )
                attemptWasSettled = false
                flowAttempt = attempt
                errorMessage = nil
                resumeFlowPollingIfLive()
                presentFlowSheet()
            } catch {
                self?.errorMessage = "Failed to start login: \(error.localizedDescription)"
            }
        }
    }

    private func presentFlowSheet() {
        guard let attempt = flowAttempt, flowSheet == nil, !isLocked else { return }
        let sheet = ProviderSignInViewController(
            attempt: attempt,
            root: root,
            visibleServerId: { [weak self] in self?.server?.id },
            onDone: { [weak self] in self?.closeFlowSheet() },
            onCancel: { [weak self] in self?.cancelFlow(attempt) }
        )
        flowSheet = sheet
        Router.present(sheet, presentation: .sheet.inNavigation(), from: self) { [weak self] in
            self?.flowSheetDismissed(attempt)
        }
    }

    private func resumeFlowPollingIfLive() {
        guard let attempt = flowAttempt, !attempt.isSettled, !isLocked else { return }
        attempt.startPolling()
    }

    /// Cancel Sign-In is the only way to end a live attempt. The sheet closes
    /// only after the server acknowledges; on failure it stays open with the error.
    private func cancelFlow(_ attempt: ProviderAuthFlowAttempt) {
        Task { [weak self] in
            guard await attempt.cancel(reason: "Cancelled by user"), let self else { return }
            // A login can commit just before the cancel lands; show the real state.
            reloadIfVisible(serverId: attempt.serverId)
            if flowAttempt === attempt { closeFlowSheet() }
        }
    }

    private func closeFlowSheet() {
        flowAttempt?.stopPolling()
        flowAttempt = nil
        if let flowSheet { Router.finish(flowSheet) }
    }

    /// Dismissing never cancels. A live attempt keeps polling and stays
    /// reachable from the list; a settled one is cleared.
    private func flowSheetDismissed(_ attempt: ProviderAuthFlowAttempt) {
        flowSheet = nil
        guard flowAttempt === attempt, !attempt.sheetDismissed() else { return }
        flowAttempt = nil
    }
}

#if DEBUG
extension ModelProvidersViewController {
    var hasLoadedProvidersForPreview: Bool {
        !statuses.isEmpty
    }
}
#endif

extension ModelProvidersViewController: LockedPage {
    var pageLock: ScopedLockTarget? { placeId == nil ? nil : lockTarget }
}
