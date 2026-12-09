import Foundation

/// Tool-output transport for one session, bound at construction.
///
/// `SessionContentAccess.toolOutputAccess(sessionId:routeScope:)` builds it from the
/// connection's current API client and the source's route scope, so timeline code never
/// touches a client or scope. It exists only when both were available at that moment;
/// otherwise the timeline has no fetch, sidecar, or copy capability, and no readiness
/// wait is started. Session identity is fixed here. The tool call is named per operation.
///
/// This value only builds requests. *When* to fetch, retry, cancel, or discard a stale
/// result stays with `ExpandedToolOutputLoader`; stored output stays in `ToolOutputStore`.
struct SessionToolOutputAccess: Sendable {
    let sessionId: String
    private let apiClient: APIClient
    private let scope: SessionRouteScope

    init(apiClient: APIClient, scope: SessionRouteScope, sessionId: String) {
        self.apiClient = apiClient
        self.scope = scope
        self.sessionId = sessionId
    }

    /// Expansion fetch: an advertised sidecar's first window (preview-only when large),
    /// or the non-empty stored output for other tools.
    func fetchForExpand(availability: ToolOutputAvailability?, toolCallId: String) async throws -> ExpandedToolOutputFetch.Result {
        try await ExpandedToolOutputFetch.fetchForExpand(
            availability: availability,
            apiClient: apiClient,
            scope: scope,
            sessionId: sessionId,
            toolCallId: toolCallId
        )
    }

    /// Windowed reads of the full sidecar, used by the full-screen terminal reader.
    func sidecarSource(toolCallId: String) -> ToolOutputSidecarWindowSource {
        ToolOutputSidecarWindowSource(
            loadFirst: { [apiClient, scope, sessionId] in
                try await apiClient.openFullToolOutputSidecar(
                    scope: scope,
                    sessionId: sessionId,
                    toolCallId: toolCallId
                )
            },
            loadNext: { [apiClient, scope, sessionId] startByte in
                try await apiClient.getFullToolOutputSidecarWindow(
                    scope: scope,
                    sessionId: sessionId,
                    toolCallId: toolCallId,
                    startByte: startByte
                )
            },
            loadRawRange: { [apiClient, scope, sessionId] range in
                if range.lowerBound == 0,
                   try await apiClient.headFullToolOutput(scope: scope, sessionId: sessionId, toolCallId: toolCallId) == 0 {
                    return TerminalOutputRange(data: Data(), start: 0, end: 0, totalBytes: 0)
                }
                do {
                    return try await apiClient.getTerminalOutputRange(
                        scope: scope, sessionId: sessionId, toolCallId: toolCallId, range: range)
                } catch let APIError.server(status, _) where status == 404 {
                    return nil
                }
            }
        )
    }

    /// Complete-output fetch for copy: the sidecar's file when the producer advertises one,
    /// otherwise the stored result while `store` holds only a preview of it (a trace page or
    /// conversation stream preview). Nil when the row already holds all there is.
    /// A complete output already held by `store` wins; a stored preview does not, so copy
    /// never yields a truncated clipboard.
    @MainActor
    func completeOutputFetch(
        availability: ToolOutputAvailability?,
        toolCallId: String,
        store: ToolOutputStore?
    ) -> (() async throws -> String?)? {
        let sidecar = availability?.hasSidecar == true
        guard sidecar || store?.hasPreviewOnlyOutput(for: toolCallId) == true else { return nil }
        return { [apiClient, scope, sessionId] in
            if let store, store.hasCompleteOutput(for: toolCallId) {
                let text = store.fullOutput(for: toolCallId)
                return text.isEmpty ? nil : text
            }
            guard sidecar else {
                return try await apiClient.getNonEmptyToolOutput(
                    scope: scope,
                    sessionId: sessionId,
                    toolCallId: toolCallId
                )
            }
            return try await ExpandedToolOutputFetch.fetchForCopy(
                apiClient: apiClient,
                scope: scope,
                sessionId: sessionId,
                toolCallId: toolCallId
            )
        }
    }
}
