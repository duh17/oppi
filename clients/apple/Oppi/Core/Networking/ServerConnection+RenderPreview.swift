import Foundation

// One server as `RenderPreviewController` talks to it: whether it offers render preview, its
// app-event stream for the `render_provider` frame, the device's three routes, and the reads a
// drawn document makes.
extension ServerConnection: RenderPreviewServer {
    var offersRenderPreview: Bool { serverCapabilities?.renderPreview?.version ?? 0 >= 1 }

    func sendRenderProviderFrame(_ frame: RenderProviderFrame) async -> Bool {
        guard appEventStreamTransportState == .connected,
              let text = try? String(decoding: JSONEncoder().encode(frame), as: UTF8.self) else { return false }
        return await appEventStreamCoordinator.send(text)
    }

    func fetchRenderRequest(id: String) async throws -> RenderPreviewRequest {
        try await renderPreviewClient().renderPreviewRequest(id: id)
    }

    func postRenderState(id: String, _ state: RenderPreviewStatePost) async throws {
        try await renderPreviewClient().postRenderPreviewState(id: id, state)
    }

    func putRenderPage(id: String, n: Int, png: Data) async throws {
        try await renderPreviewClient().putRenderPreviewPage(id: id, n: n, png: png)
    }

    /// The reads of a requested document, as the file reader of that file builds them: in its
    /// workspace when the server placed it in one (relative paths read the workspace's files),
    /// else on the host, and through the calling session's own files when a session asked.
    func renderResourceAccess(
        caller: RenderPreviewRequest.Caller,
        document: RenderPreviewRequest.Subject.Document
    ) -> MarkdownResourceAccess {
        guard let apiClient else { return .empty }
        let workspaceId = document.workspaceId
        let runtime = workspaceId.flatMap { id in workspaceStore.workspaces.first { $0.id == id }?.runtime }
        return FileViewerFileAccess(
            source: workspaceId == nil ? .hostFile : .workspaceFile,
            serverId: currentServerId,
            workspaceId: workspaceId ?? "",
            worktreeId: nil,
            sessionId: caller.sessionId,
            workspaceRuntime: runtime
        ).markdownResourceAccess(api: apiClient, audioPlayer: nil)
    }

    private func renderPreviewClient() throws -> APIClient {
        guard let apiClient else { throw APIError.invalidResponse }
        return apiClient
    }
}
