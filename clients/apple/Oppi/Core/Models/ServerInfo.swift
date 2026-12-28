import Foundation

/// Server metadata returned by `GET /server/info`.
///
/// Contains identification, uptime, platform details, and aggregate stats
/// for the server detail view.
struct ServerInfo: Codable, Sendable, Equatable {
    let name: String
    let version: String
    let uptime: Int              // seconds since server start
    let os: String               // "darwin", "linux"
    let arch: String             // "arm64", "x64"
    let hostname: String
    let nodeVersion: String
    let piVersion: String
    var piCliVersion: String? = nil
    let configVersion: Int
    let identity: IdentityInfo?
    let uploadProtocol: UploadProtocolInfo?
    let images: ImageSettingsInfo?
    let capabilities: Capabilities?
    let stats: ServerStats
    var update: UpdateInfo? = nil
    /// Server-level warnings reported by `GET /server/info` (for example, an
    /// auto-disabled plugin or safe mode). Nil or empty when the server has none.
    var warnings: [StatusWarning]? = nil
    /// Each voice feature's backend state, for About This Server → Voice. Nil from a
    /// server that does not report it; the section is then hidden.
    var voiceBackends: [VoiceBackend]? = nil
    /// Sidebar and Settings views the server's built-in plugins add (`protocol/screens.json`); the
    /// server lists only those whose feature is on.
    var sidebar: [PluginScreenSidebarEntry]? = nil
    /// Server-menu views, apart from `sidebar` so an app from before placements never lists them.
    /// Nil from such a server, and while a newer one's plugins load: the menu keeps the app's own
    /// Usage meanwhile.
    var serverMenu: [PluginScreenSidebarEntry]? = nil
    /// Chat views: what each opens in (`opens`, `size`). Which ones a chat shows is its index's
    /// (`ChatViewIndex`). Nil from a server before chat views, and while a newer one's plugins load.
    var chat: [PluginScreenSidebarEntry]? = nil
    /// Views that are the screens of the app's own places (Pinned). Nil from a server before them,
    /// and while a newer one's plugins load.
    var places: [PluginScreenSidebarEntry]? = nil
    /// The server's feature switches by `ServerFeature` raw value. Nil from a server older than
    /// the switches, and a name missing from it, mean on.
    var features: [String: Bool]? = nil

    /// `capabilities` with what this app reads beside them: the feature switches, and the
    /// plugin entries this app can draw (the server speaks this app's screen vocabulary).
    var appCapabilities: Capabilities? {
        guard var capabilities else { return nil }
        capabilities.features = features
        capabilities.uploadProtocol = uploadProtocol
        guard capabilities.screens?.v == PluginScreens.version else { return capabilities }
        capabilities.pluginSidebar = sidebar ?? []
        capabilities.pluginServerMenu = serverMenu
        capabilities.pluginChat = chat
        capabilities.pluginPlaces = places
        return capabilities
    }

    /// One `voiceBackends` entry. Labels and text come from the server; the app maps only
    /// `state` to a title and symbol (`VoiceBackendPresentation`).
    struct VoiceBackend: Codable, Sendable, Equatable, Identifiable {
        let feature: String
        let label: String
        /// Kept as sent so a state this app does not know still decodes.
        let state: String
        var target: String? = nil
        var detail: String? = nil
        /// Epoch ms of the last reachability result.
        var checkedAt: Double? = nil

        var id: String { feature }

        enum Health: Equatable {
            case ready
            case checking
            case unreachable
            case needsCredentials
            case notConfigured
            /// A state from a newer server: shown as not available.
            case unknown
        }

        var health: Health {
            switch state {
            case "ready": .ready
            case "checking": .checking
            case "unreachable": .unreachable
            case "needs_credentials": .needsCredentials
            case "not_configured": .notConfigured
            default: .unknown
            }
        }
    }

    struct UpdateInfo: Codable, Sendable, Equatable {
        let installKind: String
        let latestVersion: String?
        let available: Bool
        let manualCommand: String
        let status: String
        var targetVersion: String? = nil
        var error: String? = nil
        let restartMode: String

        /// `npm-global` updates from the registry; `source-link` (an `npm link`ed
        /// checkout) rebuilds in place, and `latestVersion` is the checkout's version.
        var isAppUpdatable: Bool { installKind == "npm-global" || isSourceLink }
        var isSourceLink: Bool { installKind == "source-link" }
        /// Installed by `install.sh` (`~/.oppi`). Its manual command reruns the
        /// installer, which restarts the service itself.
        var isInstallerManaged: Bool { installKind == "managed" }
        var isIdle: Bool { status == "idle" }
        var isInstalling: Bool { status == "installing" }
        var isRestarting: Bool { status == "restarting" }
        var isFailed: Bool { status == "failed" }
        var isRestartNeeded: Bool { status == "restart-needed" }
    }

    /// One server-level warning reported by `GET /server/info`. Kept generic so
    /// any warning kind from a newer server decodes and displays its `message`
    /// verbatim.
    struct StatusWarning: Codable, Sendable, Equatable, Hashable {
        let kind: String
        var plugin: String? = nil
        var at: String? = nil
        let message: String
    }

