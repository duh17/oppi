import Foundation

enum HostFileResolvedPathHeaders {
    static let resolvedPathField = "X-Oppi-Resolved-Path"

    static func resolvedPath(from response: URLResponse) -> String? {
        guard let http = response as? HTTPURLResponse else { return nil }
        let raw = http.value(forHTTPHeaderField: resolvedPathField)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw, !raw.isEmpty else { return nil }
        return decode(raw)
    }

    /// Inverse of the server's `encodeURIComponent` header encoding, which
    /// keeps `/` literal so ASCII paths stay readable on the wire.
    static func decode(_ raw: String) -> String? {
        guard let decoded = raw.removingPercentEncoding, decoded.hasPrefix("/") else {
            return nil
        }
        return decoded
    }
}

/// The editor's read of a file that is not there yet: there is no ETag, and the
/// first save creates the file (`If-None-Match: *`).
let workspaceFileCreatableHeader = "X-Oppi-Creatable"

// MARK: - Current-file URLs

extension APIClient {
    /// Namespace a current-file path resolves in. It selects resolution only;
    /// pairing/auth is the host-file gate and sandbox paths stay confined.
    enum CurrentFileOrigin: Sendable, Hashable {
        /// Absolute or `~/` owner-host path.
        case host
        case workspace(workspaceId: String, worktreeId: String?)
        /// Workspace session cwd; the server resolves the session by id.
        case session(sessionId: String)
        /// An editable Skill's own files, by Skill-relative path.
        case skill(skillId: String)
        /// Pi's own agent files (`SYSTEM.md`, `prompts/`), by agent-relative path.
        case pi
        /// Oppi's own prompt texts (`prompts/output-guide.md`), by data-directory-relative path.
        case oppi
        /// The file an item of the server's shows as (`PlaceItemPage`), at one version; it has no
        /// path, sidecars or media info.
        case item(id: String, rev: String)
    }

    /// `/files/current` and its per-file companions, which take the same query.
    private enum CurrentFileRoute {
        case bytes, sidecars, mediaInfo

        var pathSegments: [String] {
            switch self {
            case .bytes: ["files", "current"]
            case .sidecars: ["files", "current", "sidecars"]
            case .mediaInfo: ["files", "current", "media-info"]
            }
        }
    }

    private func makeCurrentFileURL(
        _ origin: CurrentFileOrigin,
        path: String,
        pageRoot: String? = nil,
        route: CurrentFileRoute = .bytes
    ) throws -> URL {
        var queryItems: [URLQueryItem]
        switch origin {
        case .item(let id, let rev):
            return try makeURL(pathSegments: ["items", id, "content"], queryItems: [URLQueryItem(name: "rev", value: rev)])
        case .host:
            queryItems = [URLQueryItem(name: "origin", value: "host")]
        case .workspace(let workspaceId, let worktreeId):
            queryItems = [
                URLQueryItem(name: "origin", value: "workspace"),
                URLQueryItem(name: "workspaceId", value: workspaceId),
            ] + workspaceWorktreeQueryItems(worktreeId)
        case .session(let sessionId):
            queryItems = [
                URLQueryItem(name: "origin", value: "session"),
                URLQueryItem(name: "sessionId", value: sessionId),
            ]
        case .skill(let skillId):
            queryItems = [
                URLQueryItem(name: "origin", value: "skill"),
                URLQueryItem(name: "skillId", value: skillId),
            ]
        case .pi:
            queryItems = [URLQueryItem(name: "origin", value: "pi")]
        case .oppi:
            queryItems = [URLQueryItem(name: "origin", value: "oppi")]
        }
        queryItems.append(URLQueryItem(name: "path", value: path))
        if let pageRoot { queryItems.append(URLQueryItem(name: "pageRoot", value: pageRoot)) }
        return try makeURL(pathSegments: route.pathSegments, queryItems: queryItems)
    }

