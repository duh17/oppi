import UIKit

/// How the composer sits on its screen. A list that creates things shows the
/// full composer, with its model and thinking pills (and the workspace pill
/// where the domain takes one), at all times. A page for one thing keeps the
/// bar compact at rest: one line with the field, the mic, and Send.
enum GuidedControlComposerPresentation: Equatable {
    case full
    case compact

    /// Whether the pills are showing. The compact bar opens while the field
    /// has focus, holds text, or has staged comments, and closes again once
    /// it has none of these.
    func isExpanded(isFocused: Bool, hasText: Bool, hasStagedComments: Bool) -> Bool {
        switch self {
        case .full: true
        case .compact: isFocused || hasText || hasStagedComments
        }
    }
}

/// What a screen asks of its guided composer: the definition it creates or
/// revises, the starting request, and staged review comments.
struct GuidedControlComposerConfiguration {
    let domain: ControlSessionDomain
    let intent: ControlSessionIntent
    var presentation = GuidedControlComposerPresentation.full
    var targetId: String?
    var targetName: String?
    var targetPath: String?
    /// The workspace what is revised belongs to (a schedule's). On a server with places the session
    /// runs there: an agent sees only what its own project has.
    var targetWorkspaceId: String?
    /// The workspace the session runs in when the entry belongs to one (a chat's,
    /// Workspace Settings'); nil takes the window's or the last used one.
    var sessionWorkspaceId: String?
    var initialRequest = ""
    var allowsEmptyRequest = false
    var placeholder: String
    var stagedComments: ChatReviewCommentsController?
}

/// The guided composer's state and actions: Quick Session-style intake for an
/// Agent, Schedule, Skill, Theme, Extension, or Workspace, which starts an
/// ordinary session (`EditWithSession`). `GuidedControlComposerController` draws
/// it on the chat's composer owner.
///
/// A workspace is optional context, offered only for Agents and Schedules (see
/// `offersWorkspaceContext`). It never blocks input. The session runs in a host
/// workspace (`EditWithSession.hostWorkspace`): the selected one when it is a host
/// workspace, else the entry's, the window's, or the last used one; with none, the
/// server's Home (`EditWithSession.homeWorkspace`).
@MainActor @Observable
final class GuidedControlComposerModel {
    private(set) var configuration: GuidedControlComposerConfiguration
    /// The server the session starts on. Screens pass the active server (read
    /// each time, so a server switch follows); sheets opened for one server
    /// (a chat's extension, a Skill file) pass that server.
    @ObservationIgnored private let serverConnection: @MainActor () -> ServerConnection
    @ObservationIgnored private let navigation: SceneNavigation
    @ObservationIgnored private let locks: ScopedLockService
    /// Where a prepared session goes; nil opens it in the app's navigation.
    @ObservationIgnored var onSessionPrepared: ((WorkspaceSessionNavTarget) -> Void)?
    /// Keeps a message the server made a session for but did not send, for that session's composer;
    /// set by the controller.
    @ObservationIgnored var drafts: ComposerDraftStore?
    /// The screen showing the composer; set by its controller. The AI sharing ask presents
    /// over it, so its sheet lands in this screen's window rather than whichever window is
    /// frontmost.
    @ObservationIgnored weak var presenter: UIViewController?

    var request = ""
    var textBeforeRecording: String?
    var streamingBehavior: StreamingBehavior = .followUp
    private(set) var selectedWorkspace: Workspace?
    private(set) var selectedModelId: String?
    private(set) var thinkingLevel: ThinkingLevel = AppPreferences.QuickSession.lastThinkingLevel
    private(set) var voiceInputManager: VoiceInputManager?
    private(set) var isInitialized = false
    private(set) var isCreating = false
    /// A Send is under way before its session exists: waiting for the setup it needs,
    /// or for the consent ask. Repeat taps and Return do nothing until it ends.
    private(set) var isSendPending = false
    /// What the bar shows as sending: the wait before the launch counts too.
    var isSending: Bool { isSendPending || isCreating }
    var error: String?
    var showModelPicker = false
    /// The control that opened the picker, which its popover points at.
    @ObservationIgnored private(set) weak var modelPickerSource: UIView?

