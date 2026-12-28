import Observation
import UIKit

struct TreeNavigationViewUpdate: Equatable {
    let scrollTargetID: String
    let inputText: String
    let shouldFocusComposer: Bool

    static func from(targetId: String, editorText: String?, showComposer: Bool) -> Self {
        let normalized = editorText?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        return Self(
            scrollTargetID: targetId,
            inputText: normalized,
            shouldFocusComposer: !normalized.isEmpty && !showComposer
        )
    }
}

/// The chat screen's own state: what it opens, what its footer and drawers
/// show, and the composer values that are not the draft. The controller and
/// its UIKit footer, title, and bar items read it in `updateProperties()`,
/// so a change reaches each without one pushing to another.
@MainActor @Observable
final class ChatScreenModel {
    var composerTextBeforeRecording: String?
    var busyStreamingBehavior: StreamingBehavior = .steer
    var isPreparingAttachments = false
    /// The last send's uploads, per attachment: progress while it uploads, and a
    /// failed or cancelled file until the draft is sent or the file removed.
    var attachmentUploads: AttachmentUploadBatch?
    /// Files of a stopped send that did reach the server; the next send skips them.
    @ObservationIgnored var uploadedAttachmentRefs: [String: ChatAttachmentRef] = [:]
    @ObservationIgnored var uploadSendTask: Task<Void, Never>?
    @ObservationIgnored var returnedMessagesTask: Task<Void, Never>?
    /// The timeline's user rows when Stop was pressed here: a newer one may be a message that waited.
    @ObservationIgnored var userRowsBeforeStop: Set<String>?
    var messageQueueError: String?

    /// The chat's one open panel (`showPanel`): beside the chat in its
    /// attached leaf on a wide window, a sheet on a compact one. A reader, a
    /// timeline destination, and an extension panel open beside only; a
    /// narrowing window moves them to their compact routes.
    var panel: ChatPanel?
    /// The panels this chat keeps as tabs where `ChatTabsSwitch` allows them.
    /// `panel` stays what every reader reads and equals `tabs.shown` when tabs
    /// are in use.
    var tabs = ChatTabs<ChatPanel>()
    /// The known screen titles of the tabs that take their name from their screen.
    var tabTitles: [ChatPanel: String] = [:]
    /// The session's full touched list, read by the Git button and the Git
    /// panel alike (`loadSessionTouchedListIfNeeded`).
    var sessionTouchedList: SessionTouchedList?
    @ObservationIgnored var sessionTouchedListTask: Task<Void, Never>?
    var showModelPicker = false
    /// The control that opened the picker, which its popover points at.
    @ObservationIgnored private(set) weak var modelPickerSource: UIView?
    /// A card's `pickModel` action the open picker answers, instead of a plain switch.
    @ObservationIgnored var modelPickerCardAction: (entry: Int, action: String)?

    func openModelPicker(from source: UIView, cardAction: (entry: Int, action: String)? = nil) {
        modelPickerSource = source
        modelPickerCardAction = cardAction
        showModelPicker = true
    }
    var showComposer = false
    /// What the chat's server offers behind "+" beside the app's own (`loadOffersIfNeeded`), and the one being opened.
    var offers: [ChatOffer] = []
    var openingOffer: ChatOffer?
    @ObservationIgnored var offersAsked = false
    @ObservationIgnored var offersTask: Task<Void, Never>?

