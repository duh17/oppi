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
    /// Durable Sessions is on (`capabilities.sessionEngines`): Quick Session offers the engine
    /// pill and names the engine it shows.
    var durableSessionsAvailable: Bool { serverCapabilities?.offersDurableSessions == true }
    /// The server runs classic sessions, Incognito included (`capabilities.sessionEngines.engines`).
    /// On until capabilities load, but for a server known to have places, which runs none, and on every
    /// server that lists no engines.
    var classicSessionsAvailable: Bool { serverCapabilities?.offersClassicSessions ?? !hasPlaces }
    /// Whether `session` can be resumed here: durable always, classic while the server runs it.
    func resumes(_ session: Session) -> Bool {
        serverCapabilities?.resumes(session) ?? true
    }
    /// Whether `session` shows the durable ∞ mark here: hidden on a durable-only server
    /// (`classicSessionsAvailable` false), where every session is durable.
    func showsDurableMark(for session: Session) -> Bool {
        session.showsDurableMark(serverOffersClassic: classicSessionsAvailable)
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
        // A server that takes no things would drop them and still acknowledge the message.
        if items.contains(where: { $0.thing != nil }), !takesThingsInChats {
            return String(localized: "Your computer can\u{2019}t take what this message carries now. Remove it, or update Oppi there.")
        }
        guard items.contains(where: { $0.thing == nil }) else { return nil }
        return promptContextRefusal ?? PromptContextItem.sendLimitRefusal(items)
    }
    /// Chats here offer things of their own behind "+", and messages carry things (`capabilities.chatOffers`).
    var takesThingsInChats: Bool { serverCapabilities?.chatOffers?.version ?? 0 >= 1 }
    /// The server keeps pins as pane routes (`capabilities.pins` v3); without it no Pin item or
    /// Pinned screen shows. An older server's pins have another shape, which this app does not read.
    /// A server that pins only some kinds names them (`targets`), below v3: an app that
    /// doesn't read them offers none.
    var pinsAvailable: Bool {
        guard let pins = serverCapabilities?.pins else { return false }
        return pins.version >= 3 || pins.targets?.isEmpty == false
    }
    /// Whether this server can pin `route`: every place offers Pin and Unpin by this. Where it
    /// names its `targets`, a `session` is one of its own, not a subagent's. Only one that names
    /// things has any.
    func takesPin(_ route: PaneRoute) -> Bool {
        guard pinsAvailable else { return false }
        guard let targets = serverCapabilities?.pins?.targets else {
            if case .thing = route { return false }
            return true
        }
        guard let kind = route.kind, targets.contains(kind) else { return false }
        if case .session(let id) = route { return sessionStore.session(id: id)?.parentSessionId == nil }
        return true
    }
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
    /// Whether this host keeps each person's short list of models (`capabilities.modelList`): its Models sheet offers
    /// Edit and saves the list, and a model comes `shown: false` when left out.
    var keepsModelList: Bool { serverCapabilities?.modelList?.version ?? 0 >= 1 }
    /// Whether a provider sign-in here is signed for with this device's key (`capabilities.providerSignIn`).
    var signsProviderSignIn: Bool { serverCapabilities?.providerSignIn?.version ?? 0 >= 1 }
    /// Whether this server supports saved Agents (`capabilities.surfaces.agents`).
    var offersAgents: Bool { serverCapabilities?.offersAgents ?? !hasPlaces }
    /// Whether the app changes Agents here, and Pi beside them; else it only shows and starts them
    /// (`capabilities.readOnlyAgents`).
    var changesAgents: Bool { serverCapabilities?.hasReadOnlyAgents != true }
    /// Whether Agents the app shows and starts can be made and changed here too, with the fields such a server has
    /// (`capabilities.agentEditor`). Which of them this person may change, each Agent says.
    var hasAgentEditor: Bool { !changesAgents && serverCapabilities?.agentEditor?.version ?? 0 >= 1 }
    /// Whether this server exposes server-managed Extensions (`capabilities.surfaces.extensions`).
    var offersExtensions: Bool { serverCapabilities?.offersExtensions ?? !hasPlaces }
    /// Whether this server supports pairing approvals (`capabilities.surfaces.pairingApprovals`).
    var offersPairingApprovals: Bool { serverCapabilities?.offersPairingApprovals ?? true }
    /// Whether this server shows Git status (`capabilities.surfaces.git`).
    var offersGit: Bool { serverCapabilities?.offersGit ?? !hasPlaces }
    /// The session a chat's Git requests name, on a server where each chat works in a folder of its own
    /// (`capabilities.sessionGit`); nil on every other server, whose Git goes by workspace and worktree.
    func gitSession(_ sessionId: String?) -> String? {
        serverCapabilities?.sessionGit?.version ?? 0 >= 1 ? sessionId : nil
    }
    /// The comments a chat's diffs share with the server's own page (`capabilities.reviewComments`); nil where the server
    /// keeps none: comments are then staged on this device.
    func sharedReview(_ sessionId: String?) -> SharedReview? {
        guard serverCapabilities?.reviewComments?.version ?? 0 >= 1, let sessionId = gitSession(sessionId) else { return nil }
        return keptReview(sessionId)
    }
    /// A stream may tell its comments before the capabilities are read.
    func keptReview(_ sessionId: String) -> SharedReview {
        if let kept = sharedReviews[sessionId] { return kept }
        let review = SharedReview(sessionId: sessionId) { [weak self] in self?.apiClient }
        sharedReviews[sessionId] = review
        return review
    }
    /// Whether this server says itself what `reference` names, by the path as written (`capabilities.namedPaths`):
    /// one in a code span, and any written in full, which its folder listings can't answer.
    func names(_ reference: ResourceReference) -> Bool {
        serverCapabilities?.namedPaths?.version ?? 0 >= 1 && offersFiles
            && (reference.isWrittenPath || reference.kind == .hostFile)
            && reference.workspaceID?.isEmpty == false && reference.fileCandidatePath?.isEmpty == false
    }
    /// How this server is asked which paths name something (`NamedPaths`).
    var namedPathsServer: NamedPaths.Server {
        NamedPaths.Server(asksMany: serverCapabilities.map { ($0.namedPaths?.version ?? 0) >= 2 && offersFiles }) { [weak self] questions, workspaceID, sessionID in
            guard let api = self?.apiClient else { throw URLError(.notConnectedToInternet) }
            return try await api.namedPaths(questions, workspaceId: workspaceID, sessionId: sessionID)
        }
    }
    /// Whether this server serves files, its own and a workspace's (`capabilities.surfaces.files`).
    /// One with places serves none until it says so.
    var offersFiles: Bool { serverCapabilities?.offersFiles ?? !hasPlaces }
    /// Whether this server serves computer-wide host files (`capabilities.surfaces.hostFiles`).
    var offersHostFiles: Bool { serverCapabilities?.offersHostFiles ?? !hasPlaces }
    /// Whether this server lists a session's whole outline (`capabilities.surfaces.sessionOutline`).
    var offersSessionOutline: Bool { serverCapabilities?.offersSessionOutline ?? !hasPlaces }
    /// Whether this server serves Server Settings routes (`capabilities.surfaces.serverSettings`).
    var offersServerSettings: Bool { serverCapabilities?.offersServerSettings ?? !hasPlaces }
    /// Whether this app's diagnostics may go to this server (`capabilities.surfaces.diagnostics`). One with places that
    /// doesn't say so has no address for them, and nothing is tried before the server said which it is.
    var takesDiagnostics: Bool {
        streamCapabilitiesLoaded && (serverCapabilities?.surfaces?.diagnostics ?? !hasPlaces)
    }
    /// Whether this server lists prompt templates to start a session with and theme files to import.
    /// One with places serves neither.
    var offersPromptTemplates: Bool { !hasPlaces }
    var offersThemeFiles: Bool { !hasPlaces }
    /// Whether this host serves plugin screens (`capabilities.surfaces.pluginScreens`).
    var offersPluginScreens: Bool { serverCapabilities?.offersPluginScreens ?? true }
    /// Whether this host serves an HTML page's folder reads itself (`capabilities.surfaces.serverPageFolders`).
    var offersServerPageFolders: Bool { serverCapabilities?.offersServerPageFolders ?? true }
    /// Whether this host runs the session command `type` (`capabilities.sessionCommands`): on until
    /// capabilities load, and on every server that does not list them.
    func runsSessionCommand(_ type: String) -> Bool {
        serverCapabilities?.runsSessionCommand(type) ?? true
    }
    /// Whether this host keeps Stop-returned queued messages until listed with `get_returned`
    /// and ticked off with `take_returned`.
    var offersReturnedQueue: Bool {
        serverCapabilities?.offersReturnedQueue ?? false
    }
    /// Whether this host takes a remark beside an `ask`'s picks and answers the answer
    /// (`capabilities.askAnswers`).
    var offersAskAnswers: Bool { serverCapabilities?.offersAskAnswers ?? false }
    /// Whether this host takes a yes signed on this device (`capabilities.requestApprovals`).
    var takesRequestApprovals: Bool { serverCapabilities?.requestApprovals?.version ?? 0 >= 1 }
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
    /// The server keeps its sessions in places (`capabilities.places`): its session lists are one list
    /// under the server's own marks, a session is archived, and what holds it is a project. Before the
    /// server says so, the sessions it marked before do (`Session.standing`).
    var hasPlaces: Bool {
        guard let serverCapabilities else { return sessionStore.listProjectionSessions.contains { $0.standing != nil } }
        return serverCapabilities.hasPlaces
    }
    /// Whether this server permanently deletes sessions instead of archiving them:
    /// false on a server with places (`hasPlaces`), and false while capabilities are still unknown
    /// so an archive or an indeterminate server event never drops a session's lock flag.
    var deletesSessionsPermanently: Bool {
        guard let serverCapabilities else { return false }
        return !serverCapabilities.hasPlaces
    }
    /// The app shows the server's tree of places in place of its workspaces: the server has one
    /// (`capabilities.places`). A new route reads the capabilities again: a tree already here stays
    /// meanwhile.
    var offersPlaces: Bool {
        guard let serverCapabilities else { return heldPlaceTree?.value != nil }
        return serverCapabilities.hasPlaces
    }
    /// Each workspace has its own model and thinking level for new sessions
    /// (`capabilities.sessionDefaults` v2).
    var keepsSessionDefaults: Bool { serverCapabilities?.sessionDefaults?.version ?? 0 >= 2 }
    /// The places have icons people choose (`capabilities.placeIcons`). A new route reads the
    /// capabilities again: a tree already asked for them keeps them meanwhile.
    var hasPlaceIcons: Bool {
        guard let serverCapabilities else { return heldPlaceTree?.draws?.contains(ServerPlaces.drawsIcons) == true }
        return serverCapabilities.placeIcons?.version ?? 0 >= 1
    }
    /// What a watch of the tree or a place's page says it draws.
    var placeDraws: [String]? { hasPlaceIcons ? [ServerPlaces.drawsIcons] : nil }
    /// Relay the server pushes through (`capabilities.pushNotifications`); nil when it does not.
    var pushRelay: URL? { serverCapabilities?.pushRelay }

    /// The server pushes and the user turned push on for it, so it skips this device's push
    /// only while this device holds a live stream.
    var pushNotificationsAvailable: Bool {
        guard pushRelay != nil, let currentServerId else { return false }
        return PushRegistration.isEnabled(serverId: currentServerId)
    }
}

extension ConnectionCoordinator {
    /// Whether paired server `serverId` serves computer-wide files; one out of reach may.
    func offersHostFiles(serverId: String) -> Bool { connection(for: serverId)?.offersHostFiles != false }

    /// Whether a setting that lets servers have something does anything: a paired server `takes` it, or one without
    /// places, which has always been offered it. Before the first server is paired it does.
    func someServerTakes(_ takes: (ServerConnection) -> Bool) -> Bool {
        serverStore.servers.isEmpty || serverStore.servers.contains {
            connection(for: $0.id).map { !$0.hasPlaces || takes($0) } ?? true
        }
    }
}