    private func makeWorkspaceContentsURL(
        workspaceId: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        directory: Bool = false
    ) throws -> URL {
        let normalizedPath = path == "/" ? "" : path
        let trailingSlash = directory || normalizedPath.hasSuffix("/")
        return try makeURL(
            pathSegments: ["workspaces", workspaceId, "contents"],
            appendedPath: normalizedPath,
            queryItems: queryItems,
            trailingSlash: trailingSlash
        )
    }

    private func makeHostContentsURL(path: String, queryItems: [URLQueryItem] = [], directory: Bool = false) throws -> URL {
        let normalizedPath = path == "/" ? "" : path
        let trailingSlash = directory || normalizedPath.hasSuffix("/")
        return try makeURL(
            pathSegments: ["host", "contents"],
            appendedPath: normalizedPath,
            queryItems: queryItems,
            trailingSlash: trailingSlash
        )
    }

    private static func listingCursorQueryItems(_ after: String?) -> [URLQueryItem] {
        after.map { [URLQueryItem(name: "after", value: $0)] } ?? []
    }
}

// MARK: - File reads and the file browser

extension APIClient {
    /// Fetch raw data for a workspace file or an external path reported by the session.
    func getSessionFileData(sessionId: String, path: String) async throws -> Data {
        try await get(url: makeCurrentFileURL(.session(sessionId: sessionId), path: path))
    }

    /// List entries in a workspace directory (or a session's own directory when `sessionId` is set).
    ///
    /// Pass an empty string or "/" for the workspace root. Subdirectory paths
    /// should include a trailing slash (e.g. "src/").
    ///
    /// One page of up to 1000 entries: pass the previous page's `next` as
    /// `after` for the one after it (`DirectoryListingResponse.next`).
    func listWorkspaceDirectory(
        workspaceId: String,
        path: String = "",
        worktreeId: String? = nil,
        sessionId: String? = nil,
        after: String? = nil
    ) async throws -> DirectoryListingResponse {
        let sessionItems = sessionId.flatMap { $0.isEmpty ? nil : [URLQueryItem(name: "sessionId", value: $0)] } ?? []
        return try await get(
            url: makeWorkspaceContentsURL(
                workspaceId: workspaceId,
                path: path,
                queryItems: workspaceWorktreeQueryItems(worktreeId) + sessionItems + Self.listingCursorQueryItems(after),
                directory: true
            ),
            as: DirectoryListingResponse.self
        )
    }

    /// What `path`, as written in chat `sessionId` (without: in a document of the workspace), names on the server
    /// (`capabilities.namedPaths`). `near`: the folders its message names near it.
    func namedPath(_ path: String, near: [String] = [], workspaceId: String, sessionId: String?) async throws -> NamedPathAnswer {
        try await get(
            url: makeURL(
                pathSegments: ["workspaces", workspaceId, "named-path"],
                queryItems: [URLQueryItem(name: "path", value: path)] + near.map { URLQueryItem(name: "near", value: $0) }
                    + (sessionId.flatMap { $0.isEmpty ? nil : [URLQueryItem(name: "sessionId", value: $0)] } ?? [])
            ),
            as: NamedPathAnswer.self
        )
    }

    /// Whether each of `paths` names something the person may open, in their order (`capabilities.namedPaths` 2):
    /// `file`, `directory`, `none`, or `unknown` for one the server didn't get to.
    func namedPaths(_ paths: [NamedPaths.Question], workspaceId: String, sessionId: String?) async throws -> [String] {
        struct Asked: Encodable { let sessionId: String?, paths: [NamedPaths.Question] }
        struct Answer: Decodable { let kinds: [String] }
        let workspace = workspaceId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? workspaceId
        return try await post(
            "/workspaces/\(workspace)/named-paths", body: Asked(sessionId: sessionId, paths: paths), as: Answer.self
        ).kinds
    }

    /// List entries in the connected server's home directory, one page at a
    /// time like `listWorkspaceDirectory`.
    ///
    /// Pass an empty string or "/" for `~`. Subdirectory paths are
    /// home-relative and should include a trailing slash (e.g. "Documents/").
    func listHostDirectory(path: String = "", after: String? = nil) async throws -> DirectoryListingResponse {
        try await get(
            url: makeHostContentsURL(path: path, queryItems: Self.listingCursorQueryItems(after), directory: true),
            as: DirectoryListingResponse.self
        )
    }

