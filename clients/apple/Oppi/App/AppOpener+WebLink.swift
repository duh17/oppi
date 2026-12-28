import OSLog
import Foundation

private let webLinkLog = Logger(subsystem: AppIdentifiers.subsystem, category: "AppOpener")

/// Where a web link went, for its one `Web link opened` log line
/// (`AppOpener.logWebLink`), so a report of a tap that did nothing names the
/// branch. The line never carries the address.
enum WebLinkBranch: String {
    /// A pane made for the page.
    case newPane = "new-pane"
    /// A web page or New Pane launcher already on screen took it.
    case reuse
    /// A pane in Hidden Panes or behind a zoom took it.
    case reuseHidden = "reuse-hidden"
    /// A pane folded to its strip took it.
    case reuseFolded = "reuse-folded"
    /// Safari's sheet.
    case modal
    /// Safari's sheet, in place of one already in front.
    case modalReplaced = "modal-replaced"
    /// Waiting with the parked request for an invite to finish.
    case heldByInvite = "held-by-invite"
    /// The opener has no window to show it in.
    case noWindow = "no-window"
    /// The system's browser, by the Browser setting.
    case external
}

extension AppOpener {
    /// A web address a link names. One of a server's own (`capabilities.things.origins`, `WebOrigin.owner`)
    /// opens the thing, chat or project that server says it is; one it refuses, or any other, opens as a page.
    func performWebLink(_ url: URL, sourceServerID: String?, isSignIn: Bool, generation: UInt64) async -> AppOpenOutcome {
        guard let serverId = serverOwning(url, source: sourceServerID) else {
            presentWebLink(url, isSignIn: isSignIn)
            return .finished
        }
        let link = await resolvedLink(of: url, on: serverId)
        guard isCurrent(generation) else { return .finished }
        // It was tapped in the app's own text, so it opens as an in-app link of that server's does.
        switch link.map({ AppOpenRequest(link: $0, origin: .link, sourceServerID: serverId) }) {
        case .session(let open)?: return await performSession(open, generation: generation)
        case .thing(let open)?: return await performThing(open, generation: generation)
        case .pane(let link, let source)?: return await performPane(link, sourceServerID: source, generation: generation)
        default:
            presentWebLink(url, isSignIn: isSignIn)
            return .finished
        }
    }

    /// The server whose own web address `url` is, as far as the paired servers have said.
    func serverOwning(_ url: URL, source: String?) -> String? {
        WebOrigin.owner(
            of: url,
            claims: Dictionary(uniqueKeysWithValues: serverStore.servers.map { server in
                let claimed = PaneEntries.connection(server.id, coordinator)?.serverCapabilities?.things?.origins ?? []
                return (server.id, WebOrigin.credible(claimed, of: server.baseURL))
            }),
            source: source
        )
    }

    /// What `serverId` says its address `url` is; nil when it refuses it, does not answer in time, or
    /// names anything but a thing, a chat or a project of its own.
    func resolvedLink(of url: URL, on serverId: String) async -> PaneLink? {
        guard let api = PaneEntries.connection(serverId, coordinator)?.apiClient else { return nil }
        let text = await withTaskGroup(of: String?.self) { group -> String? in
            group.addTask { try? await api.resolveLink(url) }
            // A tap waits no longer for a server that is away: the page then says so itself.
            group.addTask { () -> String? in
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            defer { group.cancelAll() }
            guard let first = await group.next() else { return nil }
            return first
        }
        guard let text, let answer = URL(string: text), case .success(let link)? = PaneLinkCodec.decode(answer),
              link.server == serverId else { return nil }
        switch link.route {
        case .thing, .session, .sessions(_?): return link
        default: return nil
        }
    }

    /// An http(s) page, by the Browser setting: Oppi's browser (a pane beside
    /// the focused one on a wide window, `presentInAppBrowser`), or the
    /// system's.
    func presentWebLink(_ url: URL, isSignIn: Bool = false) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            systemOpen(url)
            return
        }
#if DEBUG
        let mode = _browserLinkPreferenceForTesting ?? AppPreferences.Browser.linkOpeningMode
#else
        let mode = AppPreferences.Browser.linkOpeningMode
#endif
        switch mode {
        case .inApp:
            browserPresent(url, navigation.window, isSignIn)
        case .external:
            Self.logWebLink(.external)
            systemOpen(url)
        }
    }

    /// One line per web link, through the client log the server keeps, so
    /// the branch a tap took can be read from a device. `fields` describe
    /// the panes (`PaneHostController.webLinkLogFields`); never the address.
    static func logWebLink(_ branch: WebLinkBranch, _ fields: [String: String] = [:]) {
        var metadata = fields
        metadata["branch"] = branch.rawValue
        let line = metadata.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        webLinkLog.notice("Web link opened: \(line, privacy: .public)")
        ClientLog.info("Navigation", "Web link opened", metadata: metadata, flush: true)
    }
}
