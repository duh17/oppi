import Foundation

/// iOS owner of session-scoped content access: attachments, session files,
/// host files, Markdown media/sidecar resources, and tool-output capabilities for
/// assistant and tool rows.
///
/// `ServerConnection` stays authoritative for API-client installation,
/// authentication, and lifecycle. This adapter only reads the *current* client
/// and metadata through narrow capabilities each time an operation starts or
/// resumes, so cached rows can request content before the client or workspace
/// catalog is ready without pinning a stale client, runtime, or worktree.
///
/// Every content fetch (attachments, session files, host files, Markdown media) waits a
/// bounded time for readiness (`readinessAttempts` polls spaced `readinessPoll` apart),
/// honors task cancellation, and then resolves the origin (workspace, session, host, or
/// stored attachment) from the caller's bound source identity plus current metadata.
/// `toolOutputAccess` and `sessionFileReader` do not wait: they resolve synchronously from
/// the current client and return nil when the client or route scope/workspace is missing.
@MainActor
final class SessionContentAccess {
    static let readinessAttempts = 50
    static let defaultReadinessPoll: Duration = .milliseconds(100)

    private let currentAPIClient: @MainActor @Sendable () -> APIClient?
    private let currentServerId: @MainActor () -> String?
    private let allowsSpeech: @MainActor () async -> Bool
    private let speechRequestFailed: @MainActor () -> Void
    private let offersServerPageFolders: @MainActor () -> Bool
    private let sessionStore: SessionStore
    private let workspaceStore: WorkspaceStore
    private let readinessPoll: Duration

    init(
        apiClient: @escaping @MainActor @Sendable () -> APIClient?,
        serverId: @escaping @MainActor () -> String?,
        allowsSpeech: @escaping @MainActor () async -> Bool = { true },
        speechRequestFailed: @escaping @MainActor () -> Void = {},
        offersServerPageFolders: @escaping @MainActor () -> Bool = { true },
        sessionStore: SessionStore,
        workspaceStore: WorkspaceStore,
        readinessPoll: Duration = SessionContentAccess.defaultReadinessPoll
    ) {
        self.currentAPIClient = apiClient
        self.currentServerId = serverId
        self.allowsSpeech = allowsSpeech
        self.speechRequestFailed = speechRequestFailed
        self.offersServerPageFolders = offersServerPageFolders
        self.sessionStore = sessionStore
        self.workspaceStore = workspaceStore
        self.readinessPoll = readinessPoll
    }

    // MARK: - Stored session attachments

    func fetchSessionAttachment(sessionId: String, attachmentId: String) async throws -> Data {
        let apiClient = try await waitForAPIClient()
        return try await apiClient.fetchSessionAttachment(sessionId: sessionId, attachmentId: attachmentId)
    }

    func makeSessionAttachmentMediaSource(
        sessionId: String,
        attachmentId: String,
        contentTypeHint: String?,
        sourceFileExtension: String?
    ) async throws -> AuthenticatedMediaSource {
        let apiClient = try await waitForAPIClient()
        return try await apiClient.makeSessionAttachmentMediaSource(
            sessionId: sessionId,
            attachmentId: attachmentId,
            contentTypeHint: contentTypeHint,
            sourceFileExtension: sourceFileExtension
        )
    }

    /// Same session-bound read capability as tool output; loaded by the shared row loader.
    func inputCardOutputFetch(sessionId: String, routeScope: SessionRouteScope?, output: TraceEventPresentation.Output)
        -> (() async throws -> String)? {
        guard let apiClient = currentAPIClient(), let routeScope else { return nil }
        return {
            let text = try await apiClient.getInputCardOutput(scope: routeScope, sessionId: sessionId, entryId: output.entryId)
            let warning = output.truncated == true
                ? "Output truncated by producer. Earlier output is unavailable.\n\n" : ""
            return warning + (text.isEmpty ? "(no output)" : text)
        }
    }

    /// The connection's route commits, for a row that refetches stored media once the
    /// connection is back.
    var reconnectSignal: ContentReconnectSignal {
        ContentReconnectSignal(currentClient: currentAPIClient)
    }

    // MARK: - Tool output

