import UIKit

@MainActor
final class ChatTimelineControllerContext {
    var sessionId = ""
    var serverId: String?
    var workspaceId: String?
    /// The sending session's launch snapshot, by session id: read when an agent
    /// message row is built, so the card header can draw the sender's identity.
    var senderLaunch: (@MainActor (String) -> SessionLaunchMetadata?)?
    var readAloudAvailable = false
    var chromeStyle: ChatTimelineChromeStyle = .standard
    var routeScope: SessionRouteScope?
    var onFork: ((String) -> Void)?
    var onOpenCurrentFile: ((String, PaneOpenPlacement) -> Void)?
    var onOpenSession: ((String) -> Void)?
    var onOpenChatReader: ((ChatReaderPayload) -> Void)?
    var onCardAction: ((String, TraceEventPresentation.Action, UIView) -> Void)?
    var onShowEarlier: (() -> Void)?
    var onQuietWorkLineToggle: ((String) -> Void)?
    weak var scrollController: ChatScrollController?
    var reducer: TimelineReducer?
    var toolOutputStore: ToolOutputStore?
    var toolArgsStore: ToolArgsStore?
    var toolSegmentStore: ToolSegmentStore?
    var toolDetailsStore: ToolDetailsStore?
    var sessionContent: SessionContentAccess?
    var iconAssetCache: IconAssetCache?
    var openDestination: ChatTimelineOpenDestination?
    var currentModel: String?
    /// The sign-in program of the plan paying for the session's model (`ChatTimelineConfiguration.usagePlan`).
    /// Set only by `ChatTimelineController.applyUsagePlan`, which redraws the error rows it changes.
    var usagePlan: ProviderSignInPresentation?
    /// Whether the rows were last drawn with a server to read their files from.
    var canReadFiles = true
    var onErrorRowShown: (() -> Void)?
    var extensionSurface: SessionExtensionSurface?
    var extensionHiddenThinkingLabel: String?
    let interactionContext = TimelineInteractionContext()

    func didChangeSessionScope(for configuration: ChatTimelineConfiguration) -> Bool {
        sessionId != configuration.sessionId
            || serverId != configuration.serverId
            || workspaceId != configuration.workspaceId
            || routeScope != configuration.routeScope
    }

    /// What every assistant row shows besides its message: the speaker.
    func didChangeAssistantPresentation(
        for configuration: ChatTimelineConfiguration
    ) -> Bool {
        readAloudAvailable != configuration.readAloudAvailable
    }

    /// Chrome changes row geometry, so cached heights are stale with it.
    func didChangeChromeStyle(for configuration: ChatTimelineConfiguration) -> Bool {
        chromeStyle != configuration.chromeStyle
    }

    func apply(configuration: ChatTimelineConfiguration) {
        sessionId = configuration.sessionId
        serverId = configuration.serverId
        workspaceId = configuration.workspaceId
        senderLaunch = configuration.senderLaunch
        readAloudAvailable = configuration.readAloudAvailable
        chromeStyle = configuration.chromeStyle
        routeScope = configuration.routeScope
        onFork = configuration.onFork
        onOpenCurrentFile = configuration.onOpenCurrentFile
        onOpenSession = configuration.onOpenSession
        onOpenChatReader = configuration.onOpenChatReader
        onCardAction = configuration.onCardAction
        onShowEarlier = configuration.onShowEarlier
        onQuietWorkLineToggle = configuration.onQuietWorkLineToggle
        scrollController = configuration.scrollController
        reducer = configuration.reducer
        toolOutputStore = configuration.toolOutputStore
        toolArgsStore = configuration.toolArgsStore
        toolSegmentStore = configuration.toolSegmentStore
        toolDetailsStore = configuration.toolDetailsStore
        sessionContent = configuration.sessionContent
        iconAssetCache = configuration.iconAssetCache
        openDestination = configuration.openDestination
        currentModel = configuration.currentModel
        onErrorRowShown = configuration.onErrorRowShown
        extensionSurface = configuration.extensionSurface
        extensionHiddenThinkingLabel = configuration.extensionHiddenThinkingLabel
        interactionContext.reviewCommentSelectionRouter = configuration.reviewCommentSelectionRouter
        interactionContext.sessionId = configuration.sessionId
        interactionContext.openChatReader = configuration.onOpenChatReader
    }
}
