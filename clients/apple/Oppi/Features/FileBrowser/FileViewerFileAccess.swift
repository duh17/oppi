import Foundation

/// How one file viewer reads its file and the files a Markdown reader
/// references: the file's origin (workspace checkout, session copy, or host)
/// and the identity that routes relative resources.
@MainActor
struct FileViewerFileAccess {
    let source: FileBrowserContentSource
    let serverId: String?
    let workspaceId: String
    let worktreeId: String?
    let sessionId: String?
    let workspaceRuntime: WorkspaceRuntime?
    /// Reads the file as Git stores it at this revision (a commit, its parent,
    /// or HEAD) in the workspace checkout, not the working tree.
    var revision: String? = nil
    /// The folder the workspace is mounted at on the server's computer, where that is known.
    var hostMount: String? = nil

    /// The file at `path` through this viewer's origin, for a reader that keeps no copy.
    func browseFile(api: APIClient, path: String) async throws -> Data {
        if let revision {
            return try await api.getGitBlob(
                workspaceId: workspaceId, revision: revision, path: path, worktreeId: worktreeId,
                selectedSessionId: revisionSessionId
            )
        }
        if case .sessionTouched(let origin) = source { return try await origin.data(api: api, path: path) }
        return try await api.currentFileData(currentFileOrigin, path: path)
    }

    /// The file at `path` through this viewer's origin, with its version. A
    /// revision's blob has no version (`HEAD` moves), so nothing caches it.
    func read(api: APIClient, path: String, holding held: FileVersion? = nil) async throws -> FileRead {
        if revision != nil { return .modified(try await browseFile(api: api, path: path), version: nil) }
        if case .sessionTouched(let origin) = source { return try await origin.read(api: api, path: path, holding: held) }
        return try await api.currentFileRead(currentFileOrigin, path: path, holding: held)
    }

    /// The session whose folder holds the revision, where the file is that session's own.
    private var revisionSessionId: String? {
        if case .sessionFile(let sessionId) = source { sessionId } else { nil }
    }

    /// The current-file origin of every source but a touched file, which routes per path.
    private var currentFileOrigin: APIClient.CurrentFileOrigin {
        switch source {
        case .hostFile, .sessionTouched: .host
        case .sessionFile(let sessionId): .session(sessionId: sessionId)
        case .workspaceFile: .workspace(workspaceId: workspaceId, worktreeId: worktreeId)
        case .item(let id, let rev, _): .item(id: id, rev: rev)
        }
    }

    func mediaSource(
        api: APIClient,
        path: String,
        contentTypeHint: String?,
        sourceFileExtension: String?
    ) async throws -> AuthenticatedMediaSource {
        if let revision {
            return try await api.makeGitBlobMediaSource(
                workspaceId: workspaceId,
                revision: revision,
                path: path,
                worktreeId: worktreeId,
                selectedSessionId: revisionSessionId,
                contentTypeHint: contentTypeHint,
                sourceFileExtension: sourceFileExtension
            )
        }
        switch source {
        case .hostFile:
            return try await api.makeHostFileMediaSource(
                path: path,
                contentTypeHint: contentTypeHint,
                sourceFileExtension: sourceFileExtension
            )
        case .sessionFile(let sessionId):
            return try await api.makeSessionFileMediaSource(
                sessionId: sessionId,
                path: path,
                contentTypeHint: contentTypeHint,
                sourceFileExtension: sourceFileExtension
            )
        case .sessionTouched(let origin):
            return try await origin.mediaSource(api: api, path: path, contentTypeHint: contentTypeHint)
        case .item:
            return try await api.makeCurrentFileMediaSource(
                currentFileOrigin, path: path, contentTypeHint: contentTypeHint, sourceFileExtension: sourceFileExtension
            )
        case .workspaceFile:
            return try await api.makeWorkspaceMediaSource(
                workspaceId: workspaceId,
                path: path,
                worktreeId: worktreeId,
                contentTypeHint: contentTypeHint,
                sourceFileExtension: sourceFileExtension
            )
        }
    }