    /// Tool-output capabilities for `sessionId`, bound to the current API client and the
    /// caller's route scope. Nil when either is missing right now: unlike the operations
    /// above, this does not wait for readiness, so a timeline built before the client
    /// exists simply has no tool-output fetch, sidecar, or copy.
    func toolOutputAccess(
        sessionId: String,
        routeScope: SessionRouteScope?
    ) -> SessionToolOutputAccess? {
        guard let apiClient = currentAPIClient(), let routeScope else { return nil }
        return SessionToolOutputAccess(apiClient: apiClient, scope: routeScope, sessionId: sessionId)
    }

    // MARK: - Read aloud

    /// Reads message text aloud through the server's TTS provider. Nil when no client is
    /// installed right now; whether to offer read aloud at all is the timeline's
    /// `readAloudAvailable` (`capabilities.speech`). A failed request reports back so the
    /// connection reloads capabilities: a backend that went away hides the speaker. The reader
    /// runs only for a tap on the speaker, so it may ask about the voice service first; Not Now
    /// reads as a cancel.
    func speechReader() -> ((_ text: String) async throws -> SpeechAudioStream)? {
        guard let apiClient = currentAPIClient() else { return nil }
        let failed = speechRequestFailed
        let allows = allowsSpeech
        return { text in
            guard await allows() else { throw CancellationError() }
            try Task.checkCancellation()
            do {
                return try await apiClient.speech(text: text)
            } catch is CancellationError {
                throw CancellationError()
            } catch is AISharingRequiredError {
                throw CancellationError()
            } catch {
                failed()
                throw error
            }
        }
    }

    // MARK: - Session files

    /// Session-file reader for user-message image pills, bound to the current API client
    /// and the caller's workspace and session. Nil when either is missing right now: like
    /// `toolOutputAccess`, this does not wait for readiness, so a row built before the
    /// client or workspace exists simply has no reader.
    func sessionFileReader(
        workspaceId: String?,
        sessionId: String
    ) -> ((_ path: String) async throws -> Data)? {
        guard let apiClient = currentAPIClient(), workspaceId != nil else { return nil }
        return { path in
            try await apiClient.getSessionFileData(
                sessionId: sessionId,
                path: path
            )
        }
    }

    func fetchSessionFileData(
        workspaceId: String?,
        sessionId: String,
        path: String
    ) async throws -> Data {
        let context = try await waitForSessionFileContext(
            workspaceId: workspaceId,
            sessionId: sessionId
        )
        return try await context.apiClient.getSessionFileData(
            sessionId: sessionId,
            path: path
        )
    }

    func makeSessionFileMediaSource(
        workspaceId: String?,
        sessionId: String,
        path: String,
        contentTypeHint: String?,
        sourceFileExtension: String?
    ) async throws -> AuthenticatedMediaSource {
        let context = try await waitForSessionFileContext(
            workspaceId: workspaceId,
            sessionId: sessionId
        )
        return try await context.apiClient.makeSessionFileMediaSource(
            sessionId: sessionId,
            path: path,
            contentTypeHint: contentTypeHint,
            sourceFileExtension: sourceFileExtension
        )
    }

    // MARK: - Markdown resources (host / session / workspace origins)

    func makeMarkdownVideoMediaSource(
        embed: MarkdownVideoEmbed,
        workspaceId: String?,
        sessionId: String?,
        worktreeId: String?,
        workspaceRuntime: WorkspaceRuntime? = nil
    ) async throws -> AuthenticatedMediaSource {
        let apiClient = try await waitForAPIClient()
        let scope = resolveMarkdownScope(
            workspaceId: workspaceId,
            sessionId: sessionId,
            worktreeId: worktreeId,
            capturedRuntime: workspaceRuntime
        )
        guard let route = MarkdownVideoMediaSourceRoute.resolve(
            embed: embed,
            workspaceID: workspaceId,
            sessionID: sessionId,
            worktreeID: scope.worktreeId,
            workspaceRuntime: scope.runtime
        ) else {
            throw APIError.server(status: 404, message: "Video source is unavailable")
        }
        let pathExtension = (embed.filePath as NSString).pathExtension
        return try await makeMediaSource(
            route: route,
            apiClient: apiClient,
            contentType: MediaMimeType.videoMimeType(forPathExtension: pathExtension),
            pathExtension: pathExtension
        )
    }