    var visibleAudioStripItemIDs: Set<String> = []
    var nowPlayingDrawerExpanded = false
    var reviewCommentDrawerExpanded = false
    var extensionDrawerCollapseRequestID = 0
    /// The extension placements whose panel has an entry expanded. Each panel
    /// reports its own state, so collapsing one leaves the other's.
    var expandedExtensionDrawerPlacements: Set<ExtensionSurfacePlacementGroup> = []
    /// An extension drawer is expanded, so drawer rows that link to child sessions show
    /// their live tails.
    var extensionDrawerExpanded: Bool { !expandedExtensionDrawerPlacements.isEmpty }
    var reviewCommentStashPresentation: ReviewCommentStripChrome.StashPresentation?
    var activeReviewCommentRequest: ReviewCommentSelectionRequest?
    /// Bumped when Settings → Chat → Style changes.
    var chatDisplayRefresh = 0
    /// Bumped when Settings → Chat → Top Bar changes which buttons the bar
    /// shows or their order.
    var topBarRefresh = 0
    /// A folder terminal is being resolved for this chat. The bar disables its
    /// Terminal action meanwhile, so one tap cannot push two screens.
    var isOpeningTerminal = false
    /// The bar title's widest size (`updateTitleMaxWidth`).
    var titleMaxWidth: CGFloat = 320
    /// The empty chat's greeting: this chat's Agent, by name and description,
    /// read when the timeline shows empty and dropped when the first message
    /// lands. Nil for a Pi session and during a read.
    var agentGreeting: ChatAgentGreeting?
    @ObservationIgnored var agentGreetingTask: Task<Void, Never>?
    /// The sign-in programs of the providers this chat's server pays with a plan (an OAuth credential), by
    /// provider id: read when the chat first shows a coded error, so a usage-limit error offers the plan's usage page.
    var providerPlans: [String: ProviderSignInPresentation]?
    @ObservationIgnored var providerPlansLoadFailed = false
    @ObservationIgnored var providerPlansTask: Task<Void, Never>?
}

/// The chat screen. UIKit owns its structure: the timeline
/// (`ChatTimelineController`), the footer leaves, the composer
/// (`ChatComposerOwner`), its bar items, and every presentation. It reads the
/// session, the connection's stores, and its own `ChatScreenModel` in
/// `updateProperties()`; streaming never reaches it, because the timeline
/// observes `TimelineReducer` itself.
///
/// The session is fixed for the controller's lifetime. A host that swaps one
/// session's chat for another's builds a new controller: reusing one kept its
/// runtime, and the new session never connected (blank timeline after a
/// notification tap from another chat).
@MainActor
final class ChatViewController: UIViewController {
    /// A command the composer runs itself instead of sending it as a prompt.
    enum LocalSlashCommand: Equatable {
        case compact(customInstructions: String?)
        case reload, share, reviewComments

        /// Only `/compact` reaches the session's model provider (the model summarizes the
        /// conversation). Reloading resources, sharing a session, and the review-comments
        /// note send nothing to a model, so they need no AI sharing consent.
        var reachesModelProvider: Bool {
            if case .compact = self { return true }
            return false
        }
    }

    let sessionId: String
    let serverIdHint: String?
    let workspaceIdHint: String?
    let routeScope: SessionRouteScope?
    /// Presenter-local values: this chat's server, its API client, and the
    /// navigation it reports to (the chat commit viewer has its own, so its
    /// chat cannot take the app's pending quick-session message).
    ///
    /// A restored chat is built while its server is still connecting, before
    /// the connection has a client: read the connection's current client
    /// rather than keeping the nil the chat was made with.
    let connection: ServerConnection
    private let apiClientOverride: APIClient?
    var apiClient: APIClient? { apiClientOverride ?? connection.apiClient }
    let appNavigation: SceneNavigation

    let sessionManager: ChatSessionManager
    private let sessionRuntimeLease: ChatSessionManagerLease
    let scrollController = ChatScrollController()
    let actionHandler = ChatActionHandler()
    let voiceInputManager: VoiceInputManager
    let composerDraftController: ChatComposerDraftController
    let reviewComments = ChatReviewCommentsController()
    let outlineAvailability = ChatTimelineOutlineAvailability()
    let shareReview = ShareSessionRedactionReview()
    /// This chat's views, their pills by the composer (`followChatViews`).
    let chatViews = ChatViewIndex()
    let model: ChatScreenModel

