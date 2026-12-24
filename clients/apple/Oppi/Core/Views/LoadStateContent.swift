import UIKit

/// What a screen shows instead of its content while that content is not
/// there: connecting, loading, empty, no search results, or failed. Every
/// whole-screen state is `UIContentUnavailableConfiguration.loadState(...)`, so
/// the words, the theme colors, and the one Retry button are the same on every
/// screen.
enum LoadState {
    /// "Connecting…": the screen's server is not connected yet.
    case connecting
    /// A spinner with its caption. A nil caption shows the spinner alone.
    case loading(String?)
    case empty(title: String, systemImage: String, message: String? = nil)
    /// Content that is gone (`paneMissing`); `retry` reads again, for a file
    /// an agent may be about to write.
    case missing(title: String, systemImage: String, message: String, retry: RetryAction?)
    /// A search that matched nothing.
    case noResults(query: String)
    /// The server refused this device's pairing. Its one way on is pairing again
    /// (`,pairAgain`), or showing another paired server (`switchServer`, nil when
    /// this device has no other server).
    case unpaired(serverName: String, pairAgain: RetryAction, switchServer: UIMenu?)
    /// A failure. With `retry` the screen offers one "Retry" button; a screen
    /// with no way to reload passes nil and shows no button.
    case failed(title: String, message: String?, retry: RetryAction?)
}

extension LoadState {
    /// A pane's content that is gone (`PaneLeafState.missing`), in the same
    /// words wherever a pane shows it: its leaf state, or a file viewer whose
    /// file the server no longer has.
    /// A server with places (`ServerConnection.hasPlaces`) calls its workspaces projects.
    static func paneMissing(_ content: PaneMissingContent, hasPlaces: Bool = false, retry: RetryAction? = nil) -> LoadState {
        switch content {
        case .session:
            .missing(
                title: String(localized: "Session Not Found"),
                systemImage: "bubble.left.and.exclamationmark.bubble.right",
                message: String(localized: "This session no longer exists."),
                retry: retry
            )
        case .file:
            .missing(
                title: String(localized: "File Not Found"),
                systemImage: "doc.questionmark",
                message: String(localized: "This file no longer exists."),
                retry: retry
            )
        case .workspace:
            .missing(
                title: hasPlaces ? String(localized: "Project Not Found") : String(localized: "Workspace Not Found"),
                systemImage: "folder.badge.questionmark",
                message: hasPlaces
                    ? String(localized: "This project no longer exists.")
                    : String(localized: "This workspace no longer exists."),
                retry: retry
            )
        case .server:
            .missing(
                title: String(localized: "Server Removed"),
                systemImage: "server.rack",
                message: String(localized: "This pane\u{2019}s server is no longer paired with this device."),
                retry: retry
            )
        }
    }

    /// A screen pinned to a paired server that has been removed.
    static var serverUnavailable: LoadState {
        .empty(
            title: String(localized: "Server Unavailable"),
            systemImage: "server.rack",
            message: String(localized: "This paired server is no longer available.")
        )
    }

    /// The same words as one line of text, for a list that shows its state in a
    /// row instead of over the whole screen: a catalog that is loading, has
    /// nothing, or matched nothing. A failure is drawn with its reason on a line
    /// of its own (`SettingsStateRowCell`); this is the one-line form, which a
    /// row's inputs are keyed by.
    var rowText: String {
        switch self {
        case .connecting:
            String(localized: "Connecting…")
        case .loading(let caption):
            caption ?? ""
        case .empty(let title, _, let message):
            [title, message].compactMap { $0 }.joined(separator: " ")
        case .missing(let title, _, let message, _):
            "\(title) \(message)"
        case .noResults(let query):
            String(localized: "No results for “\(query)”.")
        case .unpaired(let serverName, _, _):
            DevicePairingState.unpairedTitle(serverName: serverName)
        case .failed(let title, let message, _):
            [title, message].compactMap { $0 }.joined(separator: ". ")
        }
    }

    /// The Retry a row shows under the state, for the states that have one. The
    /// row's button runs it on the main thread; `rowAction` says so.
    var rowRetry: (() -> Void)? {
        switch self {
        case .failed(_, _, let retry), .missing(_, _, _, let retry): return retry?.rowAction
        default: return nil
        }
    }
}

extension ConnectionAvailability {
    /// The words a page shows while its connection has no client: an attempt on
    /// its way is reconnecting, anything else is a server that is not there.
    var unavailableTitle: String {
        switch self {
        case .connected: String(localized: "Connected")
        case .reconnecting: String(localized: "Reconnecting to the server…")
        case .waking(let serverName): Self.wakingTitle(serverName: serverName)
        case .offline: String(localized: "Server is offline")
        case .unpaired(let serverName): DevicePairingState.unpairedTitle(serverName: serverName)
        case .wireGuardUnavailable(let failure): failure.errorDescription ?? String(localized: "WireGuard is unavailable")
        }
    }