    func makeMarkdownAudioMediaSource(
        embed: MarkdownAudioEmbed,
        workspaceId: String?,
        sessionId: String?,
        worktreeId: String?,
        workspaceRuntime: WorkspaceRuntime? = nil
    ) async throws -> AuthenticatedMediaSource {
        let apiClient = try await waitForAPIClient()
        let scope = resolveMarkdownScope(
            workspaceId: workspaceId,
            sessionId: sessionId,
            worktreeId: worktreeId,
            capturedRuntime: workspaceRuntime
        )
        guard let route = MarkdownVideoMediaSourceRoute.resolve(
            embed: embed,
            workspaceID: workspaceId,
            sessionID: sessionId,
            worktreeID: scope.worktreeId,
            workspaceRuntime: scope.runtime
        ) else {
            throw APIError.server(status: 404, message: "Audio source is unavailable")
        }
        let pathExtension = (embed.filePath as NSString).pathExtension
        return try await makeMediaSource(
            route: route,
            apiClient: apiClient,
            contentType: MediaMimeType.audioMimeType(forPathExtension: pathExtension),
            pathExtension: pathExtension
        )
    }

    func makeMarkdownUSDZFile(
        embed: MarkdownUSDZEmbed,
        workspaceId: String?,
        sessionId: String?,
        worktreeId: String?,
        workspaceRuntime: WorkspaceRuntime? = nil
    ) async throws -> USDZLocalFileStore.Handle {
        let apiClient = try await waitForAPIClient()
        let scope = resolveMarkdownScope(
            workspaceId: workspaceId,
            sessionId: sessionId,
            worktreeId: worktreeId,
            capturedRuntime: workspaceRuntime
        )
        guard let route = MarkdownVideoMediaSourceRoute.resolve(
            embed: embed,
            workspaceID: workspaceId,
            sessionID: sessionId,
            worktreeID: scope.worktreeId,
            workspaceRuntime: scope.runtime
        ) else {
            throw APIError.server(status: 404, message: "USDZ source is unavailable")
        }
        let data = try await route.data(api: apiClient)
        let key = USDZLocalFileStore.cacheKey(
            kind: embed.reference.kind,
            workspaceID: embed.reference.workspaceID ?? workspaceId,
            sessionID: embed.reference.sourceSessionID ?? sessionId,
            worktreeID: scope.worktreeId,
            path: route.path
        )
        return try await USDZLocalFileStore.shared.store(
            key: key,
            pathExtension: (route.path as NSString).pathExtension,
            data: data
        )
    }

    /// An embedded page's file and the folder it loads its own files from, the ones a tap on a
    /// link to it reads (`htmlPageContext`).
    func loadMarkdownPage(
        embed: MarkdownPageEmbed,
        serverID: String?,
        workspaceId: String?,
        sessionId: String,
        worktreeId: String?,
        workspaceRuntime: WorkspaceRuntime? = nil
    ) async throws -> LivePageContent {
        let apiClient = try await waitForAPIClient()
        let scope = resolveMarkdownScope(
            workspaceId: workspaceId,
            sessionId: sessionId,
            worktreeId: worktreeId,
            capturedRuntime: workspaceRuntime
        )
        guard let route = MarkdownVideoMediaSourceRoute.resolve(
            embed: embed,
            workspaceID: workspaceId,
            sessionID: sessionId,
            worktreeID: scope.worktreeId,
            workspaceRuntime: scope.runtime
        ) else {
            throw LivePageError.notFound
        }
        return try await LivePageContent(
            read: { try await route.data(api: apiClient) },
            context: htmlPageContext(for: route.path, serverID: serverID, workspaceID: workspaceId, sessionID: sessionId),
            path: route.path
        )
    }

    func loadTimedTextSidecar(
        mediaPath: String,
        kind: TimedText.MediaKind,
        reference: ResourceReference,
        workspaceId: String?,
        sessionId: String?,
        worktreeId: String?,
        workspaceRuntime: WorkspaceRuntime? = nil
    ) async -> TimedText.LoadResult {
        let apiClient: APIClient
        do {
            apiClient = try await waitForAPIClient()
        } catch {
            return .empty
        }
        let scope = resolveMarkdownScope(
            workspaceId: workspaceId,
            sessionId: sessionId,
            worktreeId: worktreeId,
            capturedRuntime: workspaceRuntime
        )
        return await TimedText.load(
            mediaPath: mediaPath,
            kind: kind,
            fileKind: reference.kind,
            workspaceID: reference.workspaceID ?? workspaceId,
            sessionID: sessionId,
            worktreeID: scope.worktreeId,
            workspaceRuntime: scope.runtime,
            api: apiClient
        )
    }