    struct IdentityInfo: Codable, Sendable, Equatable {
        let fingerprint: String
        let keyId: String
        let algorithm: String
    }

    struct UploadProtocolInfo: Codable, Sendable, Equatable {
        let version: Int
        /// Owner-set caps; nil means none (free disk space on the server is the limit).
        let maxFileBytes: Int?
        let maxTurnBytes: Int?
    }

    struct ImageSettingsInfo: Codable, Sendable, Equatable {
        let autoResize: Bool?
    }

    struct Capabilities: Codable, Sendable, Equatable {
        let sessionStream: CapabilityVersion?
        let dictationStream: CapabilityVersion?
        let appEventStream: CapabilityVersion?
        /// An Agent's definition states capabilities (tools, plugins, MCP servers, Skills,
        /// context) instead of Pi tool lists and extension IDs. Missing means the server stores
        /// the old shape, so the app shows an Agent read-only.
        var agentCapabilities: CapabilityVersion? = nil
        /// Guarded `PUT /files/current?origin=workspace`. Missing means read-only.
        var workspaceFileEditing: WorkspaceFileEditingCapability? = nil
        /// Guarded `PUT /files/current?origin=skill` for editable Skills. Missing means read-only.
        var skillFileEditing: WorkspaceFileEditingCapability? = nil
        /// Guarded `PUT /files/current?origin=pi` for Pi's own agent files. Missing means read-only.
        var piFileEditing: WorkspaceFileEditingCapability? = nil
        /// Guarded `PUT /files/current?origin=oppi` for Oppi's own prompt texts (the Mobile Output
        /// Guide, the docs and CLI hints). Missing means read-only.
        var oppiFileEditing: WorkspaceFileEditingCapability? = nil
        /// An editor read with `X-Oppi-Edit-Resolve` names the origin that edits
        /// the file however it was reached, and `PUT /files/current?origin=host`
        /// writes a home file no other origin owns. Missing means only the origins
        /// above edit, by the reader's own identity.
        var fileEditOrigins: WorkspaceFileEditingCapability? = nil
        /// The engine a create that names none starts on. `"durable"` means Durable Sessions is on
        /// and a create may name either engine; missing or `"classic"` means new sessions are classic.
        var sessionEngines: SessionEnginesCapability? = nil
        /// `POST /speech` reads messages aloud with the server's configured TTS provider.
        var speech: CapabilityVersion? = nil
        /// The server's Live Voice backend is set up, so a call can start (`asr.liveVoiceBackend`).
        var liveVoice: CapabilityVersion? = nil
        /// The server pushes end to end encrypted through this relay (`push.mode` relay).
        var pushNotifications: PushNotificationsCapability? = nil
        /// The durable conversation stream. v3: an attach may ask for finished tool output as
        /// previews (`previewBytes`). Missing or older: output arrives whole, so the app asks for none.
        var conversationStream: CapabilityVersion? = nil
        /// Turn commands take `context` items (staged comments).
        /// Missing means the server would drop them, so the app does not send them.
        var promptContext: CapabilityVersion? = nil
        /// Plugin screens: the sidebar's plugin entries and `WS /screens/stream`, one integer
        /// for the whole vocabulary (`protocol/screens.json`).
        var screens: ScreensCapability? = nil
        /// The server's `sidebar` entries this app draws, set from the info that carried these
        /// capabilities (`appCapabilities`); never on the wire. The sidebar lists those with the
        /// `server` scope.
        var pluginSidebar: [PluginScreenSidebarEntry]? = nil
        /// The server's `serverMenu` views this app draws, set as `pluginSidebar` is: nil from a
        /// server before placements (`HostSwitcherDestination.menuItems`).
        var pluginServerMenu: [PluginScreenSidebarEntry]? = nil
        /// The server's `chat` views this app draws, set as `pluginSidebar` is: how each chat view
        /// opens. Nil from a server before chat views.
        var pluginChat: [PluginScreenSidebarEntry]? = nil
        /// The server's `places` views this app draws, set as `pluginSidebar` is: the screen of each
        /// app place a server view owns (`ServerConnection.placeView(for:)`).
        var pluginPlaces: [PluginScreenSidebarEntry]? = nil
        /// The info's `features`, set by `appCapabilities`; never on the wire. Read through
        /// `offers(_:)`.
        var features: [String: Bool]? = nil
        /// The info's `uploadProtocol`, set by `appCapabilities`; never on the wire. Read through
        /// `offersUploads`.
        var uploadProtocol: UploadProtocolInfo? = nil
        /// `GET|POST|PUT /pins` and the `pins_changed` app event; v3 stores pane
        /// routes, the only shape this app reads. Below v3 the app offers no Pin
        /// items and no Pinned screen, unless the server names its `targets`.
        var pins: PinsCapability? = nil
        /// `GET|POST …/sessions/{id}/internal-url[/stop]`: the internal URL
        /// schemes (`proc`) the app shows in its viewer and opens from links.
        var internalUrlViews: InternalURLViewsCapability? = nil
        /// `render_provider` on the app-event stream and the `/render/requests` routes: the server
        /// can ask this app to draw a preview (`RenderPreviewController`). Below v1 the app sends nothing.
        var renderPreview: CapabilityVersion? = nil
        /// `phone_tools_provider` and `phone_mcp` on the app-event stream: the server calls this
        /// app's phone tools (`PhoneToolsWire.swift`). Below v1 the app sends nothing.
        var phoneTools: CapabilityVersion? = nil
        /// A current-file or git blob read with `pageRoot` serves only files inside that HTML
        /// page's folder. Missing means the server does not hold a page to its folder, so the
        /// app reads none: the page loads alone.
        var htmlPageFolders: CapabilityVersion? = nil
        /// What the server's host offers beside Oppi: QEMU for sandbox workspaces and a login
        /// shell a device's folder terminal can reach. Nil from a server that does not say, which
        /// offers both as before.
        var host: HostCapability? = nil
        /// `POST /sessions/{id}/dismiss`: clears the error a session stopped on, which the server keeps
        /// until then. Missing means the app offers no Dismiss.
        var sessionDismiss: CapabilityVersion? = nil
        /// Structural surfaces the host serves (`ServerSurfacesCapability` in `server/src/shared/types/capabilities.ts`).
        /// Real Oppi servers report `true` for all five; nil from older servers means all `true`.
        var surfaces: ServerSurfacesCapability? = nil
        /// The session commands the host runs (`SessionCommandsCapability` in `server/src/shared/types/protocol.ts`).
        /// Nil from Oppi servers, which run every command.
        var sessionCommands: SessionCommandsCapability? = nil