    func openModelPicker(from source: UIView) {
        modelPickerSource = source
        showModelPicker = true
    }
    /// The field has the keyboard (reported by the bar).
    private(set) var isInputFocused = false
    /// The screen holds the composer back (a lock, a write in flight): it
    /// takes no input while set.
    var isDisabled = false
    var reviewCommentDrawerExpanded = false
    var reviewCommentStashPresentation: ReviewCommentStripChrome.StashPresentation?

    @ObservationIgnored private var voiceComposerGeneration: Int?
    /// The launch the last Send froze, kept until it lands: a retry resends exactly it,
    /// under the same key, so a lost response never starts a second session.
    @ObservationIgnored private var pendingLaunch: GuidedControlSessionAtomicLaunch?
    @ObservationIgnored private var requestId = UUID().uuidString
    @ObservationIgnored private var initializeTask: Task<Void, Never>?
    /// A Send's wait for the setup and the consent ask: the composer leaving the
    /// screen ends it, so a dismissed sheet starts no session.
    @ObservationIgnored private var sendTask: Task<Void, Never>?

    init(
        configuration: GuidedControlComposerConfiguration,
        connection: @escaping @MainActor () -> ServerConnection,
        navigation: SceneNavigation,
        locks: ScopedLockService = .shared
    ) {
        self.configuration = configuration
        serverConnection = connection
        self.navigation = navigation
        self.locks = locks
    }

    var connection: ServerConnection { serverConnection() }

    var identifierPrefix: String {
        "guided.\(configuration.domain.rawValue).\(configuration.intent.rawValue)"
    }

    var workspaces: [Workspace] { connection.workspaceStore.workspaces }

    /// Loads the selected server's Genmoji workspace icons.
    var selectedServerIconAssetCache: IconAssetCache? { connection.iconAssetCache }

    var reviewCommentPresentation: GuidedControlSessionComposerReviewComments.Presentation {
        GuidedControlSessionComposerReviewComments.presentation(
            stagedCount: configuration.stagedComments?.stagedCount ?? 0
        )
    }

    var modelPresentation: NewSessionModelPresentation {
        NewSessionModelPresentation.resolve(
            explicitlySelectedModelId: selectedModelId,
            isAgent: false,
            catalogModels: connection.chatState.cachedModels
        )
    }

    var effectiveModelId: String? { modelPresentation.requestModelId }

    var supportedThinkingLevels: [ThinkingLevel] {
        ThinkingLevelMenuSource.levels(for: effectiveModelId, in: connection.chatState.cachedModels)
    }

    /// Agents and Schedules can run in a workspace, so it is real context for
    /// them; every other domain sends none.
    static func offersWorkspaceContext(for domain: ControlSessionDomain) -> Bool {
        switch domain {
        case .agents, .schedules: true
        case .extensions, .skills, .themes, .workspaces: false
        }
    }

    /// The workspace pill shows when the domain takes workspace context and
    /// the server has a workspace to pick.
    var showsWorkspacePicker: Bool {
        Self.offersWorkspaceContext(for: configuration.domain) && !workspaces.isEmpty && fixedWorkspaceId == nil
    }

    /// The project a revise session on a server with places runs in and names, whatever is
    /// selected; nil leaves the choice.
    private var fixedWorkspaceId: String? {
        connection.hasPlaces && configuration.intent == .revise ? configuration.targetWorkspaceId : nil
    }

    /// The workspace the starter message names: nil for domains without
    /// workspace context.
    var workspaceContext: Workspace? {
        Self.offersWorkspaceContext(for: configuration.domain) ? selectedWorkspace : nil
    }

    /// Whether a session on this server can do what the composer is for; it hides where none can.
    var isOffered: Bool { EditWithSession.offers(configuration.domain, on: connection) }

    /// The field takes what is typed whenever a server is there to send it to, unless
    /// the screen holds the composer back: a request typed while setup still runs is the
    /// person's, and setup never drops it.
    var takesInput: Bool {
        connection.apiClient != nil && !isDisabled && isOffered
    }

    /// The composer can start the request: the field takes what is typed and setup
    /// finished (the model catalog and the workspace are known).
    var acceptsInput: Bool {
        takesInput && isInitialized
    }

    /// Whether the pills show: always in the full presentation; in the
    /// compact one only while the field is in use.
    var isExpanded: Bool {
        // The full presentation never reads the focus, so it never re-renders for it.
        guard configuration.presentation == .compact else { return true }
        return configuration.presentation.isExpanded(
            isFocused: isInputFocused,
            hasText: !request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            hasStagedComments: reviewCommentPresentation.pendingCount > 0
        )
    }