    func fetchHostFile(
        path: String,
        holding held: FileVersion?,
        workspaceId: String?,
        sessionId: String?,
        worktreeId: String?,
        workspaceRuntime: WorkspaceRuntime? = nil
    ) async throws -> FileRead {
        let apiClient = try await waitForAPIClient()
        let scope = resolveMarkdownScope(
            workspaceId: workspaceId,
            sessionId: sessionId,
            worktreeId: worktreeId,
            capturedRuntime: workspaceRuntime
        )
        guard let route = MarkdownVideoMediaSourceRoute.resolveHostFile(
            path: path,
            workspaceID: workspaceId,
            sessionID: sessionId,
            worktreeID: scope.worktreeId,
            capturedRuntime: workspaceRuntime,
            currentRuntime: scope.currentRuntime
        ) else {
            throw APIError.server(status: 404, message: "Host image is unavailable")
        }
        return try await route.read(api: apiClient, holding: held)
    }

    // MARK: - Markdown resource access (timeline rows)

    /// The source a row's providers are bound to. Captured by value so a provider never
    /// consults whichever session is active when it runs.
    private struct BoundSource: Sendable {
        let workspaceID: String?
        let sessionID: String
        let worktreeId: String?
        let runtime: WorkspaceRuntime?
    }

    /// Builds the ``MarkdownResourceAccess`` an assistant or tool row hands to its Markdown
    /// renderers and, through them, to the full-screen reader.
    ///
    /// `serverID`, `workspaceID`, and `sessionID` are the row's bound source. The rest follows
    /// the split row construction has always used:
    ///
    /// - Captured at construction: the source session's checkout (with a fetch-time lookup only
    ///   when that captured worktree is nil), the source workspace's runtime (a fallback only),
    ///   the client's base URL, and the client that `fetchWorkspaceFile` reads through. Without
    ///   a client the base URL and that provider stay unset, and the timeline builds a fresh
    ///   value once one exists.
    /// - Resolved when a provider runs: the client and the current catalog runtime, with this
    ///   adapter's bounded waits and cancellation. The workspace is never re-derived from the
    ///   session. A row built from cached data can therefore start loading before the client
    ///   exists.
    ///
    /// `includesInlineMedia == false` leaves the video, audio, USDZ, and sidecar providers unset:
    /// expanded tool Markdown renders file reads only.
    func markdownResourceAccess(
        serverID: String?,
        workspaceID: String?,
        sessionID: String,
        audioPlayer: AudioPlayerService?,
        includesInlineMedia: Bool
    ) -> MarkdownResourceAccess {
        let client = currentAPIClient()
        let sourceSession = sessionStore.session(id: sessionID)
        let source = BoundSource(
            workspaceID: workspaceID,
            sessionID: sessionID,
            worktreeId: MarkdownVideoWorkspaceContext.firstCheckout(
                session: sourceSession,
                workspaceId: workspaceID
            ),
            runtime: boundWorkspaceRuntime(workspaceID: workspaceID, serverID: serverID)
        )

        // Missing or foreign source session lists main (nil), matching
        // WorkspaceWikiLinkFileLookupPolicy.
        let readWorkspaceFile: MarkdownResourceAccess.FetchWorkspaceFile? =
            client.map { client in
                { [sourceSession] requestedWorkspaceID, path, held in
                    let sourceSessionResolved = sourceSession?.workspaceId == requestedWorkspaceID
                    return try await WorkspaceMarkdownImageFileLookup.fetch(
                        workspaceID: requestedWorkspaceID,
                        path: path,
                        sourceSessionResolved: sourceSessionResolved,
                        sourceSessionWorktreeID: sourceSessionResolved ? sourceSession?.worktreeId : nil,
                        fetchWorkspaceFile: { @Sendable workspaceID, path, worktreeId in
                            try await client.currentFileRead(
                                .workspace(workspaceId: workspaceID, worktreeId: worktreeId),
                                path: path,
                                holding: held
                            )
                        }
                    )
                }
            }
        let readHostFile: MarkdownResourceAccess.FetchHostFile = { [source] path, held in
            try await self.fetchHostFile(
                path: path,
                holding: held,
                workspaceId: source.workspaceID,
                sessionId: source.sessionID,
                worktreeId: source.worktreeId,
                workspaceRuntime: source.runtime
            )
        }
        // A `datasource:` path reads the session's server, a sandbox session's too: sources
        // are the server's, never a workspace's files.
        let readSource: MarkdownResourceAccess.FetchSource = { path, defaults, held in
            try await self.waitForAPIClient().sourceRead(path, defaults: defaults, holding: held)
        }
        let identity = MarkdownResourceAccess.Identity(
            serverID: serverID,
            workspaceID: workspaceID,
            worktreeId: source.worktreeId,
            sessionID: sessionID,
            serverBaseURL: client?.baseURL,
            hostMount: boundWorkspaceHostMount(workspaceID: workspaceID, serverID: serverID)
        )
        guard includesInlineMedia else {
            return MarkdownResourceAccess(
                identity: identity,
                fetchWorkspaceFile: readWorkspaceFile,
                fetchHostFile: readHostFile,
                fetchSource: readSource,
                audioPlayer: audioPlayer
            )
        }
        return MarkdownResourceAccess(
            identity: identity,
            fetchWorkspaceFile: readWorkspaceFile,
            fetchHostFile: readHostFile,
            fetchSource: readSource,
            makeSourceTrack: { path, defaults in
                try await self.waitForAPIClient().makeSourceTrackMediaSource(path, defaults: defaults)
            },
            makeMarkdownVideoSource: { [source] embed in
                try await self.makeMarkdownVideoMediaSource(
                    embed: embed,
                    workspaceId: source.workspaceID,
                    sessionId: source.sessionID,
                    worktreeId: source.worktreeId,
                    workspaceRuntime: source.runtime
                )
            },
            makeMarkdownAudioSource: { [source] embed in
                try await self.makeMarkdownAudioMediaSource(
                    embed: embed,
                    workspaceId: source.workspaceID,
                    sessionId: source.sessionID,
                    worktreeId: source.worktreeId,
                    workspaceRuntime: source.runtime
                )
            },
            makeMarkdownUSDZFile: { [source] embed in
                try await self.makeMarkdownUSDZFile(
                    embed: embed,
                    workspaceId: source.workspaceID,
                    sessionId: source.sessionID,
                    worktreeId: source.worktreeId,
                    workspaceRuntime: source.runtime
                )
            },
            loadMarkdownPage: { [source, serverID] embed in
                try await self.loadMarkdownPage(
                    embed: embed,
                    serverID: serverID,
                    workspaceId: source.workspaceID,
                    sessionId: source.sessionID,
                    worktreeId: source.worktreeId,
                    workspaceRuntime: source.runtime
                )
            },
            makeTimedTextSidecar: { [source] mediaPath, kind, reference in
                await self.loadTimedTextSidecar(
                    mediaPath: mediaPath,
                    kind: kind,
                    reference: reference,
                    workspaceId: source.workspaceID,
                    sessionId: source.sessionID,
                    worktreeId: source.worktreeId,
                    workspaceRuntime: source.runtime
                )
            },
            audioPlayer: audioPlayer
        )
    }