        /// What the host does with an `ask`'s answer (`AskAnswersCapability` in
        /// `server/src/shared/types/protocol.ts`). Nil from Oppi servers.
        var askAnswers: CapabilityVersion? = nil
        /// Whether the host takes a remark beside picks and says how an answer went.
        var offersAskAnswers: Bool { askAnswers?.version ?? 0 >= 1 }

        /// The host takes a yes signed on this device to a request that gives more than an answer (`RequestApprovalsCapability` in
        /// `server/src/shared/types/capabilities.ts`). Nil from Oppi servers.
        var requestApprovals: CapabilityVersion? = nil

        /// The host's sessions live in a tree of places (`PlacesCapability` in
        /// `server/src/shared/types/capabilities.ts`), read through `ServerConnection.offersPlaces`.
        var places: CapabilityVersion? = nil
        var hasPlaces: Bool { places?.version ?? 0 >= 1 }
        /// The places have icons people choose: `icon` in the tree and on a place's page for a watch that
        /// draws them, and `PUT|DELETE /workspaces/{id}/icon`. It goes while the server has them turned off.
        var placeIcons: CapabilityVersion? = nil
        /// The app lists, shows and starts saved Agents here, and changes none (`ReadOnlyAgentsCapability` in
        /// `server/src/shared/types/protocol.ts`). It offers Agents whatever `surfaces.agents` says, which stays
        /// false for an app from before this.
        var readOnlyAgents: CapabilityVersion? = nil
        /// Beside that, this app may make, change and put away Agents by the server's own fields
        /// (`AgentEditorCapability`).
        var agentEditor: CapabilityVersion? = nil

        /// Things open by their id alone (`GET /things/<id>`, `oppi://thing/<id>`), and the web origins the
        /// host's own addresses appear under (`POST /links/resolve`). Missing: the host has no thing links.
        var things: ThingsCapability? = nil
        var offersThings: Bool { things?.version ?? 0 >= 1 }
        /// What "+" offers in a chat beside the app's own, and things sent with a message (`ChatOffersCapability`).
        var chatOffers: CapabilityVersion? = nil

        /// Git by the folder each session works in: a chat names itself in every Git request it makes
        /// (`ServerConnection.gitSession`). Such a host pushes no `git_status`.
        var sessionGit: CapabilityVersion? = nil
        /// The server keeps the comments on a chat's diffs (`ReviewCommentsCapability` in
        /// `server/src/shared/types/capabilities.ts`).
        var reviewComments: CapabilityVersion? = nil
        /// The server says what a path written in a chat names (`NamedPathAnswer`).
        var namedPaths: CapabilityVersion? = nil
        /// Each workspace keeps what its new sessions start with, answered by `GET /models?place=`. v2:
        /// it names what they really get, and a thinking level only where one is set.
        var sessionDefaults: CapabilityVersion? = nil
        /// Each person keeps a short list of models (`capabilities.modelList`): `GET /models` marks the others
        /// `shown: false`, and `PUT /models/shown` saves the list. Missing: no Edit, every model shown.
        var modelList: CapabilityVersion? = nil
        /// This device can add a model provider and sign in to one again, by signing for it
        /// (`ProviderSignInCapability` in `server/src/shared/types/capabilities.ts`). It counts whatever
        /// `features.providerAuth` says, which such a server leaves off for an app from before this.
        var providerSignIn: CapabilityVersion? = nil

