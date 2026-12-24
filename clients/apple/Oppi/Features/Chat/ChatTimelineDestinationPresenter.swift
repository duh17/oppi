import UIKit

/// Chat composition's builder and presenter for destinations the timeline requests.
///
/// The timeline raises a typed `ChatTimelineDestinationRequest`; this type picks the screen
/// and its presentation. The router hosts it with the app root services. The chat's own
/// server connection is presenter-local: its scoped stores override the active server's.
@MainActor
struct ChatTimelineDestinationPresenter {
    let connection: ServerConnection

    func open(_ request: ChatTimelineDestinationRequest) {
        switch request.destination {
        case .commitDetail(let sha):
            presentCommitDetail(sha: sha, request: request)
        case .workspaceFile(let pill):
            presentWorkspaceFile(for: pill, request: request)
        }
    }

    /// The commit viewer at the root of its router navigation controller; a
    /// chat started from it pushes onto the same stack.
    private func presentCommitDetail(sha: String, request: ChatTimelineDestinationRequest) {
        let viewer = Self.commitViewer(
            workspaceId: request.workspaceId,
            sha: sha,
            sessionId: request.sessionId,
            reviewCommentSelectionScope: request.reviewCommentSelectionScope,
            connection: connection
        )
        Router.present(
            viewer,
            presentation: .largeViewer(over: request.sourceView).inNavigation(),
            from: request.presenter
        )
    }

    /// The viewer runs its own chat stack inside the modal. A `ChatViewController`
    /// pushed there must not take the app's pending quick-session message (it
    /// would send it into this session) or change the app's split state
    /// underneath, so it gets a navigation of its own.
    static func commitViewer(
        workspaceId: String,
        sha: String,
        sessionId: String? = nil,
        reviewCommentSelectionScope: ReviewCommentSelectionScope?,
        connection: ServerConnection
    ) -> CommitDetailViewController {
        let viewer = CommitDetailViewController(
            configuration: .init(
                workspaceId: workspaceId,
                sha: sha,
                gitSessionId: connection.gitSession(sessionId),
                reviewCommentSelectionScope: reviewCommentSelectionScope,
                closeAccessibilityIdentifier: "chat.commit-detail.dismiss"
            ),
            connection: connection,
            apiClient: connection.apiClient,
            navigation: SceneNavigation()
        )
        viewer.onClose = { [weak viewer] in
            guard let viewer else { return }
            Router.finish(viewer)
        }
        return viewer
    }

    /// The file viewer at the root of a router navigation controller; its
    /// Back closes the modal.
    private func presentWorkspaceFile(for pill: UserMessagePathPill, request: ChatTimelineDestinationRequest) {
        guard connection.apiClient != nil else { return }
        var configuration = fileContent(for: pill, source: request.panelTarget)
        configuration.reviewCommentSelectionScope = request.reviewCommentSelectionScope
        let viewer = FileViewerViewController(configuration: configuration, services: .init(connection: connection))
        Router.present(
            viewer,
            presentation: .largeViewer(over: request.sourceView).inNavigation(),
            from: request.presenter
        )
    }

    /// The destination as the root of the chat's attached leaf, beside the
    /// chat instead of over it (regular width). `onClose` closes the panel;
    /// `pushChat` is where a session started from a commit opens.
    func panelScreen(
        for target: ChatTimelinePanelTarget,
        navigation: SceneNavigation,
        pushChat: @escaping (ChatViewController) -> Void,
        onClose: @escaping () -> Void
    ) -> UIViewController {
        switch target.destination {
        case .commitDetail(let sha):
            let viewer = CommitDetailViewController(
                configuration: .init(
                    workspaceId: target.workspaceId,
                    sha: sha,
                    gitSessionId: connection.gitSession(target.sessionId),
                    reviewCommentSelectionScope: target.reviewCommentSelectionScope,
                    closeAccessibilityIdentifier: "chat.commit-detail.dismiss"
                ),
                connection: connection,
                apiClient: connection.apiClient,
                navigation: navigation,
                hostedInPanel: true,
                pushChat: pushChat
            )
            viewer.onClose = onClose
            return viewer
        case .workspaceFile(let pill):
            var configuration = fileContent(for: pill, source: target)
            configuration.reviewCommentSelectionScope = target.reviewCommentSelectionScope
            configuration.isPaneRoot = true
            let viewer = FileViewerViewController(configuration: configuration, services: .init(connection: connection))
            viewer.onBackNavigation = onClose
            return viewer
        }
    }

    /// A file pill as a pane's content, read from the same origin and
    /// checkout its viewer reads (`fileContent`); nil for a commit.
    func paneContent(for request: ChatTimelineDestinationRequest) -> PaneOpenContent? {
        guard case .workspaceFile(let pill) = request.destination,
              let serverId = request.serverId ?? connection.currentServerId else { return nil }
        let file = fileContent(for: pill, source: request.panelTarget)
        let target: WorkspaceLinkedFileNavTarget = switch file.source {
        case .hostFile:
            .hostFile(serverId: serverId, workspaceId: file.workspaceId, path: file.filePath, fileName: file.fileName,
                      sourceSessionId: request.sessionId)
        case .sessionFile(let sessionId):
            .sessionFile(serverId: serverId, workspaceId: file.workspaceId, sessionId: sessionId, path: file.filePath,
                         fileName: file.fileName, sourceSessionId: request.sessionId)
        default:
            .workspaceFile(serverId: serverId, workspaceId: file.workspaceId, worktreeId: file.worktreeId,
                           path: file.filePath, fileName: file.fileName, sourceSessionId: request.sessionId)
        }
        return PaneOpenContent(file: target)
    }

    /// Upload pills open the session-origin copy the server materialized in
    /// the session's checkout. Review and repo pills open the workspace file in
    /// the session's checkout, so Edit writes where the agent works.
    func fileContent(
        for pill: UserMessagePathPill,
        source target: ChatTimelinePanelTarget
    ) -> FileViewerViewController.Configuration {
        let source: FileBrowserContentSource
        if MarkdownWikiLinkRewriter.resolvedHostPath(pill.path) != nil {
            source = .hostFile
        } else if pill.kind == .uploadedFile || connection.hasPlaces {
            source = .sessionFile(sessionId: target.sessionId)
        } else {
            source = .workspaceFile
        }
        let session = connection.sessionStore.session(id: target.sessionId)
        let sessionWorktreeId = session?.workspaceId == target.workspaceId ? session?.worktreeId : nil
        return FileViewerViewController.Configuration(
            workspaceId: target.workspaceId,
            worktreeId: source == .workspaceFile ? sessionWorktreeId : nil,
            serverId: target.serverId,
            filePath: pill.path,
            fileName: pill.label,
            source: source,
            sessionId: target.sessionId
        )
    }
}