    // MARK: - Views of MCP servers' tools

    /// How chat `sessionID` reaches its views; nil while its server gives none (`capability`).
    func mcpAppAccess(_ capability: McpAppsCapability?, serverID: String?, sessionID: String) -> McpAppAccess? {
        guard let serverID, let client = currentAPIClient(), let capability = capability?.known else { return nil }
        return McpAppAccess(
            serverID: serverID, sessionID: sessionID, ownHost: client.baseURL.host(), viewStateBytes: capability.viewState?.maxBytes,
            open: { try await self.waitForAPIClient().openMcpApp(sessionId: sessionID, app: $0) },
            send: { try await self.waitForAPIClient().sendMcpApp(sessionId: sessionID, app: $0, request: $1) }
        )
    }

    // MARK: - HTML page context (tool rows)

    /// Builds the `oppi-view://` page context for an HTML file named by a tool
    /// row (write, edit, read, or HTML output with a file path), matching what
    /// a chat link to that file gets: its folder on the session's host, read
    /// through the session's server only when it advertises
    /// `capabilities.htmlPageFolders`. Nil when `filePath` is empty, names a
    /// broad/unconfined folder, no server is available, or the host serves no
    /// page folder reads itself (`capabilities.surfaces.serverPageFolders` is
    /// false); the page then opens entry-only.
    func htmlPageContext(
        for filePath: String,
        serverID: String?,
        workspaceID: String?,
        sessionID: String
    ) -> SandboxWebPageContext? {
        let trimmed = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !offersServerPageFolders(), serverID != nil { return nil }

        let runtime = boundWorkspaceRuntime(workspaceID: workspaceID, serverID: serverID)
        let hostMount = boundWorkspaceHostMount(workspaceID: workspaceID, serverID: serverID)
        let origin = SessionTouchedFileOrigin(
            sessionId: sessionID,
            workspaceRuntime: runtime,
            hostMount: hostMount
        )
        let access = FileViewerFileAccess(
            source: .sessionTouched(origin),
            serverId: serverID,
            workspaceId: workspaceID ?? "",
            worktreeId: nil,
            sessionId: sessionID,
            workspaceRuntime: runtime
        )
        return access.makeHTMLPageContext(
            sourcePath: trimmed,
            api: currentAPIClient()
        )
    }