        /// Views of MCP servers' tools, under the protocol's own name (MCP Apps, `McpAppsCapability` in
        /// `server/src/shared/types/mcp-apps.ts`). Missing: no views from this server.
        var `io.modelcontextprotocol/ui`: McpAppsCapability? = nil
        var mcpApps: McpAppsCapability? { `io.modelcontextprotocol/ui` }

        /// The relay origin, when the server pushes and names an https relay (http only on
        /// loopback, for local testing).
        var pushRelay: URL? {
            guard let capability = pushNotifications, capability.version >= 1,
                  let relay = capability.relay, let url = URL(string: relay), let host = url.host() else { return nil }
            if url.scheme == "https" { return url }
            let loopback = host == "127.0.0.1" || host == "localhost" || host == "::1"
            return url.scheme == "http" && loopback ? url : nil
        }

        /// Whether the server offers `feature`: its switch is on, by the feature's default when
        /// the server does not list it.
        func offers(_ feature: ServerFeature) -> Bool {
            features?[feature.rawValue] ?? feature.isOnByDefault
        }

        /// Whether the server takes attachment uploads (`uploadProtocol`). Every Oppi server sends
        /// it; a host that leaves it out gets no attach button, image paste, or file drop.
        var offersUploads: Bool {
            uploadProtocol != nil
        }

        var hasReadOnlyAgents: Bool { readOnlyAgents?.version ?? 0 >= 1 }

        /// Whether the server supports saved Agents (`capabilities.surfaces.agents`; defaults on).
        var offersAgents: Bool {
            hasReadOnlyAgents || surfaces?.agents ?? true
        }

        /// Whether the server exposes server-managed Extensions (`capabilities.surfaces.extensions`; defaults on).
        var offersExtensions: Bool {
            surfaces?.extensions ?? true
        }

        /// Whether the server supports multi-device pairing approvals (`capabilities.surfaces.pairingApprovals`; defaults on).
        var offersPairingApprovals: Bool {
            surfaces?.pairingApprovals ?? true
        }

        /// Whether the server can show Git status (`capabilities.surfaces.git`; defaults on).
        var offersGit: Bool {
            surfaces?.git ?? true
        }

        /// Whether the server serves files: its folders and a workspace's (`capabilities.surfaces.files`; defaults on).
        var offersFiles: Bool {
            surfaces?.files ?? true
        }

        /// Whether the server serves computer-wide host files (`capabilities.surfaces.hostFiles`;
        /// defaults on while `files` is on).
        var offersHostFiles: Bool {
            offersFiles && (surfaces?.hostFiles ?? true)
        }

        /// Whether the server lists a session's whole outline (`capabilities.surfaces.sessionOutline`; defaults on).
        var offersSessionOutline: Bool {
            surfaces?.sessionOutline ?? true
        }

        /// Whether this server serves its Server Settings routes (`capabilities.surfaces.serverSettings`;
        /// defaults on).
        var offersServerSettings: Bool {
            surfaces?.serverSettings ?? true
        }

        /// Whether the host loads Pi extensions from disk and lists a workspace's
        /// (`capabilities.surfaces.piExtensions`; defaults on).
        var offersPiExtensions: Bool {
            surfaces?.piExtensions ?? true
        }

        /// Whether extension changes wait for a reload: plugin Reload, and a running session's
        /// reload to take a switch (`capabilities.surfaces.reload`; defaults on).
        var offersExtensionReload: Bool {
            surfaces?.reload ?? true
        }

        /// Whether `GET /sessions/search` answers content queries (`capabilities.surfaces.sessionSearch`;
        /// defaults on). Without it a session list matches by name only.
        var offersSessionSearch: Bool {
            surfaces?.sessionSearch ?? true
        }

        /// Whether the host serves plugin screens (`capabilities.surfaces.pluginScreens`; defaults on).
        /// Off on a host whose listed views are native app screens.
        var offersPluginScreens: Bool {
            surfaces?.pluginScreens ?? true
        }

        /// Whether the host serves an HTML page's folder reads itself
        /// (`capabilities.surfaces.serverPageFolders`; defaults on).
        var offersServerPageFolders: Bool {
            surfaces?.serverPageFolders ?? true
        }

        /// Whether the host runs the session command `type` (`capabilities.sessionCommands`; a
        /// server that does not list them runs every one). What an unlisted command does is hidden.
        func runsSessionCommand(_ type: String) -> Bool {
            sessionCommands?.commands.contains(type) ?? true
        }

        /// Whether Stop keeps the caller's returned queued messages on the host until the phone
        /// lists them with `get_returned`, saves them to the draft, and ticks each off with
        /// `take_returned`. Oppi servers leave `sessionCommands` out and restore via `take_queue`
        /// before Stop instead.
        var offersReturnedQueue: Bool {
            sessionCommands?.commands.contains("get_returned") == true
                && sessionCommands?.commands.contains("take_returned") == true
        }

