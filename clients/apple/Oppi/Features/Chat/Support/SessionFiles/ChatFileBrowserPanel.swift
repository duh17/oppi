import UIKit

/// What the Files panel shows and reads, taken from its chat each update.
@MainActor
struct ChatFilePanelInputs {
    let sessionId: String
    let workspaceId: String?
    let serverId: String?
    /// The session's checkout. Every reader and editor opened here uses it.
    let worktreeId: String?
    /// Where a selected-text comment from a file opened here goes.
    let reviewCommentSelectionScope: ReviewCommentSelectionScope?
    let connection: ServerConnection
    let apiClient: APIClient?
    let fileIndexStore: FileIndexStore
    let navigation: SceneNavigation

    var browserServices: FileBrowserServices {
        FileBrowserServices(
            connection: connection,
            apiClient: apiClient,
            fileIndexStore: fileIndexStore,
            navigation: navigation,
            reviewCommentSelectionScope: reviewCommentSelectionScope
        )
    }
}

/// Chat's Files panel: the session checkout's file browser
/// (`FileBrowserViewController`, the same browser as the workspace Files
/// screen). What the session changed is the Git panel's to show; here a
/// changed file carries Git's mark as it is browsed. Chat shows the panel at
/// the root of a router navigation controller: its attached leaf in
/// regular width, a sheet in compact width. Files push above it: the browser
/// is its child, so `Router.push` lands on that stack.
///
/// The panel reads its chat's values in `updateProperties()`. The browser
/// starts at the checkout's root and is built again when the session's
/// workspace, checkout, or server changes.
@MainActor
final class ChatFilePanelViewController: UIViewController {
    private let root: AppRootEnvironment
    private let readInputs: () -> ChatFilePanelInputs?
    private let onClose: () -> Void

    private let noWorkspace = UIContentUnavailableView(loadState: ChatFilePanelViewController.noWorkspaceState)
    private let search = ScreenSearchController(prompt: String(localized: "Search files"))
    private var searchInstalled = false
    private var hasAppeared = false

    /// What the shown browser lists.
    private var shownScope: BrowserScope?
    private var browser: FileBrowserViewController?
    private var searchText = ""
    private var searchScope = FileBrowserSearchScope.everywhere
    private var chrome = FileBrowserEmbeddedChrome.root
    private var lastThemeID: ThemeID?
    private var lastNoWorkspaceHasPlaces: Bool?
    private var barKey: BarKey?
    private lazy var backItem: UIBarButtonItem = {
        let item = UIBarButtonItem(
            title: String(localized: "Back"),
            image: UIImage(systemName: "chevron.left"),
            primaryAction: UIAction { [weak self] _ in self?.browser?.showParentDirectory() }
        )
        item.accessibilityIdentifier = "fileBrowser.inlineBack"
        return item
    }()
    private lazy var forwardItem: UIBarButtonItem = {
        let item = UIBarButtonItem(
            title: String(localized: "Forward"),
            image: UIImage(systemName: "chevron.right"),
            primaryAction: UIAction { [weak self] _ in self?.browser?.showForwardDirectory() }
        )
        item.accessibilityIdentifier = "fileBrowser.inlineForward"
        return item
    }()
    private lazy var viewOptionsItem = FileBrowserViewController.makeViewOptionsItem()