    /// The runtime of the row's own workspace, looked up in the row's own server partition
    /// (or the flat catalog when the row has no server). A fetch-time lookup of the current
    /// catalog wins over this snapshot; the snapshot only covers a catalog that no longer
    /// lists the workspace.
    private func boundWorkspaceRuntime(workspaceID: String?, serverID: String?) -> WorkspaceRuntime? {
        guard let workspaceID else { return nil }
        if let serverID {
            return workspaceStore.workspacesByServer[serverID]?
                .first(where: { $0.id == workspaceID })?.runtime
        }
        return workspaceStore.workspaces.first(where: { $0.id == workspaceID })?.runtime
    }

    /// The folder the row's own workspace is mounted at, looked up the same way as
    /// ``boundWorkspaceRuntime(workspaceID:serverID:)``. A row's document may be spelled
    /// absolutely, and this is what keeps its relative links reading from the root.
    private func boundWorkspaceHostMount(workspaceID: String?, serverID: String?) -> String? {
        guard let workspaceID else { return nil }
        if let serverID {
            return workspaceStore.workspacesByServer[serverID]?
                .first(where: { $0.id == workspaceID })?.hostMount
        }
        return workspaceStore.workspaces.first(where: { $0.id == workspaceID })?.hostMount
    }

    // MARK: - Routing helpers

    /// Runtime/worktree metadata is read after the client is ready: cache-first
    /// rows may hold a nil runtime snapshot, and the current catalog wins.
    private func resolveMarkdownScope(
        workspaceId: String?,
        sessionId: String?,
        worktreeId: String?,
        capturedRuntime: WorkspaceRuntime?
    ) -> (currentRuntime: WorkspaceRuntime?, runtime: WorkspaceRuntime?, worktreeId: String?) {
        let currentRuntime = MarkdownVideoWorkspaceContext.runtime(
            workspaceId: workspaceId,
            serverId: currentServerId(),
            workspacesByServer: workspaceStore.workspacesByServer,
            workspaces: workspaceStore.workspaces
        )
        let session = sessionId.flatMap { sessionStore.session(id: $0) }
        let resolvedWorktree = worktreeId ?? MarkdownVideoWorkspaceContext.firstCheckout(
            session: session,
            workspaceId: workspaceId
        )
        return (
            currentRuntime,
            MarkdownVideoWorkspaceContext.resolvedRuntime(
                captured: capturedRuntime,
                current: currentRuntime
            ),
            resolvedWorktree
        )
    }

    private func makeMediaSource(
        route: MarkdownVideoMediaSourceRoute,
        apiClient: APIClient,
        contentType: String?,
        pathExtension: String
    ) async throws -> AuthenticatedMediaSource {
        switch route {
        case .host(let path):
            return try await apiClient.makeHostFileMediaSource(
                path: path,
                contentTypeHint: contentType,
                sourceFileExtension: pathExtension
            )
        case .session(_, let sessionID, let path):
            return try await apiClient.makeSessionFileMediaSource(
                sessionId: sessionID,
                path: path,
                contentTypeHint: contentType,
                sourceFileExtension: pathExtension
            )
        case .workspace(let workspaceID, let path, let worktreeID):
            return try await apiClient.makeWorkspaceMediaSource(
                workspaceId: workspaceID,
                path: path,
                worktreeId: worktreeID,
                contentTypeHint: contentType,
                sourceFileExtension: pathExtension
            )
        }
    }

    // MARK: - Readiness