        /// The server's host can boot a sandbox VM (`host.sandbox`); a server that does not say
        /// (or has not read its host yet) can.
        var offersSandbox: Bool {
            guard let host, host.version >= 1 else { return true }
            return host.sandbox
        }

        /// The server's host has a login shell a device can reach for its folder terminals
        /// (`host.shell`); a server that does not say, or an older one, has one.
        var offersHostShell: Bool {
            guard let host, host.version >= 1 else { return true }
            return host.shell ?? true
        }

        /// Durable Sessions is on, so Quick Session offers the engine pill.
        var offersDurableSessions: Bool { sessionEngines?.offersDurable == true }

        /// The server runs classic sessions (`sessionEngines.engines`): Quick Session may launch
        /// Classic or Incognito (classic only), and a stopped classic session resumes. False on a
        /// server whose only engine is Durable; a server that lists no engines runs both.
        var offersClassicSessions: Bool {
            sessionEngines?.engines?.contains(SessionEngine.classic.rawValue) ?? true
        }

        /// Whether `session` can be resumed on this server: a durable one always, a classic one
        /// (a terminal mirror's included) only while the server runs classic sessions.
        func resumes(_ session: Session) -> Bool {
            session.engine == .durable || offersClassicSessions
        }

        /// Whether `session` shows the durable ∞ mark on this server: hidden when the server runs
        /// no classic sessions, where every session is durable and the mark says nothing.
        func showsDurableMark(for session: Session) -> Bool {
            session.showsDurableMark(serverOffersClassic: offersClassicSessions)
        }

        /// The Durable Sessions setting as the server stored it.
        mutating func noteDurableSessions(_ on: Bool) {
            guard let sessionEngines else { return }
            self.sessionEngines = SessionEnginesCapability(
                version: sessionEngines.version,
                default: (on ? SessionEngine.durable : .classic).rawValue,
                engines: sessionEngines.engines
            )
        }
    }

    struct ThingsCapability: Codable, Sendable, Equatable {
        let version: Int
        /// Scheme, host and port, as `URL.origin` writes them.
        let origins: [String]
    }

    struct SessionEnginesCapability: Codable, Sendable, Equatable {
        let version: Int
        /// Kept as sent, so an engine this app does not know still decodes.
        let `default`: String
        /// The engines this server runs, kept as sent. Missing (every server that runs both, and
        /// every older one) means both; `["durable"]` on a durable-only server.
        var engines: [String]? = nil

        static let durable = Self(version: 1, default: SessionEngine.durable.rawValue)

        /// Durable Sessions is on: new sessions start durable, and Quick Session offers Classic.
        var offersDurable: Bool { version >= 1 && self.default == SessionEngine.durable.rawValue }
    }

    /// `capabilities.host`: each facility as the server last probed its host.
    struct HostCapability: Codable, Sendable, Equatable {
        let version: Int
        let sandbox: Bool
        /// A login shell on the server's host a device's folder terminal can reach. Nil from a
        /// server from before it, which has one.
        var shell: Bool? = nil
    }

    /// `capabilities.surfaces`: structural host surfaces (`ServerSurfacesCapability`).
    struct ServerSurfacesCapability: Codable, Sendable, Equatable {
        let version: Int
        let agents: Bool
        let extensions: Bool
        let pairingApprovals: Bool
        let git: Bool
        let serverSettings: Bool
        /// Nil from Oppi servers, which load Pi extensions from disk.
        var piExtensions: Bool? = nil
        /// Nil from Oppi servers, whose extension changes wait for a reload.
        var reload: Bool? = nil
        /// Nil from Oppi servers, which answer `GET /sessions/search`.
        var sessionSearch: Bool? = nil
        /// Nil from Oppi servers, which serve their files.
        var files: Bool? = nil
        /// Nil from Oppi servers, which serve computer-wide host files at `/host/contents` and `origin=host`.
        var hostFiles: Bool? = nil
        /// Nil from Oppi servers, which answer `GET …/sessions/{id}/outline`.
        var sessionOutline: Bool? = nil
        /// Nil from Oppi servers, which serve plugin screens.
        var pluginScreens: Bool? = nil
        /// Nil from Oppi servers, which serve an HTML page's folder reads through the server.
        var serverPageFolders: Bool? = nil
        /// Whether the server keeps this app's diagnostics (`POST /telemetry/*`). Nil from Oppi servers, which do, and
        /// from a server with places before it did (`ServerConnection.takesDiagnostics`).
        var diagnostics: Bool? = nil
    }

    /// `capabilities.sessionCommands`: the client command types a host runs (`SessionCommandsCapability`).
    struct SessionCommandsCapability: Codable, Sendable, Equatable {
        let version: Int
        let commands: [String]
    }

    struct InternalURLViewsCapability: Codable, Sendable, Equatable {
        let version: Int
        let schemes: [String]
    }

    struct PushNotificationsCapability: Codable, Sendable, Equatable {
        let version: Int
        /// Primary relay origin. Optional so an unexpected shape degrades to "no push" instead
        /// of failing the whole server-info decode.
        let relay: String?
    }

