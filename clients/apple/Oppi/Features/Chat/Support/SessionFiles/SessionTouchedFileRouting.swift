import Foundation

/// Chooses the host origin vs the session origin for a session-touched file.
///
/// Sandbox workspaces always use the session origin. Guest paths like
/// `/workspace/<slug>/…` are absolute POSIX strings, so treating them as
/// host paths would send a host-origin read and 404.
enum SessionTouchedFileLoadRoute: Equatable {
    case hostFile(path: String)
    case sessionRaw(path: String)

    var requestPath: String {
        switch self {
        case let .hostFile(path), let .sessionRaw(path):
            return path
        }
    }

    static func resolve(
        path: String,
        workspaceRuntime: WorkspaceRuntime?,
        hostMount: String?
    ) -> Self {
        if workspaceRuntime == .sandbox {
            return .sessionRaw(path: path)
        }
        if MarkdownWikiLinkRewriter.resolvedHostPath(path) != nil {
            return .hostFile(path: path)
        }
        return .sessionRaw(path: path.workspaceRelativePath(hostMount: hostMount) ?? path)
    }

    static func navigationTitle(
        path: String,
        fileName: String,
        workspaceRuntime: WorkspaceRuntime?
    ) -> String {
        if workspaceRuntime == .sandbox {
            return fileName
        }
        if MarkdownWikiLinkRewriter.resolvedHostPath(path) != nil {
            return path
        }
        return fileName
    }
}

/// Session-origin markdown readers keep guest/worktree children on the session origin.
///
/// Sandbox and unknown runtime stay on the session origin even when wiki classification
/// labels an absolute guest path `hostFile`. Do not infer host ownership from a
/// leading `/` or missing workspace metadata. Confirmed host-workspace `/Users`
/// and `~/` links use the host origin.
enum SessionOriginLinkedFileRouting {
    static func routesThroughSessionRaw(
        kind: ResourceReferenceKind,
        workspaceRuntime: WorkspaceRuntime?,
        routesFileReferencesThroughSession: Bool
    ) -> Bool {
        guard routesFileReferencesThroughSession else { return false }
        if workspaceRuntime == .host {
            return kind != .hostFile
        }
        return true
    }
}

/// Reader content for a session-touched file.
///
/// The route-resolving providers come from `SessionTouchedFileOrigin`; this only
/// binds them to the source session as one ``MarkdownResourceAccess``.
enum SessionFileFullScreenContentBuilder {
    static func content(
        text: String,
        filePath: String,
        workspaceID: String?,
        serverBaseURL: URL?,
        /// The workspace's mount, when the caller knows it: a file spelled absolutely
        /// inside it still reads from the workspace root.
        hostMount: String? = nil,
        readSessionFile: ((_ path: String, _ held: FileVersion?) async throws -> FileRead)?,
        readSource: MarkdownResourceAccess.FetchSource? = nil,
        makeSourceTrack: MarkdownResourceAccess.MakeSourceTrack? = nil,
        makeMarkdownVideoSource: MarkdownVideoMediaSourceProvider? = nil,
        makeMarkdownAudioSource: MarkdownAudioMediaSourceProvider? = nil,
        makeMarkdownUSDZFile: MarkdownUSDZFileProvider? = nil,
        loadMarkdownPage: LivePageProvider? = nil,
        makeTimedTextSidecar: TimedTextSidecarProvider? = nil,
        audioPlayer: AudioPlayerService? = nil,
        sessionID: String
    ) -> FullScreenCodeContent {
        .fromText(
            text,
            filePath: filePath,
            resourceAccess: MarkdownResourceAccess(
                identity: MarkdownResourceAccess.Identity(
                    workspaceID: workspaceID,
                    sessionID: sessionID,
                    serverBaseURL: serverBaseURL,
                    hostMount: hostMount
                ),
                fetchWorkspaceFile: readSessionFile.map { read in
                    { _, path, held in try await read(path, held) }
                },
                fetchHostFile: readSessionFile,
                fetchSource: readSource,
                makeSourceTrack: makeSourceTrack,
                makeMarkdownVideoSource: makeMarkdownVideoSource,
                makeMarkdownAudioSource: makeMarkdownAudioSource,
                makeMarkdownUSDZFile: makeMarkdownUSDZFile,
                loadMarkdownPage: loadMarkdownPage,
                makeTimedTextSidecar: makeTimedTextSidecar,
                audioPlayer: audioPlayer
            )
        )
    }
}

/// The workspace file a session path names, for the editor's identity.
///
/// A session path is the session's own spelling: a guest path in a sandbox, an
/// absolute path on a host mount, a relative path the session resolved, or a path
/// outside the workspace entirely. Only one that names a workspace file has an
/// edit identity, and it names it the way `/files/current?origin=workspace` does,
/// so a reader showing a copy has a pencil that edits the live file.
enum WorkspaceFileEditPath {
    /// A path the session reported (its tool calls, the Git panel's This session).
    ///
    /// A worktree session (`worktreeId` set) resolves only its own relative
    /// paths: an absolute path names a directory outside the checkout it would
    /// be mapped onto, so mapping it against the workspace mount would edit a
    /// different file. Its absolute paths therefore have no identity here.
    static func reportedPath(
        _ path: String,
        runtime: WorkspaceRuntime?,
        hostMount: String?,
        worktreeId: String? = nil
    ) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
        let isAbsolutePath = trimmed.hasPrefix("/") || trimmed.hasPrefix("~")
        if worktreeId?.isEmpty == false, isAbsolutePath { return nil }
        // A sandbox session reads guest paths (`/workspace/<slug>/…`), which the
        // workspace origin accepts as they are; a relative path there is
        // already workspace-relative.
        if runtime == .sandbox {
            if trimmed.hasPrefix("/workspace/") { return trimmed }
            return isAbsolutePath ? nil : trimmed
        }
        // A host path resolves only inside the mount; one outside the workspace
        // is the host's file and has no workspace identity.
        return trimmed.workspaceRelativePath(hostMount: hostMount)
    }
}