    func inputFocusDidChange(_ focused: Bool) {
        isInputFocused = focused
    }

    /// The thing this page configures changed (a rename, a path that
    /// arrived): later launches name it. The draft stays.
    func updateTarget(id: String?, name: String?, path: String?, workspaceId: String? = nil) {
        guard configuration.targetId != id
            || configuration.targetName != name
            || configuration.targetPath != path
            || configuration.targetWorkspaceId != workspaceId else { return }
        configuration.targetId = id
        configuration.targetName = name
        configuration.targetPath = path
        configuration.targetWorkspaceId = workspaceId
    }

    /// What the bar says it takes. With no client the page cannot start a session;
    /// a rebuild brings the client back on its own, so the bar says it is
    /// reconnecting instead of asking the person to connect.
    var placeholder: String {
        guard connection.apiClient == nil else { return configuration.placeholder }
        switch connection.availability {
        case .reconnecting, .waking: return connection.availability.unavailableTitle
        case .offline, .unpaired, .wireGuardUnavailable, .connected: break
        }
        return "Connect to use guided \(configuration.domain.title.lowercased()) setup"
    }

    // MARK: - Choices

    func selectWorkspace(_ workspace: Workspace) {
        selectedWorkspace = workspace
        AppPreferences.QuickSession.saveWorkspaceId(workspace.id)
        error = nil
    }

    func selectModel(_ model: ModelInfo) {
        let modelId = ModelSwitchPolicy.fullModelID(for: model)
        selectedModelId = modelId
        AppPreferences.RecentModels.record(modelId)
    }

    func selectThinkingLevel(_ level: ThinkingLevel) {
        thinkingLevel = level
        AppPreferences.QuickSession.saveThinkingLevel(level)
    }

    // MARK: - Review comments

    /// The staged-comment pill and drawer go when the last comment does.
    func reconcileReviewCommentDrawer() {
        if !reviewCommentPresentation.showsPill, reviewCommentDrawerExpanded {
            reviewCommentDrawerExpanded = false
        }
    }

    func toggleReviewCommentDrawer() {
        reviewCommentDrawerExpanded.toggle()
        if reviewCommentDrawerExpanded {
            Telemetry.record(AppFeatureOpen(feature: .reviewCommentStash))
            Self.dismissKeyboard()
        }
    }

    func presentReviewCommentStash(editing comment: ReviewComment? = nil) {
        reviewCommentDrawerExpanded = false
        reviewCommentStashPresentation = ReviewCommentStripChrome.StashPresentation(editing: comment)
        Self.dismissKeyboard()
    }

    private static func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    // MARK: - Lifecycle

    /// The composer came on screen: set it up once (draft, workspace, the
    /// microphone, the model catalog). Returns the setup it started, or the one
    /// still running, so an owner that must not leave it running can await it;
    /// nil once there is nothing left to wait for.
    @discardableResult
    func appear() -> Task<Void, Never>? {
        if !isInitialized, initializeTask == nil {
            initializeTask = Task { [weak self] in
                await self?.initialize()
                // `disappear()` already dropped a cancelled task's handle; the
                // field may hold the newer task that replaced it.
                guard !Task.isCancelled else { return }
                self?.initializeTask = nil
            }
        }
        return initializeTask
    }

    /// The composer left the screen: stop setting up and hand the microphone
    /// back, cancelling a take this composer started.
    func disappear() {
        initializeTask?.cancel()
        initializeTask = nil
        sendTask?.cancel()
        sendTask = nil
        let manager = voiceInputManager
        let takeIdentity = ComposerShared.takeIdentityForDismissedComposer(
            manager: manager,
            generation: voiceComposerGeneration
        )
        if let generation = voiceComposerGeneration {
            manager?.endComposer(generation: generation)
            voiceComposerGeneration = nil
        }
        Task {
            await ComposerShared.cancelVoiceInputOnDismiss(manager: manager, matching: takeIdentity)
        }
    }

    /// Stops a dictation take this composer started, keeping its microphone:
    /// a screen that holds the bar off (a lock) must not keep taking speech.
    func cancelVoiceTake() {
        let manager = voiceInputManager
        let takeIdentity = ComposerShared.takeIdentityForDismissedComposer(
            manager: manager,
            generation: voiceComposerGeneration
        )
        Task {
            await ComposerShared.cancelVoiceInputOnDismiss(manager: manager, matching: takeIdentity)
        }
    }