    struct WorkspaceFileEditingCapability: Codable, Sendable, Equatable {
        let version: Int
        let maxBytes: Int
    }

    struct CapabilityVersion: Codable, Sendable, Equatable {
        let version: Int
    }

    struct PinsCapability: Codable, Sendable, Equatable {
        let version: Int
        /// The only route kinds the server pins (`session`); nil means every pinnable one.
        var targets: [String]? = nil
    }

    struct ScreensCapability: Codable, Sendable, Equatable {
        let v: Int
    }

    struct ServerStats: Codable, Sendable, Equatable {
        let workspaceCount: Int
        let activeSessionCount: Int
        let totalSessionCount: Int
        let skillCount: Int
        let modelCount: Int
    }
}

/// Aggregated consumer/provider quota windows from `GET /server/provider-quotas`.
struct ProviderQuotasInfo: Codable, Sendable, Equatable {
    let providers: [ProviderQuota]
    let fetchedAt: Int
    /// Why the server reports fewer providers than it has, or none.
    var note: String? = nil

    func quota(forProviderId providerId: String) -> ProviderQuota? {
        let needle = providerId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return providers.first {
            $0.providerId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == needle
        }
    }

    func providerBadges(
        for provider: String,
        presentation: ProviderQuota.WindowPresentation = .picker,
        relativeTo now: Date = Date()
    ) -> [ProviderQuota.ProviderBadge] {
        quota(forProviderId: provider)?.providerBadges(
            presentation: presentation,
            relativeTo: now
        ) ?? []
    }
}

struct ProviderQuota: Codable, Sendable, Hashable, Identifiable {
    var id: String { providerId }

    let providerId: String
    let displayName: String
    let authenticated: Bool
    let planType: String?
    let windows: [Window]
    let credits: Credits?
    let prepaidBalanceCents: Int?
    /// When this reading was taken (Unix epoch ms).
    let fetchedAt: Int
    /// A failure to read usage.
    let error: String?
    /// Guidance that is not a failure, e.g. why a provider reports no usage.
    let note: String?
    /// The server's first read of this provider is still running.
    let loading: Bool?

    init(
        providerId: String,
        displayName: String,
        authenticated: Bool,
        planType: String?,
        windows: [Window],
        credits: Credits?,
        prepaidBalanceCents: Int?,
        fetchedAt: Int,
        error: String?,
        note: String? = nil,
        loading: Bool? = nil
    ) {
        self.providerId = providerId
        self.displayName = displayName
        self.authenticated = authenticated
        self.planType = planType
        self.windows = windows
        self.credits = credits
        self.prepaidBalanceCents = prepaidBalanceCents
        self.fetchedAt = fetchedAt
        self.error = error
        self.note = note
        self.loading = loading
    }

    var isLoading: Bool { loading == true }

    /// How many usage windows to surface in a given UI density.
    enum WindowPresentation: Sendable, Equatable {
        /// Model Providers and other roomy surfaces: every window, shortest first.
        case detail
        /// Model picker and other tight surfaces: the `limit` tightest windows.
        case compact(limit: Int)

        /// Default picker density: the one tightest window.
        static let picker = Self.compact(limit: 1)
    }

    struct Window: Codable, Sendable, Hashable, Identifiable {
        var id: String { key }

        struct Pacing: Codable, Sendable, Hashable {
            let source: String
            let status: String
            let timeRemainingSeconds: Double?
            let supplyRatio: Double?
            let targetBurnPercentPerHour: Double?
            let recentBurnPercentPerHour: Double?
            let paceRatio: Double?
            let projectedExhaustionAt: Double?
            let projectedRemainingPercent: Double?

            /// The server judged this window's pace (plenty, on pace, or conserve).
            var hasVerdict: Bool {
                ["plenty", "on_pace", "conserve"].contains(status)
            }

            var statusLabel: String {
                switch status {
                case "plenty": return "Ahead of pace"
                case "on_pace": return "On pace"
                case "conserve": return "Behind pace"
                default: return "Not enough data to calculate"
                }
            }

            /// The supply ratio stays out of sight and is read to VoiceOver only.
            var accessibilityLabel: String {
                guard let supplyRatio, supplyRatio.isFinite else {
                    return statusLabel
                }
                return "\(statusLabel), supply ratio \(String(format: "%.2f", supplyRatio))"
            }
        }

        let key: String
        let shortLabel: String
        let title: String
        let usedPercent: Double
        let remainingPercent: Double
        let limitWindowSeconds: Int?
        let resetAt: Int?
        let includeWeekdayInReset: Bool
        let pacing: Pacing?

        init(
            key: String,
            shortLabel: String,
            title: String,
            usedPercent: Double,
            remainingPercent: Double,
            limitWindowSeconds: Int?,
            resetAt: Int?,
            includeWeekdayInReset: Bool,
            pacing: Pacing? = nil
        ) {
            self.key = key
            self.shortLabel = shortLabel
            self.title = title
            self.usedPercent = usedPercent
            self.remainingPercent = remainingPercent
            self.limitWindowSeconds = limitWindowSeconds
            self.resetAt = resetAt
            self.includeWeekdayInReset = includeWeekdayInReset
            self.pacing = pacing
        }