    /// Folder `path` as `~/…`, the only computer-wide folders a server lists. A full path is one when the server lists
    /// it: the home folder is then the first folder on the way to it that the server lists.
    func hostHomePath(_ path: String) async -> String? {
        guard path.hasPrefix("/") else { return path == "~" || path.hasPrefix("~/") ? path : nil }
        func lists(_ folder: String) async -> Bool {
            // One segment: the server reads its slashes as the full path they are.
            guard let url = try? makeURL(pathSegments: ["host", "contents", folder], trailingSlash: true) else { return false }
            return (try? await get(url: url, as: DirectoryListingResponse.self)) != nil
        }
        guard await lists(path) else { return nil }
        let names = path.split(separator: "/")
        for count in 1 ... max(1, names.count) where await lists("/" + names.prefix(count).joined(separator: "/")) {
            return (["~"] + names.dropFirst(count).map(String.init)).joined(separator: "/")
        }
        return nil
    }

    /// Fetch the complete file index for client-side fuzzy search.
    ///
    /// Returns all workspace-relative file paths in a single response, with
    /// the index's version. Holding that version asks with `If-None-Match`,
    /// so an unchanged index answers `.notModified` without the list.
    func fetchFileIndex(
        workspaceId: String,
        worktreeId: String? = nil,
        sessionId: String? = nil,
        holding held: FileVersion? = nil
    ) async throws -> VersionedRead<FileIndexResponse> {
        let sessionItems = sessionId.flatMap { $0.isEmpty ? nil : [URLQueryItem(name: "sessionId", value: $0)] } ?? []
        let url = try makeURL(
            pathSegments: ["workspaces", workspaceId, "paths"],
            queryItems: workspaceWorktreeQueryItems(worktreeId) + sessionItems
        )
        return try await versionedRead(url, holding: held) { try JSONDecoder().decode(FileIndexResponse.self, from: $0) }
    }

    /// Fetch a workspace file in browse mode (text/code files, not just images).
    ///
    /// Returns raw file content as `Data`. For text files, decode to String with UTF-8.
    func browseWorkspaceFile(workspaceId: String, path: String, worktreeId: String? = nil) async throws -> Data {
        try await get(url: makeCurrentFileURL(.workspace(workspaceId: workspaceId, worktreeId: worktreeId), path: path))
    }

    /// Exact-path existence check for an owner host file. 404 is unresolved.
    /// A 200 response yields the server's canonical realpath when present.
    func resolveHostFile(path: String) async throws -> String? {
        let url = try makeCurrentFileURL(.host, path: path)
        do {
            let (_, response) = try await request("HEAD", url: url)
            try checkStatus(response, data: Data())
            return HostFileResolvedPathHeaders.resolvedPath(from: response) ?? path
        } catch let APIError.server(status, _) where status == 404 {
            return nil
        }
    }

    /// Fetch an authenticated owner-host file through the host-origin current-file read.
    func browseHostFile(path: String) async throws -> Data {
        try await browseHostFileContent(path: path).data
    }

    /// Keep the server's canonical path with the bytes from the same GET: a `~/` or
    /// symlinked file's Markdown resolves its relative links from it.
    func browseHostFileContent(path: String) async throws -> (data: Data, resolvedPath: String?) {
        let (data, response) = try await request("GET", url: makeCurrentFileURL(.host, path: path))
        try checkStatus(response, data: data)
        return (data, HostFileResolvedPathHeaders.resolvedPath(from: response))
    }

    /// A file's size and version, read without its bytes (a `HEAD` of the
    /// current-file read); nil when the file is not there.
    func currentFileHead(_ origin: CurrentFileOrigin, path: String) async throws -> RemoteFileHead? {
        do {
            let url = try makeCurrentFileURL(origin, path: path)
            let (_, response) = try await request("HEAD", url: url)
            try checkStatus(response, data: Data())
            guard let http = response as? HTTPURLResponse else { return nil }
            return RemoteFileHead(response: http, location: url)
        } catch let APIError.server(status, _) where status == 404 {
            return nil
        }
    }