/// Where a session-touched file and the files its Markdown references are
/// read: the host for confirmed host paths, else the session's copy.
struct SessionTouchedFileOrigin: Equatable {
    let sessionId: String
    let workspaceRuntime: WorkspaceRuntime?
    let hostMount: String?

    func route(_ path: String) -> SessionTouchedFileLoadRoute {
        SessionTouchedFileLoadRoute.resolve(path: path, workspaceRuntime: workspaceRuntime, hostMount: hostMount)
    }

    func read(api: APIClient, path: String, holding held: FileVersion? = nil) async throws -> FileRead {
        let (origin, requestPath) = currentFile(path)
        return try await api.currentFileRead(origin, path: requestPath, holding: held)
    }

    /// The file's bytes, for a reader that keeps no copy.
    func data(api: APIClient, path: String) async throws -> Data {
        let (origin, requestPath) = currentFile(path)
        return try await api.currentFileData(origin, path: requestPath)
    }

    private func currentFile(_ path: String) -> (APIClient.CurrentFileOrigin, String) {
        switch route(path) {
        case .hostFile(let hostPath): (.host, hostPath)
        case .sessionRaw(let rawPath): (.session(sessionId: sessionId), rawPath)
        }
    }

    func mediaSource(
        api: APIClient,
        path: String,
        contentTypeHint: String?
    ) async throws -> AuthenticatedMediaSource {
        let route = route(path)
        let pathExtension = (route.requestPath as NSString).pathExtension
        switch route {
        case .hostFile(let hostPath):
            return try await api.makeHostFileMediaSource(
                path: hostPath,
                contentTypeHint: contentTypeHint,
                sourceFileExtension: pathExtension
            )
        case .sessionRaw(let rawPath):
            return try await api.makeSessionFileMediaSource(
                sessionId: sessionId,
                path: rawPath,
                contentTypeHint: contentTypeHint,
                sourceFileExtension: pathExtension
            )
        }
    }

    func loadTimedText(
        api: APIClient,
        workspaceId: String,
        mediaPath: String,
        kind: TimedText.MediaKind
    ) async -> TimedText.LoadResult {
        let mediaRoute: MarkdownVideoMediaSourceRoute = switch route(mediaPath) {
        case .hostFile:
            .host(path: mediaPath)
        case .sessionRaw(let rawPath):
            .session(workspaceID: workspaceId, sessionID: sessionId, path: rawPath)
        }
        return await TimedText.load(
            mediaPath: mediaRoute.path,
            kind: kind,
            locale: .current,
            access: TimedText.access(for: mediaRoute, api: api)
        )
    }

    /// Reader content whose images, media, 3D scenes, and captions resolve
    /// the way the file itself was read.
    func fullScreenContent(
        text: String,
        filePath: String,
        workspaceId: String,
        api: APIClient,
        audioPlayer: AudioPlayerService?
    ) -> FullScreenCodeContent {
        let origin = self
        return SessionFileFullScreenContentBuilder.content(
            text: text,
            filePath: filePath,
            workspaceID: workspaceId,
            serverBaseURL: api.baseURL,
            hostMount: hostMount,
            readSessionFile: { path, held in try await origin.read(api: api, path: path, holding: held) },
            readSource: { path, defaults, held in try await api.sourceRead(path, defaults: defaults, holding: held) },
            makeSourceTrack: { path, defaults in try await api.makeSourceTrackMediaSource(path, defaults: defaults) },
            makeMarkdownVideoSource: { embed in
                try await origin.mediaSource(
                    api: api,
                    path: embed.filePath,
                    contentTypeHint: MediaMimeType.videoMimeType(forPathExtension: (embed.filePath as NSString).pathExtension)
                )
            },
            makeMarkdownAudioSource: { embed in
                try await origin.mediaSource(
                    api: api,
                    path: embed.filePath,
                    contentTypeHint: MediaMimeType.audioMimeType(forPathExtension: (embed.filePath as NSString).pathExtension)
                )
            },
            makeMarkdownUSDZFile: { embed in
                let data = try await origin.data(api: api, path: embed.filePath)
                let key = USDZLocalFileStore.cacheKey(
                    kind: embed.reference.kind,
                    workspaceID: embed.reference.workspaceID ?? workspaceId,
                    sessionID: embed.reference.sourceSessionID ?? origin.sessionId,
                    worktreeID: nil,
                    path: embed.filePath
                )
                return try await USDZLocalFileStore.shared.store(
                    key: key,
                    pathExtension: (embed.filePath as NSString).pathExtension,
                    data: data
                )
            },
            loadMarkdownPage: { embed in
                let access = FileViewerFileAccess(
                    source: .sessionTouched(origin),
                    serverId: nil,
                    workspaceId: workspaceId,
                    worktreeId: nil,
                    sessionId: origin.sessionId,
                    workspaceRuntime: origin.workspaceRuntime
                )
                return try await LivePageContent(
                    read: { try await origin.data(api: api, path: embed.filePath) },
                    context: access.makeHTMLPageContext(sourcePath: embed.filePath, api: api),
                    path: embed.filePath
                )
            },
            makeTimedTextSidecar: { mediaPath, kind, _ in
                await origin.loadTimedText(api: api, workspaceId: workspaceId, mediaPath: mediaPath, kind: kind)
            },
            audioPlayer: audioPlayer,
            sessionID: sessionId
        )
    }
}