    /// The file at `path` as Share downloads it: the raw-file or blob read
    /// the players range over, written whole to a temporary file. `size` is
    /// the folder listing's, when there is one.
    ///
    /// `api` is read again before every attempt, so a download that dropped
    /// when the server's route changed (Wi-Fi to the tailnet, a new Tailscale
    /// proxy) resumes through the client the connection installed for the
    /// new route. While there is none the attempt counts as an interruption.
    func remoteFileShare(
        api: @escaping @MainActor () -> APIClient?,
        path: String,
        fileName: String,
        size: Int?
    ) -> RemoteFileShare {
        let access = self
        return RemoteFileShare(fileName: fileName, expectedBytes: size.map(Int64.init)) { destination, onProgress in
            let download = ResumableFileDownload { @MainActor in
                guard let api = api() else { throw URLError(.cannotConnectToHost) }
                let source = try await access.mediaSource(
                    api: api,
                    path: path,
                    contentTypeHint: nil,
                    sourceFileExtension: (path as NSString).pathExtension
                )
                // The API session gives a resource 30 seconds; a large file needs
                // longer. A slower transfer times out into a resume, not a failure.
                let configuration = api.sessionConfiguration
                configuration.timeoutIntervalForResource = 3_600
                return source.downloadEndpoint(configuration: configuration)
            }
            try await download.run(to: destination, onProgress: onProgress)
        }
    }

    func loadTimedText(
        api: APIClient,
        path: String,
        kind: TimedText.MediaKind
    ) async -> TimedText.LoadResult {
        // Captions sit beside a working-tree file, not in a revision or an item.
        if revision != nil || source.isItem { return .empty }
        if case .sessionTouched(let origin) = source {
            return await origin.loadTimedText(api: api, workspaceId: workspaceId, mediaPath: path, kind: kind)
        }
        let route: MarkdownVideoMediaSourceRoute = switch source {
        case .hostFile, .sessionTouched:
            .host(path: path)
        case .sessionFile(let sessionId):
            .session(workspaceID: workspaceId, sessionID: sessionId, path: path)
        case .workspaceFile, .item:
            .workspace(workspaceID: workspaceId, path: path, worktreeID: worktreeId)
        }
        return await TimedText.load(
            mediaPath: path,
            kind: kind,
            locale: .current,
            access: TimedText.access(for: route, api: api)
        )
    }

    /// Reader content with this file's origin, so relative images, media, 3D
    /// scenes, HTML sibling assets, and captions resolve where the file lives.
    /// `sourcePath` is the resolved host path when the server reported one;
    /// `pagePath`, the path as this origin names it, is the folder an HTML
    /// page's files are read from (a workspace origin takes no host path).
    func fullScreenContent(
        text: String,
        sourcePath: String,
        pagePath: String? = nil,
        api: APIClient?,
        audioPlayer: AudioPlayerService?
    ) -> FullScreenCodeContent {
        let base: FullScreenCodeContent
        var sourcePath = sourcePath
        if case .item(_, _, let path?) = source { sourcePath = path }
        if let api {
            if case .sessionTouched(let origin) = source {
                base = origin.fullScreenContent(
                    text: text,
                    filePath: sourcePath,
                    workspaceId: workspaceId,
                    api: api,
                    audioPlayer: audioPlayer
                )
            } else {
                base = .fromText(text, filePath: sourcePath, resourceAccess: markdownResourceAccess(
                    api: api, audioPlayer: audioPlayer, openedAt: source == .hostFile ? pagePath : nil
                ))
            }
        } else {
            base = .fromText(text, filePath: sourcePath)
        }

        if case .html(let content, let filePath, nil) = base,
           let pageContext = makeHTMLPageContext(
               sourcePath: pagePath ?? sourcePath,
               api: api
           ) {
            return .html(content: content, filePath: filePath, pageContext: pageContext)
        }
        return base
    }