    init(
        root: AppRootEnvironment,
        inputs: @escaping () -> ChatFilePanelInputs?,
        onClose: @escaping () -> Void
    ) {
        self.root = root
        readInputs = inputs
        self.onClose = onClose
        super.init(nibName: nil, bundle: nil)
        traitOverrides.appRootEnvironment = root
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.title = String(localized: "Files")
        // The search stays in the bar under the title, as the hosted panel's
        // did; in the toolbar it covered the list's last rows.
        navigationItem.searchBarPlacementAllowsToolbarIntegration = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        noWorkspace.isHidden = true
        noWorkspace.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(noWorkspace)
        NSLayoutConstraint.activate([
            noWorkspace.topAnchor.constraint(equalTo: view.topAnchor),
            noWorkspace.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            noWorkspace.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            noWorkspace.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        search.onTextChange = { [weak self] text in
            guard let self, searchText != text else { return }
            searchText = text
            setNeedsUpdateProperties()
        }
        search.scopeAccessibilityIdentifier = "fileBrowser.searchScope"
        search.onScopeChange = { [weak self] index in
            guard let self else { return }
            searchScope = FileBrowserSearchScope(rawValue: index) ?? .everywhere
            setNeedsUpdateProperties()
        }
        search.keepsNavigationBarInWideWindow()
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        setNeedsUpdateProperties()
        updatePropertiesIfNeeded()
        log("Chat file panel appeared")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
        if searchInstalled {
            search.hostDidAppear(self)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        hasAppeared = false
        log("Chat file panel disappeared")
    }

    override func updateProperties() {
        super.updateProperties()
        let themeID = root.themeStore.activeThemeID
        let inputs = readInputs()
        let hasPlaces = inputs?.connection.hasPlaces == true
        if themeID != lastThemeID || hasPlaces != lastNoWorkspaceHasPlaces {
            lastThemeID = themeID
            lastNoWorkspaceHasPlaces = hasPlaces
            applyTheme(themeID.palette, hasPlaces: hasPlaces)
        }
        guard let inputs else { return }
        let scope = BrowserScope(inputs)
        if scope != shownScope {
            showBrowser(for: inputs, scope: scope)
        }
        browser?.updateEmbedding(services: inputs.browserServices, searchText: searchText, searchScope: searchScope)
        syncBar(browses: browser != nil)
    }

    private func applyTheme(_ palette: ThemePalette, hasPlaces: Bool) {
        view.backgroundColor = palette.ui.bg
        noWorkspace.configuration = UIContentUnavailableConfiguration.loadState(
            Self.noWorkspaceState(hasPlaces: hasPlaces),
            palette: palette,
            background: palette.ui.bg
        )
        barKey = nil
    }

    private static let noWorkspaceState = noWorkspaceState(hasPlaces: false)

    private static func noWorkspaceState(hasPlaces: Bool) -> LoadState {
        .empty(
            title: hasPlaces ? String(localized: "No Project") : String(localized: "No Workspace"),
            systemImage: "folder.badge.questionmark",
            message: hasPlaces
                ? String(localized: "This session is not attached to a project.")
                : String(localized: "This session is not attached to a workspace.")
        )
    }

    // MARK: Browser

    /// The checkout's browser, built fresh at its root; none without a
    /// workspace.
    private func showBrowser(for inputs: ChatFilePanelInputs, scope: BrowserScope) {
        shownScope = scope
        if let browser {
            browser.willMove(toParent: nil)
            browser.view.removeFromSuperview()
            browser.removeFromParent()
            self.browser = nil
        }
        searchText = ""
        searchScope = .everywhere
        chrome = .root
        guard let workspaceId = inputs.workspaceId else {
            noWorkspace.isHidden = false
            return
        }
        noWorkspace.isHidden = true
        let browser = Self.makeBrowser(root: root, inputs: inputs, workspaceId: workspaceId)
        browser.onEmbeddedChromeChange = { [weak self] chrome in
            self?.chrome = chrome
            self?.setNeedsUpdateProperties()
        }
        addChild(browser)
        browser.view.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(browser.view, belowSubview: noWorkspace)
        NSLayoutConstraint.activate([
            browser.view.topAnchor.constraint(equalTo: view.topAnchor),
            browser.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            browser.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            browser.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        browser.didMove(toParent: self)
        self.browser = browser
    }

    /// The panel's browser: compact only, on the panel's server stores and
    /// review scope. On a server with places (Pi Roam), opens the session's
    /// own folder rather than the project's; on an ordinary Oppi server, opens
    /// the workspace checkout as before.
    static func makeBrowser(
        root: AppRootEnvironment,
        inputs: ChatFilePanelInputs,
        workspaceId: String
    ) -> FileBrowserViewController {
        let scope: FileBrowserScope = inputs.connection.hasPlaces
            ? .session(workspaceId: workspaceId, sessionId: inputs.sessionId)
            : .workspace(workspaceId: workspaceId, worktreeId: inputs.worktreeId)
        return FileBrowserViewController(
            root: root,
            services: inputs.browserServices,
            serverId: inputs.serverId,
            scope: scope
        )
    }

    // MARK: Bar and search

    /// The browser's folder over the panel; Close leading; View Options,
    /// Forward, and Back trailing, always there while it browses so the bar
    /// holds still, Back and Forward disabled when there is nowhere to go;
    /// the search in the bar, with Everywhere / this folder below the root.
    private func syncBar(browses: Bool) {
        let key = BarKey(
            title: browses ? chrome.title : String(localized: "Files"),
            browses: browses,
            themeID: root.themeStore.activeThemeID
        )
        if key != barKey {
            barKey = key
            navigationItem.title = key.title
            let close = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
                self?.onClose()
            })
            close.accessibilityIdentifier = "fileBrowser.close"
            navigationItem.leftBarButtonItems = [close]
            // Rightmost first: Back sits left of Forward, View Options rightmost.
            navigationItem.rightBarButtonItems = browses ? [viewOptionsItem, forwardItem, backItem] : nil
        }
        backItem.isEnabled = browses && chrome.canGoBack
        forwardItem.isEnabled = browses && chrome.canGoForward

        let showsSearch = browses && readInputs()?.connection.hasPlaces != true
        if showsSearch {
            if !searchInstalled {
                searchInstalled = true
                search.install(on: self, alwaysVisible: true)
                if hasAppeared { search.hostDidAppear(self) }
            }
            search.setText(searchText)
            search.setScopes(chrome.searchScopeTitles, selected: chrome.searchScope.rawValue)
        } else if searchInstalled {
            searchInstalled = false
            search.uninstall(from: self)
        }
    }

    private func log(_ message: String) {
        let inputs = readInputs()
        ClientLog.info("FileBrowser", message, metadata: [
            "sessionId": inputs?.sessionId ?? "",
            "workspaceId": inputs?.workspaceId ?? "none",
        ])
    }

    private struct BarKey: Equatable {
        let title: String
        let browses: Bool
        let themeID: ThemeID
    }

    /// The session's workspace, checkout, session scope, and server: what the browser lists.
    @MainActor
    private struct BrowserScope: Equatable {
        let sessionId: String
        let workspaceId: String?
        let worktreeId: String?
        let serverId: String?
        let usesSessionFolder: Bool

        init(_ inputs: ChatFilePanelInputs) {
            sessionId = inputs.sessionId
            workspaceId = inputs.workspaceId
            worktreeId = inputs.worktreeId
            serverId = inputs.serverId
            usesSessionFolder = inputs.connection.hasPlaces
        }
    }
}

private extension FileBrowserEmbeddedChrome {
    /// The panel before its browser reports: the checkout's root.
    static var root: Self {
        Self(
            title: String(localized: "Files"),
            canGoBack: false,
            canGoForward: false,
            searchScopeTitles: nil,
            searchScope: .everywhere
        )
    }
}

#if DEBUG
extension ChatFilePanelViewController {
    /// The panel's browser as the panel builds it, on `inputs`.
    static func debugBrowserForTesting(
        root: AppRootEnvironment,
        inputs: ChatFilePanelInputs,
        workspaceId: String
    ) -> FileBrowserViewController {
        makeBrowser(root: root, inputs: inputs, workspaceId: workspaceId)
    }
}
#endif