        var resetDate: Date? {
            guard let resetAt else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(resetAt))
        }

        /// The reset this reading names has passed: its numbers belong to the old window.
        func hasReset(at now: Date) -> Bool {
            resetDate.map { $0 <= now } ?? false
        }

        /// The pace verdict worth showing at `now`: none for an untouched
        /// window, or once the reset has passed.
        func paceVerdict(at now: Date) -> Pacing? {
            guard let pacing, pacing.hasVerdict, remainingPercent < 100, !hasReset(at: now) else { return nil }
            return pacing
        }

        /// "On pace", or "Behind pace · ≈1.6%/day to last until reset".
        func paceLabel(at now: Date) -> String? {
            guard let verdict = paceVerdict(at: now) else { return nil }
            guard verdict.status == "conserve", let budgetLabel else { return verdict.statusLabel }
            return "\(verdict.statusLabel) · \(budgetLabel)"
        }

        /// The steady spend that lasts until the reset: per hour for windows
        /// of a day or less, per day for longer ones.
        var budgetLabel: String? {
            guard let rate = pacing?.targetBurnPercentPerHour, rate.isFinite, rate >= 0 else { return nil }
            let perDay = (limitWindowSeconds ?? 0) > 24 * 60 * 60
            let value = perDay ? rate * 24 : rate
            let amount = value < 10 ? String(format: "%.1f", value) : "\(Int(value.rounded()))"
            return "≈\(amount)%/\(perDay ? "day" : "hour") to last until reset"
        }

        /// The pace verdict's color, as Model Providers and the model picker
        /// show it. Without a verdict, the share left decides.
        func tone(at now: Date) -> BadgeTone {
            let byRemaining = ProviderQuota.badgeTone(for: remainingPercent)
            switch paceVerdict(at: now)?.status {
            case "plenty": return .green
            case "on_pace": return .blue
            case "conserve": return byRemaining == .red ? .red : .orange
            default: return byRemaining
            }
        }