    let timeline = ChatTimelineController()
    var timelineView: UICollectionView?
    /// The timeline's trailing edge on the safe area; a live resize swaps it
    /// for `timelineHeldWidth` while a divider moves (`PaneLiveResizing`).
    var timelineTrailing: NSLayoutConstraint?
    var timelineHeldWidth: NSLayoutConstraint?
    let composer = ChatComposerOwner()
    /// The strip's pill bands reach past the footer's edges, over the timeline (see
    /// `ExtensionStripPillHitBand`); the composer still wins inside its own bounds.
    let footerStack: UIStackView = ExtensionStripPillHitBandStackView()
    /// The footer's width: the chat's reading column, set on every layout pass.
    var footerWidth: NSLayoutConstraint?
    /// The chat's background fading in under the composer, shown only while
    /// the chat's pane stops short of the window's bottom (a pane above
    /// another): there is no home-indicator strip there, so the transcript
    /// would otherwise peek between the composer and the divider.
    let footerBacking = ChatFooterBackingView()
    /// Behind the bar while a tab covers the chat: the tab begins under the bar, whose glass would show the chat's text.
    let barBacking = UIView()
    /// The one-time "Chat tools are in the menu" hint under the bar, for a chat on the
    /// default bar (`updateTopBarTip`).
    let topBarTip = FeatureEducationTipHostView(
        descriptor: FeatureEducationTips.topBarMoreTools,
        insets: NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12),
        // The message names four tools and a settings path: two lines on a phone.
        fitsMessage: true
    )
    /// Set once the footer rows, title, and jump hint are installed.
    var footerAbove: ChatFooterAboveView?
    var footerBelow: ChatFooterBelowView?
    let canvasAnchor = ComposerCanvasDestinationAnchorController()
    lazy var attachedLeaf = AttachedLeafController(screen: self)
    /// Holds the stack's back gestures while a covering tab shows.
    var tabPopHold = ContentPopHold()
    /// The question that stands before a tab or its page goes with words.
    weak var discardQuestion: UIAlertController?
    /// Whether the panels were tabs at the last update pass; the window's width decides.
    var tabsInUse = false
    /// Whether this chat has read the tabs remembered for its session.
    var didRestoreTabs = false
    /// Modals the chat presents; each is one router presentation slot.
    let modals = ChatModalSlots()
    let barItems = ChatBarItems()
    /// What this chat has made, as its server lists it now (`loadMadeThingsIfNeeded`).
    let madeThings = ChatMadeThings()

    /// The bottom the timeline and footer sit on: the keyboard's top, or the
    /// safe area while a field in another leaf has the keyboard
    /// (`PaneKeyboardFollowing`).
    let contentBottomGuide = UILayoutGuide()
    var bottomFollowsKeyboard: NSLayoutConstraint?
    var bottomAtSafeArea: NSLayoutConstraint?

    /// Whether the timeline and footer follow the keyboard. The pane host
    /// turns it off while a field in another leaf (the Outline's search) has
    /// the keyboard: the keyboard spans the window, and following it lifted
    /// this chat's composer over its timeline beside the panel.
    var followsKeyboard: Bool = true {
        didSet {
            guard followsKeyboard != oldValue else { return }
            bottomFollowsKeyboard?.isActive = followsKeyboard
            bottomAtSafeArea?.isActive = !followsKeyboard
        }
    }

    var timelineTopOverlap: CGFloat = 0
    var footerHeight: CGFloat = 0
    var timelineWidth: CGFloat = 0
    /// Last evaluated visibility of chat view pills while an inline Ask card is open.
    var lastShowsChatViewsWithActiveAsk: Bool?
    var lastTimelineChrome: ChatTimelineChromeKey?
    var observed = ChatObservedValues()
    /// Whether this chat played its opening icon moment.
    var hasPlayedOpenMoment = false
    /// The session status the last moment pass compared against, so a turn ending
    /// and a session needing the person each play one burst.
    var lastStatusKind: SessionStatusKind?
    var sessionEntryTask: Task<Void, Never>?
    var hasAppeared = false
    /// The call center told this chat is on screen; kept because the app root is gone from the
    /// traits once the chat leaves the window, when it must say it left.
    weak var callCenterShowingChat: LiveVoiceCallCenter?
    /// The workspace route held this chat's session when it appeared. Only
    /// such a chat can tell from `SceneNavigation` that it was left; one pushed
    /// straight onto a stack (`pushChat`) never ends an incognito session.
    var isRouteManaged = false
    /// Watches the route for an incognito chat hidden while still in it, so a
    /// later change that drops the session ends it. Cancelled when this chat shows again.
    var incognitoRouteWatch: IncognitoRouteWatch?
    nonisolated(unsafe) var notificationObservers: [NSObjectProtocol] = []
    var cachedReviewCommentRouter: (templates: [UUID], router: ReviewCommentSelectionRouter)?