    /// A file's bytes and their version through the current-file read of
    /// `origin`. Holding a version of this same read asks with
    /// `If-None-Match`: an unchanged file answers `.notModified` with no bytes.
    /// A held version from another location is not sent; that read returns the
    /// bytes.
    func currentFileRead(
        _ origin: CurrentFileOrigin,
        path: String,
        holding held: FileVersion? = nil
    ) async throws -> FileRead {
        try await versionedRead(try makeCurrentFileURL(origin, path: path), holding: held) { $0 }
    }

    /// A file's bytes through the current-file read of `origin`, for a reader
    /// that keeps no copy (so holds no version to send). `pageRoot` makes it an
    /// HTML page's read of that folder, which the server holds to it.
    func currentFileData(_ origin: CurrentFileOrigin, path: String, pageRoot: String? = nil) async throws -> Data {
        try await get(url: makeCurrentFileURL(origin, path: path, pageRoot: pageRoot))
    }

    /// A GET of `url` holding `held` (`FileVersion.ifNoneMatch`). The HTTP cache
    /// is off for every Oppi request, so a `304` reaches the caller.
    private func versionedRead<Body: Sendable>(
        _ url: URL,
        holding held: FileVersion?,
        body: (Data) throws -> Body
    ) async throws -> VersionedRead<Body> {
        let ifNoneMatch = held?.ifNoneMatch(for: url)
        let (data, response) = try await performAuthorized {
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            req.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
            return req
        }
        if let held, ifNoneMatch != nil, (response as? HTTPURLResponse)?.statusCode == 304 {
            return .notModified(held)
        }
        try checkStatus(response, data: data)
        return .modified(try body(data), version: FileVersion(location: url, response: response))
    }

    /// Same-stem timed-text sidecar names beside an existing media file.
    func listCurrentFileSidecars(_ origin: CurrentFileOrigin, mediaPath: String) async throws -> [String] {
        struct Response: Decodable { let names: [String] }
        return try await get(url: makeCurrentFileURL(origin, path: mediaPath, route: .sidecars), as: Response.self).names
    }
}

// MARK: - File Editing

extension APIClient {
    /// Editing capability for this server and owner. Nil means read-only:
    /// workspace files need `workspaceFileEditing`, Skill files `skillFileEditing`,
    /// Pi's own agent files `piFileEditing`, Oppi's prompt texts `oppiFileEditing`, host files
    /// `fileEditOrigins`.
    func fileEditingCapability(
        for owner: WorkspaceFileEditIdentity.Owner
    ) -> ServerInfo.WorkspaceFileEditingCapability? {
        let capability: ServerInfo.WorkspaceFileEditingCapability? = switch owner {
        case .workspace: workspaceFileEditing
        case .skill: skillFileEditing
        case .pi: piFileEditing
        case .oppi: oppiFileEditing
        case .host: fileEditOrigins
        // A record's prompt is edited through its own route, which every server of
        // this version answers; it has no file-editing capability to check.
        case .agent, .schedule: nil
        }
        guard let capability, capability.version >= 1, capability.maxBytes > 0 else { return nil }
        return capability
    }

