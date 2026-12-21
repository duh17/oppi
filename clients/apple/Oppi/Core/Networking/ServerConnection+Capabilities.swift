import Foundation

// MARK: - Server Capabilities

extension ServerConnection {
    /// Server dictation can take a recording: the server's dictation backend answers
    /// (`capabilities.dictationStream`). The one source for dictation routing;
    /// `stream_connected.serverDictationAvailable` only says dictation is configured.
    var dictationStreamAvailable: Bool {
        !dictationStreamUnsupportedByEndpoint && serverCapabilities?.dictationStream?.version ?? 0 >= 1
    }
    var appEventStreamAvailable: Bool { serverCapabilities?.appEventStream?.version ?? 0 >= 1 }
    /// The app-event stream numbers its events and replays what a reconnect missed (v2).
    var appEventResumeAvailable: Bool { serverCapabilities?.appEventStream?.version ?? 0 >= 2 }
    /// Durable Sessions is on (`capabilities.sessionEngines`, or an older server's
    /// `durableSessions`): Quick Session offers the engine pill and names the engine it shows.
    var durableSessionsAvailable: Bool { serverCapabilities?.offersDurableSessions == true }
    /// The server runs classic sessions, Incognito included (`capabilities.sessionEngines.engines`).
    /// On until capabilities load, and on every server that lists no engines.
    var classicSessionsAvailable: Bool { serverCapabilities?.offersClassicSessions ?? true }
    /// Whether `session` can be resumed here: durable always, classic while the server runs it,
    /// and never a mirror of a named host (`mirror.host`), which belongs to that host.
    func resumes(_ session: Session) -> Bool {
        session.mirror?.host == nil && (serverCapabilities?.resumes(session) ?? true)
    }
    /// The server takes attachment uploads (`uploadProtocol`): the composers offer attach, image
    /// paste, and file drop. On until capabilities load.
    var uploadsAvailable: Bool { serverCapabilities?.offersUploads ?? true }
    /// The client a session list's content search goes to (`capabilities.surfaces.sessionSearch`);
    /// nil on a host without it, where lists match by name only.
    var sessionSearchClient: APIClient? {
        serverCapabilities?.offersSessionSearch ?? true ? apiClient : nil
    }
    /// The server clears a stopped session's error on Dismiss (`capabilities.sessionDismiss`).
    var sessionDismissAvailable: Bool { serverCapabilities?.sessionDismiss?.version ?? 0 >= 1 }
    /// The server reads messages aloud (`capabilities.speech`, `POST /speech`).
    var speechAvailable: Bool { serverCapabilities?.speech?.version ?? 0 >= 1 }
    /// A Live Voice call can start (`capabilities.liveVoice`): the server's backend is ready.
    var liveVoiceAvailable: Bool { serverCapabilities?.liveVoice?.version ?? 0 >= 1 }
    /// Why staged comments cannot go with a message to this server, or nil when they can
    /// (`capabilities.promptContext`). An older server would drop them and still acknowledge.
    var promptContextRefusal: String? {
        guard let capabilities = serverCapabilities else {
            return String(localized: "This server's details are still loading. Send again in a moment; your comments stay staged.")
        }
        guard capabilities.promptContext?.version ?? 0 >= 1 else {
            return String(localized: "This server can't receive comments. Update the server, then send again; your comments stay staged.")
        }
        return nil
    }
    /// Why staged comments cannot go with the next message, or nil when they can: this server
    /// takes none, or they break a limit. The send stops and the comments stay staged.
    func promptContextSendRefusal(_ items: [PromptContextItem]) -> String? {
        guard !items.isEmpty else { return nil }
        return promptContextRefusal ?? PromptContextItem.sendLimitRefusal(items)
    }
    /// The server keeps pins as pane routes (`capabilities.pins` v3); without it no Pin item or
    /// Pinned screen shows. An older server's pins have another shape, which this app does not read.
    var pinsAvailable: Bool { serverCapabilities?.pins?.version ?? 0 >= 3 }
    /// Whether the viewer shows `url`: its scheme is one the server lists in
    /// `capabilities.internalUrlViews`, so a link to it opens the session's viewer.
    func showsInternalURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let capability = serverCapabilities?.internalUrlViews, capability.version >= 1 else { return false }
        return capability.schemes.contains(scheme)
    }
    /// Whether this server stores an Agent's capabilities as Pi tools (v2, `capabilities.tools`).
    /// An older server keeps the coding tier, so the app shows its Agents read-only instead of
    /// sending a body it would refuse. Until `/server/info` arrives nothing is known, and the
    /// editor stays as it was.
    var editsAgentCapabilities: Bool {
        serverCapabilities == nil || (serverCapabilities?.agentCapabilities?.version ?? 0) >= 2
    }
    /// Whether this server keeps an Agent's fallback models (`agentCapabilities` v3). Edit
    /// Agent shows the list only then; an older server would refuse the field.
    var editsAgentFallbackModels: Bool {
        (serverCapabilities?.agentCapabilities?.version ?? 0) >= 3
    }
    /// Whether this server offers `feature` (its switch in `/server/info`). Every feature reads on
    /// until capabilities load, so a pane restored at launch waits for them rather than closing.
    func offers(_ feature: ServerFeature) -> Bool {
        serverCapabilities?.offers(feature) ?? true
    }
    /// Whether this server supports saved Agents (`capabilities.surfaces.agents`).
    var offersAgents: Bool { serverCapabilities?.offersAgents ?? true }
    /// Whether this server exposes server-managed Extensions (`capabilities.surfaces.extensions`).
    var offersExtensions: Bool { serverCapabilities?.offersExtensions ?? true }
    /// Whether this server supports pairing approvals (`capabilities.surfaces.pairingApprovals`).
    var offersPairingApprovals: Bool { serverCapabilities?.offersPairingApprovals ?? true }
    /// Whether this server shows Git status (`capabilities.surfaces.git`).
    var offersGit: Bool { serverCapabilities?.offersGit ?? true }
    /// Whether this server serves Server Settings routes (`capabilities.surfaces.serverSettings`).
    var offersServerSettings: Bool { serverCapabilities?.offersServerSettings ?? true }
    /// Whether this host serves plugin screens (`capabilities.surfaces.pluginScreens`).
    var offersPluginScreens: Bool { serverCapabilities?.offersPluginScreens ?? true }
    /// Whether this host serves an HTML page's folder reads itself (`capabilities.surfaces.serverPageFolders`).
    var offersServerPageFolders: Bool { serverCapabilities?.offersServerPageFolders ?? true }
    /// Whether this host runs the session command `type` (`capabilities.sessionCommands`): on until
    /// capabilities load, and on every server that does not list them.
    func runsSessionCommand(_ type: String) -> Bool {
        serverCapabilities?.runsSessionCommand(type) ?? true
    }
    /// Custom model endpoints capability advertised by the host (`capabilities.customEndpoints`).
    var customEndpointsCapability: ServerInfo.CustomEndpointsCapability? {
        guard let capability = serverCapabilities?.customEndpoints, capability.version >= 1 else { return nil }
        return capability
    }
    /// Whether this host manages user-configured custom model endpoints (`capabilities.customEndpoints`).
    var offersCustomEndpoints: Bool { customEndpointsCapability != nil }
    /// Whether this server offers the experimental credential vault
    /// (`capabilities.credentialVault`). Off until `/server/info` says so, so a server without the
    /// capability (flag off and no installed vault) hides the vault section, enrollment/approval UI
    /// and vault push alerts.
    var offersCredentialVault: Bool { serverCapabilities?.offersCredentialVault ?? false }
    /// Whether this host serves the Models page's jobs (`capabilities.modelJobs`). Off until
    /// `/server/info` says so: Server Settings and the host switcher offer no Models page before.
    var offersModelJobs: Bool { serverCapabilities?.offersModelJobs ?? false }
    /// The server's host can boot a sandbox VM (`capabilities.host.sandbox`): on until capabilities
    /// load, as a feature is, and on every server that does not say.
    var sandboxAvailable: Bool { serverCapabilities?.offersSandbox ?? true }
    /// The server's host has a login shell a device's folder terminal can reach
    /// (`capabilities.host.shell`): on until capabilities load, and on every server that does not say.
    var hostShellAvailable: Bool { serverCapabilities?.offersHostShell ?? true }
    /// The plugin entry that serves `feature`'s page in `scope` (`server` or `workspace`), when
    /// the server has one: how a native screen links to a feature that is a plugin page.
    func pluginEntry(for feature: ServerFeature, scope: String) -> PluginScreenSidebarEntry? {
        serverCapabilities?.pluginSidebar?.first { $0.feature == feature.rawValue && $0.scopes.contains(scope) }
    }
    /// The server view that is the screen of the app place `place` (`pinned`), when the server
    /// lists one; nil from a server that lists none, and until its capabilities load.
    func placeView(for place: String) -> PluginScreenSidebarEntry? {
        serverCapabilities?.pluginPlaces?.first { $0.place == place }
    }
    /// The plugin entries Settings lists in `scope` (`server`: Server Settings; `workspace`:
    /// Workspace Settings), in the server's order.
    func settingsEntries(scope: String) -> [PluginScreenSidebarEntry] {
        serverCapabilities?.pluginSidebar?.filter { $0.placement == "settings" && $0.scopes.contains(scope) } ?? []
    }
    /// The plugin entries App Settings lists on its `topic` page (`voice`) for this server.
    func settingsEntries(topic: String) -> [PluginScreenSidebarEntry] {
        serverCapabilities?.pluginSidebar?.filter {
            $0.placement == "settings" && $0.settings?.topic == topic && $0.scopes.contains("server")
        } ?? []
    }
    /// Relay the server pushes through (`capabilities.pushNotifications`); nil when it does not.
    var pushRelay: URL? { serverCapabilities?.pushRelay }

    /// The server pushes and the user turned push on for it, so it skips this device's push
    /// only while this device holds a live stream.
    var pushNotificationsAvailable: Bool {
        guard pushRelay != nil, let currentServerId else { return false }
        return PushRegistration.isEnabled(serverId: currentServerId)
    }
}