    /// Builds the `oppi-view://` page context for an HTML file, using a `ServerFolderPageSource`
    /// scoped to the page's own folder for a workspace, revision, session, host or
    /// session-touched file read through the server. Nil when there is no server
    /// to read from or the path names no folder the page may read; the page then
    /// loads alone. A server that does not hold reads to the folder gets none
    /// (`pageFolderRead`).
    func makeHTMLPageContext(
        sourcePath: String,
        api: APIClient?
    ) -> SandboxWebPageContext? {
        let (directory, fileName) = SandboxWebPathConfinement.splitDirectoryAndFileName(for: sourcePath)
        guard !fileName.isEmpty else { return nil }

        // Read sibling assets through the server's file API, under the page's folder only.
        guard let api else { return nil }
        let offered: @Sendable () async -> Bool = { await api.readsHTMLPageFolders }
        let pageSource: ServerFolderPageSource?
        if let revision {
            let wsID = workspaceId
            let wtID = worktreeId
            let sessionID = revisionSessionId
            pageSource = ServerFolderPageSource(baseDirectory: directory, fetchBytes: Self.pageFolderRead(offered: offered) { path, pageRoot in
                try await api.getGitBlob(
                    workspaceId: wsID, revision: revision, path: path, worktreeId: wtID,
                    selectedSessionId: sessionID, pageRoot: pageRoot
                )
            })
        } else {
            switch source {
            case .item:
                return nil
            case .hostFile:
                pageSource = ServerFolderPageSource(absoluteFolder: directory, fetchBytes: Self.pageFolderRead(offered: offered) { path, pageRoot in
                    try await api.currentFileData(.host, path: path, pageRoot: pageRoot)
                })
            case .sessionTouched(let origin):
                // The folder routes as the page does: a host path on the host, else the session's copy.
                let route = origin.route(sourcePath)
                let (folder, _) = SandboxWebPathConfinement.splitDirectoryAndFileName(for: route.requestPath)
                let fileOrigin: APIClient.CurrentFileOrigin = switch route {
                case .hostFile: .host
                case .sessionRaw: .session(sessionId: origin.sessionId)
                }
                let fetch = Self.pageFolderRead(offered: offered) { path, pageRoot in
                    try await api.currentFileData(fileOrigin, path: path, pageRoot: pageRoot)
                }
                pageSource = ServerFolderPageSource(absoluteFolder: folder, fetchBytes: fetch)
                    ?? ServerFolderPageSource(baseDirectory: folder, fetchBytes: fetch)
            case .workspaceFile:
                let origin = currentFileOrigin
                pageSource = ServerFolderPageSource(baseDirectory: directory, fetchBytes: Self.pageFolderRead(offered: offered) { path, pageRoot in
                    try await api.currentFileData(origin, path: path, pageRoot: pageRoot)
                })
            case .sessionFile(let sessionId):
                // A session file (including a completed `write` tool row) may name a
                // workspace-relative path, a sandbox guest path, or a host absolute/home path.
                let origin = APIClient.CurrentFileOrigin.session(sessionId: sessionId)
                let fetch = Self.pageFolderRead(offered: offered) { path, pageRoot in
                    try await api.currentFileData(origin, path: path, pageRoot: pageRoot)
                }
                pageSource = ServerFolderPageSource(absoluteFolder: directory, fetchBytes: fetch)
                    ?? ServerFolderPageSource(baseDirectory: directory, fetchBytes: fetch)
            }
        }
        guard let pageSource else { return nil }
        return SandboxWebPageContext(pageSource: pageSource, entryRelativePath: fileName)
    }

    /// A page folder's server read, made only when the server holds page reads to
    /// the folder (`offered`, `capabilities.htmlPageFolders`): elsewhere no request
    /// goes out and every file but the page is not found, so the page loads alone.
    /// The read asks the server to leave credential files out
    /// (`APIClient.excludesCredentialFiles`): a page's script is not the owner.
    nonisolated static func pageFolderRead(
        offered: @escaping @Sendable () async -> Bool,
        _ read: @escaping ServerFolderPageSource.FetchBytes
    ) -> ServerFolderPageSource.FetchBytes {
        { path, pageRoot in
            guard await offered() else { throw PageSourceError.notFound }
            return try await APIClient.$excludesCredentialFiles.withValue(true) { try await read(path, pageRoot) }
        }
    }