#if DEBUG
    var hasSeededE2EChatImageAttachment = false
#endif

    init(
        sessionId: String,
        connection: ServerConnection,
        navigation: SceneNavigation,
        apiClient: APIClient? = nil,
        serverIdHint: String? = nil,
        workspaceIdHint: String? = nil,
        routeScope: SessionRouteScope? = nil,
        initialInputText: String = "",
        initialPendingFiles: [PendingFileReference] = [],
        historyPort: (any ChatSessionHistoryPort)? = nil,
        voiceInputManager: VoiceInputManager = .shared
    ) {
        self.sessionId = sessionId
        self.voiceInputManager = voiceInputManager
        self.connection = connection
        self.apiClientOverride = apiClient
        self.appNavigation = navigation
        self.serverIdHint = serverIdHint
        self.workspaceIdHint = workspaceIdHint
        let routeScope = routeScope ?? workspaceIdHint.map(SessionRouteScope.workspace)
        self.routeScope = routeScope
        let manager = ChatSessionManager(
            sessionId: sessionId,
            workspaceIdHint: workspaceIdHint,
            routeScope: routeScope,
            historyPort: historyPort
        )
        sessionManager = manager
        // Busy comes from this session's status before any appearance or stream:
        // bind the store now so the first layout reads it and Observation tracks it.
        manager.bindRuntime(connection: connection, sessionStore: connection.sessionStore)
        sessionRuntimeLease = ChatSessionManagerLease(manager: manager)
        composerDraftController = ChatComposerDraftController(
            initialText: initialInputText,
            initialRepoPointers: initialPendingFiles
        )
        model = ChatScreenModel()
        super.init(nibName: nil, bundle: nil)
        navigationItem.largeTitleDisplayMode = .never
        // A reader opened from this chat sends its staged comments here.
        reviewComments.sendStaged = ReviewCommentStashSendAction(
            title: { String(localized: "Send") },
            perform: { [weak self] sheet in
                // Not `self?.… ?? failure`: optional chaining flattens a sent nil into the failure.
                guard let self else { return Self.stagedCommentsFailedMessage }
                return await self.sendStagedReviewComments(from: sheet)
            }
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Leaving for good, exactly once: a covered chat can be destroyed without
    /// a second disappearance (stack rebuilds, stack↔split, a lock). Inline
    /// video stops here; fullscreen and Picture in Picture hold its player
    /// past the cell, so a closed chat kept playing.
    isolated deinit {
        if let timelineView {
            timeline.dismantle(timelineView)
        }
        // The shared media caches outlive this screen and `NSCache` returns
        // their memory only under a warning, so a closed chat gives back what it
        // decoded here. A reader pushed over the chat keeps it alive, and so
        // keeps its images.
        MarkdownMediaCaches.releaseAfterChatClose()
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        callCenterShowingChat?.chatDisappeared(self)
    }

    // MARK: - Derived state

    var root: AppRootEnvironment? { AppRootEnvironment.near(self) }
    var sessionStore: SessionStore { connection.sessionStore }
    var chatState: ChatSessionState { connection.chatState }
    var audioPlayer: AudioPlayerService { connection.audioPlayer }

    /// The screen the stack shows: this chat, or the shell route around it.
    /// Bar items, pushes, and `finish()` go through it.
    var screen: UIViewController {
        (parent as? ChatRouteViewController) ?? self
    }

    /// Per-session reducer, owned by sessionManager.
    var reducer: TimelineReducer { sessionManager.reducer }

    var session: Session? {
        sessionStore.sessions.first { $0.id == sessionId }
    }

    var assistantIdentityPresentation: AssistantIdentityPresentation {
        AssistantIdentityPresentation.resolve(
            agentId: session?.launch?.agentId,
            agentIcon: session?.launch?.agentIcon
        )
    }

    var timelineWorkspaceId: String? {
        let sessionWorkspaceId = session?.workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let sessionWorkspaceId, !sessionWorkspaceId.isEmpty {
            return sessionWorkspaceId
        }
        let fallback = workspaceIdHint?.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback?.isEmpty == false ? fallback : nil
    }

    var focusedRouteScope: SessionRouteScope? {
        if let timelineWorkspaceId { return .workspace(timelineWorkspaceId) }
        return routeScope
    }

    var resolvedServerId: String? {
        serverIdHint ?? connection.currentServerId ?? sessionStore.activeServerId
    }

    /// This session's Live Voice call. The app owns it (`LiveVoiceCallCenter`), so it keeps
    /// running when this chat goes away and shows again in the next chat on the session.
    var liveVoiceCall: LiveVoiceCallController? {
        guard let resolvedServerId else { return nil }
        return root?.liveVoiceCalls.call(serverId: resolvedServerId, sessionId: sessionId)
    }

    var reviewCommentLocalScopeId: String? { focusedRouteScope?.workspaceId }

    var composerDraftKey: ComposerDraftKey? {
        guard let serverID = connection.currentServerId ?? sessionStore.activeServerId,
              let workspaceID = focusedRouteScope?.composerDraftScopeID else {
            return nil
        }
        return ComposerDraftKey(
            serverID: serverID,
            workspaceID: workspaceID,
            sessionID: sessionId
        )
    }

    /// Unknown session metadata stays memory-only until the session record confirms
    /// that local persistence is allowed. This avoids briefly writing incognito text.
    var composerDraftIsMemoryOnly: Bool {
        Self.composerDraftIsMemoryOnly(
            hasSessionMetadata: session != nil,
            isEphemeral: session?.ephemeral
        )
    }

    static func composerDraftIsMemoryOnly(
        hasSessionMetadata: Bool,
        isEphemeral: Bool?
    ) -> Bool {
        !hasSessionMetadata || isEphemeral == true
    }

    var sessionDisplayName: String {
        session?.displayTitle ?? "Session \(String(sessionId.prefix(8)))"
    }

    /// A stop the user asked for, or the server's own. Busy is not derived here:
    /// `sessionManager.isBusy` owns that rule.
    var isStopping: Bool {
        actionHandler.isStopping || session?.status == .stopping
    }

    var isStopped: Bool {
        session?.status == .stopped
    }

    /// Whether this session resumes, or forks, on its server (`ServerConnection.resumes`): not a
    /// classic one on a server that runs no classic sessions. True until the session loads.
    var resumesHere: Bool {
        session.map(connection.resumes) ?? true
    }

    /// The Agent's chat style on this device when it has one, else Settings →
    /// Chat → Style, at every width.

    /// The defaults saved here are the server's own setting: none on a server without one.
    var canPersistSessionDefaults: Bool {
        connection.offersServerSettings && session?.supportsPersistingDefaults ?? true
    }

    lazy var canvasDestination = ComposerCanvasDestination(sessionId: sessionId) { [weak self] attachment, recognizedText in
        guard let self, connection.uploadsAvailable else { return false }
        let isTaken = Self.deliverCanvasToComposer(
            attachment: attachment,
            recognizedText: recognizedText,
            draftController: composerDraftController
        )
        if isTaken { showMessageField(focused: false) }
        return isTaken
    }

    /// The canvas destination handed to viewers and the chat's anchor: nil on
    /// hosts without uploads, so Annotate cannot stage a
    /// PNG the host would reject.
    var activeCanvasDestination: ComposerCanvasDestination? {
        connection.uploadsAvailable ? canvasDestination : nil
    }
}
