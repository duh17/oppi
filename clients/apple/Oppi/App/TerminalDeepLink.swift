import Foundation

/// `oppi://terminal/rex?session=<session id>&block=<block id>[&server=<server id>]`:
/// opens one Rex pane in the SSH terminal. Rex names a pane by its session and
/// block ids (`session:<uuid>`, `block:<uuid>`, as `rex ls --json` and
/// `rex split --json` print them). Optional `server` names the paired Oppi
/// server whose host the pane lives on (matching `oppi://session/<id>?server=`).
///
/// The link only opens. It carries no command, and any parameter beyond
/// `session`, `block`, and `server` makes it invalid, so nothing a link says is
/// ever typed or run.
struct TerminalDeepLink: Equatable, Sendable {
    let sessionID: String
    let blockID: String
    let serverID: String?

    init(sessionID: String, blockID: String, serverID: String? = nil) {
        self.sessionID = sessionID
        self.blockID = blockID
        self.serverID = serverID
    }
}

enum TerminalDeepLinkError: Error, Equatable, Sendable {
    /// Only Rex panes can be opened by link.
    case unsupportedMultiplexer
    case missing(String)
    case unknownParameter(String)
    case duplicateParameter(String)
    /// A fragment, user-info, or port: nothing a terminal link has.
    case unexpectedComponent(String)
}

/// One terminal link opened from a tap, a scene URL, or a push. `sourceServerID`
/// is the server of the chat the link was tapped in; a scene URL has none.
struct TerminalOpen: Equatable, Sendable {
    var sourceServerID: String?
    var link: Result<TerminalDeepLink, TerminalDeepLinkError>

    /// Nil unless `url` is an `oppi://terminal/...` link, valid or not.
    init?(url: URL, sourceServerID: String? = nil) {
        guard url.scheme?.lowercased() == "oppi" else { return nil }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var parts = (components?.percentEncodedPath ?? url.path)
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { String($0).removingPercentEncoding ?? String($0) }
        // `oppi://terminal/rex` has the route as its host; `oppi:///terminal/rex` as its first path part.
        if let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
            parts.insert(host, at: 0)
        }
        guard parts.first?.lowercased() == "terminal" else { return nil }
        self.sourceServerID = sourceServerID
        let unexpected = [
            ("fragment", components?.fragment), ("user", components?.user),
            ("password", components?.password), ("port", components?.port.map(String.init)),
        ].first { $0.1 != nil }?.0
        if let unexpected {
            link = .failure(.unexpectedComponent(unexpected))
        } else {
            link = Self.parse(multiplexer: parts.dropFirst().first, extra: parts.dropFirst(2).first, query: components?.queryItems ?? [])
        }
    }

    private static func parse(
        multiplexer: String?, extra: String?, query: [URLQueryItem]
    ) -> Result<TerminalDeepLink, TerminalDeepLinkError> {
        guard multiplexer?.lowercased() == "rex", extra == nil else { return .failure(.unsupportedMultiplexer) }
        var values: [String: String] = [:]
        var seen: Set<String> = []
        for item in query {
            let name = item.name.lowercased()
            guard name == "session" || name == "block" || name == "server" else {
                return .failure(.unknownParameter(item.name))
            }
            let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // A repeated name could mean two things; refuse rather than pick one.
            guard values[name] == nil, !seen.contains(name) else { return .failure(.duplicateParameter(name)) }
            seen.insert(name)
            if !value.isEmpty { values[name] = value }
        }
        guard let session = values["session"] else { return .failure(.missing("session")) }
        guard let block = values["block"] else { return .failure(.missing("block")) }
        return .success(TerminalDeepLink(sessionID: session, blockID: block, serverID: values["server"]))
    }
}

/// What a terminal link does, decided from the link, the server it belongs to,
/// the saved SSH hosts, and the Rexes this device reaches over Tailscale. The
/// decision never touches the network, and it takes the route the Rex screen
/// takes to the same machine, so nothing a host's own settings leave out stands
/// between a tapped link and its pane.
enum TerminalLinkRoute: Equatable {
    case invalid(TerminalDeepLinkError)
    /// No server to take a host from.
    case noServerHost
    /// No route to the server's Rex at all: Add Host, with the server's host
    /// filled in.
    case addHost(serverHost: String)
    /// A saved host with Multiplexer set to Rex: the pane opens straight in its
    /// terminal, or in that host's pane list when the list is already on top.
    case openPane(SSHTerminalProfile, TerminalDeepLink)
    /// A saved host whose Multiplexer is not Rex still reaches its Rex, over
    /// Tailscale where that Rex serves there and over the SSH bridge otherwise,
    /// as the Rex screen does: the pane opens there, with no host setting to
    /// change first.
    case openHostPane(SSHTerminalProfile, TerminalDeepLink)
    /// A Rex listed over Tailscale alone (`RexTailnetHost`): no SSH host of its
    /// own and no sign-in, so no host setting of any kind is in its way.
    case openTailnetPane(RexTailnetHost, TerminalDeepLink)

    /// The link shows one of the server's panes, so a locked server asks first.
    var opensPane: Bool {
        switch self {
        case .openPane, .openHostPane, .openTailnetPane: true
        case .invalid, .noServerHost, .addHost: false
        }
    }

    /// Picks the server ID and host for `open`, preferring the link's own
    /// `?server=` parameter over `sourceServerID` and `activeServerID`.
    /// When `?server=` names an unpaired server, returns `(named, nil)` rather
    /// than falling back to another server's host.
    static func resolveServer(
        for open: TerminalOpen,
        activeServerID: String?,
        servers: [(id: String, host: String)]
    ) -> (serverID: String?, serverHost: String?) {
        let requested: String?
        let explicitServer: Bool
        if case .success(let pane) = open.link, let serverID = pane.serverID {
            requested = serverID
            explicitServer = true
        } else {
            requested = open.sourceServerID ?? activeServerID
            explicitServer = false
        }
        guard let requested else { return (nil, nil) }
        if let exact = servers.first(where: { $0.id == requested }) {
            return (exact.id, exact.host)
        }
        if explicitServer,
           let normalized = servers.first(where: { WorkspaceDeepLink.fingerprintsMatch($0.id, requested) }) {
            return (normalized.id, normalized.host)
        }
        return (requested, nil)
    }

    static func decide(
        link: Result<TerminalDeepLink, TerminalDeepLinkError>,
        serverHost: String?,
        profiles: [SSHTerminalProfile],
        tailnetRex: [RexTailnetHost] = []
    ) -> Self {
        let pane: TerminalDeepLink
        switch link {
        case .failure(let error): return .invalid(error)
        case .success(let value): pane = value
        }
        let host = serverHost?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !host.isEmpty else { return .noServerHost }
        // A Rex host first, so a plain shell entry for the same machine does not hide it.
        if let rexHost = SSHTerminalHostMatch.bestMatch(in: profiles.filter(\.opensRexSessions), serverHost: host) {
            return .openPane(rexHost, pane)
        }
        // The same machine under its tailnet name, reached with nothing to sign
        // in to: the Rex screen lists it beside the saved hosts (`RexTailnetSection`).
        if let rex = tailnetRex.first(where: { SSHTerminalHostMatch.matches($0.machine, host) }) {
            return .openTailnetPane(rex, pane)
        }
        // Any other saved host for the server reaches its Rex too, and that is
        // where the pane opens. Its Multiplexer is not what opens one pane.
        if let saved = SSHTerminalHostMatch.bestMatch(in: profiles, serverHost: host) {
            return .openHostPane(saved, pane)
        }
        return .addHost(serverHost: host)
    }
}