    /// The editor's read: the exact bytes with their strong ETag, or — for a file
    /// the server offers to create — an empty base with no tag. Only on servers
    /// that advertise editing for the identity's owner.
    func readFileForEditing(_ identity: WorkspaceFileEditIdentity) async throws -> WorkspaceFileDiskSnapshot {
        guard identity.owner.isFile, fileEditingCapability(for: identity.owner) != nil else {
            throw CocoaError(.featureUnsupported)
        }
        let url = try makeFileEditURL(identity)
        // A host file is tagged only on a read that asks for its owner.
        let (data, response) = try await performAuthorized {
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            req.httpMethod = "GET"
            req.setValue("1", forHTTPHeaderField: fileEditResolveHeader)
            return req
        }
        try checkStatus(response, data: data)
        let http = response as? HTTPURLResponse
        // The server names a file it would let the editor create; the body is
        // empty and there is no version to overwrite.
        let creatable = http?.value(forHTTPHeaderField: workspaceFileCreatableHeader) != nil
        // Every read names a version; a refused one's is not a tag to write over.
        let refused = http?.value(forHTTPHeaderField: fileEditRefusalHeader) != nil
        let etag = creatable || refused ? nil : http?.value(forHTTPHeaderField: "ETag")
        return WorkspaceFileDiskSnapshot(bytes: data, etag: etag, creatable: creatable)
    }

    func readFileForEditingOutcome(_ identity: WorkspaceFileEditIdentity) async -> WorkspaceFileReadOutcome {
        do {
            let snapshot = try await readFileForEditing(identity)
            return snapshot.creatable ? .creatable : .snapshot(snapshot)
        } catch let APIError.server(status, _) where status == 404 {
            return .missing
        } catch let APIError.codedServer(status, _, _) where status == 404 {
            return .missing
        } catch {
            return .failed
        }
    }

    /// Who edits the file a reader read at `location`, and that read's bytes and
    /// tag: one `GET /files/current` with `X-Oppi-Edit-Resolve`, through the
    /// origin the reader used. The server follows the path to its canonical file
    /// and names the origin that owns it, so a chat link, an Org `file:` link,
    /// and the workspace tree all edit one file the same way. A read through a
    /// sandbox session stays inside its sandbox. A failed read is `.unresolved`.
    func resolveFileForEditing(_ location: FileEditLocation) async -> FileEditResolution {
        do {
            let url = try makeCurrentFileURL(location.origin, path: location.path)
            let (data, response) = try await performAuthorized {
                var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                req.setValue("1", forHTTPHeaderField: fileEditResolveHeader)
                return req
            }
            guard let http = response as? HTTPURLResponse else { return .unresolved }
            return FileEditResolution(response: http, body: data, serverId: location.serverId)
        } catch {
            return .unresolved
        }
    }

    /// Guarded write of one text file. The only file-write URL this client builds:
    /// `PUT /files/current` with `origin=workspace`, `origin=skill`, `origin=pi`,
    /// or `origin=host`, raw bytes, and one precondition — the version it
    /// overwrites, or `If-None-Match: *` for a file it read as absent.
    func writeEditedFile(
        _ identity: WorkspaceFileEditIdentity,
        bytes: Data,
        condition: WorkspaceFileWriteCondition
    ) async -> WorkspaceFileWriteOutcome {
        guard identity.owner.isFile, fileEditingCapability(for: identity.owner) != nil else {
            return .rejected(status: 0, message: "Editing is not available on this server")
        }
        if case .version(let tag) = condition, tag.isEmpty || tag == "*" {
            return .rejected(status: 0, message: "Editing is not available on this server")
        }
        let data: Data
        let response: URLResponse
        do {
            let url = try makeFileEditURL(identity)
            (data, response) = try await performAuthorized {
                var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                req.httpMethod = "PUT"
                req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                switch condition {
                case .version(let tag):
                    req.setValue(tag, forHTTPHeaderField: "If-Match")
                case .absent:
                    req.setValue("*", forHTTPHeaderField: "If-None-Match")
                }
                req.httpBody = bytes
                return req
            }
        } catch {
            return WorkspaceFileWriteFailureClassifier.outcome(for: error)
        }
        guard let http = response as? HTTPURLResponse else { return .unknown }
        switch http.statusCode {
        case 200:
            struct Body: Decodable { let etag: String }
            guard let body = try? JSONDecoder().decode(Body.self, from: data), !body.etag.isEmpty else {
                return .unknown
            }
            return .saved(etag: body.etag)
        case 412:
            return .stale
        case 404:
            return .missing
        default:
            struct ErrorBody: Decodable { let error: String }
            let message = (try? JSONDecoder().decode(ErrorBody.self, from: data).error)
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            return .rejected(status: http.statusCode, message: message)
        }
    }