    private func initialize() async {
        // A request typed while setup ran is the person's, not the seed's.
        if request.isEmpty {
            request = configuration.initialRequest
        }

        if Self.offersWorkspaceContext(for: configuration.domain) {
            let workspaces = workspaces
            if let preferred = AppPreferences.QuickSession.preferredWorkspaceSelection(
                in: workspaces.map { (id: $0.id, name: $0.name) }
            ) {
                selectedWorkspace = workspaces.first(where: { $0.id == preferred.id })
            }
            if selectedWorkspace == nil {
                selectedWorkspace = workspaces.first
            }
        }

        let manager = VoiceInputManager.shared
        await ComposerShared.cancelVoiceInputOnDismiss(manager: manager)
        if Task.isCancelled { return }
        configureVoiceInput(manager)
        voiceInputManager = manager

        if let apiClient = connection.apiClient {
            await connection.chatState.refreshModelCache(api: apiClient)
        }
        // A composer that left the screen meanwhile is not set up: a Send still
        // waiting on this setup must not go ahead.
        guard !Task.isCancelled else { return }
        isInitialized = true
    }

    func configureVoiceInput(_ manager: VoiceInputManager) {
        let connection = connection
        let serverId = connection.currentServerId
            ?? connection.credentials.map { "\($0.host):\($0.port)" }
            ?? ""
        voiceComposerGeneration = ComposerShared.prepareStandaloneVoiceInput(
            manager: manager,
            serverId: serverId,
            credentials: connection.credentials,
            connection: connection,
            playbackInterrupter: connection.audioPlayer,
            ownedGeneration: voiceComposerGeneration
        )
    }

    // MARK: - Launch

    /// Send starts the session only once this device allows the model provider it reaches;
    /// Not Now keeps the request in the bar.
    func send() {
        // A hardware-keyboard Return reaches Send past the bar's disabled touch block,
        // and the setup or its consent ask can hold the launch for a while: one Send at
        // a time, or repeat taps stack consent sheets or start a second session.
        guard !isSending else { return }
        let connection = connection
        guard let serverId = connection.currentServerId else { return }
        isSendPending = true
        sendTask = Task { @MainActor [weak self] in
            defer { self?.isSendPending = false }
            guard let self else { return }
            // The field takes the request before the setup finishes; a Send in that moment
            // waits for the setup it needs instead of dropping the request.
            await initializeTask?.value
            // Nothing to send asks no consent.
            guard !Task.isCancelled, acceptsInput, hasRequest else { return }
            guard await AISharingConsentPrompt.requestModelSharing(
                modelId: effectiveModelId,
                serverId: serverId,
                connection: connection,
                from: presenter
            ), !Task.isCancelled else { return }
            // The launch itself outlives the screen: a session that starts opens.
            sendTask = nil
            await createSession()
        }
    }