    private func waitForAPIClient() async throws -> APIClient {
        for _ in 0..<Self.readinessAttempts {
            if let apiClient = currentAPIClient() {
                return apiClient
            }
            try Task.checkCancellation()
            try await Task.sleep(for: readinessPoll)
        }

        throw APIError.server(status: 503, message: "Server client is not ready")
    }

    private func waitForSessionFileContext(
        workspaceId: String?,
        sessionId: String
    ) async throws -> (apiClient: APIClient, workspaceId: String) {
        for _ in 0..<Self.readinessAttempts {
            let resolvedWorkspaceId = Self.normalizedWorkspaceId(workspaceId)
                ?? Self.normalizedWorkspaceId(sessionStore.workspaceId(for: sessionId))
            if let apiClient = currentAPIClient(), let resolvedWorkspaceId {
                return (apiClient, resolvedWorkspaceId)
            }
            try Task.checkCancellation()
            try await Task.sleep(for: readinessPoll)
        }

        throw APIError.server(status: 503, message: "Session file client is not ready")
    }

    private static func normalizedWorkspaceId(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }
}

// MARK: - Reconnect signal

/// A content row's view of route commits. Every committed route installs a new API
/// client on `ServerConnection` (an observable property), so "the connection is back"
/// is a client other than the one an attempt started with. Waiting observes that
/// property; it never polls.
@MainActor
struct ContentReconnectSignal {
    /// The route an attempt started on. Weak, so a torn-down client that is freed
    /// (and whose address a new client may reuse) still reads as gone.
    struct Mark {
        fileprivate weak var client: APIClient?
    }

    fileprivate let currentClient: @MainActor @Sendable () -> APIClient?

    func mark() -> Mark {
        Mark(client: currentClient())
    }

    /// Returns once a client other than `mark`'s is installed, or when the task is cancelled.
    func waitForRoute(after mark: Mark) async {
        for await committed in Observations({ isRoute(after: mark) }) where committed { return }
    }

    private func isRoute(after mark: Mark) -> Bool {
        guard let client = currentClient() else { return false }
        return client !== mark.client
    }
}

// MARK: - Route policy

enum MarkdownVideoWorkspaceContext {
    /// Cache-first rows may snapshot a nil runtime before the catalog arrives.
    /// Fetch-time lookup always prefers the current store value.
    static func resolvedRuntime(
        captured: WorkspaceRuntime?,
        current: WorkspaceRuntime?
    ) -> WorkspaceRuntime? {
        current ?? captured
    }

    static func runtime(
        workspaceId: String?,
        serverId: String?,
        workspacesByServer: [String: [Workspace]],
        workspaces: [Workspace]
    ) -> WorkspaceRuntime? {
        guard let workspaceId, !workspaceId.isEmpty else { return nil }
        if let serverId,
           let match = workspacesByServer[serverId]?.first(where: { $0.id == workspaceId }) {
            return match.runtime
        }
        return workspaces.first(where: { $0.id == workspaceId })?.runtime
    }

    static func firstCheckout(session: Session?, workspaceId: String?) -> String? {
        let sourceSessionResolved = session?.workspaceId == workspaceId
        return WorkspaceWikiLinkFileLookupPolicy.firstCheckout(
            sourceSessionResolved: sourceSessionResolved,
            sourceSessionWorktreeID: sourceSessionResolved ? session?.worktreeId : nil
        )
    }
}

enum MarkdownVideoMediaSourceRoute: Equatable {
    case host(path: String)
    case session(workspaceID: String, sessionID: String, path: String)
    case workspace(workspaceID: String, path: String, worktreeID: String?)

    var path: String {
        switch self {
        case .host(let path), .session(_, _, let path), .workspace(_, let path, _):
            return path
        }
    }

    /// This route's file through its current-file read (`APIClient.currentFileRead`).
    func read(api: APIClient, holding held: FileVersion?) async throws -> FileRead {
        try await api.currentFileRead(origin, path: path, holding: held)
    }

    /// This route's bytes, for a reader that keeps no copy.
    func data(api: APIClient) async throws -> Data {
        try await api.currentFileData(origin, path: path)
    }

    private var origin: APIClient.CurrentFileOrigin {
        switch self {
        case .host: .host
        case .session(_, let sessionID, _): .session(sessionId: sessionID)
        case .workspace(let workspaceID, _, let worktreeID): .workspace(workspaceId: workspaceID, worktreeId: worktreeID)
        }
    }