    private func makeFileEditURL(_ identity: WorkspaceFileEditIdentity) throws -> URL {
        let origin: CurrentFileOrigin = switch identity.owner {
        case .workspace(let workspaceId, let worktreeId): .workspace(workspaceId: workspaceId, worktreeId: worktreeId)
        case .skill(let skillId): .skill(skillId: skillId)
        case .pi: .pi
        case .oppi: .oppi
        case .host: .host
        case .agent, .schedule: throw CocoaError(.featureUnsupported)
        }
        return try makeCurrentFileURL(origin, path: identity.path)
    }
}

// MARK: - Media sources

extension APIClient {
    func makeHostFileMediaSource(
        path: String,
        contentTypeHint: String? = nil,
        sourceFileExtension: String? = nil
    ) throws -> AuthenticatedMediaSource {
        try makeCurrentFileMediaSource(
            .host,
            path: path,
            contentTypeHint: contentTypeHint,
            sourceFileExtension: sourceFileExtension
        )
    }

    /// Build a bearer-authenticated media source for AVPlayer resource loading.
    ///
    /// AVPlayer receives a local `oppi-media://` asset URL. The resource loader
    /// translates byte-range requests to the workspace-origin current-file URL with the normal
    /// `Authorization: Bearer ...` header.
    func makeWorkspaceMediaSource(
        workspaceId: String,
        path: String,
        worktreeId: String? = nil,
        contentTypeHint: String? = nil,
        sourceFileExtension: String? = nil
    ) throws -> AuthenticatedMediaSource {
        try makeCurrentFileMediaSource(
            .workspace(workspaceId: workspaceId, worktreeId: worktreeId),
            path: path,
            contentTypeHint: contentTypeHint,
            sourceFileExtension: sourceFileExtension
        )
    }

    /// Build a bearer-authenticated, range-capable media source for a file
    /// addressable through the owning session's session-origin current-file read.
    func makeSessionFileMediaSource(
        sessionId: String,
        path: String,
        contentTypeHint: String? = nil,
        sourceFileExtension: String? = nil
    ) throws -> AuthenticatedMediaSource {
        try makeCurrentFileMediaSource(
            .session(sessionId: sessionId),
            path: path,
            contentTypeHint: contentTypeHint,
            sourceFileExtension: sourceFileExtension
        )
    }

    func makeCurrentFileMediaSource(
        _ origin: CurrentFileOrigin,
        path: String,
        contentTypeHint: String?,
        sourceFileExtension: String?
    ) throws -> AuthenticatedMediaSource {
        let hasMediaInfo = if case .item = origin { false } else { true }
        return AuthenticatedMediaSource(
            url: try makeCurrentFileURL(origin, path: path),
            authorizationProvider: mediaAuthorizationProvider(),
            tlsCertFingerprint: tlsCertFingerprint,
            tlsServerName: environment.tlsServerName,
            contentTypeHint: contentTypeHint,
            sourceFileExtension: sourceFileExtension,
            mediaInfoURL: hasMediaInfo ? try makeCurrentFileURL(origin, path: path, route: .mediaInfo) : nil,
            session: pinnedSession
        )
    }

    /// Build a bearer-authenticated media source for a session attachment.
    func makeSessionAttachmentMediaSource(
        sessionId: String,
        attachmentId: String,
        contentTypeHint: String? = nil,
        sourceFileExtension: String? = nil
    ) throws -> AuthenticatedMediaSource {
        AuthenticatedMediaSource(
            url: try makeURL(pathSegments: ["sessions", sessionId, "attachments", attachmentId]),
            authorizationProvider: mediaAuthorizationProvider(),
            tlsCertFingerprint: tlsCertFingerprint,
            tlsServerName: environment.tlsServerName,
            contentTypeHint: contentTypeHint,
            sourceFileExtension: sourceFileExtension,
            session: pinnedSession
        )
    }
}