    /// The field holds a request, or the screen launches without one.
    private var hasRequest: Bool {
        configuration.allowsEmptyRequest || !request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The host workspace the session runs in: the selected one, else the entry's,
    /// the window's, or the last used one (`EditWithSession.hostWorkspace`).
    var sessionWorkspace: Workspace? {
        let window = navigation.currentPlace.workspace
        return EditWithSession.hostWorkspace(
            preferredId: workspaceContext?.id ?? configuration.sessionWorkspaceId,
            windowWorkspaceId: window?.serverId == connection.currentServerId ? window?.workspace.id : nil,
            in: workspaces
        )
    }

    func createSession() async {
        let connection = connection
        // A hardware-keyboard Return reaches Send past a disabled bar's touch block.
        guard acceptsInput, connection.apiClient != nil, !isCreating else { return }
        let cleanRequest = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard configuration.allowsEmptyRequest || !cleanRequest.isEmpty else { return }

        isCreating = true
        defer { isCreating = false }

        let sessionStore = connection.sessionStore
        let comments = configuration.stagedComments
        do {
            // Freeze every field and the exact comment snapshots before the first
            // network attempt. A lost response cannot bind revised draft content to
            // the old key.
            let launch: GuidedControlSessionAtomicLaunch
            if let pendingLaunch {
                launch = pendingLaunch
            } else {
                // A server with no host workspace gets its Home first.
                let workspaceId: String
                if let found = fixedWorkspaceId ?? sessionWorkspace?.id {
                    workspaceId = found
                } else {
                    workspaceId = try await EditWithSession.homeWorkspace(connection: connection).id
                }
                launch = makeLaunch(cleanRequest: cleanRequest, sessionWorkspaceId: workspaceId)
                // A launch past the comment limits would fail: nothing is sent and the
                // comments stay staged.
                // A server with places gets them in the message's text, whatever it takes beside it.
                let context = launch.request.context
                if let refusal = connection.hasPlaces
                    ? PromptContextItem.sendLimitRefusal(context)
                    : connection.promptContextSendRefusal(context) {
                    error = refusal
                    return
                }
            }
            // A locked workspace asks before anything starts in it. Cancel starts nothing and
            // freezes nothing, so the next Send takes the draft as it is then.
            guard let serverId = connection.currentServerId ?? sessionStore.activeServerId else {
                throw GuidedControlSessionLaunchCoordinator.LaunchError.serverUnavailable
            }
            guard await locks.authorize(
                .workspace(serverId: serverId, workspaceId: launch.request.workspaceId)
            ) else { return }
            // Only a server that knows the launch's key can be sent it again without a second session.
            pendingLaunch = connection.hasPlaces ? nil : launch
            var isUnsent = false
            let completion = try await GuidedControlSessionLaunchCoordinator.prepare(
                launch: launch,
                serverId: connection.currentServerId,
                fallbackServerId: sessionStore.activeServerId,
                currentDraftText: request,
                currentComments: comments?.stagedComments ?? [],
                start: { request in
                    try await EditWithSession.start(request, connection: connection) { [drafts] session, text in
                        isUnsent = true
                        drafts?.keepUnsentMessage(
                            text, serverID: serverId, workspaceID: request.workspaceId, sessionID: session.id
                        )
                    }
                }
            )
            comments?.clearSent(ids: completion.sentCommentIdsToDispose)
            sessionStore.cacheSessionForNavigation(completion.session)

            if completion.shouldClearDraft {
                request = ""
            }
            pendingLaunch = nil
            requestId = UUID().uuidString
            if completion.hasUnsentContentAfterDisposal {
                error = isUnsent
                    ? "Your earlier request wasn't sent. It waits in the message field of the new chat “\(launch.request.name)”. Revised text or comments are still here."
                    : "Your earlier request was delivered. Revised text or comments are still ready to send."
                return
            }

            error = nil
            // A page leaves with its session: the keyboard goes too.
            if configuration.presentation == .compact { Self.dismissKeyboard() }
            if let onSessionPrepared {
                onSessionPrepared(completion.sessionTarget)
            } else {
                navigation.open(.chat(completion.sessionTarget))
            }
        } catch {
            self.error = configuration.targetId == nil
                ? error.localizedDescription
                : "\(error.localizedDescription) Your staged comments are still saved."
        }
    }

    /// The launch this composer would start for `cleanRequest` in `sessionWorkspaceId`:
    /// the workspace context only for domains that take one and only when one is selected or fixed.
    func makeLaunch(cleanRequest: String, sessionWorkspaceId: String) -> GuidedControlSessionAtomicLaunch {
        let context = fixedWorkspaceId.map { id in (id: id, name: workspaces.first { $0.id == id }?.name) }
            ?? workspaceContext.map { (id: $0.id, name: $0.name) }
        return GuidedControlSessionAtomicLaunch.make(
            domain: configuration.domain,
            intent: configuration.intent,
            targetId: configuration.targetId,
            targetName: configuration.targetName,
            targetPath: configuration.targetPath,
            workspaceId: context?.id,
            workspaceName: context?.name,
            hasPlaces: connection.hasPlaces,
            sessionWorkspaceId: sessionWorkspaceId,
            sourceDraftText: request,
            cleanRequest: cleanRequest,
            sessionName: sessionName(request: cleanRequest),
            model: effectiveModelId,
            thinking: thinkingLevel,
            requestId: requestId,
            comments: configuration.stagedComments
        )
    }

    private func sessionName(request: String) -> String {
        let title = configuration.domain.title
        if configuration.intent == .revise {
            return "Revise \(configuration.targetName ?? title)"
        }
        let fallback = "Create \(title)"
        guard !request.isEmpty else { return fallback }
        return "\(title): \(String(request.prefix(48)))"
    }
}
