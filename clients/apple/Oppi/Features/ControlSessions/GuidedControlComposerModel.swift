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

/// What a screen asks of its guided control-session composer: the definition
/// it creates or revises, the starting request, and staged review comments.
struct GuidedControlComposerConfiguration {
    let domain: ControlSessionDomain
    let intent: ControlSessionIntent
    var presentation = GuidedControlComposerPresentation.full
    var targetId: String?
    var targetName: String?
    var targetPath: String?
    var initialRequest = ""
    var allowsEmptyRequest = false
    var placeholder: String
    var stagedComments: ChatReviewCommentsController?
}

/// The guided control-session composer's state and actions: Quick Session-style
/// intake for server-scoped Agent, Schedule, Skill, Theme, Extension, and
/// Workspace control sessions. `GuidedControlComposerController` draws it on
/// the chat's composer owner.
///
/// A workspace is optional prompt context, offered only for Agents and
/// Schedules (see `offersWorkspaceContext`). It never blocks input or Send.
/// Control sessions stay workspace-less. The server gives them the `oppi` tool
/// (writes confirm on cards) and host bash, file read, edit, and write.
@MainActor @Observable
final class GuidedControlComposerModel {
    private(set) var configuration: GuidedControlComposerConfiguration
    /// The server the session starts on. Screens pass the active server (read
    /// each time, so a server switch follows); sheets opened for one server
    /// (a chat's extension, a Skill file) pass that server.
    @ObservationIgnored private let serverConnection: @MainActor () -> ServerConnection
    @ObservationIgnored private let navigation: SceneNavigation
    /// Where a prepared session goes; nil opens it in the app's navigation.
    @ObservationIgnored var onSessionPrepared: ((WorkspaceSessionNavTarget) -> Void)?

    var request = ""
    var textBeforeRecording: String?
    var streamingBehavior: StreamingBehavior = .followUp
    private(set) var selectedWorkspace: Workspace?
    private(set) var selectedModelId: String?
    private(set) var thinkingLevel: ThinkingLevel = AppPreferences.QuickSession.lastThinkingLevel
    private(set) var voiceInputManager: VoiceInputManager?
    private(set) var isInitialized = false
    private(set) var isCreating = false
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
    @ObservationIgnored private var revisionLaunchState = ControlRevisionSessionRetryState()
    @ObservationIgnored private var initializeTask: Task<Void, Never>?

    init(
        configuration: GuidedControlComposerConfiguration,
        connection: @escaping @MainActor () -> ServerConnection,
        navigation: SceneNavigation
    ) {
        self.configuration = configuration
        serverConnection = connection
        self.navigation = navigation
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
        Self.offersWorkspaceContext(for: configuration.domain) && !workspaces.isEmpty
    }

    /// The workspace the starter message names: nil for domains without
    /// workspace context.
    var workspaceContext: Workspace? {
        Self.offersWorkspaceContext(for: configuration.domain) ? selectedWorkspace : nil
    }

    /// The composer takes input once it is set up and has a server, unless
    /// its screen holds it back.
    var acceptsInput: Bool {
        isInitialized && connection.apiClient != nil && !isDisabled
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
    func updateTarget(id: String?, name: String?, path: String?) {
        guard configuration.targetId != id
            || configuration.targetName != name
            || configuration.targetPath != path else { return }
        configuration.targetId = id
        configuration.targetName = name
        configuration.targetPath = path
    }

    /// What the bar says it takes. With no client the page cannot start a session;
    /// a rebuild brings the client back on its own, so the bar says it is
    /// reconnecting instead of asking the person to connect.
    var placeholder: String {
        guard connection.apiClient == nil else { return configuration.placeholder }
        if connection.availability == .reconnecting { return ConnectionAvailability.reconnecting.unavailableTitle }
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
        request = configuration.initialRequest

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
        let connection = connection
        Task { @MainActor [weak self] in
            guard let self, let serverId = connection.currentServerId else { return }
            guard await AISharingConsentPrompt.requestModelSharing(
                modelId: effectiveModelId,
                serverId: serverId,
                connection: connection,
                from: nil
            ) else { return }
            await createControlSession()
        }
    }

    func createControlSession() async {
        let connection = connection
        // A hardware-keyboard Return reaches Send past a disabled bar's touch block.
        guard acceptsInput, let apiClient = connection.apiClient, !isCreating else { return }
        let cleanRequest = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard configuration.allowsEmptyRequest || !cleanRequest.isEmpty else { return }

        isCreating = true
        defer { isCreating = false }

        let sessionStore = connection.sessionStore
        let comments = configuration.stagedComments
        do {
            let candidateLaunch = makeLaunch(cleanRequest: cleanRequest)
            // An older server would drop the comments; a launch past the limits would fail.
            // Either way nothing is posted and the comments stay staged.
            if let refusal = connection.promptContextSendRefusal(candidateLaunch.initialPrompt.context) {
                error = refusal
                return
            }
            // Freeze every POST field and the exact comment snapshots before
            // the first network attempt. A lost response cannot bind revised
            // draft content to the old idempotency key.
            let launch = revisionLaunchState.freeze(candidateLaunch)
            let completion = try await GuidedControlSessionLaunchCoordinator.prepare(
                launch: launch,
                existingSession: revisionLaunchState.createdSession,
                starterPromptDelivered: revisionLaunchState.starterPromptDelivered,
                serverId: connection.currentServerId,
                fallbackServerId: sessionStore.activeServerId,
                currentDraftText: request,
                currentComments: comments?.stagedComments ?? [],
                create: { request in
                    let response = try await apiClient.createControlSession(request)
                    return (
                        response.session,
                        response.prompted ?? (response.session.firstMessage != nil)
                    )
                },
                onSessionCreated: { [weak self] session, delivered in
                    self?.revisionLaunchState.recordCreatedSession(session, promptDelivered: delivered)
                    sessionStore.cacheSessionForNavigation(session)
                }
            )
            revisionLaunchState.starterPromptDelivered = completion.starterPromptDelivered
            comments?.clearSent(ids: completion.sentCommentIdsToDispose)
            sessionStore.cacheSessionForNavigation(completion.session)

            if completion.shouldClearDraft {
                request = ""
            }
            revisionLaunchState.resetForNextLaunch()
            if completion.hasUnsentContentAfterDisposal {
                error = "Your earlier request was delivered. Revised text or comments are still ready to send."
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

    /// The launch this composer would post for `cleanRequest`: the workspace
    /// context only for domains that take one and only when one is selected.
    func makeLaunch(cleanRequest: String) -> GuidedControlSessionAtomicLaunch {
        GuidedControlSessionAtomicLaunch.make(
            domain: configuration.domain,
            intent: configuration.intent,
            targetId: configuration.targetId,
            targetName: configuration.targetName,
            targetPath: configuration.targetPath,
            workspaceId: workspaceContext?.id,
            workspaceName: workspaceContext?.name,
            sourceDraftText: request,
            cleanRequest: cleanRequest,
            sessionName: sessionName(request: cleanRequest),
            model: effectiveModelId,
            thinking: thinkingLevel,
            requestId: revisionLaunchState.requestId,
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