    /// The reads a Markdown document from this origin makes: its data, images, media, 3D
    /// scenes, and captions, resolved where the file lives. A touched file routes per path
    /// through its own origin (`fullScreenContent`). `openedAt`: the path a host file was opened by, which may be a link
    /// to where it really is.
    func markdownResourceAccess(
        api: APIClient, audioPlayer: AudioPlayerService?, openedAt: String? = nil
    ) -> MarkdownResourceAccess {
        // An item without a path has nothing beside it: its links and images name no file of this server's.
        if case .item(_, _, nil) = source { return .empty }
        let access = self
        return MarkdownResourceAccess(
            identity: MarkdownResourceAccess.Identity(
                serverID: serverId,
                workspaceID: workspaceId,
                worktreeId: worktreeId,
                sessionID: sessionId,
                workspaceRuntime: workspaceRuntime,
                serverBaseURL: api.baseURL,
                hostMount: hostMount,
                openedFolder: openedAt.map { ($0 as NSString).deletingLastPathComponent },
                routesFileReferencesThroughSession: source.routesFileReferencesThroughSession
            ),
            fetchWorkspaceFile: { wsID, filePath, held in
                // The working tree, also beside a revision's blob.
                var current = access
                current.revision = nil
                if case .workspaceFile = access.source, !wsID.isEmpty {
                    return try await api.currentFileRead(
                        .workspace(workspaceId: wsID, worktreeId: access.worktreeId),
                        path: filePath,
                        holding: held
                    )
                }
                return try await current.read(api: api, path: filePath, holding: held)
            },
            fetchSessionFile: { _, sourceSessionID, path, held in
                try await api.currentFileRead(.session(sessionId: sourceSessionID), path: path, holding: held)
            },
            fetchHostFile: { path, held in
                if case .sessionFile = access.source {
                    return try await access.read(api: api, path: path, holding: held)
                }
                let route = MarkdownVideoMediaSourceRoute.resolve(
                    filePath: path,
                    kind: .hostFile,
                    referenceWorkspaceID: access.workspaceId,
                    workspaceID: access.workspaceId,
                    sessionID: access.sessionId,
                    worktreeID: access.worktreeId,
                    workspaceRuntime: access.workspaceRuntime
                )
                guard let route else { throw CocoaError(.fileNoSuchFile) }
                return try await access.served(route, by: api).read(api: api, holding: held)
            },
            // A `datasource:` path reads this file's server, whatever folder the file is in.
            fetchSource: { path, defaults, held in
                try await api.sourceRead(path, defaults: defaults, holding: held)
            },
            makeSourceTrack: { path, defaults in
                try await api.makeSourceTrackMediaSource(path, defaults: defaults)
            },
            makeMarkdownVideoSource: { embed in
                try await access.markdownMediaSource(
                    api: api, path: embed.filePath, reference: embed.reference,
                    mimeType: MediaMimeType.videoMimeType(forPathExtension:)
                )
            },
            makeMarkdownAudioSource: { embed in
                try await access.markdownMediaSource(
                    api: api, path: embed.filePath, reference: embed.reference,
                    mimeType: MediaMimeType.audioMimeType(forPathExtension:)
                )
            },
            makeMarkdownUSDZFile: { embed in
                try await access.markdownUSDZFile(api: api, embed: embed)
            },
            loadMarkdownPage: { embed in
                try await access.markdownPage(api: api, embed: embed)
            },
            makeTimedTextSidecar: { mediaPath, kind, reference in
                if case .sessionFile = access.source {
                    return await access.loadTimedText(api: api, path: mediaPath, kind: kind)
                }
                return await TimedText.load(
                    mediaPath: mediaPath,
                    kind: kind,
                    fileKind: reference.kind,
                    workspaceID: reference.workspaceID ?? access.workspaceId,
                    sessionID: access.sessionId,
                    worktreeID: access.worktreeId,
                    workspaceRuntime: access.workspaceRuntime,
                    api: api
                )
            },
            audioPlayer: audioPlayer
        )
    }