        /// The share of the window still ahead at `now`, 0...1: where
        /// `remainingPercent / 100` would sit if usage were spread evenly over
        /// the window. Nil without a reset time and window length, or once the
        /// reset has passed.
        func evenPaceRemainingFraction(at now: Date) -> Double? {
            guard let resetDate, let limitWindowSeconds, limitWindowSeconds > 0 else { return nil }
            let secondsLeft = resetDate.timeIntervalSince(now)
            guard secondsLeft > 0 else { return nil }
            return min(1, secondsLeft / Double(limitWindowSeconds))
        }
    }

    struct Credits: Codable, Sendable, Hashable {
        let hasCredits: Bool
        let unlimited: Bool
        let balance: String?
    }

    enum BadgeTone: Sendable, Equatable {
        case green
        case blue
        case orange
        case red
    }

    struct ProviderBadge: Sendable, Equatable {
        let label: String
        let accessibilityLabel: String
        let tone: BadgeTone
    }

    private struct ResetCountdown {
        let compact: String
        let spoken: String
        let hasElapsed: Bool
    }

    /// All windows, shortest period first. Null durations sort last; original order breaks ties.
    var detailWindows: [Window] {
        windows(for: .detail)
    }

    /// The tightest window for space-limited chrome (model picker).
    var compactWindows: [Window] {
        windows(for: .picker)
    }

    var planLabel: String? {
        guard let planType else { return nil }
        let normalized = planType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        switch normalized.lowercased() {
        case "prolite": return "Pro Lite"
        case "free_workspace": return "Free Workspace"
        case "supergrok": return "SuperGrok"
        default:
            return normalized
                .split(separator: "_")
                .map { part in
                    let lower = part.lowercased()
                    return lower.prefix(1).uppercased() + lower.dropFirst()
                }
                .joined(separator: " ")
        }
    }

    static func badgeTone(for remainingPercent: Double) -> BadgeTone {
        if remainingPercent <= 20 { return .red }
        if remainingPercent <= 50 { return .orange }
        return .green
    }

    /// Provider-agnostic window selection. Never branches on provider id or window key names.
    func windows(for presentation: WindowPresentation) -> [Window] {
        switch presentation {
        case .detail:
            return Self.sortedWindows(windows)
        case .compact(let limit):
            guard limit > 0 else { return [] }
            return Array(Self.tightestWindows(windows).prefix(limit))
        }
    }

    func providerBadges(
        presentation: WindowPresentation = .picker,
        relativeTo now: Date = Date()
    ) -> [ProviderBadge] {
        guard authenticated else { return [] }
        return windows(for: presentation).map { window in
            let usageLabel = "\(window.shortLabel) \(Int(window.remainingPercent.rounded()))% left"
            let tone = window.tone(at: now)
            guard let resetDate = window.resetDate else {
                return ProviderBadge(label: usageLabel, accessibilityLabel: usageLabel, tone: tone)
            }

            let countdown = Self.resetCountdown(from: now, to: resetDate)
            let resetPhrase = countdown.hasElapsed
                ? "resets now"
                : "resets in \(countdown.spoken)"
            return ProviderBadge(
                label: "\(usageLabel) · \(countdown.compact)",
                accessibilityLabel: "\(usageLabel), \(resetPhrase)",
                tone: tone
            )
        }
    }

    /// Countdown to `resetDate` such as "4h 59m" or "10d 2h"; nil once it has passed.
    static func resetCountdownLabel(from now: Date, to resetDate: Date) -> String? {
        let countdown = resetCountdown(from: now, to: resetDate)
        return countdown.hasElapsed ? nil : countdown.compact
    }

    /// Behind pace first, then the least left; shortest period breaks ties.
    static func tightestWindows(_ windows: [Window]) -> [Window] {
        sortedWindows(windows).enumerated()
            .sorted { left, right in
                let leftConserve = left.element.pacing?.status == "conserve"
                let rightConserve = right.element.pacing?.status == "conserve"
                if leftConserve != rightConserve { return leftConserve }
                let leftRemaining = left.element.remainingPercent
                let rightRemaining = right.element.remainingPercent
                if leftRemaining != rightRemaining { return leftRemaining < rightRemaining }
                return left.offset < right.offset
            }
            .map(\.element)
    }

    static func sortedWindows(_ windows: [Window]) -> [Window] {
        windows.enumerated()
            .sorted { left, right in
                let leftSeconds = left.element.limitWindowSeconds
                let rightSeconds = right.element.limitWindowSeconds
                let leftRank = leftSeconds ?? Int.max
                let rightRank = rightSeconds ?? Int.max
                if leftRank != rightRank { return leftRank < rightRank }
                return left.offset < right.offset
            }
            .map(\.element)
    }

    private static func resetCountdown(from now: Date, to resetDate: Date) -> ResetCountdown {
        let secondsRemaining = resetDate.timeIntervalSince(now)
        guard secondsRemaining > 0 else {
            return ResetCountdown(compact: "now", spoken: "now", hasElapsed: true)
        }

        let totalMinutes = max(1, Int(ceil(secondsRemaining / 60)))
        let totalHours = totalMinutes / 60
        let days = totalHours / 24
        let hours = totalHours % 24
        let minutes = totalMinutes % 60

        if days > 0 {
            return ResetCountdown(
                compact: hours > 0 ? "\(days)d \(hours)h" : "\(days)d",
                spoken: joinedDuration(
                    primaryValue: days,
                    primaryUnit: "day",
                    secondaryValue: hours,
                    secondaryUnit: "hour"
                ),
                hasElapsed: false
            )
        }
        if totalHours > 0 {
            return ResetCountdown(
                compact: minutes > 0 ? "\(totalHours)h \(minutes)m" : "\(totalHours)h",
                spoken: joinedDuration(
                    primaryValue: totalHours,
                    primaryUnit: "hour",
                    secondaryValue: minutes,
                    secondaryUnit: "minute"
                ),
                hasElapsed: false
            )
        }
        return ResetCountdown(
            compact: "\(totalMinutes)m",
            spoken: "\(totalMinutes) \(pluralized("minute", count: totalMinutes))",
            hasElapsed: false
        )
    }

    private static func joinedDuration(
        primaryValue: Int,
        primaryUnit: String,
        secondaryValue: Int,
        secondaryUnit: String
    ) -> String {
        let primary = "\(primaryValue) \(pluralized(primaryUnit, count: primaryValue))"
        guard secondaryValue > 0 else { return primary }
        return "\(primary) \(secondaryValue) \(pluralized(secondaryUnit, count: secondaryValue))"
    }

    private static func pluralized(_ unit: String, count: Int) -> String {
        count == 1 ? unit : "\(unit)s"
    }
}

// MARK: - Presentation Helpers

extension ServerInfo.Capabilities {
    static let requiredSplitStreamCapabilityNames = [
        "sessionStream",
    ]

    static func missingRequiredSplitStreamCapabilities(in capabilities: ServerInfo.Capabilities?) -> [String] {
        guard let capabilities else { return requiredSplitStreamCapabilityNames }

        var missing: [String] = []
        if capabilities.sessionStream?.version ?? 0 < 1 {
            missing.append("sessionStream")
        }
        return missing
    }

    var missingRequiredSplitStreamCapabilities: [String] {
        Self.missingRequiredSplitStreamCapabilities(in: self)
    }

    var hasRequiredSplitStreamCapabilities: Bool {
        missingRequiredSplitStreamCapabilities.isEmpty
    }
}

extension ServerInfo {
    /// Human-readable uptime (e.g. "2d 14h", "3h 25m", "45s").
    var uptimeLabel: String {
        let days = uptime / 86400
        let hours = (uptime % 86400) / 3600
        let minutes = (uptime % 3600) / 60
        let seconds = uptime % 60

        if days > 0 {
            return "\(days)d \(hours)h"
        } else if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else if minutes > 0 {
            return "\(minutes)m \(seconds)s"
        } else {
            return "\(seconds)s"
        }
    }
}