    static func resolve(
        embed: MarkdownVideoEmbed,
        workspaceID: String?,
        sessionID: String?,
        worktreeID: String?,
        workspaceRuntime: WorkspaceRuntime? = nil
    ) -> Self? {
        resolve(
            filePath: embed.filePath,
            kind: embed.reference.kind,
            referenceWorkspaceID: embed.reference.workspaceID,
            workspaceID: workspaceID,
            sessionID: sessionID,
            worktreeID: worktreeID,
            workspaceRuntime: workspaceRuntime
        )
    }

    static func resolve(
        embed: MarkdownAudioEmbed,
        workspaceID: String?,
        sessionID: String?,
        worktreeID: String?,
        workspaceRuntime: WorkspaceRuntime? = nil
    ) -> Self? {
        resolve(
            filePath: embed.filePath,
            kind: embed.reference.kind,
            referenceWorkspaceID: embed.reference.workspaceID,
            workspaceID: workspaceID,
            sessionID: sessionID,
            worktreeID: worktreeID,
            workspaceRuntime: workspaceRuntime
        )
    }

    static func resolve(
        embed: MarkdownUSDZEmbed,
        workspaceID: String?,
        sessionID: String?,
        worktreeID: String?,
        workspaceRuntime: WorkspaceRuntime? = nil
    ) -> Self? {
        resolve(
            filePath: embed.filePath,
            kind: embed.reference.kind,
            referenceWorkspaceID: embed.reference.workspaceID,
            workspaceID: workspaceID,
            sessionID: sessionID,
            worktreeID: worktreeID,
            workspaceRuntime: workspaceRuntime
        )
    }

    static func resolve(
        embed: MarkdownPageEmbed,
        workspaceID: String?,
        sessionID: String?,
        worktreeID: String?,
        workspaceRuntime: WorkspaceRuntime? = nil
    ) -> Self? {
        resolve(
            filePath: embed.filePath,
            kind: embed.reference.kind,
            referenceWorkspaceID: embed.reference.workspaceID,
            workspaceID: workspaceID,
            sessionID: sessionID,
            worktreeID: worktreeID,
            workspaceRuntime: workspaceRuntime
        )
    }

    static func resolve(
        filePath: String,
        kind: ResourceReferenceKind,
        referenceWorkspaceID: String?,
        workspaceID: String?,
        sessionID: String?,
        worktreeID: String?,
        workspaceRuntime: WorkspaceRuntime? = nil
    ) -> Self? {
        let path = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        switch kind {
        case .hostFile:
            if workspaceRuntime == .sandbox {
                let workspace = workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines)
                let session = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let workspace, !workspace.isEmpty,
                   let session, !session.isEmpty {
                    return .session(workspaceID: workspace, sessionID: session, path: path)
                }
                if let workspace, !workspace.isEmpty {
                    // Guest POSIX paths are not owner-host files. Prefer the
                    // workspace origin over the host origin.
                    return .workspace(
                        workspaceID: workspace,
                        path: path,
                        worktreeID: worktreeID
                    )
                }
                return nil
            }
            return .host(path: path)
        case .workspaceFile:
            let workspace = (referenceWorkspaceID ?? workspaceID)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let workspace, !workspace.isEmpty else { return nil }
            if let session = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !session.isEmpty {
                return .session(workspaceID: workspace, sessionID: session, path: path)
            }
            return .workspace(
                workspaceID: workspace,
                path: path,
                worktreeID: worktreeID
            )
        }
    }

    /// Absolute / `~/` / `file://` markdown images use the same host-file
    /// route as AV. Unknown catalog runtime is treated as owner-host read;
    /// only a known sandbox workspace remaps away from the host origin.
    static func resolveHostFile(
        path: String,
        workspaceID: String?,
        sessionID: String?,
        worktreeID: String?,
        capturedRuntime: WorkspaceRuntime?,
        currentRuntime: WorkspaceRuntime?
    ) -> Self? {
        resolve(
            filePath: path,
            kind: .hostFile,
            referenceWorkspaceID: workspaceID,
            workspaceID: workspaceID,
            sessionID: sessionID,
            worktreeID: worktreeID,
            workspaceRuntime: MarkdownVideoWorkspaceContext.resolvedRuntime(
                captured: capturedRuntime,
                current: currentRuntime
            )
        )
    }
}