    private func markdownPage(api: APIClient, embed: MarkdownPageEmbed) async throws -> LivePageContent {
        let path = embed.filePath
        // The page's folder is read as the page is: from the host for a path outside this file's origin.
        func reading(_ source: FileBrowserContentSource) -> Self {
            Self(
                source: source, serverId: serverId, workspaceId: workspaceId, worktreeId: worktreeId,
                sessionId: sessionId, workspaceRuntime: workspaceRuntime
            )
        }
        if case .sessionFile = source {
            let access = reading(source)
            return try await LivePageContent(
                read: { try await access.browseFile(api: api, path: path) },
                context: access.makeHTMLPageContext(sourcePath: path, api: api),
                path: path
            )
        }
        guard let written = MarkdownVideoMediaSourceRoute.resolve(
            embed: embed,
            workspaceID: workspaceId,
            sessionID: sessionId,
            worktreeID: worktreeId,
            workspaceRuntime: workspaceRuntime
        ) else { throw LivePageError.notFound }
        let route = await served(written, by: api)
        let origin: FileBrowserContentSource = switch route {
        case .host: .hostFile
        case .session(_, let sessionID, _): .sessionFile(sessionId: sessionID)
        case .workspace: .workspaceFile
        }
        return try await LivePageContent(
            read: { try await route.data(api: api) },
            context: reading(origin).makeHTMLPageContext(sourcePath: route.path, api: api),
            path: route.path
        )
    }

    /// `route` as `api`'s server serves it: one without computer-wide files finds a full path itself, for the workspace.
    private func served(_ route: MarkdownVideoMediaSourceRoute, by api: APIClient) async -> MarkdownVideoMediaSourceRoute {
        guard case .host(let path) = route, !workspaceId.isEmpty, await !api.readsHostFiles else { return route }
        return .workspace(workspaceID: workspaceId, path: path, worktreeID: nil)
    }

    private func markdownUSDZFile(
        api: APIClient,
        embed: MarkdownUSDZEmbed
    ) async throws -> USDZLocalFileStore.Handle {
        let path = embed.filePath
        let data: Data
        if case .sessionFile = source {
            data = try await browseFile(api: api, path: path)
        } else {
            guard let route = MarkdownVideoMediaSourceRoute.resolve(
                embed: embed,
                workspaceID: workspaceId,
                sessionID: sessionId,
                worktreeID: worktreeId,
                workspaceRuntime: workspaceRuntime
            ) else {
                throw CocoaError(.fileNoSuchFile)
            }
            data = try await served(route, by: api).data(api: api)
        }
        let key = USDZLocalFileStore.cacheKey(
            kind: embed.reference.kind,
            workspaceID: embed.reference.workspaceID ?? workspaceId,
            sessionID: embed.reference.sourceSessionID ?? sessionId,
            worktreeID: worktreeId,
            path: path
        )
        return try await USDZLocalFileStore.shared.store(
            key: key,
            pathExtension: (path as NSString).pathExtension,
            data: data
        )
    }

    private func markdownMediaSource(
        api: APIClient,
        path: String,
        reference: ResourceReference,
        mimeType: (String?) -> String?
    ) async throws -> AuthenticatedMediaSource {
        // Exact session readers keep their captured origin even without runtime metadata.
        if case .sessionFile = source {
            let pathExtension = (path as NSString).pathExtension
            return try await mediaSource(
                api: api, path: path,
                contentTypeHint: mimeType(pathExtension),
                sourceFileExtension: pathExtension
            )
        }
        guard let written = MarkdownVideoMediaSourceRoute.resolve(
            filePath: path,
            kind: reference.kind,
            referenceWorkspaceID: reference.workspaceID,
            workspaceID: workspaceId,
            sessionID: sessionId,
            worktreeID: worktreeId,
            workspaceRuntime: workspaceRuntime
        ) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let route = await served(written, by: api)
        let pathExtension = (route.path as NSString).pathExtension
        let contentType = mimeType(pathExtension)
        switch route {
        case .host(let path):
            return try await api.makeHostFileMediaSource(
                path: path,
                contentTypeHint: contentType,
                sourceFileExtension: pathExtension
            )
        case .session(_, let sessionID, let path):
            return try await api.makeSessionFileMediaSource(
                sessionId: sessionID,
                path: path,
                contentTypeHint: contentType,
                sourceFileExtension: pathExtension
            )
        case .workspace(let workspaceID, let path, let worktreeID):
            return try await api.makeWorkspaceMediaSource(
                workspaceId: workspaceID,
                path: path,
                worktreeId: worktreeID,
                contentTypeHint: contentType,
                sourceFileExtension: pathExtension
            )
        }
    }
}
