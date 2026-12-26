import UIKit

/// Add Provider (opened from Providers): every provider the host has that is not connected yet, with a
/// search field, the few the host suggests first, then every other provider. Its rows are Providers' own
/// rows with their Connect, Sign In, or Set Key; the page that opened the sheet supplies their actions,
/// which close the sheet and run the page's flow.
@MainActor
final class ModelProviderAddViewController: ListScreenController<
    ModelProviderAddViewController.Section, ModelProviderAddViewController.Item
> {
    enum Section: Hashable, Sendable { case place, suggested, all }

    enum Item: Hashable, Sendable {
        case provider(String)
        /// Nothing left to connect.
        case allConnected
        /// Where the new provider goes.
        case place
    }

    /// What the sheet lists, read from the page each pass.
    struct Model {
        /// The providers not connected yet.
        var providers: [ProviderAuthProviderStatus]
        var hostLabel: String
        /// Where a new provider goes, on a server with places.
        var place: ProviderPlace?
    }

    /// The rows of each section for `query`: the suggested providers (as the host flags them) and
    /// every other provider, each sorted by name. A query keeps the providers whose name or id contains it.
    static func groups(
        providers: [ProviderAuthProviderStatus],
        query: String
    ) -> (suggested: [String], all: [String]) {
        let matching = providers
            .filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return (
            matching.filter { $0.suggested == true }.map(\.id),
            matching.filter { $0.suggested != true }.map(\.id)
        )
    }

    private let root: AppRootEnvironment
    private let model: () -> Model
    private let action: (ProviderAuthProviderStatus, ModelProviderAddViewController) -> ProviderRowAction
    private let search = ScreenSearchController(prompt: String(localized: "Search providers"))
    private var query = "" {
        didSet { setNeedsUpdateProperties() }
    }

    init(
        root: AppRootEnvironment,
        model: @escaping () -> Model,
        action: @escaping (ProviderAuthProviderStatus, ModelProviderAddViewController) -> ProviderRowAction
    ) {
        self.root = root
        self.model = model
        self.action = action
        super.init(
            title: String(localized: "Add Provider"),
            listIdentifier: "server.modelProviders.add.list",
            headers: true
        )
        traitOverrides.appRootEnvironment = root
        search.install(on: self, alwaysVisible: true)
        search.searchController.searchBar.accessibilityIdentifier = "server.modelProviders.add.search"
        search.searchController.searchBar.autocapitalizationType = .none
        search.onTextChange = { [weak self] text in
            guard let self else { return }
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard trimmed != query else { return }
            query = trimmed
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            Router.finish(self)
        })
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        search.hostDidAppear(self)
    }

    /// The page's providers or actions changed: draw the rows again.
    func refresh() { setNeedsUpdateProperties() }

    // MARK: - List

    override func sections() -> [ListSection<Section, Item>] {
        let model = model()
        let groups = Self.groups(providers: model.providers, query: query)
        var sections: [ListSection<Section, Item>] = []
        // Where it goes, above whatever is offered; a search that finds nothing says only that.
        if let place = model.place, !(groups.suggested.isEmpty && groups.all.isEmpty) {
            sections.append(ListSection(
                .place, footer: String(localized: "Sessions in \(place.title), and in the projects inside it, can use it."), items: [.place]
            ))
        }
        if !groups.suggested.isEmpty {
            sections.append(ListSection(.suggested, header: String(localized: "Suggested"), items: groups.suggested.map(Item.provider)))
        }
        if !groups.all.isEmpty {
            let header = groups.suggested.isEmpty && query.isEmpty ? nil : String(localized: "All Providers")
            sections.append(ListSection(.all, header: header, items: groups.all.map(Item.provider)))
        } else if model.providers.isEmpty, query.isEmpty {
            sections.append(ListSection(.all, items: [.allConnected]))
        }
        return sections
    }

    /// A search that matched nothing.
    override func emptyState() -> LoadState? {
        query.isEmpty ? nil : .noResults(query: query)
    }

    override func inputs(of item: Item) -> AnyHashable {
        let model = model()
        switch item {
        case .provider(let id):
            guard let provider = model.providers.first(where: { $0.id == id }) else { return AnyHashable(0) }
            // A row's action is rebuilt with it; its enablement is what changes.
            let enabled: Bool? = if case .connect(_, let enabled, _, _) = action(provider, self) { enabled } else { nil }
            return AnyHashable([AnyHashable(provider.name), AnyHashable(provider.oauth != nil),
                                AnyHashable(provider.supportsApiKey), AnyHashable(enabled), AnyHashable(model.hostLabel)])
        case .allConnected:
            return AnyHashable(0)
        case .place:
            return AnyHashable(model.place)
        }
    }

    override var rowStyle: ListRowStyle { .card }

    /// A row that adds something: a blue plus, its title in blue, and what it adds under it.
    static func addRow(title: String, detail: String, palette: ThemePalette) -> ControlViewContent {
        ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
            let icon = UIImageView(image: .icon(.providerAdd))
            icon.tintColor = palette.ui.blue
            icon.contentMode = .scaleAspectFit
            NSLayoutConstraint.activate([
                icon.widthAnchor.constraint(equalToConstant: 18),
                icon.heightAnchor.constraint(equalToConstant: 18),
            ])
            return ControlRowViews.stack([
                icon,
                ControlRowViews.stack([
                    ControlRowViews.label(title, style: .body, color: palette.ui.blue),
                    ControlRowViews.label(detail, style: .caption1, color: palette.ui.comment),
                ], spacing: 2),
            ], axis: .horizontal, spacing: 12, alignment: .center)
        }
    }

    override func configureCard(_ cell: SidebarListCell, item: Item) {
        let palette = root.themeStore.activeThemeID.palette
        let model = model()
        switch item {
        case .provider(let id):
            ListScreen.staticRow(cell)
            guard let provider = model.providers.first(where: { $0.id == id }) else { return }
            cell.contentConfiguration = ProviderRowConfiguration(
                provider: provider,
                usage: nil,
                action: action(provider, self),
                themeID: root.themeStore.activeThemeID,
                now: Date(),
                hostLabel: model.hostLabel
            )
        case .allConnected:
            ListScreen.staticRow(cell)
            var content = UIListContentConfiguration.cell()
            content.text = String(localized: "All providers are currently connected")
            content.textProperties.color = palette.ui.comment
            cell.contentConfiguration = content
        case .place:
            ListScreen.staticRow(cell, identifier: "server.modelProviders.add.place")
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 11, leading: 0, bottom: 11, trailing: 0)) {
                ControlRowViews.valueRow(String(localized: "Add to"), model.place?.title ?? "", palette: palette, style: .body)
            }
        }
    }
}

#if DEBUG
extension ModelProviderAddViewController {
    /// The search field filled in, as if typed: the screenshot preview's search state.
    func searchForPreview(_ text: String) {
        search.searchController.searchBar.text = text
        query = text
    }
}
#endif