    /// What every surface says while its server wakes: "Connecting to Studio… (waking up)".
    static func wakingTitle(serverName: String) -> String {
        let name = serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return String(localized: "Connecting to the server… (waking up)") }
        return String(localized: "Connecting to \(name)… (waking up)")
    }
}

/// What the Retry button does: one `@MainActor` closure the state's view runs
/// when the person presses it.
struct RetryAction {
    let run: @MainActor () -> Void

    init(run: @escaping @MainActor () -> Void) {
        self.run = run
    }

    /// The same action as a plain closure, for a tap handler that does not say
    /// what actor it runs on (a list row's button): the button runs on the main
    /// thread, so the hop is the assertion.
    var rowAction: () -> Void {
        { MainActor.assumeIsolated { self.run() } }
    }
}

extension UIContentUnavailableConfiguration {
    /// A `LoadState` as a whole screen (or, with no `background`, as one list
    /// cell's content): the theme's text and symbol colors, the theme
    /// `background` behind it, a warning-colored symbol on a failure, and for
    /// a retry the one Retry button (prominent, titled "Retry").
    @MainActor
    static func loadState(
        _ state: LoadState,
        palette: ThemePalette,
        background: UIColor? = nil
    ) -> Self {
        let fg = palette.ui.fg
        let comment = palette.ui.comment
        var config: UIContentUnavailableConfiguration
        switch state {
        case .connecting:
            config = loading()
            config.text = String(localized: "Connecting…")
            config.textProperties.color = comment
        case .loading(let caption):
            config = loading()
            config.text = caption
            config.textProperties.color = comment
        case .empty(let title, let systemImage, let message):
            config = empty()
            config.image = UIImage(systemName: systemImage)
            config.imageProperties.tintColor = comment
            config.text = title
            config.textProperties.color = fg
            config.secondaryText = message
        case .missing(let title, let systemImage, let message, let retry):
            config = empty()
            config.image = UIImage(systemName: systemImage)
            config.imageProperties.tintColor = comment
            config.text = title
            config.textProperties.color = fg
            config.secondaryText = message
            if let retry {
                config.setProminentButton(String(localized: "Retry"), action: retry.run)
            }
        case .noResults(let query):
            config = search()
            config.imageProperties.tintColor = comment
            config.text = String(localized: "No Results")
            config.textProperties.color = fg
            config.secondaryText = String(localized: "No results for “\(query)”.")
        case .unpaired(let serverName, let pairAgain, let switchServer):
            config = empty()
            config.image = UIImage(systemName: "key.slash")
            // The red every surface gives a server it cannot use (Offline, Not
            // Paired on its row, a chat's reconnect failure).
            config.imageProperties.tintColor = palette.ui.red
            config.text = DevicePairingState.unpairedTitle(serverName: serverName)
            config.textProperties.color = fg
            config.secondaryText = DevicePairingState.unpairedMessage(serverName: serverName)
            config.setProminentButton(String(localized: "Pair Again"), action: pairAgain.run)
            if let switchServer {
                config.setSecondaryButton(String(localized: "Switch Server"), menu: switchServer)
            }
        case .failed(let title, let message, let retry):
            config = empty()
            config.image = UIImage(systemName: "exclamationmark.triangle")
            config.imageProperties.tintColor = palette.ui.orange
            config.text = title
            config.textProperties.color = fg
            config.secondaryText = message
            if let retry {
                config.setProminentButton(String(localized: "Retry"), action: retry.run)
            }
        }
        config.secondaryTextProperties.color = comment
        if let background { config.background.backgroundColor = background }
        return config
    }

    /// A button under the prominent one that opens `menu` instead of running an
    /// action (the unpaired state's Switch Server).
    @MainActor
    mutating func setSecondaryButton(_ title: String, menu: UIMenu) {
        var button = UIButton.Configuration.gray()
        button.title = title
        self.secondaryButton = button
        secondaryButtonProperties.menu = menu
    }

    /// The prominent button every load state uses (Retry, or a screen's one
    /// way out of its state, such as Server Metrics' Turn On).
    @MainActor
    mutating func setProminentButton(_ title: String, action: @escaping @MainActor () -> Void) {
        var button = UIButton.Configuration.borderedProminent()
        button.title = title
        self.button = button
        buttonProperties.primaryAction = UIAction { _ in action() }
    }
}

extension UIContentUnavailableView {
    /// A view that shows `state` (see `UIContentUnavailableConfiguration.loadState`),
    /// for a state that fills a region of a screen. Assign `configuration` to
    /// change it.
    convenience init(
        loadState state: LoadState,
        palette: ThemePalette = ThemeRuntimeState.currentPalette(),
        background: UIColor? = nil
    ) {
        self.init(configuration: .loadState(state, palette: palette, background: background))
    }
}
