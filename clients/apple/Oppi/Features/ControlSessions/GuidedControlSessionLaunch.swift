import Foundation

@MainActor
enum GuidedControlSessionInitialPrompt {
    struct PreparedPrompt: Equatable {
        let message: String
        /// The staged comments, sent beside the message for the server to render.
        let context: [PromptContextItem]
        let sentComments: [ReviewComment]
    }

    static func make(
        domain: ControlSessionDomain,
        intent: ControlSessionIntent,
        targetId: String?,
        targetName: String?,
        targetPath: String?,
        workspaceId: String?,
        workspaceName: String?,
        hasPlaces: Bool,
        userRequest: String,
        comments: ChatReviewCommentsController?
    ) -> PreparedPrompt {
        let context = comments?.contextItems(pathFormatting: pathFormatting(domain)) ?? []
        return PreparedPrompt(
            message: EditWithSession.prompt(
                domain: domain,
                intent: intent,
                targetId: targetId,
                targetName: targetName,
                targetPath: targetPath,
                workspaceId: workspaceId,
                workspaceName: workspaceName,
                hasComments: !context.isEmpty,
                hasPlaces: hasPlaces,
                request: userRequest
            ),
            context: context,
            sentComments: comments?.stagedComments ?? []
        )
    }

    /// Skill and extension sessions edit host files at their exact paths.
    static func pathFormatting(_ domain: ControlSessionDomain) -> ReviewCommentPathFormatting {
        domain == .skills || domain == .extensions ? .verbatim : .normalizedDisplay
    }
}

@MainActor
struct GuidedControlSessionAtomicLaunch {
    let request: EditWithSession.Request
    let sourceDraftText: String
    let initialPrompt: GuidedControlSessionInitialPrompt.PreparedPrompt

    static func make(
        domain: ControlSessionDomain,
        intent: ControlSessionIntent,
        targetId: String?,
        targetName: String?,
        targetPath: String?,
        workspaceId: String?,
        workspaceName: String?,
        hasPlaces: Bool,
        sessionWorkspaceId: String,
        sourceDraftText: String,
        cleanRequest: String,
        sessionName: String,
        model: String?,
        thinking: ThinkingLevel,
        requestId: String,
        comments: ChatReviewCommentsController?
    ) -> Self {
        let initialPrompt = GuidedControlSessionInitialPrompt.make(
            domain: domain,
            intent: intent,
            targetId: targetId,
            targetName: targetName,
            targetPath: targetPath,
            workspaceId: workspaceId,
            workspaceName: workspaceName,
            hasPlaces: hasPlaces,
            userRequest: cleanRequest,
            comments: comments
        )
        return Self(
            request: EditWithSession.Request(
                workspaceId: sessionWorkspaceId,
                name: sessionName,
                model: model,
                thinking: thinking,
                text: initialPrompt.message,
                context: initialPrompt.context,
                key: requestId
            ),
            sourceDraftText: sourceDraftText,
            initialPrompt: initialPrompt
        )
    }

    func unchangedSentCommentIds(in currentComments: [ReviewComment]) -> [String] {
        initialPrompt.sentComments.compactMap { sentComment in
            currentComments.first(where: { $0.id == sentComment.id }) == sentComment
                ? sentComment.id
                : nil
        }
    }

    func shouldClearDraft(currentText: String) -> Bool {
        currentText == sourceDraftText
    }
}

@MainActor
enum GuidedControlSessionLaunchCoordinator {
    struct Completion {
        let session: Session
        let sessionTarget: WorkspaceSessionNavTarget
        let sentCommentIdsToDispose: [String]
        let shouldClearDraft: Bool
        let hasUnsentContentAfterDisposal: Bool
    }

    enum LaunchError: LocalizedError, Equatable {
        case serverUnavailable

        var errorDescription: String? {
            switch self {
            case .serverUnavailable: "Could not open the new Oppi session"
            }
        }
    }

    /// Starts the frozen launch, then works out what the composer keeps: comments are
    /// disposed of only when unchanged since they were sent, and the draft only when it is
    /// still the text that went out. The draft and the comments are read once the start answered:
    /// what the person changed meanwhile stays.
    static func prepare(
        launch: GuidedControlSessionAtomicLaunch,
        serverId: String?,
        fallbackServerId: String?,
        currentDraftText: @autoclosure () -> String,
        currentComments: @autoclosure () -> [ReviewComment],
        start: (EditWithSession.Request) async throws -> Session
    ) async throws -> Completion {
        guard let resolvedServerId = serverId ?? fallbackServerId else {
            throw LaunchError.serverUnavailable
        }
        let session = try await start(launch.request)
        let currentDraftText = currentDraftText()
        let currentComments = currentComments()
        let sentCommentIdsToDispose = launch.unchangedSentCommentIds(in: currentComments)
        let sentCommentIdSet = Set(sentCommentIdsToDispose)
        let shouldClearDraft = launch.shouldClearDraft(currentText: currentDraftText)
        let hasRemainingComments = currentComments.contains { !sentCommentIdSet.contains($0.id) }
        return Completion(
            session: session,
            sessionTarget: WorkspaceSessionNavTarget(
                serverId: resolvedServerId,
                sessionId: session.id,
                workspaceId: launch.request.workspaceId
            ),
            sentCommentIdsToDispose: sentCommentIdsToDispose,
            shouldClearDraft: shouldClearDraft,
            hasUnsentContentAfterDisposal: (!shouldClearDraft && !currentDraftText.isEmpty) || hasRemainingComments
        )
    }
}

enum GuidedControlSessionComposerReviewComments {
    struct Presentation: Equatable {
        let pendingCount: Int
        let showsPill: Bool
        let title: String?
        let pillCountText: String?
    }

    static func presentation(stagedCount: Int) -> Presentation {
        let showsPill = ReviewCommentStripChrome.shouldShowPill(
            stagedCount: stagedCount,
            isDraftingComment: false
        )
        return Presentation(
            pendingCount: stagedCount,
            showsPill: showsPill,
            title: showsPill ? ReviewCommentStripChrome.stashTitle(count: stagedCount) : nil,
            pillCountText: showsPill ? ReviewCommentStripChrome.pillCountText(count: stagedCount) : nil
        )
    }
}
