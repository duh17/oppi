import Foundation

extension APIClient {
    /// File bytes as Git stores them at `revision` (`HEAD`, a commit, or either
    /// with `^` for its parent), for the file a diff cannot show as text.
    /// `pageRoot` makes it an HTML page's read of that checkout folder;
    /// `selectedSessionId` names the chat whose folder it is (`ServerConnection.gitSession`).
    func gitBlobURL(
        workspaceId: String,
        revision: String,
        path: String,
        worktreeId: String? = nil,
        selectedSessionId: String? = nil,
        pageRoot: String? = nil
    ) throws -> URL {
        try makeURL(
            pathSegments: ["workspaces", workspaceId, "git", "blob"],
            queryItems: [
                URLQueryItem(name: "rev", value: revision),
                URLQueryItem(name: "path", value: path),
            ] + (pageRoot.map { [URLQueryItem(name: "pageRoot", value: $0)] } ?? [])
                + workspaceWorktreeQueryItems(worktreeId) + Self.selectedSessionItems(selectedSessionId)
        )
    }

    func getGitBlob(
        workspaceId: String,
        revision: String,
        path: String,
        worktreeId: String? = nil,
        selectedSessionId: String? = nil,
        pageRoot: String? = nil
    ) async throws -> Data {
        try await get(url: gitBlobURL(
            workspaceId: workspaceId, revision: revision, path: path, worktreeId: worktreeId,
            selectedSessionId: selectedSessionId, pageRoot: pageRoot
        ))
    }

    /// A bearer-authenticated, range-capable source for AVPlayer. The server
    /// describes no media length for a blob, so there is no media-info URL.
    func makeGitBlobMediaSource(
        workspaceId: String,
        revision: String,
        path: String,
        worktreeId: String? = nil,
        selectedSessionId: String? = nil,
        contentTypeHint: String?,
        sourceFileExtension: String?
    ) throws -> AuthenticatedMediaSource {
        AuthenticatedMediaSource(
            url: try gitBlobURL(
                workspaceId: workspaceId, revision: revision, path: path, worktreeId: worktreeId,
                selectedSessionId: selectedSessionId
            ),
            authorizationProvider: mediaAuthorizationProvider(),
            tlsCertFingerprint: tlsCertFingerprint,
            tlsServerName: environment.tlsServerName,
            contentTypeHint: contentTypeHint,
            sourceFileExtension: sourceFileExtension,
            session: pinnedSession
        )
    }
}
