#if DEBUG
import UIKit

/// The real shell over a made-up Pi Roam whose projects nest, with the menu open
/// (`SCREENSHOT_SCREEN=project-list`).
///
/// `SCREENSHOT_PROJECT` opens the project of that id. `SCREENSHOT_UNFOLDED` and `SCREENSHOT_FOLDED` name the
/// projects this device unfolded and folded before, and `archive` for the archived ones. `SCREENSHOT_SERVER=workspaces` shows an Oppi
/// server's workspaces instead. `SCREENSHOT_ROW` scrolls the menu to its row of that number.
final class ProjectListPreviewController: PreviewRootController {
    private let isRoam: Bool
    private let sessionStore: SessionStore

    init() {
        let environment = ProcessInfo.processInfo.environment
        ScreenshotVolatileDefaults.applyThemeScheme(environment["SCREENSHOT_COLOR_SCHEME"])
        // Rex and Terminal hidden, as a person who has a Roam may have it.
        ScreenshotVolatileDefaults.apply([
            WorkspaceSidebarPlaces.layoutPreference.orderKey: ["schedules", "rex", "terminal"],
            WorkspaceSidebarPlaces.layoutPreference.shownKey: ["schedules"],
        ])
        let store = ServerStore(loadServers: { .init(records: [Self.server], unreadableIds: []) }, saveServer: { _, _ in })
        store.load()
        let coordinator = ConnectionCoordinator(serverStore: store)
        isRoam = environment["SCREENSHOT_SERVER"] != "workspaces"
        // The lists answer as the server would, so nothing reads as out of date.
        let workspaces = isRoam ? [] : Self.workspaces
        RouterModalSitesURLProtocol.serveLists(sessions: Self.sessions, workspaces: workspaces)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RouterModalSitesURLProtocol.self]
        let client = APIClient(
            baseURL: URL(string: "https://router-modal-sites.oppi") ?? URL(fileURLWithPath: "/"), token: "sk_preview", configuration: configuration
        )
        let connection = coordinator.activatePreviewServer(Self.server, apiClient: client, serverMenu: [], keepsPlaces: isRoam)
        connection.setIconAssetCacheForTesting(IconAssetCache(fetch: { id in await Self.picture(id) }))
        sessionStore = connection.sessionStore
        connection.sessionStore.switchServer(to: Self.server.id)
        if isRoam {
            PreviewScreens.serve(on: connection) { entry, page in Self.page(entry, page) }
        } else {
            workspaces.forEach { connection.workspaceStore.upsert($0, serverId: Self.server.id) }
        }
        connection.sessionStore.sessions = Self.sessions
        // Every launch starts as a new device.
        UserDefaults.standard.removeObject(
            forKey: PluginScreenDeviceMemory.key("folds", server: Self.server.id, entry: ServerPlaces.treeEntry, scope: "server")
        )
        for (name, folded) in [("SCREENSHOT_UNFOLDED", false), ("SCREENSHOT_FOLDED", true)] {
            for id in environment[name]?.split(separator: ",").map(String.init) ?? [] {
                PluginScreenDeviceMemory().setFolded(
                    folded, section: id == "archive" ? WorkspaceSidebarViewController.archiveFold : id,
                    server: Self.server.id, entry: ServerPlaces.treeEntry, scope: "server"
                )
            }
        }
        let root = AppRootEnvironment.preview(coordinator: coordinator)
        root.navigation.app.revealPairedServerShell()
        if let project = environment["SCREENSHOT_PROJECT"] {
            root.navigation.open(.place(.utility(.serverPlace(.init(serverId: Self.server.id, placeId: project)))))
        }
        super.init(root: root, themeStore: root.themeStore, content: QuickSessionOverShellController(root: root))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        ScreenshotPreviewOrientation.applyRequested()
        Task {
            try? await Task.sleep(for: .seconds(1))
            // The marks are not on the wire this fixture answers over: back to the whole sessions.
            if isRoam { sessionStore.sessions = Self.sessions }
            Self.first(WorkspaceDrawerController.self, in: self)?.toggleSidebar()
            guard let row = ProcessInfo.processInfo.environment["SCREENSHOT_ROW"].flatMap(Int.init),
                  let menu = Self.first(WorkspaceSidebarViewController.self, in: self)?.view,
                  let list = menu.subviews.lazy.compactMap({ $0 as? UICollectionView }).first else { return }
            try? await Task.sleep(for: .seconds(1))
            list.scrollToItem(at: IndexPath(item: min(row, list.numberOfItems(inSection: 0) - 1), section: 0), at: .top, animated: false)
        }
    }

    private static func first<Controller: UIViewController>(_: Controller.Type, in root: UIViewController) -> Controller? {
        root as? Controller ?? root.children.lazy.compactMap { first(Controller.self, in: $0) }.first
    }

    // MARK: The made-up server

    private static let server: PairedServer = {
        let fingerprint = "sha256:project-list-preview"
        guard let server = PairedServer(from: ServerCredentials(
            host: "home-mac.invalid", port: 7749, token: "sk_preview", name: "home-mac", scheme: .https,
            serverFingerprint: fingerprint, tlsCertFingerprint: "\(fingerprint)-leaf"
        ), sortOrder: 0) else { preconditionFailure("project list preview server") }
        return server
    }()

    /// Ids the model accepts: `ia_` and 43 characters.
    private static let websiteAsset = "ia_" + String(repeating: "w", count: 43)
    private static let gardenAsset = "ia_" + String(repeating: "g", count: 43)

    /// By name, as Pi Roam lists them. Garden goes six levels down.
    private static let projects = PlaceTree(places: [
        .init(id: "global", title: "Global", symbol: "globe"),
        .init(id: "long", title: "A very long project name that does not fit on one line", icon: .symbol("ruler")),
        .init(id: "bakery", title: "Bakery", icon: .emoji("🥐")),
        .init(id: "orders", parent: "bakery", title: "Orders", icon: .symbol("cart")),
        .init(id: "recipes", parent: "bakery", title: "Recipes", icon: .symbol("book.closed")),
        .init(id: "pastry", parent: "recipes", title: "Pastry"),
        .init(id: "sourdough", parent: "recipes", title: "Sourdough", icon: .emoji("🍞"), waiting: 1),
        .init(id: "suppliers", parent: "bakery", title: "Suppliers", icon: .symbol("truck.box")),
        .init(id: "website", parent: "bakery", title: "Website", icon: .image(assetId: websiteAsset)),
        .init(id: "garden", title: "Garden", icon: .image(assetId: gardenAsset)),
        .init(id: "greenhouse", parent: "garden", title: "Greenhouse"),
        .init(id: "tomatoes", parent: "greenhouse", title: "Tomatoes", icon: .emoji("🍅")),
        .init(id: "heirloom", parent: "tomatoes", title: "Heirloom Varieties", icon: .symbol("leaf")),
        .init(id: "seeds", parent: "heirloom", title: "Seed Saving"),
        .init(id: "germination", parent: "seeds", title: "Germination Tests for Next Spring", icon: .symbol("thermometer.medium"), waiting: 1),
        .init(id: "notes", title: "Notes"),
        .init(id: "reading", title: "Reading", icon: .emoji("📚")),
        .init(id: "market", title: "Market Stall", icon: .symbol("storefront"), archived: true),
        .init(id: "signs", parent: "market", title: "Signs", icon: .symbol("signpost.right")),
        .init(id: "chalk", parent: "signs", title: "Chalk Boards"),
    ])

    /// What the server's stream says: the tree, and a project's page with its sessions.
    private static func page(_ entry: String, _ page: String) -> [String: Any]? {
        switch entry {
        case ServerPlaces.treeEntry:
            return ["places": projects.places.map { place in
                var said: [String: Any] = ["id": place.id, "title": place.title]
                said["parent"] = place.parent
                said["symbol"] = place.symbol
                said["waiting"] = place.waiting
                said["archived"] = place.archived
                said["icon"] = place.icon.flatMap { try? JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) }
                return said
            }]
        case ServerPlaces.placeEntry:
            let rows: [[String: Any]] = sessions.filter { $0.workspaceId == page }.map {
                ["kind": "session", "id": $0.id, "title": $0.name ?? "", "at": $0.lastActivity.timeIntervalSince1970 * 1000, "place": page]
            }
            return projects[page].map { ["title": $0.title, "sections": [["id": "sessions", "header": "Sessions", "rows": rows]]] }
        default:
            return nil
        }
    }

    private static let workspaces = projects.places.filter { ["bakery", "garden", "website", "notes", "reading"].contains($0.id) }.map { node in
        Workspace(
            id: node.id, name: node.title, description: node.id == "bakery" ? "Orders, recipes and the shop" : nil,
            icon: node.icon ?? .defaultValue, systemPrompt: nil, hostMount: "~/\(node.id)", gitStatusEnabled: false,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000), updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    private static let sessions: [Session] = [
        session("Try the rye starter again", in: "sourdough", minutesAgo: 2, mark: .needsYou),
        session("Move the menu to the front page", in: "website", minutesAgo: 6, mark: .working, status: .busy),
        session("Plan the spring beds", in: "garden", minutesAgo: 41, mark: .unread),
        session("Sum up last week's orders", in: "orders", minutesAgo: 95, mark: nil),
        session("Sort the reading list", in: "reading", minutesAgo: 180, mark: nil),
        session("Compare flour prices", in: "suppliers", minutesAgo: 300, mark: nil),
    ]

    private static func session(_ name: String, in project: String, minutesAgo: Double, mark: SessionMark?, status: SessionStatus = .ready) -> Session {
        let last = Date().addingTimeInterval(-minutesAgo * 60)
        var session = Session(
            id: name, workspaceId: project, workspaceName: projects[project]?.title, name: name, status: status,
            createdAt: last.addingTimeInterval(-900), lastActivity: last, model: "anthropic/claude-opus-5-5",
            messageCount: 6, tokens: TokenUsage(input: 9_000, output: 1_400), cost: 0.21
        )
        session.standing = .init(mark: mark)
        return session
    }

    /// The two chosen pictures: a page of a website, and a garden bed under the sun.
    @MainActor private static func picture(_ id: String) -> Data {
        let size = CGSize(width: 256, height: 256)
        return UIGraphicsImageRenderer(size: size).pngData { _ in
            func fill(_ color: UIColor, _ path: UIBezierPath) { color.setFill(); path.fill() }
            let all = CGRect(origin: .zero, size: size)
            if id == gardenAsset {
                fill(UIColor(red: 0.55, green: 0.80, blue: 0.95, alpha: 1), UIBezierPath(rect: all))
                fill(UIColor(red: 1, green: 0.82, blue: 0.30, alpha: 1), UIBezierPath(ovalIn: CGRect(x: 160, y: 28, width: 64, height: 64)))
                fill(UIColor(red: 0.36, green: 0.66, blue: 0.34, alpha: 1), UIBezierPath(ovalIn: CGRect(x: -80, y: 120, width: 320, height: 240)))
                fill(UIColor(red: 0.22, green: 0.50, blue: 0.27, alpha: 1), UIBezierPath(ovalIn: CGRect(x: 70, y: 160, width: 320, height: 240)))
            } else {
                fill(UIColor(red: 0.95, green: 0.55, blue: 0.40, alpha: 1), UIBezierPath(rect: all))
                fill(UIColor(white: 1, alpha: 1), UIBezierPath(roundedRect: CGRect(x: 36, y: 52, width: 184, height: 152), cornerRadius: 18))
                fill(UIColor(red: 0.30, green: 0.34, blue: 0.48, alpha: 1), UIBezierPath(roundedRect: CGRect(x: 36, y: 52, width: 184, height: 40), cornerRadius: 18))
                fill(UIColor(white: 0.78, alpha: 1), UIBezierPath(roundedRect: CGRect(x: 58, y: 112, width: 140, height: 16), cornerRadius: 8))
                fill(UIColor(white: 0.78, alpha: 1), UIBezierPath(roundedRect: CGRect(x: 58, y: 144, width: 92, height: 16), cornerRadius: 8))
            }
        }
    }
}
#endif
